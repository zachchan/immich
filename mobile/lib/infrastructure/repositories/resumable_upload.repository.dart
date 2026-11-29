import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/data/db/main/table/upload/resumable_upload.drift.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/models/upload/resumable_upload.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.drift.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:logging/logging.dart';

class UploadLimits {
  const UploadLimits({this.maxAppendSize, this.maxAgeSeconds, this.minSize});

  final int? maxAppendSize;
  final int? maxAgeSeconds;
  final int? minSize;

  static UploadLimits parse(String? headerValue) {
    int? maxAppendSize;
    int? maxAgeSeconds;
    int? minSize;
    if (headerValue != null) {
      for (final part in headerValue.split(',')) {
        final kv = part.trim().split('=');
        if (kv.length != 2) {
          continue;
        }
        final value = int.tryParse(kv[1].trim());
        switch (kv[0].trim()) {
          case 'max-append-size':
            maxAppendSize = value;
          case 'max-age':
            maxAgeSeconds = value;
          case 'min-size':
            minSize = value;
        }
      }
    }
    return UploadLimits(maxAppendSize: maxAppendSize, maxAgeSeconds: maxAgeSeconds, minSize: minSize);
  }
}

class StartUploadResult {
  const StartUploadResult({required this.uploadId, required this.uploadedBytes, this.completedAssetId, this.limits});

  const StartUploadResult.completed(String assetId)
    : this(uploadId: assetId, uploadedBytes: -1, completedAssetId: assetId);

  final String uploadId;
  final int uploadedBytes;
  final String? completedAssetId;
  final UploadLimits? limits;
}

class AppendChunkResult {
  const AppendChunkResult({required this.uploadedBytes, this.completedAssetId});

  final int uploadedBytes;
  final String? completedAssetId;
}

class UploadStatusResult {
  const UploadStatusResult({required this.uploadedBytes, required this.isComplete, this.totalSize});

  final int uploadedBytes;
  final bool isComplete;
  final int? totalSize;
}

enum StartUploadOutcome { started, completed, alreadyExists, incompleteExists }

class StartUploadOutcomeResult {
  const StartUploadOutcomeResult(this.outcome, {this.start});

  final StartUploadOutcome outcome;
  final StartUploadResult? start;
}

abstract class ResumableUploadTransport {
  Future<UploadLimits> getUploadOptions();

  Future<StartUploadOutcomeResult> startUpload(ResumableUploadRequest request, List<int> firstChunk);

  Future<AppendChunkResult> appendChunk({
    required String uploadId,
    required int offset,
    required List<int> chunk,
    required int totalSize,
    required bool isFinal,
  });

  Future<UploadStatusResult> getUploadStatus(String uploadId);

  Future<void> cancelUpload(String uploadId);

  Future<String?> lookupAssetIdByChecksum(String deviceAssetId, Uint8List checksum);
}

String _structuredString(String value) {
  return '"${value.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"';
}

String _assetDataHeader(ResumableUploadRequest request) {
  final parts = <String>[
    'device-asset-id=${_structuredString(request.deviceAssetId)}',
    'device-id=${_structuredString(request.deviceId)}',
    'filename=${_structuredString(request.filename)}',
    'file-created-at=${_structuredString(request.fileCreatedAt.toUtc().toIso8601String())}',
    'file-modified-at=${_structuredString(request.fileModifiedAt.toUtc().toIso8601String())}',
    if (request.isFavorite) 'is-favorite=?1',
    if (request.livePhotoVideoId != null) 'live-photo-video-id=${_structuredString(request.livePhotoVideoId!)}',
    if (request.iCloudId != null) 'icloud-id=${_structuredString(request.iCloudId!)}',
  ];
  return parts.join(', ');
}

String _reprDigestHeader(Uint8List checksum) {
  return 'sha=:${base64.encode(checksum)}:';
}

String _uploadIdFromLocation(String? location) {
  if (location == null || location.isEmpty) {
    throw const FormatException('Missing Location header on resumable upload start');
  }
  final uri = Uri.parse(location);
  final segments = uri.pathSegments.where((segment) => segment.isNotEmpty).toList();
  return segments.last;
}

class HttpResumableUploadTransport implements ResumableUploadTransport {
  HttpResumableUploadTransport({http.Client? client, Map<String, String> Function()? headers, String? endpoint})
    : _client = client ?? NetworkRepository.client,
      _headers = headers ?? ApiService.getRequestHeaders,
      _endpointOverride = endpoint;

  final http.Client _client;
  final Map<String, String> Function() _headers;
  final String? _endpointOverride;
  final _log = Logger('HttpResumableUploadTransport');

  String get _endpoint => _endpointOverride ?? Store.get(StoreKey.serverEndpoint);

