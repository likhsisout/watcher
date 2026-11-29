import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:watcher/models/show.dart';
import 'package:watcher/providers/show_provider.dart';
import 'package:watcher/services/storage_service.dart';

// Ids deliberately do not start with "tt"/"tmdb_tv_", so no test ever
// triggers a TMDB network request.

final DateTime _t0 = DateTime.utc(2026, 1, 1);

Show _series(
  String id, {
  int totalSeasons = 1,
  int currentSeason = 1,
  int currentEpisode = 0,
  Map<int, int> counts = const <int, int>{},
  Map<int, bool> finalized = const <int, bool>{},
  bool seriesEnded = false,
  String status = 'Watching',
  DateTime? updatedAt,
}) {
  return Show.fromJson(<String, dynamic>{
    'id': id,
    'title': 'Series $id',
    'type': 'Series',
    'status': status,
    'totalSeasons': totalSeasons,
    'currentSeason': currentSeason,
    'currentEpisode': currentEpisode,
    'seasonProgress': <String, int>{'$currentSeason': currentEpisode},
    'createdAt': _t0.toIso8601String(),
    'updatedAt': (updatedAt ?? _t0).toIso8601String(),
  }).copyWith(
    seasonEpisodeCounts: counts,
    seasonEpisodeCountFinalized: finalized,
    seriesEnded: seriesEnded,
  );
}

Show _movie(String id, {DateTime? updatedAt}) {
  return Show.fromJson(<String, dynamic>{
    'id': id,
    'title': 'Movie $id',
    'type': 'Movie',
    'status': 'Plan to Watch',
    'createdAt': _t0.toIso8601String(),
    'updatedAt': (updatedAt ?? _t0).toIso8601String(),
  });
}

Future<ShowProvider> _providerWith(Map<String, Object> prefs) async {
  SharedPreferences.setMockInitialValues(prefs);

  final provider = ShowProvider();

  // The constructor already queued a load; awaiting a second one
  // guarantees the first has completed.
  await provider.loadShows();

  return provider;
}

