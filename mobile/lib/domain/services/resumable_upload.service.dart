import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:immich_mobile/data/db/main/table/upload/resumable_upload.drift.dart';
import 'package:immich_mobile/domain/models/upload/resumable_upload.model.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.dart';
import 'package:logging/logging.dart';

String checksumToHex(Uint8List checksum) {
  return checksum.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

class ResumableUploadService {
  ResumableUploadService(this._transport, this._progress, {int? defaultChunkSize})
    : _defaultChunkSize = defaultChunkSize ?? kDefaultResumableChunkSize;

  final ResumableUploadTransport _transport;
  final ResumableUploadProgressRepository _progress;
  final int _defaultChunkSize;
  final _log = Logger('ResumableUploadService');

  Future<List<ResumableUploadEntityData>> pendingUploads() {
    return _progress.getAllPending();
  }

  Future<void> cancelUpload(String localAssetId) async {
    final saved = await _progress.getByLocalAssetId(localAssetId);
    if (saved == null) {
      return;
    }
    if (saved.uploadId != null) {
      try {
        await _transport.cancelUpload(saved.uploadId!);
      } catch (error) {
        _log.warning('Failed to cancel server upload ${saved.uploadId}', error);
      }
    }
    await _progress.deleteByLocalAssetId(localAssetId);
  }

  Future<ResumableUploadResult> upload(
    ResumableUploadRequest request, {
    void Function(ResumableUploadProgress progress)? onProgress,
    Completer<void>? cancelToken,
  }) async {
    final fileSize = await request.file.length();
    final checksumHex = checksumToHex(request.checksum);
    final saved = await _progress.getByLocalAssetId(request.localAssetId);

    var chunkSize = _defaultChunkSize;
    try {
      final limits = await _transport.getUploadOptions();
      if (limits.maxAppendSize != null && limits.maxAppendSize! > 0) {
        chunkSize = chunkSize < limits.maxAppendSize! ? chunkSize : limits.maxAppendSize!;
      }
    } catch (error) {
      _log.fine('Could not fetch upload limits, using default chunk size', error);
    }

    String? uploadId = saved?.uploadId;
    var uploadedBytes = 0;

    if (saved != null && saved.checksum == checksumHex && saved.fileSize == fileSize) {
      chunkSize = saved.chunkSize;
      uploadedBytes = saved.uploadedBytes;
    } else if (saved != null) {
      await _progress.deleteByLocalAssetId(request.localAssetId);
    }

    void reportProgress() {
      onProgress?.call(
        ResumableUploadProgress(
          localAssetId: request.localAssetId,
          uploadId: uploadId,
          uploadedBytes: uploadedBytes,
          fileSize: fileSize,
        ),
      );
    }

    Future<void> persist() {
      return _progress.upsertProgress(
        localAssetId: request.localAssetId,
        uploadId: uploadId,
        checksum: checksumHex,
        fileSize: fileSize,
        uploadedBytes: uploadedBytes,
        chunkSize: chunkSize,
        filename: request.filename,
        deviceAssetId: request.deviceAssetId,
        deviceId: request.deviceId,
        fileCreatedAt: request.fileCreatedAt,
        fileModifiedAt: request.fileModifiedAt,
        isFavorite: request.isFavorite,
        livePhotoVideoId: request.livePhotoVideoId,
        iCloudId: request.iCloudId,
      );
    }

    bool isCancelled() => cancelToken?.isCompleted ?? false;

    try {
      if (uploadId != null) {
        try {
          final status = await _transport.getUploadStatus(uploadId);
          if (status.isComplete) {
            await _progress.deleteByLocalAssetId(request.localAssetId);
            return ResumableUploadResult.completed(uploadId, uploadedBytes: fileSize);
          }
          uploadedBytes = status.uploadedBytes;
          await persist();
        } on UploadNotFoundException {
          uploadId = null;
          uploadedBytes = 0;
          await _progress.deleteByLocalAssetId(request.localAssetId);
        }
      }

      final file = await request.file.open();

      try {
        while (uploadedBytes < fileSize) {
          if (isCancelled()) {
            await cancelUpload(request.localAssetId);
            return ResumableUploadResult.cancelled(uploadedBytes: uploadedBytes);
          }

          final remaining = fileSize - uploadedBytes;
          final length = remaining < chunkSize ? remaining : chunkSize;
          final isFinal = uploadedBytes + length >= fileSize;
          final chunk = await _readChunk(file, uploadedBytes, length);

          if (uploadId == null) {
            final outcome = await _transport.startUpload(request, chunk);
            switch (outcome.outcome) {
              case StartUploadOutcome.completed:
                await _progress.deleteByLocalAssetId(request.localAssetId);
                return ResumableUploadResult.completed(outcome.start!.completedAssetId!, uploadedBytes: fileSize);
              case StartUploadOutcome.alreadyExists:
                await _progress.deleteByLocalAssetId(request.localAssetId);
                return const ResumableUploadResult.alreadyExists();
              case StartUploadOutcome.incompleteExists:
                final recoveredId = await _transport.lookupAssetIdByChecksum(request.deviceAssetId, request.checksum);
                if (recoveredId == null) {
                  return ResumableUploadResult.failed(
                    errorMessage: 'Server has an incomplete upload but its id could not be resolved',
                    uploadedBytes: uploadedBytes,
                  );
                }
                uploadId = recoveredId;
                final status = await _transport.getUploadStatus(uploadId);
                uploadedBytes = status.uploadedBytes;
                await persist();
                reportProgress();
                continue;
              case StartUploadOutcome.started:
                uploadId = outcome.start!.uploadId;
                uploadedBytes = outcome.start!.uploadedBytes;
                if (outcome.start!.limits?.maxAppendSize != null && outcome.start!.limits!.maxAppendSize! > 0) {
                  chunkSize = chunkSize < outcome.start!.limits!.maxAppendSize!
                      ? chunkSize
                      : outcome.start!.limits!.maxAppendSize!;
                }
                await persist();
                reportProgress();
                if (isFinal) {
                  break;
                }
                continue;
            }
          }

          try {
            final appended = await _transport.appendChunk(
              uploadId: uploadId,
              offset: uploadedBytes,
              chunk: chunk,
              totalSize: fileSize,
              isFinal: isFinal,
            );
            uploadedBytes = appended.uploadedBytes;
            await persist();
            reportProgress();
            if (appended.completedAssetId != null) {
              await _progress.deleteByLocalAssetId(request.localAssetId);
              return ResumableUploadResult.completed(appended.completedAssetId!, uploadedBytes: fileSize);
            }
          } on http.ClientException catch (error) {
            _log.warning('Chunk append failed at offset $uploadedBytes, re-syncing with server', error);
            final status = await _transport.getUploadStatus(uploadId);
            if (status.isComplete) {
              await _progress.deleteByLocalAssetId(request.localAssetId);
              return ResumableUploadResult.completed(uploadId, uploadedBytes: fileSize);
            }
            uploadedBytes = status.uploadedBytes;
            await persist();
            reportProgress();
            final retried = await _transport.appendChunk(
              uploadId: uploadId,
              offset: uploadedBytes,
              chunk: await _readChunk(file, uploadedBytes, _chunkLength(fileSize, uploadedBytes, chunkSize)),
              totalSize: fileSize,
              isFinal: uploadedBytes + _chunkLength(fileSize, uploadedBytes, chunkSize) >= fileSize,
            );
            uploadedBytes = retried.uploadedBytes;
            await persist();
            reportProgress();
            if (retried.completedAssetId != null) {
              await _progress.deleteByLocalAssetId(request.localAssetId);
              return ResumableUploadResult.completed(retried.completedAssetId!, uploadedBytes: fileSize);
            }
          }
        }
      } finally {
        await file.close();
      }

      await _progress.deleteByLocalAssetId(request.localAssetId);
      return ResumableUploadResult.completed(uploadId!, uploadedBytes: fileSize);
    } on SocketException catch (error) {
      _log.warning('Upload interrupted at offset $uploadedBytes', error);
      await persist();
      return ResumableUploadResult.failed(errorMessage: error.toString(), uploadedBytes: uploadedBytes);
    } on http.ClientException catch (error) {
      _log.warning('Upload failed at offset $uploadedBytes', error);
      await persist();
      return ResumableUploadResult.failed(errorMessage: error.toString(), uploadedBytes: uploadedBytes);
    }
  }

  int _chunkLength(int fileSize, int offset, int chunkSize) {
    final remaining = fileSize - offset;
    return remaining < chunkSize ? remaining : chunkSize;
  }

  Future<List<int>> _readChunk(RandomAccessFile file, int offset, int length) async {
    await file.setPosition(offset);
    return file.read(length);
  }
}
