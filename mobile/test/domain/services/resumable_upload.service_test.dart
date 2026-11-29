import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/upload/resumable_upload.model.dart';
import 'package:immich_mobile/domain/services/resumable_upload.service.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.dart';

class _FakeTransport implements ResumableUploadTransport {
  _FakeTransport({this.failAtOffset, this.headOffset});

  int? failAtOffset;
  int? headOffset;
  int startCalls = 0;
  int appendCalls = 0;
  int headCalls = 0;
  int cancelCalls = 0;
  int serverOffset = 0;
  String? serverUploadId;
  bool serverComplete = false;

  @override
  Future<UploadLimits> getUploadOptions() async => const UploadLimits();

  @override
  Future<StartUploadOutcomeResult> startUpload(ResumableUploadRequest request, List<int> firstChunk) async {
    startCalls++;
    serverUploadId ??= 'up-1';
    serverOffset = firstChunk.length;
    final fileSize = await request.file.length();
    if (firstChunk.length >= fileSize) {
      serverComplete = true;
      return const StartUploadOutcomeResult(
        StartUploadOutcome.completed,
        start: StartUploadResult.completed('asset-1'),
      );
    }
    return StartUploadOutcomeResult(
      StartUploadOutcome.started,
      start: StartUploadResult(uploadId: serverUploadId!, uploadedBytes: serverOffset),
    );
  }

  @override
  Future<AppendChunkResult> appendChunk({
    required String uploadId,
    required int offset,
    required List<int> chunk,
    required int totalSize,
    required bool isFinal,
  }) async {
    appendCalls++;
    if (failAtOffset != null && offset == failAtOffset) {
      throw http.ClientException('simulated network failure');
    }
    serverOffset = offset + chunk.length;
    if (isFinal) {
      serverComplete = true;
      return AppendChunkResult(uploadedBytes: totalSize, completedAssetId: 'asset-1');
    }
    return AppendChunkResult(uploadedBytes: serverOffset);
  }

  @override
  Future<UploadStatusResult> getUploadStatus(String uploadId) async {
    headCalls++;
    if (headOffset == null) {
      throw const UploadNotFoundException();
    }
    return UploadStatusResult(uploadedBytes: headOffset!, isComplete: serverComplete);
  }

  @override
  Future<void> cancelUpload(String uploadId) async {
    cancelCalls++;
    serverOffset = 0;
  }

  @override
  Future<String?> lookupAssetIdByChecksum(String deviceAssetId, Uint8List checksum) async => null;
}

Future<(Drift, ResumableUploadService, _FakeTransport)> _setup({_FakeTransport? transport}) async {
  drift.driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
  final fake = transport ?? _FakeTransport();
  final service = ResumableUploadService(fake, db.resumableUploadProgressRepository, defaultChunkSize: 5);
  return (db, service, fake);
}

