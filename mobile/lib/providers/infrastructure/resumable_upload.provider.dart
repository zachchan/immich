import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/services/resumable_upload.service.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';

final resumableUploadTransportProvider = Provider<ResumableUploadTransport>((ref) {
  return HttpResumableUploadTransport();
});

final resumableUploadServiceProvider = Provider<ResumableUploadService>((ref) {
  final drift = ref.watch(driftProvider);
  return ResumableUploadService(ref.watch(resumableUploadTransportProvider), drift.resumableUploadProgressRepository);
});
