import 'dart:io';
import 'dart:typed_data';

const int kResumableUploadInteropVersion = 6;
const int kDefaultResumableChunkSize = 5 * 1024 * 1024;
const String kPartialUploadContentType = 'application/partial-upload';

class ResumableUploadRequest {
  const ResumableUploadRequest({
    required this.localAssetId,
    required this.file,
    required this.filename,
    required this.deviceAssetId,
    required this.deviceId,
    required this.checksum,
    required this.fileCreatedAt,
    required this.fileModifiedAt,
    this.isFavorite = false,
    this.livePhotoVideoId,
    this.iCloudId,
  });

  final String localAssetId;
  final File file;
  final String filename;
  final String deviceAssetId;
  final String deviceId;
  final Uint8List checksum;
  final DateTime fileCreatedAt;
  final DateTime fileModifiedAt;
  final bool isFavorite;
  final String? livePhotoVideoId;
  final String? iCloudId;
}

class ResumableUploadProgress {
  const ResumableUploadProgress({
    required this.localAssetId,
    required this.uploadId,
    required this.uploadedBytes,
    required this.fileSize,
  });

  final String localAssetId;
  final String? uploadId;
  final int uploadedBytes;
  final int fileSize;

  double get fraction => fileSize <= 0 ? 0 : uploadedBytes / fileSize;
}

enum ResumableUploadOutcome { completed, alreadyExists, failed, cancelled }

class ResumableUploadResult {
  const ResumableUploadResult({required this.outcome, this.remoteAssetId, this.uploadedBytes = 0, this.errorMessage});

  const ResumableUploadResult.completed(String remoteAssetId, {int uploadedBytes = 0})
    : this(outcome: ResumableUploadOutcome.completed, remoteAssetId: remoteAssetId, uploadedBytes: uploadedBytes);

  const ResumableUploadResult.alreadyExists() : this(outcome: ResumableUploadOutcome.alreadyExists);

  const ResumableUploadResult.failed({String? errorMessage, int uploadedBytes = 0})
    : this(outcome: ResumableUploadOutcome.failed, errorMessage: errorMessage, uploadedBytes: uploadedBytes);

  const ResumableUploadResult.cancelled({int uploadedBytes = 0})
    : this(outcome: ResumableUploadOutcome.cancelled, uploadedBytes: uploadedBytes);

  final ResumableUploadOutcome outcome;
  final String? remoteAssetId;
  final int uploadedBytes;
  final String? errorMessage;

  bool get isSuccess => outcome == ResumableUploadOutcome.completed || outcome == ResumableUploadOutcome.alreadyExists;
  bool get isCancelled => outcome == ResumableUploadOutcome.cancelled;
}
