import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immich_mobile/domain/models/upload/resumable_upload.model.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.dart';

void main() {
  const endpoint = 'https://example.test';

  late File file;
  late ResumableUploadRequest request;

  setUp(() async {
    final tempDir = await Directory.systemTemp.createTemp('resumable_transport_test');
    file = File('${tempDir.path}/photo.jpg')..writeAsBytesSync(List.generate(10, (i) => i));
    addTearDown(() => tempDir.delete(recursive: true));
    request = ResumableUploadRequest(
      localAssetId: 'local-1',
      file: file,
      filename: 'photo.jpg',
      deviceAssetId: 'device-asset-1',
      deviceId: 'device-1',
      checksum: Uint8List.fromList(List.generate(20, (i) => i)),
      fileCreatedAt: DateTime.utc(2026, 11, 29, 12),
      fileModifiedAt: DateTime.utc(2026, 11, 29, 12),
    );
  });

  HttpResumableUploadTransport transportWith(MockClient client) {
    return HttpResumableUploadTransport(client: client, headers: () => {}, endpoint: endpoint);
  }

  test('startUpload sends structured asset data and returns the session id from Location', () async {
    http.BaseRequest? captured;
    final client = MockClient((http.BaseRequest req) async {
      captured = req;
      return http.Response('', 201, headers: {'location': '/upload/abc-123'});
    });
    final transport = transportWith(client);

    final result = await transport.startUpload(request, [1, 2, 3, 4, 5]);

    expect(result.outcome, StartUploadOutcome.started);
    expect(result.start!.uploadId, 'abc-123');
    expect(result.start!.uploadedBytes, 5);
    final headers = captured!.headers;
    expect(headers['x-immich-asset-data'], contains('device-asset-id="device-asset-1"'));
    expect(headers['x-immich-asset-data'], contains('filename="photo.jpg"'));
    expect(headers['repr-digest'], startsWith('sha=:'));
    expect(headers['upload-length'], '10');
    expect(headers['upload-draft-interop-version'], '6');
    expect(headers['upload-complete'], '?0');
  });

  test('startUpload returns completed on 200', () async {
    final client = MockClient((_) async => http.Response(jsonEncode({'id': 'asset-9'}), 200));
    final result = await transportWith(client).startUpload(request, List.generate(10, (i) => i));

    expect(result.outcome, StartUploadOutcome.completed);
    expect(result.start!.completedAssetId, 'asset-9');
  });

  test('startUpload maps duplicate errors to alreadyExists and incompleteExists', () async {
    final completedClient = MockClient(
      (_) async => http.Response(
        jsonEncode({'type': 'completed-upload', 'message': 'Asset already exists'}),
        400,
        headers: {'content-type': 'application/problem+json'},
      ),
    );
    final completed = await transportWith(completedClient).startUpload(request, [1]);
    expect(completed.outcome, StartUploadOutcome.alreadyExists);

    final incompleteClient = MockClient((_) async => http.Response('Incomplete asset already exists', 500));
    final incomplete = await transportWith(incompleteClient).startUpload(request, [1]);
    expect(incomplete.outcome, StartUploadOutcome.incompleteExists);
  });

  test('appendChunk sends offset and final flag, parses 204 offset and 200 completion', () async {
    final midClient = MockClient((http.BaseRequest req) async {
      expect(req.headers['upload-offset'], '5');
      expect(req.headers['upload-complete'], '?0');
      expect(req.headers['content-type'], 'application/partial-upload');
      return http.Response('', 204, headers: {'upload-offset': '8'});
    });
    final mid = await transportWith(
      midClient,
    ).appendChunk(uploadId: 'abc-123', offset: 5, chunk: [1, 2, 3], totalSize: 10, isFinal: false);
    expect(mid.uploadedBytes, 8);
    expect(mid.completedAssetId, isNull);

    final finalClient = MockClient((http.BaseRequest req) async {
      expect(req.headers['upload-complete'], '?1');
      return http.Response(jsonEncode({'id': 'asset-9'}), 200);
    });
    final done = await transportWith(
      finalClient,
    ).appendChunk(uploadId: 'abc-123', offset: 8, chunk: [1, 2], totalSize: 10, isFinal: true);
    expect(done.completedAssetId, 'asset-9');
    expect(done.uploadedBytes, 10);
  });

  test('getUploadStatus parses offset and completion, throws on 404', () async {
    final client = MockClient(
      (_) async => http.Response('', 204, headers: {'upload-offset': '7', 'upload-complete': '?0'}),
    );
    final status = await transportWith(client).getUploadStatus('abc-123');
    expect(status.uploadedBytes, 7);
    expect(status.isComplete, isFalse);

    final missing = MockClient((_) async => http.Response('', 404));
    await expectLater(transportWith(missing).getUploadStatus('abc-123'), throwsA(isA<UploadNotFoundException>()));
  });

  test('getUploadOptions parses Upload-Limit', () async {
    final client = MockClient(
      (_) async => http.Response('', 204, headers: {'upload-limit': 'min-size=1, max-append-size=5242880'}),
    );
    final limits = await transportWith(client).getUploadOptions();
    expect(limits.minSize, 1);
    expect(limits.maxAppendSize, 5242880);
  });

  test('lookupAssetIdByChecksum posts the checksum and returns the asset id', () async {
    String? capturedBody;
    final client = MockClient((http.Request req) async {
      capturedBody = req.body;
      return http.Response(
        jsonEncode({
          'results': [
            {'id': 'device-asset-1', 'action': 'reject', 'reason': 'duplicate', 'assetId': 'asset-5'},
          ],
        }),
        200,
      );
    });
    final assetId = await transportWith(client).lookupAssetIdByChecksum('device-asset-1', request.checksum);
    expect(assetId, 'asset-5');
    final body = jsonDecode(capturedBody!) as Map<String, dynamic>;
    expect((body['assets'] as List).first['checksum'], '000102030405060708090a0b0c0d0e0f10111213');
  });
}
