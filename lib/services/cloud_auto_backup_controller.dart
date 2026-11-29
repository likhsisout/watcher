import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/cloud_backup_provider.dart';
import '../providers/show_provider.dart';
import 'google_drive_backup_service.dart';
import 'storage_service.dart';

class CloudAutoBackupController {
  CloudAutoBackupController({
    required this.showProvider,
    required this.cloudProvider,
  }) {
    active = this;
    showProvider.addListener(_onShowProviderChanged);
    cloudProvider.addListener(_onCloudProviderChanged);
    unawaited(_initialize());
  }

  static CloudAutoBackupController? active;

  static const Duration _changeDetectionDelay = Duration(milliseconds: 500);
  static const Duration _uploadDebounce = Duration(seconds: 6);
  static const Duration _retryBaseDelay = Duration(seconds: 15);
  static const Duration _retryMaxDelay = Duration(minutes: 10);
  static const Duration _resumeThrottle = Duration(seconds: 8);

  static const String _uploadedSignatureKey =
      'cloud_auto_backup_last_uploaded_signature_v2';

  final ShowProvider showProvider;
  final CloudBackupProvider cloudProvider;

  Timer? _changeDetectionTimer;
  Timer? _syncTimer;

  bool _initialized = false;
  bool _disposed = false;
  bool _syncing = false;
  bool _syncAgain = false;

  String? _lastObservedSignature;
  String? _lastUploadedSignature;
  DateTime? _lastSyncAttemptAt;

  /// Consecutive failed attempts; drives exponential retry backoff.
  int _failedAttempts = 0;

  /// Set when Drive needs the user to re-authorize. Automatic retries stop
  /// until the cloud provider state changes (e.g. user reconnects).
  bool _waitingForAuthorization = false;

  Future<void> _initialize() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      _lastUploadedSignature = preferences.getString(_uploadedSignatureKey);