  Map<String, String> _requestHeaders([Map<String, String>? extra]) {
    return {..._headers(), ...?extra};
  }

  @override
  Future<UploadLimits> getUploadOptions() async {
    final response = await _client.send(
      http.Request('OPTIONS', Uri.parse('$_endpoint/upload'))..headers.addAll(_requestHeaders()),
    );
    final body = await response.stream.bytesToString();
    if (response.statusCode != 204) {
      throw http.ClientException('OPTIONS /upload failed with ${response.statusCode}: $body');
    }
    return UploadLimits.parse(response.headers['upload-limit']);
  }

  @override
  Future<StartUploadOutcomeResult> startUpload(ResumableUploadRequest request, List<int> firstChunk) async {
    final fileSize = await request.file.length();
    final isFinal = firstChunk.length >= fileSize;
    final headers = _requestHeaders({
      'x-immich-asset-data': _assetDataHeader(request),
      'repr-digest': _reprDigestHeader(request.checksum),
      'upload-length': fileSize.toString(),
      'upload-draft-interop-version': kResumableUploadInteropVersion.toString(),
      'upload-complete': isFinal ? '?1' : '?0',
      'content-type': 'application/octet-stream',
      'content-length': firstChunk.length.toString(),
    });
    final streamed = http.StreamedRequest('POST', Uri.parse('$_endpoint/upload'))
      ..headers.addAll(headers)
      ..contentLength = firstChunk.length;
    streamed.sink.add(firstChunk);
    // The close future only completes once the request is being sent, so it must not be awaited here.
    unawaited(streamed.sink.close());
    final response = await _client.send(streamed);
    final body = await response.stream.bytesToString();

    if (response.statusCode == 200) {
      final id = (jsonDecode(body) as Map<String, dynamic>)['id'] as String;
      return StartUploadOutcomeResult(StartUploadOutcome.completed, start: StartUploadResult.completed(id));
    }
    if (response.statusCode == 201) {
      final uploadId = _uploadIdFromLocation(response.headers['location']);
      return StartUploadOutcomeResult(
        StartUploadOutcome.started,
        start: StartUploadResult(
          uploadId: uploadId,
          uploadedBytes: firstChunk.length,
          limits: UploadLimits.parse(response.headers['upload-limit']),
        ),
      );
    }
    if (response.statusCode == 400 && body.contains('completed-upload')) {
      return const StartUploadOutcomeResult(StartUploadOutcome.alreadyExists);
    }
    if (response.statusCode == 500 && body.contains('Incomplete asset already exists')) {
      return const StartUploadOutcomeResult(StartUploadOutcome.incompleteExists);
    }
    _log.warning('POST /upload failed with ${response.statusCode}: $body');
    throw http.ClientException('POST /upload failed with ${response.statusCode}: $body');
  }

  @override
  Future<AppendChunkResult> appendChunk({
    required String uploadId,
    required int offset,
    required List<int> chunk,
    required int totalSize,
    required bool isFinal,
  }) async {
    final headers = _requestHeaders({
      'upload-offset': offset.toString(),
      'upload-length': totalSize.toString(),
      'upload-draft-interop-version': kResumableUploadInteropVersion.toString(),
      'upload-complete': isFinal ? '?1' : '?0',
      'content-type': kPartialUploadContentType,
      'content-length': chunk.length.toString(),
    });
    final streamed = http.StreamedRequest('PATCH', Uri.parse('$_endpoint/upload/$uploadId'))
      ..headers.addAll(headers)
      ..contentLength = chunk.length;
    streamed.sink.add(chunk);
    // The close future only completes once the request is being sent, so it must not be awaited here.
    unawaited(streamed.sink.close());
    final response = await _client.send(streamed);
    final body = await response.stream.bytesToString();

    if (response.statusCode == 200) {
      final id = (jsonDecode(body) as Map<String, dynamic>)['id'] as String;
      return AppendChunkResult(uploadedBytes: totalSize, completedAssetId: id);
    }
    if (response.statusCode == 204) {
      final serverOffset = int.tryParse(response.headers['upload-offset'] ?? '') ?? (offset + chunk.length);
      return AppendChunkResult(uploadedBytes: serverOffset);
    }
    _log.warning('PATCH /upload/$uploadId failed with ${response.statusCode}: $body');
    throw http.ClientException('PATCH /upload/$uploadId failed with ${response.statusCode}: $body');
  }