String _libraryJson(List<Show> shows) =>
    jsonEncode(shows.map((show) => show.toJson()).toList());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('library load safety', () {
    test('unreadable library is preserved and never overwritten', () async {
      const corrupt = '{this is not json';

      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: corrupt,
      });

      expect(provider.libraryLoadFailed, isTrue);
      expect(provider.allShows, isEmpty);

      final prefs = await SharedPreferences.getInstance();

      final preservedKeys = prefs.getKeys().where(
        (key) => key.startsWith(ShowProvider.corruptLibraryKeyPrefix),
      );

      expect(preservedKeys, isNotEmpty);
      expect(prefs.getString(preservedKeys.first), corrupt);

      // A change while the load failure is unresolved must not be written
      // over the unreadable data.
      await provider.addShow(_movie('m1'));

      expect(prefs.getString(StorageService.showsKey), corrupt);

      // Explicitly starting fresh re-enables saving.
      await provider.discardUnreadableLibrary();
      await provider.addShow(_movie('m2'));

      expect(provider.libraryLoadFailed, isFalse);
      expect(prefs.getString(StorageService.showsKey), contains('m2'));
    });

    test('a single unreadable record is skipped, the rest load', () async {
      final raw = jsonEncode(<Object>[_movie('good').toJson(), 42]);

      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: raw,
      });

      expect(provider.libraryLoadFailed, isFalse);
      expect(provider.allShows.map((show) => show.id), <String>['good']);

      final prefs = await SharedPreferences.getInstance();

      expect(
        prefs.getKeys().any(
          (key) => key.startsWith(ShowProvider.corruptLibraryKeyPrefix),
        ),
        isTrue,
      );
    });

    test('replaceAll (restore) resolves a load failure', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: 'garbage',
      });

      expect(provider.libraryLoadFailed, isTrue);

      await provider.replaceAll(<Show>[_movie('restored')]);

      final prefs = await SharedPreferences.getInstance();

      expect(provider.libraryLoadFailed, isFalse);
      expect(prefs.getString(StorageService.showsKey), contains('restored'));
    });
  });

  group('updatedAt (sync clock)', () {
    test('copyWith keeps updatedAt unless one is given', () {
      final show = _movie('m', updatedAt: _t0);

      expect(show.copyWith(plot: 'x').updatedAt, _t0);

      final later = DateTime.utc(2026, 2, 1);

      expect(show.copyWith(updatedAt: later).updatedAt, later);
    });

    test('user actions bump updatedAt, metadata refresh does not', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[
          _series('s', counts: const <int, int>{1: 10}),
        ]),
      });

      await provider.applyRefreshedMetadata(
        's',
        _series('s').copyWith(plot: 'New plot'),
      );

      expect(provider.byId('s')!.plot, 'New plot');
      expect(provider.byId('s')!.updatedAt, _t0);

      await provider.incrementEpisode('s');

      expect(provider.byId('s')!.updatedAt.isAfter(_t0), isTrue);
    });
  });

  group('mutation queue', () {
    test('metadata update cannot overwrite a concurrent episode tap', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[_series('s')]),
      });

      // Fired back-to-back without awaiting, like a background sync
      // landing while the user taps +1.
      final metadata = provider.setSeasonEpisodeCount('s', 1, 10);
      final tap = provider.incrementEpisode('s');

      await Future.wait(<Future<void>>[metadata, tap]);

      final show = provider.byId('s')!;

      expect(show.currentEpisode, 1);
      expect(show.seasonEpisodeCounts[1], 10);
    });

    test('many rapid taps are all applied', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[_series('s')]),
      });

      await Future.wait(
        List<Future<bool>>.generate(
          5,
          (_) => provider.incrementEpisode('s'),
        ),
      );

      expect(provider.byId('s')!.currentEpisode, 5);
    });
  });

  group('episode progress', () {
    test('no phantom season after the latest season of an ongoing series',
        () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[
          _series(
            's',
            currentEpisode: 8,
            counts: const <int, int>{1: 8},
            finalized: const <int, bool>{1: true},
          ),
        ]),
      });

      final changed = await provider.incrementEpisode('s');

      final show = provider.byId('s')!;

      expect(changed, isFalse);
      expect(show.currentSeason, 1);
      expect(show.totalSeasons, 1);
      expect(show.currentEpisode, 8);
    });

    test('moves to the next season when one is known', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[
          _series(
            's',
            totalSeasons: 2,
            currentEpisode: 8,
            counts: const <int, int>{1: 8},
            finalized: const <int, bool>{1: true},
          ),
        ]),
      });

      final changed = await provider.incrementEpisode('s');

      expect(changed, isTrue);
      expect(provider.byId('s')!.currentSeason, 2);
    });

    test('ended series auto-completes on the final episode', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[
          _series(
            's',
            currentEpisode: 7,
            counts: const <int, int>{1: 8},
            finalized: const <int, bool>{1: true},
            seriesEnded: true,
          ),
        ]),
      });

      await provider.incrementEpisode('s');

      expect(provider.byId('s')!.status, 'Completed');
    });
  });

  group('metadata refresh', () {
    test('does not flip the type of a title with progress', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[
          _series('s', currentEpisode: 3),
        ]),
      });

      await provider.applyRefreshedMetadata('s', _movie('s'));

      expect(provider.byId('s')!.isSeries, isTrue);
    });

    test('keeps custom tags', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[_movie('m')]),
      });

      await provider.addTagToShow('m', 'favourites');
      await provider.applyRefreshedMetadata('m', _movie('m'));

      expect(provider.byId('m')!.customTags, <String>['favourites']);
    });
  });

  group('poster repair', () {
    const tmdbPoster = 'https://image.tmdb.org/t/p/w780/new.jpg';

    test('replaces a missing poster without touching updatedAt', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[
          _series('s').copyWith(posterUrl: 'https://example.invalid/dead.jpg'),
        ]),
      });

      provider.posterResolverOverride = (_) async => tmdbPoster;

      final repaired = await provider.repairPosterIfMissing('s');

      final prefs = await SharedPreferences.getInstance();

      expect(repaired, isTrue);
      expect(provider.byId('s')!.posterUrl, tmdbPoster);
      expect(provider.byId('s')!.updatedAt, _t0);
      expect(prefs.getString(StorageService.showsKey), contains('new.jpg'));
    });

    test('looks a title up at most once per cooldown', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[_series('s')]),
      });

      var lookups = 0;

      provider.posterResolverOverride = (_) async {
        lookups++;
        return null; // TMDB has no poster either.
      };

      await provider.repairPosterIfMissing('s');
      await provider.repairPosterIfMissing('s');
      await provider.repairPosterIfMissing('s');

      expect(lookups, 1);
      expect(provider.byId('s')!.posterUrl, isEmpty);
    });

    test('a failed lookup leaves the show unchanged', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[_series('s')]),
      });

      provider.posterResolverOverride = (_) async => throw Exception('offline');

      expect(await provider.repairPosterIfMissing('s'), isFalse);
      expect(provider.byId('s')!.posterUrl, isEmpty);
    });

    test('metadata refresh keeps a repaired TMDB poster', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[
          _series('s').copyWith(posterUrl: tmdbPoster),
        ]),
      });

      await provider.applyRefreshedMetadata(
        's',
        _series('s').copyWith(posterUrl: 'https://example.invalid/dead.jpg'),
      );

      expect(provider.byId('s')!.posterUrl, tmdbPoster);
    });
  });

  group('delete', () {
    test('records a tombstone', () async {
      final provider = await _providerWith(<String, Object>{
        StorageService.showsKey: _libraryJson(<Show>[_movie('m')]),
      });

      await provider.deleteShow('m');

      expect(provider.byId('m'), isNull);
      expect(provider.deletedShowTombstones.containsKey('m'), isTrue);
    });
  });
}