      if (!showProvider.loading) {
        _lastObservedSignature = _createCurrentStateSignature();
      }
    } catch (error) {
      debugPrint('Cloud sync controller initialize error: $error');
    } finally {
      _initialized = true;
      _maybeScheduleStartupSync();
    }
  }

  void _onShowProviderChanged() {
    if (_disposed || !_initialized || showProvider.loading) {
      return;
    }

    // Edits made while a sync/backup is in flight are picked up by the
    // post-run check in [_finishRun]; nothing is dropped here.
    if (_syncing) {
      return;
    }

    _changeDetectionTimer?.cancel();
    _changeDetectionTimer = Timer(
      _changeDetectionDelay,
      _detectActualLibraryChange,
    );
  }

  void _detectActualLibraryChange() {
    if (_disposed || showProvider.loading || _syncing) {
      return;
    }

    final signature = _createCurrentStateSignature();
    final previous = _lastObservedSignature;

    if (previous == null) {
      _lastObservedSignature = signature;
      _maybeScheduleStartupSync();
      return;
    }

    if (previous == signature) {
      return;
    }

    _lastObservedSignature = signature;

    if (cloudProvider.autoSyncEnabled && _canUseCloud()) {
      _scheduleSync(_uploadDebounce);
      return;
    }

    if (cloudProvider.autoBackupEnabled && _canUseCloud()) {
      _scheduleBackupOnly(_uploadDebounce);
    }
  }

  void _onCloudProviderChanged() {
    if (_disposed || !_initialized) {
      return;
    }

    // Any connection/authorization change is a reason to try again.
    _waitingForAuthorization = false;
    _failedAttempts = 0;

    if (!_canUseCloud()) {
      _syncTimer?.cancel();
      _syncTimer = null;
      return;
    }

    _maybeScheduleStartupSync();
  }

  bool _canUseCloud() {
    return !_disposed && cloudProvider.initialized && cloudProvider.isConnected;
  }

  void _maybeScheduleStartupSync() {
    if (!_canUseCloud() || showProvider.loading) {
      return;
    }

    if (cloudProvider.autoSyncEnabled) {
      _scheduleSync(const Duration(milliseconds: 700));
    }
  }

  void onAppResumed() {
    if (!_canUseCloud() || !cloudProvider.autoSyncEnabled) {
      return;
    }

    final now = DateTime.now();

    if (_lastSyncAttemptAt != null &&
        now.difference(_lastSyncAttemptAt!) < _resumeThrottle) {
      return;
    }

    _scheduleSync(const Duration(milliseconds: 350));
  }

  Future<bool> syncNow() async {
    if (!_canUseCloud() || showProvider.loading) {
      return false;
    }

    return _performTwoWaySync(manual: true);
  }

  void _scheduleSync(Duration delay) {
    _syncTimer?.cancel();
    _syncTimer = Timer(delay, () {
      unawaited(_performTwoWaySync());
    });
  }

  void _scheduleBackupOnly(Duration delay) {
    _syncTimer?.cancel();
    _syncTimer = Timer(delay, () {
      unawaited(_performBackupOnly());
    });
  }

  Future<bool> _performTwoWaySync({bool manual = false}) async {
    if (_disposed || !_canUseCloud() || showProvider.loading) {
      return false;
    }

    if (!manual && _waitingForAuthorization) {
      return false;
    }

    if (_syncing) {
      _syncAgain = true;
      return false;
    }

    _syncing = true;
    _syncAgain = false;
    _lastSyncAttemptAt = DateTime.now();

    var succeeded = false;

    try {
      final drive = GoogleDriveBackupService.instance;
      var snapshot = await drive.downloadBackupSnapshot();

      if (snapshot != null) {
        final cloudState = StorageService.decodeSyncBackup(snapshot.jsonData);
        await showProvider.mergeCloudSyncState(
          cloudState.shows,
          cloudState.deletedShows,
        );
      }

      // Optimistic re-check. If another device updated Drive while we were
      // merging, pull that newer snapshot once more before our upload.
      if (snapshot != null) {
        final newestInfo = await drive.getBackupInfo();
        final firstModified = snapshot.info.modifiedTime?.toUtc();
        final newestModified = newestInfo?.modifiedTime?.toUtc();

        if (firstModified != null &&
            newestModified != null &&
            newestModified.isAfter(firstModified)) {
          final newerSnapshot = await drive.downloadBackupSnapshot();

          if (newerSnapshot != null) {
            final newerState = StorageService.decodeSyncBackup(
              newerSnapshot.jsonData,
            );
            await showProvider.mergeCloudSyncState(
              newerState.shows,
              newerState.deletedShows,
            );
            snapshot = newerSnapshot;
          }
        }
      }

      // Never upload while the local library is unreadable: that would
      // replace the cloud copy with an empty library.
      if (showProvider.libraryLoadFailed) {
        debugPrint('Watcher Auto Sync: upload skipped, local library unreadable.');
        succeeded = true;
        return false;
      }

      // Snapshot exactly what will be uploaded, and derive the signature
      // from that same snapshot. Edits made during the upload therefore
      // remain "not uploaded" and are caught by [_finishRun].
      final shows = showProvider.allShows;
      final deletions = showProvider.deletedShowTombstones;
      final payloadSignature = _createStateSignature(shows, deletions);

      final cloudSignature = snapshot == null
          ? null
          : _createDecodedCloudSignature(snapshot.jsonData);

      GoogleDriveBackupInfo? uploadedInfo;

      if (snapshot == null || cloudSignature != payloadSignature) {
        final jsonData = await StorageService.encodeSyncBackup(
          shows,
          deletions,
        );

        uploadedInfo = await drive.uploadBackupJson(jsonData);
        await cloudProvider.markCloudBackupCompleted(info: uploadedInfo);
      }

      _lastUploadedSignature = payloadSignature;
      await _persistUploadedSignature(payloadSignature);

      await cloudProvider.markCloudSyncCompleted(
        completedAt: uploadedInfo?.modifiedTime ?? DateTime.now(),
      );

      succeeded = true;
      return true;
    } on GoogleDriveAuthorizationRequiredException catch (error) {
      debugPrint('Watcher Auto Sync authorization required: $error');
      _waitingForAuthorization = true;
      return false;
    } on GoogleDriveNotConnectedException catch (error) {
      debugPrint('Watcher Auto Sync not connected: $error');
      _waitingForAuthorization = true;
      return false;
    } catch (error) {
      debugPrint('Watcher Auto Sync failed: $error');
      return false;
    } finally {
      _syncing = false;
      _finishRun(succeeded: succeeded, twoWay: true, manual: manual);
    }
  }

  Future<void> _performBackupOnly() async {
    if (_disposed || !_canUseCloud() || !cloudProvider.autoBackupEnabled) {
      return;
    }

    if (_waitingForAuthorization) {
      return;
    }

    if (_syncing) {
      _syncAgain = true;
      return;
    }

    _syncing = true;
    _syncAgain = false;

    var succeeded = false;

    try {
      // Never upload while the local library is unreadable.
      if (showProvider.libraryLoadFailed) {
        succeeded = true;
        return;
      }

      final shows = showProvider.allShows;
      final deletions = showProvider.deletedShowTombstones;
      final signature = _createStateSignature(shows, deletions);

      if (signature == _lastUploadedSignature) {
        succeeded = true;
        return;
      }

      final jsonData = await StorageService.encodeSyncBackup(shows, deletions);

      final info = await GoogleDriveBackupService.instance.uploadBackupJson(
        jsonData,
      );

      _lastUploadedSignature = signature;
      await _persistUploadedSignature(signature);
      await cloudProvider.markCloudBackupCompleted(info: info);

      succeeded = true;
    } on GoogleDriveAuthorizationRequiredException catch (error) {
      debugPrint('Watcher Auto Backup authorization required: $error');
      _waitingForAuthorization = true;
    } on GoogleDriveNotConnectedException catch (error) {
      debugPrint('Watcher Auto Backup not connected: $error');
      _waitingForAuthorization = true;
    } catch (error) {
      debugPrint('Watcher Auto Backup failed: $error');
    } finally {
      _syncing = false;
      _finishRun(succeeded: succeeded, twoWay: false, manual: false);
    }
  }

  // ==========================================================
  // POST-RUN SCHEDULING
  // ==========================================================
  //
  // - Failure: exponential backoff (15s, 30s, 60s ... max 10 min),
  //   except when Drive authorization is needed (no automatic retry).
  // - Success: if the library changed while the run was in flight
  //   (current state != what was uploaded), schedule another run.
  // ==========================================================

  void _finishRun({
    required bool succeeded,
    required bool twoWay,
    required bool manual,
  }) {
    if (_disposed) {
      return;
    }

    final requestedAgain = _syncAgain;
    _syncAgain = false;

    if (!_canUseCloud()) {
      return;
    }

    if (!succeeded) {
      if (_waitingForAuthorization || manual) {
        return;
      }

      _failedAttempts++;
      final delay = _retryDelayFor(_failedAttempts);

      if (twoWay) {
        _scheduleSync(delay);
      } else {
        _scheduleBackupOnly(delay);
      }

      return;
    }

    _failedAttempts = 0;

    final current = _createCurrentStateSignature();
    _lastObservedSignature = current;

    final pendingLocalChanges =
        !showProvider.libraryLoadFailed && current != _lastUploadedSignature;

    if (!requestedAgain && !pendingLocalChanges) {
      return;
    }

    if (cloudProvider.autoSyncEnabled) {
      _scheduleSync(const Duration(seconds: 2));
    } else if (cloudProvider.autoBackupEnabled) {
      _scheduleBackupOnly(const Duration(seconds: 2));
    }
  }

  static Duration _retryDelayFor(int failedAttempts) {
    final exponent = (failedAttempts - 1).clamp(0, 10);
    final delay = _retryBaseDelay * (1 << exponent);

    return delay > _retryMaxDelay ? _retryMaxDelay : delay;
  }

  @visibleForTesting
  static Duration retryDelayForTesting(int failedAttempts) =>
      _retryDelayFor(failedAttempts);

  String _createDecodedCloudSignature(String raw) {
    final state = StorageService.decodeSyncBackup(raw);
    return _createStateSignature(state.shows, state.deletedShows);
  }

  String _createCurrentStateSignature() {
    return _createStateSignature(
      showProvider.allShows,
      showProvider.deletedShowTombstones,
    );
  }

  String _createStateSignature(
    List<dynamic> shows,
    Map<String, DateTime> deletions,
  ) {
    final showJson =
        shows
            .map((item) {
              if (item is Map<String, dynamic>) {
                return item;
              }
              return (item as dynamic).toJson() as Map<String, dynamic>;
            })
            .toList(growable: false)
          ..sort(
            (a, b) => (a['id'] ?? '').toString().compareTo(
              (b['id'] ?? '').toString(),
            ),
          );

    final deletionJson = deletions.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));

    return _fnv1a32(
      jsonEncode(<String, dynamic>{
        'shows': showJson,
        'deletedShows': <String, String>{
          for (final entry in deletionJson)
            entry.key: entry.value.toUtc().toIso8601String(),
        },
      }),
    );
  }

  String _fnv1a32(String raw) {
    int hash = 0x811C9DC5;

    for (final unit in raw.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }

    return hash.toRadixString(16).padLeft(8, '0');
  }

  Future<void> _persistUploadedSignature(String signature) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_uploadedSignatureKey, signature);
    } catch (_) {}
  }

  void dispose() {
    if (_disposed) {
      return;
    }

    _disposed = true;
    _changeDetectionTimer?.cancel();
    _syncTimer?.cancel();
    showProvider.removeListener(_onShowProviderChanged);
    cloudProvider.removeListener(_onCloudProviderChanged);

    if (identical(active, this)) {
      active = null;
    }
  }
}