  @override
  Future<UploadStatusResult> getUploadStatus(String uploadId) async {
    final headers = _requestHeaders({'upload-draft-interop-version': kResumableUploadInteropVersion.toString()});
    final response = await _client.send(
      http.Request('HEAD', Uri.parse('$_endpoint/upload/$uploadId'))..headers.addAll(headers),
    );
    await response.stream.bytesToString();
    if (response.statusCode == 404) {
      throw const UploadNotFoundException();
    }
    if (response.statusCode != 204) {
      throw http.ClientException('HEAD /upload/$uploadId failed with ${response.statusCode}');
    }
    final offset = int.tryParse(response.headers['upload-offset'] ?? '') ?? 0;
    final isComplete = response.headers['upload-complete'] == '?1';
    final totalSize = int.tryParse(response.headers['upload-length'] ?? '');
    return UploadStatusResult(uploadedBytes: offset, isComplete: isComplete, totalSize: totalSize);
  }

  @override
  Future<void> cancelUpload(String uploadId) async {
    final response = await _client.send(
      http.Request('DELETE', Uri.parse('$_endpoint/upload/$uploadId'))..headers.addAll(_requestHeaders()),
    );
    await response.stream.bytesToString();
    if (response.statusCode != 204 && response.statusCode != 404) {
      throw http.ClientException('DELETE /upload/$uploadId failed with ${response.statusCode}');
    }
  }

  @override
  Future<String?> lookupAssetIdByChecksum(String deviceAssetId, Uint8List checksum) async {
    final checksumHex = checksum.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    final request = http.Request('POST', Uri.parse('$_endpoint/assets/bulk-upload-check'))
      ..headers.addAll(_requestHeaders({'content-type': 'application/json'}))
      ..body = jsonEncode({
        'assets': [
          {'id': deviceAssetId, 'checksum': checksumHex},
        ],
      });
    final response = await _client.send(request);
    final body = await response.stream.bytesToString();
    if (response.statusCode != 200) {
      throw http.ClientException('POST /assets/bulk-upload-check failed with ${response.statusCode}: $body');
    }
    final results = (jsonDecode(body) as Map<String, dynamic>)['results'] as List<dynamic>;
    if (results.isEmpty) {
      return null;
    }
    return (results.first as Map<String, dynamic>)['assetId'] as String?;
  }
}

class UploadNotFoundException implements Exception {
  const UploadNotFoundException();
}

@DriftAccessor()
class ResumableUploadProgressRepository extends DatabaseAccessor<Drift> with $ResumableUploadProgressRepositoryMixin {
  ResumableUploadProgressRepository(super.attachedDatabase);

  Drift get _db => attachedDatabase;

  Future<ResumableUploadEntityData?> getByLocalAssetId(String localAssetId) {
    return (_db.select(
      _db.resumableUploadEntity,
    )..where((row) => row.localAssetId.equals(localAssetId))).getSingleOrNull();
  }

  Future<List<ResumableUploadEntityData>> getAllPending() {
    return (_db.select(_db.resumableUploadEntity)..where((row) => row.uploadedBytes.isSmallerThan(row.fileSize))).get();
  }

  Future<void> upsertProgress({
    required String localAssetId,
    required String? uploadId,
    required String checksum,
    required int fileSize,
    required int uploadedBytes,
    required int chunkSize,
    required String filename,
    required String deviceAssetId,
    required String deviceId,
    required DateTime fileCreatedAt,
    required DateTime fileModifiedAt,
    required bool isFavorite,
    String? livePhotoVideoId,
    String? iCloudId,
  }) {
    final row = ResumableUploadEntityCompanion.insert(
      localAssetId: localAssetId,
      uploadId: Value(uploadId),
      checksum: checksum,
      fileSize: fileSize,
      uploadedBytes: Value(uploadedBytes),
      chunkSize: chunkSize,
      filename: filename,
      deviceAssetId: deviceAssetId,
      deviceId: deviceId,
      fileCreatedAt: fileCreatedAt,
      fileModifiedAt: fileModifiedAt,
      isFavorite: Value(isFavorite),
      livePhotoVideoId: Value(livePhotoVideoId),
      iCloudId: Value(iCloudId),
      updatedAt: Value(DateTime.now()),
    );
    return _db.into(_db.resumableUploadEntity).insertOnConflictUpdate(row);
  }

  Future<void> updateUploadedBytes(String localAssetId, int uploadedBytes) {
    return (_db.update(_db.resumableUploadEntity)..where((row) => row.localAssetId.equals(localAssetId))).write(
      ResumableUploadEntityCompanion(uploadedBytes: Value(uploadedBytes), updatedAt: Value(DateTime.now())),
    );
  }

  Future<void> updateUploadId(String localAssetId, String uploadId) {
    return (_db.update(_db.resumableUploadEntity)..where((row) => row.localAssetId.equals(localAssetId))).write(
      ResumableUploadEntityCompanion(uploadId: Value(uploadId), updatedAt: Value(DateTime.now())),
    );
  }

  Future<void> deleteByLocalAssetId(String localAssetId) {
    return (_db.delete(_db.resumableUploadEntity)..where((row) => row.localAssetId.equals(localAssetId))).go();
  }
}
