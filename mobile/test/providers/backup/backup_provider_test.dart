import 'dart:async';

import 'package:background_downloader/background_downloader.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/utils/upload_speed_calculator.dart';
import 'package:mocktail/mocktail.dart';

class MockForegroundUploadService extends Mock implements ForegroundUploadService {}

class MockBackgroundUploadService extends Mock implements BackgroundUploadService {}

void main() {
  late MockForegroundUploadService foregroundUploadService;
  late MockBackgroundUploadService backgroundUploadService;
  late BackupNotifier notifier;

  setUpAll(() {
    registerFallbackValue(Completer<void>());
    registerFallbackValue(const UploadCallbacks());
  });

  setUp(() {
    foregroundUploadService = MockForegroundUploadService();
    backgroundUploadService = MockBackgroundUploadService();
    notifier = BackupNotifier(foregroundUploadService, backgroundUploadService, UploadSpeedManager());
    addTearDown(() {
      if (notifier.mounted) {
        notifier.dispose();
      }
    });
  });

  void mockCounts({required int total, required int remainder, int processing = 0}) {
    when(
      () => foregroundUploadService.getBackupCounts('user-1'),
    ).thenAnswer((_) async => (total: total, remainder: remainder, processing: processing));
  }

  // Drives a backup run so we can grab the onSuccess callback the notifier wires up.
  Future<void Function(String, String)> startAndCaptureOnSuccess() async {
    void Function(String, String)? onSuccess;
    when(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks'))).thenAnswer((
      invocation,
    ) async {
      onSuccess = (invocation.namedArguments[#callbacks] as UploadCallbacks).onSuccess;
    });
    await notifier.startForegroundBackup('user-1');
    return onSuccess!;
  }

  group('foreground backup counts', () {
    test('successes move one asset from remainder to backup', () async {
      mockCounts(total: 25, remainder: 25);
      final onSuccess = await startAndCaptureOnSuccess();

      for (var i = 0; i < 10; i++) {
        onSuccess('asset-$i', 'remote-$i');
      }

      expect(notifier.state.remainderCount, 15);
      expect(notifier.state.backupCount, 10);
      expect(notifier.state.backupCount + notifier.state.remainderCount, notifier.state.totalCount);
    });

    test('a duplicate success after pause and resume cannot go below zero', () async {
      // #26215: app pauses mid-backup, sync has not recorded the upload yet, so the
      // resumed run re-uploads the same asset and the server answers 200 duplicate.
      // The start of each run re-baselines the counters from the DB, so the duplicate
      // success is counted against a baseline that includes the asset again.
      mockCounts(total: 1, remainder: 1);

      final firstRun = await startAndCaptureOnSuccess();
      expect(notifier.state.remainderCount, 1);
      firstRun('asset-1', 'remote-1');
      expect(notifier.state.remainderCount, 0);

      notifier.stopForegroundBackup(reason: "test");

      final resumedRun = await startAndCaptureOnSuccess();
      expect(notifier.state.remainderCount, 1);
      verify(() => foregroundUploadService.getBackupCounts('user-1')).called(2);

      resumedRun('asset-1', 'remote-1');
      expect(notifier.state.remainderCount, 0);
      expect(notifier.state.backupCount, 1);
    });

    test('a drifted counter state heals at run start', () async {
      mockCounts(total: 91, remainder: 7);
      notifier.state = notifier.state.copyWith(totalCount: 91, backupCount: 103, remainderCount: -12);

      await startAndCaptureOnSuccess();

      expect(notifier.state.totalCount, 91);
      expect(notifier.state.remainderCount, 7);
      expect(notifier.state.backupCount, 84);
    });

    test('on iOS foreground start reconciles the background queue instead of cancelling it', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      mockCounts(total: 1, remainder: 1);
      final reconcile = Completer<void>();
      when(() => backgroundUploadService.reconcileBeforeForeground()).thenAnswer((_) => reconcile.future);
      when(
        () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
      ).thenAnswer((_) async {});

      final backup = notifier.startForegroundBackup('user-1');
      await pumpEventQueue();
      verifyNever(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')));

      reconcile.complete();
      await backup;
      verify(() => backgroundUploadService.reconcileBeforeForeground()).called(1);
      verifyNever(() => backgroundUploadService.cancel());
      verify(
        () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
      ).called(1);
    });

    test('a late success after dispose does not throw', () async {
      mockCounts(total: 2, remainder: 2);
      final onSuccess = await startAndCaptureOnSuccess();
      notifier.dispose();

      onSuccess('asset-1', 'remote-1');
    });
  });

  group('startBackupWithURLSession', () {
    void mockSession({required bool hasPendingRetries}) {
      when(() => backgroundUploadService.reconcileRetryJournal(any())).thenAnswer((_) async {});
      when(() => backgroundUploadService.getActiveTasks(any())).thenAnswer((_) async => []);
      when(() => backgroundUploadService.uploadBackupCandidates(any())).thenAnswer((_) async {});
      when(() => backgroundUploadService.resume()).thenAnswer((_) async {});
      when(() => backgroundUploadService.hasPendingRetries()).thenAnswer((_) async => hasPendingRetries);
    }

    test('returns true when retries are pending after a new batch', () async {
      mockSession(hasPendingRetries: true);
      final needsRetry = await notifier.startBackupWithURLSession('user-1', Future.value(true));
      expect(needsRetry, isTrue);
      verify(() => backgroundUploadService.reconcileRetryJournal('user-1')).called(1);
      verify(() => backgroundUploadService.uploadBackupCandidates('user-1')).called(1);
    });

    test('returns false when nothing is pending', () async {
      mockSession(hasPendingRetries: false);
      final needsRetry = await notifier.startBackupWithURLSession('user-1', Future.value(true));
      expect(needsRetry, isFalse);
    });

    test('returns pending retries when the remote sync fails', () async {
      mockSession(hasPendingRetries: true);
      final needsRetry = await notifier.startBackupWithURLSession('user-1', Future.value(false));
      expect(needsRetry, isTrue);
      verifyNever(() => backgroundUploadService.uploadBackupCandidates(any()));
    });

    test('returns pending retries when resuming active tasks', () async {
      when(() => backgroundUploadService.reconcileRetryJournal(any())).thenAnswer((_) async {});
      when(
        () => backgroundUploadService.getActiveTasks(any()),
      ).thenAnswer((_) async => [UploadTask(url: 'https://example.com', filename: 'photo.jpg')]);
      when(() => backgroundUploadService.resume()).thenAnswer((_) async {});
      when(() => backgroundUploadService.hasPendingRetries()).thenAnswer((_) async => true);

      final needsRetry = await notifier.startBackupWithURLSession('user-1', Future.value(true));

      expect(needsRetry, isTrue);
      verify(() => backgroundUploadService.resume()).called(1);
      verifyNever(() => backgroundUploadService.uploadBackupCandidates(any()));
    });
  });

  group('foreground recheck timer', () {
    void mockRun() {
      when(
        () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
      ).thenAnswer((_) async {});
    }

    test('restarts the backup after five minutes when items remain', () {
      fakeAsync((async) {
        mockCounts(total: 5, remainder: 5);
        mockRun();
        unawaited(notifier.startForegroundBackup('user-1'));
        async.flushMicrotasks();
        verify(
          () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
        ).called(1);

        async.elapse(const Duration(minutes: 5));
        async.flushMicrotasks();
        verify(
          () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
        ).called(1);
        notifier.stopForegroundBackup(reason: 'test end');
      });
    });

    test('does not restart when everything is backed up', () {
      fakeAsync((async) {
        mockCounts(total: 5, remainder: 0);
        mockRun();
        unawaited(notifier.startForegroundBackup('user-1'));
        async.flushMicrotasks();
        verify(
          () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
        ).called(1);

        async.elapse(const Duration(minutes: 10));
        async.flushMicrotasks();
        verifyNever(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')));
        notifier.stopForegroundBackup(reason: 'test end');
      });
    });

    test('stopping the backup cancels the recheck timer', () {
      fakeAsync((async) {
        mockCounts(total: 5, remainder: 5);
        mockRun();
        unawaited(notifier.startForegroundBackup('user-1'));
        async.flushMicrotasks();
        verify(
          () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
        ).called(1);

        notifier.stopForegroundBackup(reason: 'test');
        async.elapse(const Duration(minutes: 10));
        async.flushMicrotasks();
        verifyNever(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')));
      });
    });

    test('does not restart after the backup was stopped mid-run', () {
      fakeAsync((async) {
        mockCounts(total: 5, remainder: 5);
        final upload = Completer<void>();
        when(
          () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
        ).thenAnswer((_) => upload.future);
        unawaited(notifier.startForegroundBackup('user-1'));
        async.flushMicrotasks();
        verify(
          () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
        ).called(1);

        notifier.stopForegroundBackup(reason: 'test');
        upload.complete();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 10));
        async.flushMicrotasks();
        verifyNever(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')));
      });
    });
  });
}
