import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:watcher/models/show.dart';
import 'package:watcher/providers/show_provider.dart';
import 'package:watcher/services/cloud_auto_backup_controller.dart';
import 'package:watcher/services/storage_service.dart';

final DateTime _t0 = DateTime.utc(2026, 1, 1);

Show _movie(String id, {required DateTime updatedAt, String plot = ''}) {
  return Show.fromJson(<String, dynamic>{
    'id': id,
    'title': 'Movie $id',
    'type': 'Movie',
    'status': 'Plan to Watch',
    'plot': plot,
    'createdAt': _t0.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
  });
}

Future<ShowProvider> _providerWith(List<Show> shows) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    StorageService.showsKey: jsonEncode(
      shows.map((show) => show.toJson()).toList(),
    ),
  });

  final provider = ShowProvider();

  await provider.loadShows();

  return provider;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('mergeCloudSyncState', () {
    test('newer record wins per show', () async {
      final provider = await _providerWith(<Show>[
        _movie('a', updatedAt: DateTime.utc(2026, 3, 1), plot: 'local-new'),
        _movie('b', updatedAt: DateTime.utc(2026, 1, 1), plot: 'local-old'),
      ]);

      await provider.mergeCloudSyncState(<Show>[
        _movie('a', updatedAt: DateTime.utc(2026, 2, 1), plot: 'cloud-old'),
        _movie('b', updatedAt: DateTime.utc(2026, 4, 1), plot: 'cloud-new'),
      ], const <String, DateTime>{});

      expect(provider.byId('a')!.plot, 'local-new');
      expect(provider.byId('b')!.plot, 'cloud-new');
    });

    test('adds titles that only exist in the cloud', () async {
      final provider = await _providerWith(const <Show>[]);

      await provider.mergeCloudSyncState(<Show>[
        _movie('c', updatedAt: _t0),
      ], const <String, DateTime>{});

      expect(provider.byId('c'), isNotNull);
    });

    test('a newer tombstone removes the show', () async {
      // Relative dates: tombstones older than 180 days are pruned on save.
      final now = DateTime.now().toUtc();

      final provider = await _providerWith(<Show>[
        _movie('a', updatedAt: now.subtract(const Duration(days: 10))),
      ]);

      await provider.mergeCloudSyncState(const <Show>[], <String, DateTime>{
        'a': now.subtract(const Duration(days: 1)),
      });

      expect(provider.byId('a'), isNull);
      expect(provider.deletedShowTombstones.containsKey('a'), isTrue);
    });

    test('a newer edit beats an older tombstone', () async {
      final provider = await _providerWith(<Show>[
        _movie('a', updatedAt: DateTime.utc(2026, 3, 1)),
      ]);

      await provider.mergeCloudSyncState(const <Show>[], <String, DateTime>{
        'a': DateTime.utc(2026, 2, 1),
      });

      expect(provider.byId('a'), isNotNull);
      expect(provider.deletedShowTombstones.containsKey('a'), isFalse);
    });

    test('cloud data resolves a local load failure', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        StorageService.showsKey: 'garbage',
      });

      final provider = ShowProvider();
      await provider.loadShows();

      expect(provider.libraryLoadFailed, isTrue);

      await provider.mergeCloudSyncState(<Show>[
        _movie('from-cloud', updatedAt: _t0),
      ], const <String, DateTime>{});

      final prefs = await SharedPreferences.getInstance();

      expect(provider.libraryLoadFailed, isFalse);
      expect(provider.byId('from-cloud'), isNotNull);
      expect(prefs.getString(StorageService.showsKey), contains('from-cloud'));
    });

    test('round-trips through the sync backup format', () async {
      final shows = <Show>[_movie('a', updatedAt: _t0)];
      final deletions = <String, DateTime>{'gone': DateTime.utc(2026, 5, 1)};

      final decoded = StorageService.decodeSyncBackup(
        await StorageService.encodeSyncBackup(shows, deletions),
      );

      expect(decoded.shows.single.id, 'a');
      expect(decoded.deletedShows['gone'], DateTime.utc(2026, 5, 1));
    });
  });

  group('cloud retry backoff', () {
    test('grows exponentially and is capped at 10 minutes', () {
      Duration delay(int attempts) =>
          CloudAutoBackupController.retryDelayForTesting(attempts);

      expect(delay(1), const Duration(seconds: 15));
      expect(delay(2), const Duration(seconds: 30));
      expect(delay(3), const Duration(seconds: 60));
      expect(delay(20), const Duration(minutes: 10));
    });
  });
}