ResumableUploadRequest _request(File file, {String localAssetId = 'local-1'}) {
  final bytes = file.readAsBytesSync();
  return ResumableUploadRequest(
    localAssetId: localAssetId,
    file: file,
    filename: 'photo.jpg',
    deviceAssetId: 'device-asset-1',
    deviceId: 'device-1',
    checksum: Uint8List.fromList(sha1.convert(bytes).bytes),
    fileCreatedAt: DateTime.utc(2026, 11, 29, 12),
    fileModifiedAt: DateTime.utc(2026, 11, 29, 12),
  );
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('resumable_upload_test');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  test('fresh upload completes in chunks and clears progress', () async {
    final file = File('${tempDir.path}/photo.jpg')..writeAsBytesSync(List.generate(12, (i) => i));
    final (db, service, fake) = await _setup();
    addTearDown(db.close);

    final progress = <ResumableUploadProgress>[];
    final result = await service.upload(_request(file), onProgress: progress.add);

    expect(result.isSuccess, isTrue);
    expect(result.remoteAssetId, 'asset-1');
    expect(fake.startCalls, 1);
    expect(fake.appendCalls, 2);
    expect(progress.last.uploadedBytes, 12);
    expect(await db.resumableUploadProgressRepository.getByLocalAssetId('local-1'), isNull);
  });

  test('resume after persisted progress uses HEAD offset', () async {
    final file = File('${tempDir.path}/photo.jpg')..writeAsBytesSync(List.generate(12, (i) => i));
    final (db, service, fake) = await _setup(transport: _FakeTransport(headOffset: 5));
    addTearDown(db.close);

    final request = _request(file);
    await db.resumableUploadProgressRepository.upsertProgress(
      localAssetId: request.localAssetId,
      uploadId: 'up-1',
      checksum: checksumToHex(request.checksum),
      fileSize: 12,
      uploadedBytes: 5,
      chunkSize: 5,
      filename: request.filename,
      deviceAssetId: request.deviceAssetId,
      deviceId: request.deviceId,
      fileCreatedAt: request.fileCreatedAt,
      fileModifiedAt: request.fileModifiedAt,
      isFavorite: false,
    );

    final result = await service.upload(request);

    expect(result.isSuccess, isTrue);
    expect(fake.startCalls, 0);
    expect(fake.headCalls, 1);
    expect(fake.appendCalls, 2);
    expect(await db.resumableUploadProgressRepository.getByLocalAssetId('local-1'), isNull);
  });

  test('HEAD 404 restarts the upload from scratch', () async {
    final file = File('${tempDir.path}/photo.jpg')..writeAsBytesSync(List.generate(12, (i) => i));
    final (db, service, fake) = await _setup(transport: _FakeTransport(headOffset: null));
    addTearDown(db.close);

    final request = _request(file);
    await db.resumableUploadProgressRepository.upsertProgress(
      localAssetId: request.localAssetId,
      uploadId: 'up-gone',
      checksum: checksumToHex(request.checksum),
      fileSize: 12,
      uploadedBytes: 5,
      chunkSize: 5,
      filename: request.filename,
      deviceAssetId: request.deviceAssetId,
      deviceId: request.deviceId,
      fileCreatedAt: request.fileCreatedAt,
      fileModifiedAt: request.fileModifiedAt,
      isFavorite: false,
    );

    final result = await service.upload(request);

    expect(result.isSuccess, isTrue);
    expect(fake.headCalls, 1);
    expect(fake.startCalls, 1);
    expect(fake.appendCalls, 2);
  });

  test('chunk failure persists progress and a later call resumes', () async {
    final file = File('${tempDir.path}/photo.jpg')..writeAsBytesSync(List.generate(12, (i) => i));
    final (db, service, fake) = await _setup(transport: _FakeTransport(failAtOffset: 5, headOffset: 5));
    addTearDown(db.close);

    final request = _request(file);
    final failed = await service.upload(request);
    expect(failed.isSuccess, isFalse);
    expect(failed.uploadedBytes, 5);

    final saved = await db.resumableUploadProgressRepository.getByLocalAssetId('local-1');
    expect(saved, isNotNull);
    expect(saved!.uploadedBytes, 5);
    expect(saved.uploadId, 'up-1');

    fake.failAtOffset = null;
    final resumed = await service.upload(request);
    expect(resumed.isSuccess, isTrue);
    expect(resumed.remoteAssetId, 'asset-1');
  });

  test('cancel token cancels the upload and deletes server session and progress', () async {
    final file = File('${tempDir.path}/photo.jpg')..writeAsBytesSync(List.generate(12, (i) => i));
    final (db, service, fake) = await _setup(transport: _FakeTransport(headOffset: 5));
    addTearDown(db.close);

    final request = _request(file);
    await db.resumableUploadProgressRepository.upsertProgress(
      localAssetId: request.localAssetId,
      uploadId: 'up-1',
      checksum: checksumToHex(request.checksum),
      fileSize: 12,
      uploadedBytes: 5,
      chunkSize: 5,
      filename: request.filename,
      deviceAssetId: request.deviceAssetId,
      deviceId: request.deviceId,
      fileCreatedAt: request.fileCreatedAt,
      fileModifiedAt: request.fileModifiedAt,
      isFavorite: false,
    );

    final cancelToken = Completer<void>()..complete();
    final result = await service.upload(request, cancelToken: cancelToken);

    expect(result.isCancelled, isTrue);
    expect(fake.cancelCalls, 1);
    expect(await db.resumableUploadProgressRepository.getByLocalAssetId('local-1'), isNull);
  });

  test('single-chunk file completes on start', () async {
    final file = File('${tempDir.path}/small.jpg')..writeAsBytesSync(List.generate(3, (i) => i));
    final fake = _FakeTransport();
    final (db, service, _) = await _setup(transport: fake);
    addTearDown(db.close);

    final result = await service.upload(_request(file));
    expect(result.isSuccess, isTrue);
    expect(fake.startCalls, 1);
    expect(fake.appendCalls, 0);
  });
}
