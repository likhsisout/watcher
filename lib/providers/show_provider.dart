import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/show.dart';
import '../services/notification_service.dart';
import '../services/storage_service.dart';
import '../services/tmdb_service.dart';

// ============================================================
// SERIES SYNC RESULT
// ============================================================

class _SeriesSyncResult {
  final bool changed;
  final bool success;

  const _SeriesSyncResult({required this.changed, required this.success});
}

// ============================================================
// EPISODE REMINDER RESULT
// ============================================================
//
// Used by the Details screen so it can show the correct message
// after the user enables or disables episode reminders.
//
// ============================================================

enum EpisodeReminderResult {
  scheduled,
  enabledWaitingForEpisode,
  disabled,
  permissionDenied,
  showNotFound,
  notSeries,
  statusNotEligible,
}

// ============================================================
// SHOW PROVIDER
// ============================================================

class ShowProvider with ChangeNotifier {
  static const String _seriesMetadataSyncKey =
      'watcher_series_metadata_sync_v1';

  static const Duration _seriesMetadataSyncInterval = Duration(hours: 6);

  static const String _deletedShowTombstonesKey =
      'watcher_deleted_show_tombstones_v1';

  List<Show> _shows = <Show>[];

  final Map<String, DateTime> _deletedShowTombstones = <String, DateTime>{};

  String _selectedCategory = 'All';
  String? _selectedTag;
  String _searchQuery = '';

  bool _loading = true;

  bool _backgroundSeriesSyncRunning = false;

  final Map<String, Future<_SeriesSyncResult>> _seriesSyncInFlight =
      <String, Future<_SeriesSyncResult>>{};

  /// Prefix for preserved copies of a library that could not be parsed.
  static const String corruptLibraryKeyPrefix = 'watcher_shows_corrupt_';

  /// True when the saved library existed but could not be read.
  ///
  /// While this is set, [_save] refuses to write so the unreadable data is
  /// never overwritten by an empty list, and cloud upload is skipped.
  bool _libraryLoadFailed = false;

  String? _libraryLoadError;

  /// Tail of the serial mutation queue. See [_serial].
  Future<void> _mutationTail = Future<void>.value();

  int _revision = 0;

  ShowProvider() {
    loadShows();
  }

  // ==========================================================
  // SERIAL MUTATION QUEUE
  // ==========================================================
  //
  // Every read-modify-write of [_shows] that spans an `await` runs through
  // this queue, so a background TMDB sync can never overwrite a change the
  // user made while it was waiting (lost update), and indices are never
  // reused across an await.
  //
  // Rule: a task running inside the queue must NOT call another public
  // mutator (that would wait on itself). Use the *Locked helpers instead.
  // Network calls stay outside the queue so taps are never blocked by them.
  // ==========================================================

  Future<T> _serial<T>(Future<T> Function() task) {
    final completer = Completer<T>();

    _mutationTail = _mutationTail.then((_) async {
      try {
        completer.complete(await task());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });

    return completer.future;
  }

  @override
  void notifyListeners() {
    _revision++;
    super.notifyListeners();
  }

  // ==========================================================
  // GETTERS
  // ==========================================================

  /// Increments on every change. Cheap value for `context.select`.
  int get revision => _revision;

  bool get libraryLoadFailed => _libraryLoadFailed;

  String? get libraryLoadError => _libraryLoadError;

  List<Show> get allShows => List<Show>.unmodifiable(_shows);

  String get selectedCategory => _selectedCategory;

  String? get selectedTag => _selectedTag;

  String get searchQuery => _searchQuery;

  bool get loading => _loading;

  Map<String, DateTime> get deletedShowTombstones =>
      Map<String, DateTime>.unmodifiable(_deletedShowTombstones);

  List<String> get allCustomTags {
    final tags = <String>{};
    for (final show in _shows) {
      tags.addAll(show.customTags);
    }
    final list = tags.toList()..sort();
    return list;
  }

  void setSelectedTag(String? tag) {
    if (_selectedTag == tag) return;
    _selectedTag = tag;
    notifyListeners();
  }

  // ==========================================================
  // FILTERED SHOWS
  // ==========================================================

  List<Show> get shows {
    Iterable<Show> filtered = _shows;

    if (_selectedCategory != 'All') {
      filtered = filtered.where((show) => show.status == _selectedCategory);
    }

    if (_selectedTag != null && _selectedTag!.isNotEmpty) {
      filtered = filtered.where((show) => show.customTags.contains(_selectedTag));
    }

    final query = _searchQuery.trim().toLowerCase();

    if (query.isNotEmpty) {
      filtered = filtered.where(
        (show) => show.title.toLowerCase().contains(query),
      );
    }

    final list = filtered.toList();

    list.sort((a, b) {
      final activity = b.recentActivityAt.compareTo(a.recentActivityAt);

      if (activity != 0) {
        return activity;
      }

      return b.createdAt.compareTo(a.createdAt);
    });

    return list;
  }

  // ==========================================================
  // FIND BY INTERNAL ID
  // ==========================================================

  Show? byId(String id) {
    for (final show in _shows) {
      if (show.id == id) {
        return show;
      }
    }

    return null;
  }

  // ==========================================================
  // PHASE 2
  // LIBRARY MATCHING
  // ==========================================================

  /// Finds an already-saved title using the safest information
  /// available.
  ///
  /// Priority:
  ///
  /// 1. Exact IMDb/internal ID
  /// 2. Exact TMDB fallback ID
  /// 3. Normalized Title + Type + Release Year
  /// 4. Title + Type only when the match is unambiguous
  Show? findLibraryMatch({
    required String title,
    required String type,
    String? yearText,
    String? exactId,
    String? tmdbId,
    String? tmdbMediaType,
  }) {
    // ========================================================
    // 1. EXACT INTERNAL / IMDB ID
    // ========================================================

    final cleanExactId = exactId?.trim() ?? '';

    if (cleanExactId.isNotEmpty) {
      for (final show in _shows) {
        if (show.id == cleanExactId) {
          return show;
        }
      }
    }

    // ========================================================
    // 2. EXACT TMDB FALLBACK ID
    // ========================================================

    final cleanTmdbId = tmdbId?.trim() ?? '';

    if (cleanTmdbId.isNotEmpty) {
      final media = _normalizeTmdbMediaType(tmdbMediaType, fallbackType: type);

      final fallbackId = 'tmdb_${media}_$cleanTmdbId';

      for (final show in _shows) {
        if (show.id == fallbackId) {
          return show;
        }
      }
    }

    // ========================================================
    // 3. TITLE + TYPE
    // ========================================================

    final normalizedTitle = _normalizeLibraryTitle(title);

    final normalizedType = _normalizeLibraryType(type);

    if (normalizedTitle.isEmpty) {
      return null;
    }

    final titleTypeMatches = _shows
        .where((show) {
          return _normalizeLibraryTitle(show.title) == normalizedTitle &&
              _normalizeLibraryType(show.type) == normalizedType;
        })
        .toList(growable: false);

    if (titleTypeMatches.isEmpty) {
      return null;
    }

    // ========================================================
    // 4. RELEASE YEAR
    // ========================================================

    final targetYear = _extractLibraryYear(yearText);

    if (targetYear != null) {
      for (final show in titleTypeMatches) {
        final showYear = _extractLibraryYear(show.yearText);

        if (showYear == targetYear) {
          return show;
        }
      }

      final unknownYearMatches = titleTypeMatches
          .where((show) => _extractLibraryYear(show.yearText) == null)
          .toList(growable: false);

      if (unknownYearMatches.length == 1) {
        return unknownYearMatches.first;
      }

      return null;
    }

    if (titleTypeMatches.length == 1) {
      return titleTypeMatches.first;
    }

    return null;
  }

  // ==========================================================
  // FIND IMDB SEARCH RESULT
  // ==========================================================

  Show? findLibraryMatchForImdb({
    required String imdbId,
    required String title,
    required String type,
    String? yearText,
  }) {
    return findLibraryMatch(
      exactId: imdbId,
      title: title,
      type: type,
      yearText: yearText,
    );
  }

  // ==========================================================
  // FIND TMDB DISCOVER RESULT
  // ==========================================================

  Show? findLibraryMatchForTmdb({
    required String tmdbId,
    required String mediaType,
    required String title,
    String? yearText,
  }) {
    final showType = mediaType.trim().toLowerCase() == 'tv'
        ? 'Series'
        : 'Movie';

    return findLibraryMatch(
      tmdbId: tmdbId,
      tmdbMediaType: mediaType,
      title: title,
      type: showType,
      yearText: yearText,
    );
  }

  // ==========================================================
  // SIMPLE LIBRARY BOOLEAN
  // ==========================================================

  bool isInLibrary({
    required String title,
    required String type,
    String? yearText,
    String? exactId,
    String? tmdbId,
    String? tmdbMediaType,
  }) {
    return findLibraryMatch(
          title: title,
          type: type,
          yearText: yearText,
          exactId: exactId,
          tmdbId: tmdbId,
          tmdbMediaType: tmdbMediaType,
        ) !=
        null;
  }

  // ==========================================================
  // NORMALIZE TITLE
  // ==========================================================

  String _normalizeLibraryTitle(String value) {
    var result = value.trim().toLowerCase();

    const punctuation = <String>[
      '-',
      '_',
      ':',
      ';',
      '.',
      ',',
      '!',
      '?',
      '\'',
      '"',
      '(',
      ')',
      '[',
      ']',
      '{',
      '}',
      '/',
      '\\',
      '&',
      '+',
    ];

    for (final character in punctuation) {
      result = result.replaceAll(character, ' ');
    }

    result = result.replaceAll(RegExp(r'\s+'), ' ');

    return result.trim();
  }

  // ==========================================================
  // NORMALIZE SHOW TYPE
  // ==========================================================

  String _normalizeLibraryType(String value) {
    final normalized = value.trim().toLowerCase();

    if (normalized == 'tv' ||
        normalized == 'series' ||
        normalized.contains('series')) {
      return 'Series';
    }

    return 'Movie';
  }

  // ==========================================================
  // NORMALIZE TMDB TYPE
  // ==========================================================

  String _normalizeTmdbMediaType(
    String? mediaType, {
    required String fallbackType,
  }) {
    final normalized = mediaType?.trim().toLowerCase();

    if (normalized == 'tv') {
      return 'tv';
    }

    if (normalized == 'movie') {
      return 'movie';
    }

    return _normalizeLibraryType(fallbackType) == 'Series' ? 'tv' : 'movie';
  }

  // ==========================================================
  // EXTRACT RELEASE YEAR
  // ==========================================================

  int? _extractLibraryYear(String? value) {
    final text = value?.trim() ?? '';

    final match = RegExp(r'(?:19|20)\d{2}').firstMatch(text);

    if (match == null) {
      return null;
    }

    return int.tryParse(match.group(0) ?? '');
  }

  // ==========================================================
  // LOAD
  // ==========================================================

  Future<void> loadShows() {
    return _serial(() async {
      _loading = true;

      notifyListeners();

      final prefs = await SharedPreferences.getInstance();

      _loadDeletedShowTombstones(prefs);

      final raw = prefs.getString(StorageService.showsKey);

      _libraryLoadFailed = false;
      _libraryLoadError = null;

      if (raw == null || raw.trim().isEmpty) {
        _shows = <Show>[];
      } else {
        _shows = await _decodeSavedLibrary(prefs, raw);
      }

      _loading = false;

      notifyListeners();
    }).then((_) {
      // ======================================================
      // PHASE 3
      // RECONCILE SAVED REMINDERS AFTER STARTUP
      // ======================================================
      //
      // No permission popup happens here.
      //
      // This only restores / validates reminders when permission
      // already exists.
      // ======================================================

      unawaited(_serial(_reconcileLoadedReminders));
    });
  }

  /// Decodes the saved library without ever silently discarding data.
  ///
  /// - Unreadable JSON: a copy of the raw string is preserved under
  ///   [corruptLibraryKeyPrefix], the library loads empty and saving is
  ///   blocked until the user restores or explicitly starts fresh.
  /// - Individual unreadable records are skipped (the rest still load) and
  ///   the raw string is preserved as well.
  Future<List<Show>> _decodeSavedLibrary(
    SharedPreferences prefs,
    String raw,
  ) async {
    Object? decoded;

    try {
      decoded = jsonDecode(raw);
    } catch (error) {
      decoded = null;
      debugPrint('Watcher library decode failed: $error');
    }

    if (decoded is! List) {
      await _preserveCorruptLibrary(prefs, raw);

      _libraryLoadFailed = true;
      _libraryLoadError =
          'Your saved library could not be read. A copy was kept on this '
          'device. Restore a backup, or start fresh.';

      return <Show>[];
    }

    final shows = <Show>[];
    var skipped = 0;

    for (final item in decoded) {
      if (item is! Map) {
        skipped++;
        continue;
      }

      try {
        shows.add(Show.fromJson(Map<String, dynamic>.from(item)));
      } catch (error) {
        skipped++;
        debugPrint('Watcher skipped unreadable show: $error');
      }
    }

    if (skipped > 0) {
      await _preserveCorruptLibrary(prefs, raw);
    }

    return shows;
  }

  Future<void> _preserveCorruptLibrary(
    SharedPreferences prefs,
    String raw,
  ) async {
    try {
      final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;

      await prefs.setString('$corruptLibraryKeyPrefix$stamp', raw);
    } catch (error) {
      debugPrint('Watcher could not preserve corrupt library: $error');
    }
  }

  /// User chose to start with an empty library after a load failure.
  /// The preserved raw copy is kept.
  Future<void> discardUnreadableLibrary() {
    return _serial(() async {
      if (!_libraryLoadFailed) {
        return;
      }

      _clearLoadFailure();

      await _save();

      notifyListeners();
    });
  }

  void _clearLoadFailure() {
    _libraryLoadFailed = false;
    _libraryLoadError = null;
  }

  // ==========================================================
  // CATEGORY
  // ==========================================================

  void setCategory(String category) {
    if (_selectedCategory == category) {
      return;
    }

    _selectedCategory = category;

    notifyListeners();
  }

  // ==========================================================
  // SEARCH
  // ==========================================================

  void setSearchQuery(String query) {
    if (_searchQuery == query) {
      return;
    }

    _searchQuery = query;

    notifyListeners();
  }

  // ==========================================================
  // ADD
  // ==========================================================

  Future<bool> addShow(Show show) async {
    final addedShow = await _serial<Show?>(() async {
      final duplicate = findLibraryMatch(
        exactId: show.id,
        title: show.title,
        type: show.type,
        yearText: show.yearText,
      );

      if (duplicate != null) {
        return null;
      }

      final added = show.copyWith(updatedAt: DateTime.now());

      _shows.add(added);

      _deletedShowTombstones.remove(show.id);

      await _save();

      notifyListeners();

      return added;
    });

    if (addedShow == null) {
      return false;
    }

    // ========================================================
    // SERIES ADDED DIRECTLY AS COMPLETED
    // ========================================================
    //
    // Discover Details and recommendation Quick Add can create a
    // brand-new series with status already set to Completed. In
    // that case setStatus() is never involved, so the normal
    // completion reconciliation would otherwise be skipped.
    //
    // Run the same central completion path here so every add flow
    // produces consistent season/episode progress.
    // ========================================================

    if (addedShow.isSeries && addedShow.status == 'Completed') {
      // Runs after the add has left the queue: it performs network
      // requests and then queues its own final write.
      await _setSeriesCompleted(addedShow.id);
    }

    return true;
  }

  // ==========================================================
  // UPDATE
  // ==========================================================

  Future<void> updateShow(Show updatedShow) {
    return _serial(() => _updateShowLocked(updatedShow));
  }

  /// Must only be called from inside [_serial].
  Future<void> _updateShowLocked(Show updatedShow) async {
    final previous = byId(updatedShow.id);

    if (previous == null) {
      return;
    }

    final safeLastWatchedAt =
        updatedShow.lastWatchedAt ?? previous.lastWatchedAt;

    var safeUpdated = updatedShow.copyWith(
      lastWatchedAt: safeLastWatchedAt,
      updatedAt: DateTime.now(),
    );

    // ========================================================
    // PHASE 3
    // COMPLETED / DROPPED TITLES MUST NOT KEEP A REMINDER
    // ========================================================

    final finished =
        safeUpdated.status == 'Completed' || safeUpdated.status == 'Dropped';

    if (safeUpdated.isSeries && finished) {
      safeUpdated = await _disableReminderForShow(safeUpdated);
    }

    if (!safeUpdated.isSeries && finished && safeUpdated.movieReminderEnabled) {
      await NotificationService.cancelMovieReminder(safeUpdated.id);

      safeUpdated = safeUpdated.copyWith(movieReminderEnabled: false);
    }

    // Look the index up again: never reuse an index across an await.
    final index = _shows.indexWhere((show) => show.id == safeUpdated.id);

    if (index == -1) {
      return;
    }

    _shows[index] = safeUpdated;

    _deletedShowTombstones.remove(safeUpdated.id);

    await _save();

    notifyListeners();
  }

  // ==========================================================
  // APPLY REFRESHED DESCRIPTIVE METADATA
  // ==========================================================

  Future<bool> applyRefreshedMetadata(String id, Show metadataShow) {
    return _serial(() => _applyRefreshedMetadataLocked(id, metadataShow));
  }

  Future<bool> _applyRefreshedMetadataLocked(
    String id,
    Show metadataShow,
  ) async {
    final index = _shows.indexWhere((show) => show.id == id);

    if (index == -1) {
      return false;
    }

    final current = _shows[index];

    final now = DateTime.now();

    // Show.fromOmdb turns a missing/odd Type into 'Movie'. Never let a
    // metadata refresh flip the type of a title that already has watch
    // progress, or that progress would disappear from the UI.
    final hasProgress =
        current.currentEpisode > 0 ||
        current.seasonProgress.values.any((value) => value > 0);

    final safeType = metadataShow.type != current.type && hasProgress
        ? current.type
        : metadataShow.type;

    final merged = current.copyWith(
      title: metadataShow.title.isNotEmpty ? metadataShow.title : current.title,

      type: safeType,

      // A saved TMDB poster is kept: OMDb's link may be the dead one that
      // repairPosterIfMissing() just replaced.
      posterUrl:
          metadataShow.posterUrl.isNotEmpty &&
              !current.posterUrl.contains('image.tmdb.org')
          ? metadataShow.posterUrl
          : current.posterUrl,

      yearText: metadataShow.yearText.isNotEmpty
          ? metadataShow.yearText
          : current.yearText,

      genre: metadataShow.genre.isNotEmpty ? metadataShow.genre : current.genre,

      plot: metadataShow.plot.isNotEmpty ? metadataShow.plot : current.plot,

      director: metadataShow.director.isNotEmpty
          ? metadataShow.director
          : current.director,

      writer: metadataShow.writer.isNotEmpty
          ? metadataShow.writer
          : current.writer,

      actors: metadataShow.actors.isNotEmpty
          ? metadataShow.actors
          : current.actors,

      language: metadataShow.language.isNotEmpty
          ? metadataShow.language
          : current.language,

      awards: metadataShow.awards.isNotEmpty
          ? metadataShow.awards
          : current.awards,

      runtimeMinutes: metadataShow.runtimeMinutes > 0
          ? metadataShow.runtimeMinutes
          : current.runtimeMinutes,

      rating: metadataShow.rating > 0 ? metadataShow.rating : current.rating,

      totalSeasons: metadataShow.totalSeasons > current.totalSeasons
          ? metadataShow.totalSeasons
          : current.totalSeasons,

      status: current.status,

      personalNote: current.personalNote,

      currentSeason: current.currentSeason,

      currentEpisode: current.currentEpisode,

      seasonProgress: current.seasonProgress,

      seasonEpisodeCounts: current.seasonEpisodeCounts,

      seasonEpisodeCountFinalized: current.seasonEpisodeCountFinalized,

      seasonLastAiredEpisodes: current.seasonLastAiredEpisodes,

      seasonNextEpisodes: current.seasonNextEpisodes,

      lastWatchedAt: current.lastWatchedAt,

      metadataUpdatedAt: now,

      nextEpisodeSeason: current.nextEpisodeSeason,

      nextEpisodeNumber: current.nextEpisodeNumber,

      nextEpisodeAirDate: current.nextEpisodeAirDate,

      seriesEnded: current.seriesEnded,

      episodeReminderEnabled: current.episodeReminderEnabled,

      reminderSeason: current.reminderSeason,

      reminderEpisode: current.reminderEpisode,

      reminderAirDate: current.reminderAirDate,

      createdAt: current.createdAt,

      updatedAt: current.updatedAt,
    );

    _shows[index] = merged;

    await _save();

    notifyListeners();

    return true;
  }

  // ==========================================================
  // REPAIR A MISSING POSTER
  // ==========================================================
  //
  // OMDb sometimes returns poster links that no longer exist (HTTP 404),
  // which leaves a blank card in the library. When the UI reports that a
  // saved poster is empty or definitively missing, look the title up on
  // TMDB by its id and store that poster instead.
  //
  // This is a metadata repair, not a user edit: updatedAt is not bumped.
  // ==========================================================

  static const Duration _posterRepairCooldown = Duration(minutes: 10);

  final Map<String, DateTime> _posterRepairAttempts = <String, DateTime>{};

  /// Test seam: replaces the TMDB lookup.
  @visibleForTesting
  Future<String?> Function(Show show)? posterResolverOverride;

  Future<bool> repairPosterIfMissing(String id) async {
    final show = byId(id);

    if (show == null) {
      return false;
    }

    final lastAttempt = _posterRepairAttempts[id];

    if (lastAttempt != null &&
        DateTime.now().difference(lastAttempt) < _posterRepairCooldown) {
      return false;
    }

    _posterRepairAttempts[id] = DateTime.now();

    final brokenUrl = show.posterUrl;

    String? replacement;

    try {
      final resolver = posterResolverOverride;

      replacement = resolver != null
          ? await resolver(show)
          : await TmdbService.fetchPosterUrlForSavedTitle(
              showId: show.id,
              title: show.title,
              type: show.type,
            );
    } catch (error) {
      debugPrint('Watcher poster repair lookup failed: $error');

      return false;
    }

    final cleanReplacement = replacement?.trim() ?? '';

    if (cleanReplacement.isEmpty || cleanReplacement == brokenUrl) {
      return false;
    }

    return _serial(() async {
      final index = _shows.indexWhere((item) => item.id == id);

      if (index == -1) {
        return false;
      }

      final latest = _shows[index];

      // The poster changed while we were looking it up: leave it alone.
      if (latest.posterUrl != brokenUrl) {
        return false;
      }

      _shows[index] = latest.copyWith(posterUrl: cleanReplacement);

      await _save();

      notifyListeners();

      return true;
    });
  }

  // ==========================================================
  // DELETE
  // ==========================================================

  Future<void> deleteShow(String id) {
    return _serial(() async {
      final existing = byId(id);

      if (existing != null) {
        await _cancelAllRemindersFor(existing);
      }

      _shows.removeWhere((show) => show.id == id);

      _deletedShowTombstones[id] = DateTime.now().toUtc();

      await _save();

      notifyListeners();
    });
  }

  Future<void> _cancelAllRemindersFor(Show show) async {
    if (show.isSeries) {
      await NotificationService.cancelEpisodeReminder(show.id);
    } else {
      await NotificationService.cancelMovieReminder(show.id);
    }
  }

  // ==========================================================
  // STATUS
  // ==========================================================

  Future<void> setStatus(String id, String status) async {
    final show = byId(id);

    if (show == null || show.status == status) {
      return;
    }

    // ========================================================
    // SERIES -> COMPLETED
    // ========================================================
    //
    // Changing a series to Completed should also make its saved
    // progress consistent with that status. This is handled here
    // in the provider so Home, Discover and Details all behave
    // the same way.
    //
    // ========================================================

    if (show.isSeries && status == 'Completed') {
      await _setSeriesCompleted(show.id);
      return;
    }

    await _serial(() async {
      final latest = byId(id);

      if (latest == null || latest.status == status) {
        return;
      }

      final shouldMarkAsWatched =
          status == 'Watching' || status == 'Completed';

      await _updateShowLocked(
        latest.copyWith(
          status: status,

          lastWatchedAt: shouldMarkAsWatched
              ? DateTime.now()
              : latest.lastWatchedAt,
        ),
      );
    });
  }

  // ==========================================================
  // COMPLETE SERIES FROM STATUS CHANGE
  // ==========================================================
  //
  // Network refreshes run outside the mutation queue; the final
  // progress calculation runs inside it on the freshest state.
  // Must NOT be called from inside [_serial].
  // ==========================================================

  Future<void> _setSeriesCompleted(String id) async {
    final original = byId(id);

    if (original == null) {
      return;
    }

    // ------------------------------------------------------
    // NETWORK PHASE (outside the queue)
    // ------------------------------------------------------
    //
    // First refresh the currently known season. This can update
    // totalSeasons and reveal a newer/final season before we
    // calculate the completion target.

    if (_canResolveSeries(original)) {
      try {
        await _syncOneSeries(id, original.currentSeason, forceRefresh: true);

        final refreshed = byId(id) ?? original;

        final finalSeason = _finalKnownSeason(refreshed);

        // If the final season differs from the current one, fetch that
        // season specifically so its episode count is as fresh as
        // possible.
        if (finalSeason != refreshed.currentSeason) {
          await _syncOneSeries(id, finalSeason, forceRefresh: true);

          final afterFinal = byId(id) ?? refreshed;

          if (afterFinal.totalSeasons > finalSeason) {
            await _syncOneSeries(
              id,
              afterFinal.totalSeasons,
              forceRefresh: true,
            );
          }
        }
      } catch (_) {
        // Existing saved metadata is still safe to use.
      }
    }

    // ------------------------------------------------------
    // WRITE PHASE (inside the queue, on the freshest state)
    // ------------------------------------------------------

    await _serial(() async {
      final show = byId(id);

      if (show == null) {
        return;
      }

      final finalSeason = _finalKnownSeason(show);

      final progress = Map<int, int>.from(show.seasonProgress);
      final counts = Map<int, int>.from(show.seasonEpisodeCounts);

      // Mark every season with a known episode count as complete.
      for (final entry in counts.entries) {
        final season = entry.key;
        final count = entry.value;

        if (season > 0 && count > 0) {
          progress[season] = count;
        }
      }

      var finalEpisode = counts[finalSeason] ?? 0;

      // If TMDB does not yet expose a final count, keep the best
      // known progress instead of inventing an arbitrary episode.
      if (finalEpisode <= 0) {
        finalEpisode = progress[finalSeason] ?? 0;
      }

      if (finalEpisode <= 0 && finalSeason == show.currentSeason) {
        finalEpisode = show.currentEpisode;
      }

      if (finalEpisode > 0) {
        progress[finalSeason] = finalEpisode;
      }

      await _updateShowLocked(
        show.copyWith(
          status: 'Completed',

          currentSeason: finalSeason,

          currentEpisode: finalEpisode,

          seasonProgress: progress,

          lastWatchedAt: DateTime.now(),
        ),
      );
    });
  }

  int _finalKnownSeason(Show show) {
    var finalSeason = show.totalSeasons > 0 ? show.totalSeasons : 1;

    for (final season in show.seasonEpisodeCounts.keys) {
      if (season > finalSeason) {
        finalSeason = season;
      }
    }

    for (final season in show.seasonProgress.keys) {
      if (season > finalSeason) {
        finalSeason = season;
      }
    }

    return finalSeason;
  }

  // ==========================================================
  // PHASE 3
  // SET EPISODE REMINDER
  // ==========================================================

  Future<EpisodeReminderResult> setEpisodeReminderEnabled(
    String id,
    bool enabled,
  ) async {
    final original = byId(id);

    if (original == null) {
      return EpisodeReminderResult.showNotFound;
    }

    if (!original.isSeries) {
      return EpisodeReminderResult.notSeries;
    }

    // ========================================================
    // TURN OFF
    // ========================================================

    if (!enabled) {
      return _serial(() async {
        final latest = byId(id);

        if (latest == null) {
          return EpisodeReminderResult.showNotFound;
        }

        final updated = await _disableReminderForShow(latest);

        final index = _shows.indexWhere((show) => show.id == id);

        if (index == -1) {
          return EpisodeReminderResult.showNotFound;
        }

        _shows[index] = updated.copyWith(updatedAt: DateTime.now());

        await _save();

        notifyListeners();

        return EpisodeReminderResult.disabled;
      });
    }

    // ========================================================
    // BLOCK COMPLETED / DROPPED
    // ========================================================

    if (original.status == 'Completed' || original.status == 'Dropped') {
      return EpisodeReminderResult.statusNotEligible;
    }

    // ========================================================
    // ASK PERMISSION ONLY HERE
    // ========================================================

    final permission =
        await NotificationService.requestNotificationPermission();

    if (!permission) {
      return EpisodeReminderResult.permissionDenied;
    }

    // ========================================================
    // GET FRESHEST TMDB DATA POSSIBLE
    // ========================================================
    //
    // Reminder is still OFF during this refresh, so the sync
    // itself will not schedule anything yet.
    // ========================================================

    if (_canResolveSeries(original)) {
      await forceRefreshSeriesMetadata(original.id);
    }

    return _serial(() async {
      final refreshed = byId(id);

      if (refreshed == null) {
        return EpisodeReminderResult.showNotFound;
      }

      // TMDB refresh may have safely auto-completed the series.
      if (refreshed.status == 'Completed' || refreshed.status == 'Dropped') {
        return EpisodeReminderResult.statusNotEligible;
      }

      // ======================================================
      // SAVE USER PREFERENCE AS ON
      // ======================================================

      var enabledShow = refreshed.copyWith(
        episodeReminderEnabled: true,

        reminderSeason: null,

        reminderEpisode: null,

        reminderAirDate: null,

        updatedAt: DateTime.now(),
      );

      // ======================================================
      // SCHEDULE IF UPCOMING EPISODE EXISTS
      // ======================================================

      enabledShow = await _reconcileReminderForShow(
        enabledShow,
        forceSchedule: true,
      );

      final index = _shows.indexWhere((show) => show.id == id);

      if (index == -1) {
        return EpisodeReminderResult.showNotFound;
      }

      _shows[index] = enabledShow;

      await _save();

      notifyListeners();

      if (enabledShow.hasScheduledEpisodeReminder) {
        return EpisodeReminderResult.scheduled;
      }

      // Reminder preference remains ON.
      //
      // If TMDB does not know the next episode yet, a future
      // metadata refresh can schedule it automatically.
      return EpisodeReminderResult.enabledWaitingForEpisode;
    });
  }

  // ==========================================================
  // PHASE 3
  // RECONCILE ONE REMINDER
  // ==========================================================

  Future<Show> _reconcileReminderForShow(
    Show show, {
    bool forceSchedule = false,
  }) async {
    // ========================================================
    // REMINDER OFF
    // ========================================================

    if (!show.episodeReminderEnabled) {
      if (show.reminderSeason != null ||
          show.reminderEpisode != null ||
          show.reminderAirDate != null) {
        await NotificationService.cancelEpisodeReminder(show.id);

        return show.copyWith(
          reminderSeason: null,
          reminderEpisode: null,
          reminderAirDate: null,
          updatedAt: show.updatedAt,
        );
      }

      return show;
    }

    // ========================================================
    // INVALID TYPE
    // ========================================================

    if (!show.isSeries) {
      return _disableReminderForShow(show);
    }

    // ========================================================
    // STATUS CANCEL
    // ========================================================

    if (show.status == 'Completed' || show.status == 'Dropped') {
      return _disableReminderForShow(show);
    }

    // ========================================================
    // SERIES DEFINITELY ENDED WITH NOTHING UPCOMING
    // ========================================================

    if (show.seriesEnded && !show.hasReminderTarget) {
      return _disableReminderForShow(show);
    }

    // ========================================================
    // NO UPCOMING TARGET YET
    // ========================================================

    if (!show.hasReminderTarget) {
      await NotificationService.cancelEpisodeReminder(show.id);

      return show.copyWith(
        reminderSeason: null,
        reminderEpisode: null,
        reminderAirDate: null,
        updatedAt: show.updatedAt,
      );
    }

    // ========================================================
    // ALREADY MATCHES CURRENT NEXT EPISODE
    // ========================================================

    if (!forceSchedule && show.reminderMatchesNextEpisode) {
      return show;
    }

    // ========================================================
    // TARGET CHANGED
    // ========================================================
    //
    // Cancel the old target first. This also prevents a stale
    // notification from surviving if Android permission has
    // been disabled after the previous reminder was scheduled.
    // ========================================================

    await NotificationService.cancelEpisodeReminder(show.id);

    final nextSeason = show.nextEpisodeSeason!;

    final nextEpisode = show.nextEpisodeNumber!;

    final nextAirDate = show.nextEpisodeAirDate!;

    final scheduled = await NotificationService.scheduleEpisodeReminder(
      showId: show.id,

      showTitle: show.title,

      season: nextSeason,

      episode: nextEpisode,

      airDate: nextAirDate,
    );

    if (!scheduled) {
      // Keep preference ON.
      //
      // The next metadata sync can try again later.
      return show.copyWith(
        reminderSeason: null,
        reminderEpisode: null,
        reminderAirDate: null,
        updatedAt: show.updatedAt,
      );
    }

    return show.copyWith(
      episodeReminderEnabled: true,

      reminderSeason: nextSeason,

      reminderEpisode: nextEpisode,

      reminderAirDate: nextAirDate,

      updatedAt: show.updatedAt,
    );
  }

  // ==========================================================
  // PHASE 3
  // DISABLE ONE REMINDER
  // ==========================================================

  Future<Show> _disableReminderForShow(Show show) async {
    await NotificationService.cancelEpisodeReminder(show.id);

    return show.copyWith(
      episodeReminderEnabled: false,

      reminderSeason: null,

      reminderEpisode: null,

      reminderAirDate: null,

      updatedAt: show.updatedAt,
    );
  }

  // ==========================================================
  // PHASE 3
  // RECONCILE REMINDERS AFTER APP LOAD
  // ==========================================================

  /// Runs inside [_serial] (queued right after load).
  Future<void> _reconcileLoadedReminders() async {
    if (_shows.isEmpty) {
      return;
    }

    bool changed = false;

    // Iterate over ids, not indices: reconciliation awaits.
    final ids = _shows.map((show) => show.id).toList(growable: false);

    for (final id in ids) {
      final show = byId(id);

      if (show == null) {
        continue;
      }

      Show updated;

      if (show.isSeries) {
        if (!show.episodeReminderEnabled &&
            show.reminderSeason == null &&
            show.reminderEpisode == null &&
            show.reminderAirDate == null) {
          continue;
        }

        updated = await _reconcileReminderForShow(show);
      } else {
        if (!show.movieReminderEnabled) {
          continue;
        }

        updated = await _reconcileMovieReminderForShow(show);
      }

      if (!_sameReminderState(show, updated)) {
        final index = _shows.indexWhere((item) => item.id == id);

        if (index != -1) {
          _shows[index] = updated;

          changed = true;
        }
      }
    }

    if (!changed) {
      return;
    }

    await _save();

    notifyListeners();
  }

  // ==========================================================
  // PHASE 3
  // REMINDER STATE COMPARISON
  // ==========================================================

  // ==========================================================
  // MOVIE PREMIERE REMINDER RECONCILE
  // ==========================================================
  //
  // Re-schedules an enabled movie reminder (after load, restore or
  // cloud merge), and turns it off once the movie is finished or has
  // already been released. When scheduling fails only because
  // notifications are currently not allowed, the preference stays on.
  // ==========================================================

  Future<Show> _reconcileMovieReminderForShow(Show show) async {
    if (show.isSeries || !show.movieReminderEnabled) {
      return show;
    }

    if (show.status == 'Completed' || show.status == 'Dropped') {
      await NotificationService.cancelMovieReminder(show.id);

      return show.copyWith(movieReminderEnabled: false);
    }

    final releaseDate = show.movieReleaseDate;

    if (releaseDate == null) {
      return show;
    }

    final scheduled = await NotificationService.scheduleMovieReminder(
      showId: show.id,
      showTitle: show.title,
      releaseDate: releaseDate,
    );

    if (scheduled) {
      return show;
    }

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final releaseDay = DateTime(
      releaseDate.year,
      releaseDate.month,
      releaseDate.day,
    );

    if (!releaseDay.isAfter(today)) {
      // Already released: the reminder can never fire again.
      await NotificationService.cancelMovieReminder(show.id);

      return show.copyWith(movieReminderEnabled: false);
    }

    return show;
  }

  bool _sameReminderState(Show first, Show second) {
    return first.movieReminderEnabled == second.movieReminderEnabled &&
        first.episodeReminderEnabled == second.episodeReminderEnabled &&
        first.reminderSeason == second.reminderSeason &&
        first.reminderEpisode == second.reminderEpisode &&
        _sameNullableDate(first.reminderAirDate, second.reminderAirDate);
  }

  bool _sameNullableDate(DateTime? first, DateTime? second) {
    if (first == null && second == null) {
      return true;
    }

    if (first == null || second == null) {
      return false;
    }

    return first.year == second.year &&
        first.month == second.month &&
        first.day == second.day;
  }

  // ==========================================================
  // SEASON
  // ==========================================================

  Future<void> setSeason(String id, int season) {
    return _serial<void>(() async {
      final show = byId(id);

      if (show == null || !show.isSeries) {
        return;
      }

      final newSeason = season < 1 ? 1 : season;

      final newTotalSeasons = newSeason > show.totalSeasons
          ? newSeason
          : show.totalSeasons;

      final progress = show.seasonProgress[newSeason] ?? 0;

      var newStatus = show.status;

      if (newSeason != show.currentSeason && show.status == 'Completed') {
        newStatus = 'Watching';
      }

      await _updateShowLocked(
        show.copyWith(
          totalSeasons: newTotalSeasons,

          currentSeason: newSeason,

          currentEpisode: progress,

          status: newStatus,
        ),
      );
    });
  }

  // ==========================================================
  // SET EPISODE METADATA
  // ==========================================================

  Future<void> setSeasonEpisodeCount(
    String id,
    int season,
    int count, {
    bool isFinal = false,
    int? lastAiredEpisode,
    int? nextEpisode,
    int? upcomingSeason,
    int? upcomingEpisode,
    DateTime? upcomingAirDate,
    int? totalSeasons,
    bool? seriesEnded,
    bool markMetadataUpdated = true,
  }) {
    return _serial<void>(() async {
      if (season < 1 || count <= 0) {
        return;
      }

      final show = byId(id);

      if (show == null || !show.isSeries) {
        return;
      }

      final counts = Map<int, int>.from(show.seasonEpisodeCounts);

      final finalized = Map<int, bool>.from(show.seasonEpisodeCountFinalized);

      final lastAired = Map<int, int>.from(show.seasonLastAiredEpisodes);

      final nextEpisodes = Map<int, int>.from(show.seasonNextEpisodes);

      final storedProgress = show.seasonProgress[season] ?? 0;

      final currentProgress = show.currentSeason == season
          ? show.currentEpisode
          : storedProgress;

      final existingCount = counts[season] ?? 0;

      final existingLastAired = lastAired[season] ?? 0;

      var safeCount = count;

      if (existingCount > safeCount) {
        safeCount = existingCount;
      }

      if (storedProgress > safeCount) {
        safeCount = storedProgress;
      }

      if (currentProgress > safeCount) {
        safeCount = currentProgress;
      }

      final safeLastAired = lastAiredEpisode ?? 0;

      if (safeLastAired > safeCount) {
        safeCount = safeLastAired;
      }

      final safeNextEpisode = nextEpisode ?? 0;

      if (safeNextEpisode > safeCount) {
        safeCount = safeNextEpisode;
      }

      counts[season] = safeCount;

      finalized[season] = (finalized[season] ?? false) || isFinal;

      if (safeLastAired > 0 || existingLastAired > 0) {
        lastAired[season] = safeLastAired > existingLastAired
            ? safeLastAired
            : existingLastAired;
      }

      if (safeNextEpisode > 0) {
        nextEpisodes[season] = safeNextEpisode;
      } else if (isFinal) {
        nextEpisodes.remove(season);
      }

      var newTotalSeasons = show.totalSeasons;

      if (totalSeasons != null && totalSeasons > 0) {
        newTotalSeasons = totalSeasons;
      }

      if (season > newTotalSeasons) {
        newTotalSeasons = season;
      }

      if ((upcomingSeason ?? 0) > newTotalSeasons) {
        newTotalSeasons = upcomingSeason!;
      }

      final now = DateTime.now();

      final index = _shows.indexWhere((item) => item.id == id);

      if (index == -1) {
        return;
      }

      var updated = show.copyWith(
        totalSeasons: newTotalSeasons,

        seasonEpisodeCounts: counts,

        seasonEpisodeCountFinalized: finalized,

        seasonLastAiredEpisodes: lastAired,

        seasonNextEpisodes: nextEpisodes,

        metadataUpdatedAt: markMetadataUpdated ? now : show.metadataUpdatedAt,

        nextEpisodeSeason: upcomingSeason ?? show.nextEpisodeSeason,

        nextEpisodeNumber: upcomingEpisode ?? show.nextEpisodeNumber,

        nextEpisodeAirDate: upcomingAirDate ?? show.nextEpisodeAirDate,

        seriesEnded: seriesEnded ?? show.seriesEnded,

        lastWatchedAt: show.lastWatchedAt,

        updatedAt: show.updatedAt,
      );

      if (updated.isSeriesFullyWatched && updated.status != 'Completed') {
        updated = updated.copyWith(
          status: 'Completed',

          lastWatchedAt: show.lastWatchedAt,

          updatedAt: show.updatedAt,
        );
      }

      // ========================================================
      // PHASE 3
      // METADATA CHANGED, SO RECHECK REMINDER
      // ========================================================

      updated = await _reconcileReminderForShow(updated);

      final latestIndex = _shows.indexWhere((item) => item.id == id);

      if (latestIndex == -1) {
        return;
      }

      _shows[latestIndex] = updated;

      await _save();

      notifyListeners();
    });
  }

  // ==========================================================
  // MARK SEASON COMPLETE
  // ==========================================================

  Future<bool> markSeasonComplete(String id, {int? season}) {
    return _serial<bool>(() async {
      final show = byId(id);

      if (show == null || !show.isSeries) {
        return false;
      }

      final targetSeason = season ?? show.currentSeason;

      if (targetSeason < 1) {
        return false;
      }

      final count = show.seasonEpisodeCounts[targetSeason] ?? 0;

      final isFinal = show.isSeasonEpisodeCountFinal(targetSeason);

      if (!isFinal || count <= 0) {
        return false;
      }

      final progress = Map<int, int>.from(show.seasonProgress);

      progress[targetSeason] = count;

      final now = DateTime.now();

      final isCurrentSeason = targetSeason == show.currentSeason;

      var updated = show.copyWith(
        currentEpisode: isCurrentSeason ? count : show.currentEpisode,

        seasonProgress: progress,

        status: show.status == 'Plan to Watch' ? 'Watching' : show.status,

        lastWatchedAt: now,
      );

      if (updated.isSeriesFullyWatched) {
        updated = updated.copyWith(status: 'Completed', lastWatchedAt: now);
      }

      await _updateShowLocked(updated);

      return true;
    });
  }

  // ==========================================================
  // EPISODE +
  // ==========================================================

  /// Returns false when nothing changed (e.g. the final known episode of
  /// an ongoing series was already reached and no later season exists yet).
  Future<bool> incrementEpisode(String id) {
    return _serial<bool>(() async {
      final show = byId(id);

      if (show == null || !show.isSeries) {
        return false;
      }

      var season = show.currentSeason;

      var episode = show.currentEpisode;

      final progress = Map<int, int>.from(show.seasonProgress);

      final counts = Map<int, int>.from(show.seasonEpisodeCounts);

      final limit = counts[season] ?? 0;

      final limitIsFinal = show.isSeasonEpisodeCountFinal(season);

      if (limitIsFinal && limit > 0 && episode >= limit) {
        if (show.canAutoCompleteSeries) {
          var completed = show.copyWith(
            currentEpisode: limit,

            status: 'Completed',

            lastWatchedAt: DateTime.now(),
          );

          final completedProgress = Map<int, int>.from(completed.seasonProgress);

          completedProgress[season] = limit;

          completed = completed.copyWith(seasonProgress: completedProgress);

          await _updateShowLocked(completed);

          return true;
        }

        // Only move on to the next season when one is actually known.
        // Otherwise finishing the latest aired season of an ongoing
        // series would invent a phantom season N+1.
        final laterSeasonKnown =
            season < show.totalSeasons ||
            (show.nextEpisodeSeason ?? 0) > season ||
            show.seasonEpisodeCounts.keys.any((key) => key > season);

        if (!laterSeasonKnown) {
          return false;
        }

        season += 1;

        episode = progress[season] ?? 0;
      } else {
        episode += 1;

        final currentKnownCount = counts[season] ?? 0;

        if (!show.isSeasonEpisodeCountFinal(season) &&
            episode > currentKnownCount) {
          counts[season] = episode;
        }
      }

      progress[season] = episode;

      final newTotal = season > show.totalSeasons ? season : show.totalSeasons;

      var status = show.status;

      if (status == 'Plan to Watch' || status == 'Completed') {
        status = 'Watching';
      }

      var updated = show.copyWith(
        totalSeasons: newTotal,

        currentSeason: season,

        currentEpisode: episode,

        seasonProgress: progress,

        seasonEpisodeCounts: counts,

        status: status,

        lastWatchedAt: DateTime.now(),
      );

      if (updated.isSeriesFullyWatched) {
        updated = updated.copyWith(
          status: 'Completed',

          lastWatchedAt: DateTime.now(),
        );
      }

      await _updateShowLocked(updated);

      return true;
    });
  }

  // ==========================================================
  // EPISODE -
  // ==========================================================

  Future<void> decrementEpisode(String id) {
    return _serial<void>(() async {
      final show = byId(id);

      if (show == null || !show.isSeries) {
        return;
      }

      var season = show.currentSeason;

      var episode = show.currentEpisode;

      final progress = Map<int, int>.from(show.seasonProgress);

      if (episode > 0) {
        episode -= 1;
      } else if (season > 1) {
        season -= 1;

        episode = progress[season] ?? 0;
      } else {
        return;
      }

      progress[season] = episode;

      var updated = show.copyWith(
        currentSeason: season,

        currentEpisode: episode,

        seasonProgress: progress,
      );

      if (show.status == 'Completed' &&
          show.seriesEnded &&
          !updated.isSeriesFullyWatched) {
        updated = updated.copyWith(status: 'Watching');
      }

      await _updateShowLocked(updated);
    });
  }

  // ==========================================================
  // CUSTOM TAGS & LISTS
  // ==========================================================

  Future<void> addTagToShow(String id, String tag) {
    return _serial<void>(() async {
      final cleanTag = tag.trim();
      if (cleanTag.isEmpty) return;
      final show = byId(id);
      if (show == null || show.customTags.contains(cleanTag)) return;
      final tags = List<String>.from(show.customTags)..add(cleanTag);
      await _updateShowLocked(show.copyWith(customTags: tags));
    });
  }

  Future<void> removeTagFromShow(String id, String tag) {
    return _serial<void>(() async {
      final cleanTag = tag.trim();
      final show = byId(id);
      if (show == null || !show.customTags.contains(cleanTag)) return;
      final tags = List<String>.from(show.customTags)..remove(cleanTag);
      await _updateShowLocked(show.copyWith(customTags: tags));
    });
  }

  // ==========================================================
  // EPISODE GUIDE CHECKLIST
  // ==========================================================

  Future<void> setEpisodeWatched(
    String id,
    int season,
    int episode,
    bool watched,
  ) {
    return _serial<void>(() async {
      final show = byId(id);
      if (show == null || !show.isSeries) return;

      final progress = Map<int, int>.from(show.seasonProgress);
      int targetEpisode;
      if (watched) {
        targetEpisode = episode;
      } else {
        targetEpisode = (episode - 1).clamp(0, 99999);
      }

      progress[season] = targetEpisode;
      final isCurrent = season == show.currentSeason;
      var status = show.status;
      if (status == 'Plan to Watch' && targetEpisode > 0) {
        status = 'Watching';
      }

      var updated = show.copyWith(
        currentSeason: isCurrent ? show.currentSeason : season,
        currentEpisode: targetEpisode,
        seasonProgress: progress,
        status: status,
        lastWatchedAt: DateTime.now(),
      );

      if (updated.isSeriesFullyWatched) {
        updated = updated.copyWith(
          status: 'Completed',
          lastWatchedAt: DateTime.now(),
        );
      }

      await _updateShowLocked(updated);
    });
  }

  Future<void> markEpisodesUpTo(String id, int season, int episode) {
    return _serial<void>(() async {
      final show = byId(id);
      if (show == null || !show.isSeries) return;

      final progress = Map<int, int>.from(show.seasonProgress);
      progress[season] = episode;
      var status = show.status;
      if (status == 'Plan to Watch' && episode > 0) {
        status = 'Watching';
      }

      var updated = show.copyWith(
        currentSeason: season,
        currentEpisode: episode,
        seasonProgress: progress,
        status: status,
        lastWatchedAt: DateTime.now(),
      );

      if (updated.isSeriesFullyWatched) {
        updated = updated.copyWith(
          status: 'Completed',
          lastWatchedAt: DateTime.now(),
        );
      }

      await _updateShowLocked(updated);
    });
  }

  // ==========================================================
  // MOVIE PREMIERE REMINDER
  // ==========================================================

  Future<EpisodeReminderResult> setMovieReminderEnabled(
    String id,
    bool enabled, {
    DateTime? releaseDate,
  }) async {
    final original = byId(id);
    if (original == null) return EpisodeReminderResult.showNotFound;
    if (original.isSeries) return EpisodeReminderResult.notSeries;

    if (!enabled) {
      return _serial(() async {
        final latest = byId(id);
        if (latest == null) return EpisodeReminderResult.showNotFound;

        await NotificationService.cancelMovieReminder(latest.id);
        await _updateShowLocked(
          latest.copyWith(movieReminderEnabled: false, movieReleaseDate: null),
        );
        return EpisodeReminderResult.disabled;
      });
    }

    // Permission UI must run outside the mutation queue.
    final permission =
        await NotificationService.requestNotificationPermission();
    if (!permission) return EpisodeReminderResult.permissionDenied;

    return _serial(() async {
      final latest = byId(id);
      if (latest == null) return EpisodeReminderResult.showNotFound;

      final targetDate = releaseDate ?? latest.movieReleaseDate;

      if (targetDate == null || !targetDate.isAfter(DateTime.now())) {
        await _updateShowLocked(
          latest.copyWith(
            movieReminderEnabled: true,
            movieReleaseDate: targetDate,
          ),
        );
        return EpisodeReminderResult.enabledWaitingForEpisode;
      }

      final scheduled = await NotificationService.scheduleMovieReminder(
        showId: latest.id,
        showTitle: latest.title,
        releaseDate: targetDate,
      );

      await _updateShowLocked(
        latest.copyWith(movieReminderEnabled: true, movieReleaseDate: targetDate),
      );

      return scheduled
          ? EpisodeReminderResult.scheduled
          : EpisodeReminderResult.enabledWaitingForEpisode;
    });
  }


  // ==========================================================
  // HOME SILENT SERIES SYNC
  // ==========================================================

  Future<void> syncSeriesMetadataInBackground({bool force = false}) async {
    if (_loading || _backgroundSeriesSyncRunning) {
      return;
    }

    final candidates = _shows.where(_shouldSyncSeries).toList();

    if (candidates.isEmpty) {
      return;
    }

    _backgroundSeriesSyncRunning = true;

    try {
      final prefs = await SharedPreferences.getInstance();

      final syncTimes = _readSyncTimes(prefs);

      final now = DateTime.now();

      final pending = candidates.where((show) {
        if (force) {
          return true;
        }

        final key = _syncKey(show.id, show.currentSeason);

        final timestamp = syncTimes[key];

        if (timestamp == null) {
          return true;
        }

        final lastSync = DateTime.fromMillisecondsSinceEpoch(timestamp);

        return now.difference(lastSync) >= _seriesMetadataSyncInterval;
      }).toList();

      if (pending.isEmpty) {
        return;
      }

      pending.sort((a, b) {
        final priority = _syncPriority(a).compareTo(_syncPriority(b));

        if (priority != 0) {
          return priority;
        }

        return b.recentActivityAt.compareTo(a.recentActivityAt);
      });

      bool anyChanged = false;

      bool syncTimesChanged = false;

      for (int i = 0; i < pending.length; i += 2) {
        final batch = pending.skip(i).take(2).toList(growable: false);

        final results = await Future.wait(
          batch.map(
            (show) => _syncOneSeries(
              show.id,
              show.currentSeason,
              forceRefresh: force,
            ),
          ),
        );

        for (int j = 0; j < results.length; j++) {
          final result = results[j];

          final show = batch[j];

          if (result.changed) {
            anyChanged = true;
          }

          if (result.success) {
            syncTimes[_syncKey(show.id, show.currentSeason)] =
                DateTime.now().millisecondsSinceEpoch;

            syncTimesChanged = true;
          }
        }

        if (i + 2 < pending.length) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      if (anyChanged) {
        await _persistSyncChanges();
      }

      if (syncTimesChanged) {
        await prefs.setString(_seriesMetadataSyncKey, jsonEncode(syncTimes));
      }
    } finally {
      _backgroundSeriesSyncRunning = false;
    }
  }

  // ==========================================================
  // NORMAL SINGLE-SERIES SYNC
  // ==========================================================

  Future<void> syncSeriesMetadataForShow(
    String id, {
    bool force = false,
  }) async {
    final show = byId(id);

    if (show == null || !_shouldSyncSeries(show)) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();

    final syncTimes = _readSyncTimes(prefs);

    final key = _syncKey(show.id, show.currentSeason);

    if (!force) {
      final timestamp = syncTimes[key];

      if (timestamp != null) {
        final lastSync = DateTime.fromMillisecondsSinceEpoch(timestamp);

        if (DateTime.now().difference(lastSync) < _seriesMetadataSyncInterval) {
          return;
        }
      }
    }

    final result = await _syncOneSeries(
      show.id,
      show.currentSeason,
      forceRefresh: force,
    );

    if (result.changed) {
      await _persistSyncChanges();
    }

    if (result.success) {
      syncTimes[key] = DateTime.now().millisecondsSinceEpoch;

      await prefs.setString(_seriesMetadataSyncKey, jsonEncode(syncTimes));
    }
  }

  // ==========================================================
  // MANUAL FORCE REFRESH
  // ==========================================================

  Future<bool> forceRefreshSeriesMetadata(String id) async {
    final show = byId(id);

    if (show == null || !show.isSeries || !_canResolveSeries(show)) {
      return false;
    }

    final result = await _syncOneSeries(
      show.id,
      show.currentSeason,
      forceRefresh: true,
    );

    if (result.changed) {
      await _persistSyncChanges();
    }

    if (result.success) {
      final prefs = await SharedPreferences.getInstance();

      final syncTimes = _readSyncTimes(prefs);

      syncTimes[_syncKey(show.id, show.currentSeason)] =
          DateTime.now().millisecondsSinceEpoch;

      await prefs.setString(_seriesMetadataSyncKey, jsonEncode(syncTimes));
    }

    return result.success;
  }

  // ==========================================================
  // SHOULD SYNC SERIES
  // ==========================================================

  bool _shouldSyncSeries(Show show) {
    if (!show.isSeries) {
      return false;
    }

    if (show.status == 'Dropped') {
      return false;
    }

    if (show.status == 'Completed' &&
        show.seriesEnded &&
        show.currentSeasonEpisodeCountIsFinal &&
        !show.hasUpcomingEpisode) {
      return false;
    }

    return _canResolveSeries(show);
  }

  // ==========================================================
  // CAN RESOLVE SERIES
  // ==========================================================

  bool _canResolveSeries(Show show) {
    return show.id.startsWith('tt') || show.id.startsWith('tmdb_tv_');
  }

  // ==========================================================
  // SYNC PRIORITY
  // ==========================================================

  int _syncPriority(Show show) {
    switch (show.status) {
      case 'Watching':
        return 0;

      case 'Plan to Watch':
        return 1;

      case 'On Hold':
        return 2;

      case 'Completed':
        return 3;

      default:
        return 4;
    }
  }

  // ==========================================================
  // SYNC ONE SHOW
  // ==========================================================

  Future<_SeriesSyncResult> _syncOneSeries(
    String showId,
    int season, {
    required bool forceRefresh,
  }) {
    final requestKey = '$showId:$season';

    final existing = _seriesSyncInFlight[requestKey];

    if (existing != null) {
      return existing;
    }

    late final Future<_SeriesSyncResult> request;

    request = _performOneSeriesSync(showId, season, forceRefresh: forceRefresh)
        .whenComplete(() {
          _seriesSyncInFlight.remove(requestKey);
        });

    _seriesSyncInFlight[requestKey] = request;

    return request;
  }

  // ==========================================================
  // PERFORM ONE SERIES SYNC
  // ==========================================================

  Future<_SeriesSyncResult> _performOneSeriesSync(
    String showId,
    int season, {
    required bool forceRefresh,
  }) async {
    final originalShow = byId(showId);

    if (originalShow == null || !originalShow.isSeries || season < 1) {
      return const _SeriesSyncResult(changed: false, success: false);
    }

    TmdbSeasonProgressInfo? info;

    try {
      if (originalShow.id.startsWith('tt')) {
        info = await TmdbService.fetchSeasonProgressByImdbId(
          originalShow.id,
          season,
          forceRefresh: forceRefresh,
        );
      } else if (originalShow.id.startsWith('tmdb_tv_')) {
        final tmdbId = originalShow.id.substring('tmdb_tv_'.length);

        info = await TmdbService.fetchSeasonProgressByTmdbId(
          tmdbId,
          season,
          forceRefresh: forceRefresh,
        );
      }
    } catch (_) {
      info = null;
    }

    if (info == null || info.knownEpisodeCount <= 0) {
      return const _SeriesSyncResult(changed: false, success: false);
    }

    final fetched = info;

    // Apply inside the mutation queue on the freshest copy of the show,
    // so progress the user changed while TMDB was loading is kept.
    // The caller persists the change (see [_persistSyncChanges]).
    return _serial(() async {
      final currentShow = byId(showId);

      if (currentShow == null) {
        return const _SeriesSyncResult(changed: false, success: true);
      }

      var updated = _applyTmdbMetadata(currentShow, fetched);

      if (updated == null) {
        return const _SeriesSyncResult(changed: false, success: true);
      }

      // ======================================================
      // PHASE 3
      // NEXT EPISODE MAY HAVE CHANGED
      // ======================================================

      updated = await _reconcileReminderForShow(updated);

      final index = _shows.indexWhere((show) => show.id == showId);

      if (index == -1) {
        return const _SeriesSyncResult(changed: false, success: true);
      }

      _shows[index] = updated;

      return const _SeriesSyncResult(changed: true, success: true);
    });
  }

  Future<void> _persistSyncChanges() {
    return _serial(() async {
      await _save();

      notifyListeners();
    });
  }

  // ==========================================================
  // APPLY TMDB METADATA
  // ==========================================================

  Show? _applyTmdbMetadata(Show show, TmdbSeasonProgressInfo info) {
    final season = info.seasonNumber;

    if (season < 1) {
      return null;
    }

    final counts = Map<int, int>.from(show.seasonEpisodeCounts);

    final finalized = Map<int, bool>.from(show.seasonEpisodeCountFinalized);

    final lastAired = Map<int, int>.from(show.seasonLastAiredEpisodes);

    final nextEpisodes = Map<int, int>.from(show.seasonNextEpisodes);

    final storedProgress = show.seasonProgress[season] ?? 0;

    final currentProgress = show.currentSeason == season
        ? show.currentEpisode
        : storedProgress;

    var safeCount = info.knownEpisodeCount;

    if (storedProgress > safeCount) {
      safeCount = storedProgress;
    }

    if (currentProgress > safeCount) {
      safeCount = currentProgress;
    }

    if (info.lastAiredEpisode > safeCount) {
      safeCount = info.lastAiredEpisode;
    }

    if ((info.nextEpisode ?? 0) > safeCount) {
      safeCount = info.nextEpisode!;
    }

    counts[season] = safeCount;

    finalized[season] = info.isFinal;

    if (info.lastAiredEpisode > 0) {
      lastAired[season] = info.lastAiredEpisode;
    } else {
      lastAired.remove(season);
    }

    if (info.nextEpisode != null && info.nextEpisode! > 0) {
      nextEpisodes[season] = info.nextEpisode!;
    } else {
      nextEpisodes.remove(season);
    }

    var totalSeasons = info.totalSeasons > 0
        ? info.totalSeasons
        : show.totalSeasons;

    if (show.currentSeason > totalSeasons) {
      totalSeasons = show.currentSeason;
    }

    if ((info.upcomingSeason ?? 0) > totalSeasons) {
      totalSeasons = info.upcomingSeason!;
    }

    final now = DateTime.now();

    var updated = show.copyWith(
      totalSeasons: totalSeasons,

      seasonEpisodeCounts: counts,

      seasonEpisodeCountFinalized: finalized,

      seasonLastAiredEpisodes: lastAired,

      seasonNextEpisodes: nextEpisodes,

      metadataUpdatedAt: now,

      // These values are authoritative from the latest TMDB
      // progress response. Passing null intentionally clears
      // stale previous next-episode metadata.
      nextEpisodeSeason: info.upcomingSeason,

      nextEpisodeNumber: info.upcomingEpisode,

      nextEpisodeAirDate: info.upcomingAirDate,

      seriesEnded: info.seriesEnded,

      lastWatchedAt: show.lastWatchedAt,

      updatedAt: show.updatedAt,
    );

    // ========================================================
    // KEEP COMPLETED SERIES PROGRESS IN SYNC WITH NEW METADATA
    // ========================================================
    //
    // A title may be saved as Completed before TMDB has returned
    // its episode count. When that metadata arrives later, fill the
    // synced season to its known count instead of leaving Completed
    // with partial/zero progress.
    // ========================================================

    if (updated.status == 'Completed' && safeCount > 0) {
      final completedProgress = Map<int, int>.from(updated.seasonProgress);

      completedProgress[season] = safeCount;

      final completedCurrentEpisode = updated.currentSeason == season
          ? safeCount
          : updated.currentEpisode;

      updated = updated.copyWith(
        currentEpisode: completedCurrentEpisode,

        seasonProgress: completedProgress,

        lastWatchedAt: show.lastWatchedAt,

        updatedAt: show.updatedAt,
      );
    }

    if (updated.isSeriesFullyWatched && updated.status != 'Completed') {
      updated = updated.copyWith(
        status: 'Completed',

        lastWatchedAt: show.lastWatchedAt,

        updatedAt: show.updatedAt,
      );
    }

    return updated;
  }

  // ==========================================================
  // BACKUP / RESTORE
  // ==========================================================

  Future<void> replaceAll(List<Show> shows) {
    return _serial(() async {
      final replacementIds = shows.map((show) => show.id).toSet();
      final deletedAt = DateTime.now().toUtc();

      for (final existing in _shows) {
        if (!replacementIds.contains(existing.id)) {
          _deletedShowTombstones[existing.id] = deletedAt;
        }
      }

      for (final replacement in shows) {
        _deletedShowTombstones.remove(replacement.id);
      }

      // Cancel reminders (episode + movie) belonging to the previous library.
      for (final show in _shows) {
        await _cancelAllRemindersFor(show);
      }

      _shows = List<Show>.from(shows);

      // An explicit restore is the user's answer to a load failure.
      _clearLoadFailure();

      // Recreate valid reminders from the restored library.
      await _reconcileAllRemindersLocked();

      await _save();

      notifyListeners();
    });
  }

  /// Re-schedules every enabled reminder (episode and movie) on this
  /// device. Must only be called from inside [_serial].
  Future<void> _reconcileAllRemindersLocked() async {
    final ids = _shows.map((show) => show.id).toList(growable: false);

    for (final id in ids) {
      final show = byId(id);

      if (show == null) {
        continue;
      }

      Show updated;

      if (show.isSeries && show.episodeReminderEnabled) {
        updated = await _reconcileReminderForShow(show, forceSchedule: true);
      } else if (!show.isSeries && show.movieReminderEnabled) {
        updated = await _reconcileMovieReminderForShow(show);
      } else {
        continue;
      }

      final index = _shows.indexWhere((item) => item.id == id);

      if (index != -1) {
        _shows[index] = updated;
      }
    }
  }


  Future<int> mergeShows(List<Show> newShows) {
    return _serial(() async {
      int addedCount = 0;

      bool reminderStateChanged = false;

      for (final newShow in newShows) {
        final existing = findLibraryMatch(
          exactId: newShow.id,
          title: newShow.title,
          type: newShow.type,
          yearText: newShow.yearText,
        );

        if (existing == null) {
          var showToAdd = newShow;

          Show? reconciled;

          if (showToAdd.isSeries && showToAdd.episodeReminderEnabled) {
            reconciled = await _reconcileReminderForShow(
              showToAdd,
              forceSchedule: true,
            );
          } else if (!showToAdd.isSeries && showToAdd.movieReminderEnabled) {
            reconciled = await _reconcileMovieReminderForShow(showToAdd);
          }

          if (reconciled != null) {
            reminderStateChanged |= !_sameReminderState(showToAdd, reconciled);

            showToAdd = reconciled;
          }

          _shows.add(showToAdd);
          _deletedShowTombstones.remove(showToAdd.id);

          addedCount++;
        }
      }

      final wasLoadFailure = _libraryLoadFailed;

      if (addedCount > 0) {
        // An explicit import is the user's answer to a load failure.
        _clearLoadFailure();
      }

      if (addedCount > 0 || reminderStateChanged || wasLoadFailure) {
        await _save();

        notifyListeners();
      }

      return addedCount;
    });
  }


  // ==========================================================
  // MULTI-DEVICE CLOUD SYNC
  // ==========================================================

  Future<bool> mergeCloudSyncState(
    List<Show> cloudShows,
    Map<String, DateTime> cloudDeletedShows,
  ) {
    return _serial(
      () => _mergeCloudSyncStateLocked(cloudShows, cloudDeletedShows),
    );
  }

  Future<bool> _mergeCloudSyncStateLocked(
    List<Show> cloudShows,
    Map<String, DateTime> cloudDeletedShows,
  ) async {
    final localById = <String, Show>{for (final show in _shows) show.id: show};
    final cloudById = <String, Show>{
      for (final show in cloudShows) show.id: show,
    };

    final mergedDeleted = <String, DateTime>{..._deletedShowTombstones};

    cloudDeletedShows.forEach((id, cloudDeletedAt) {
      final existing = mergedDeleted[id];
      final normalized = cloudDeletedAt.toUtc();

      if (existing == null || normalized.isAfter(existing)) {
        mergedDeleted[id] = normalized;
      }
    });

    final allIds = <String>{
      ...localById.keys,
      ...cloudById.keys,
      ...mergedDeleted.keys,
    };

    final mergedShows = <Show>[];

    for (final id in allIds) {
      final local = localById[id];
      final cloud = cloudById[id];
      final deletedAt = mergedDeleted[id];

      Show? newest;

      if (local != null && cloud != null) {
        newest = cloud.updatedAt.toUtc().isAfter(local.updatedAt.toUtc())
            ? cloud
            : local;
      } else {
        newest = local ?? cloud;
      }

      if (newest == null) {
        continue;
      }

      if (deletedAt != null &&
          !newest.updatedAt.toUtc().isAfter(deletedAt.toUtc())) {
        continue;
      }

      // A newer explicit add/update wins over an older deletion tombstone.
      if (deletedAt != null && newest.updatedAt.toUtc().isAfter(deletedAt)) {
        mergedDeleted.remove(id);
      }

      mergedShows.add(newest);
    }

    mergedShows.sort((a, b) => a.createdAt.compareTo(b.createdAt));

    final before = jsonEncode(_shows.map((show) => show.toJson()).toList());
    final after = jsonEncode(mergedShows.map((show) => show.toJson()).toList());
    final tombstonesChanged = !_sameDeletionMap(
      _deletedShowTombstones,
      mergedDeleted,
    );

    // A load failure is resolved once the cloud has given us a library.
    final recoveredFromCloud = _libraryLoadFailed && cloudShows.isNotEmpty;

    if (before == after && !tombstonesChanged && !recoveredFromCloud) {
      return false;
    }

    final mergedIds = mergedShows.map((show) => show.id).toSet();

    // Titles removed by the merge (deleted on another device) must not
    // keep firing reminders on this one.
    for (final local in localById.values) {
      if (!mergedIds.contains(local.id)) {
        await _cancelAllRemindersFor(local);
      }
    }

    _shows = mergedShows;
    _deletedShowTombstones
      ..clear()
      ..addAll(mergedDeleted);

    if (recoveredFromCloud) {
      _clearLoadFailure();
    }

    // Reconcile reminders on this device. Reminder scheduling itself is local,
    // while the preference/target fields remain synced in the Show model.
    await _reconcileAllRemindersLocked();

    await _save();
    notifyListeners();

    return true;
  }

  bool _sameDeletionMap(
    Map<String, DateTime> first,
    Map<String, DateTime> second,
  ) {
    if (first.length != second.length) {
      return false;
    }

    for (final entry in first.entries) {
      final other = second[entry.key];

      if (other == null ||
          other.toUtc().millisecondsSinceEpoch !=
              entry.value.toUtc().millisecondsSinceEpoch) {
        return false;
      }
    }

    return true;
  }

  void _loadDeletedShowTombstones(SharedPreferences prefs) {
    _deletedShowTombstones.clear();

    final raw = prefs.getString(_deletedShowTombstonesKey);

    if (raw == null || raw.trim().isEmpty) {
      return;
    }

    try {
      final decoded = jsonDecode(raw);

      if (decoded is! Map) {
        return;
      }

      decoded.forEach((key, value) {
        final id = key.toString().trim();
        final date = DateTime.tryParse(value?.toString() ?? '');

        if (id.isNotEmpty && date != null) {
          _deletedShowTombstones[id] = date.toUtc();
        }
      });
    } catch (_) {}
  }

  Future<void> _saveDeletedShowTombstones(SharedPreferences prefs) async {
    // Keep tombstones for a bounded period. This prevents the map from growing
    // forever while still protecting normal multi-device sync gaps.
    final cutoff = DateTime.now().toUtc().subtract(const Duration(days: 180));

    _deletedShowTombstones.removeWhere(
      (_, deletedAt) => deletedAt.toUtc().isBefore(cutoff),
    );

    await prefs.setString(
      _deletedShowTombstonesKey,
      jsonEncode(
        _deletedShowTombstones.map(
          (id, deletedAt) => MapEntry(id, deletedAt.toUtc().toIso8601String()),
        ),
      ),
    );
  }

  // ==========================================================
  // SYNC CACHE KEY
  // ==========================================================

  String _syncKey(String id, int season) {
    return '$id:$season';
  }

  // ==========================================================
  // READ SYNC TIMES
  // ==========================================================

  Map<String, int> _readSyncTimes(SharedPreferences prefs) {
    final raw = prefs.getString(_seriesMetadataSyncKey);

    if (raw == null || raw.trim().isEmpty) {
      return <String, int>{};
    }

    try {
      final decoded = jsonDecode(raw);

      if (decoded is! Map) {
        return <String, int>{};
      }

      final result = <String, int>{};

      decoded.forEach((key, value) {
        final parsed = value is int
            ? value
            : int.tryParse(value?.toString() ?? '');

        if (parsed != null && parsed > 0) {
          result[key.toString()] = parsed;
        }
      });

      return result;
    } catch (_) {
      return <String, int>{};
    }
  }

  // ==========================================================
  // SAVE
  // ==========================================================

  Future<void> _save() async {
    if (_libraryLoadFailed) {
      // Never overwrite an unreadable library with an empty one.
      // The user resolves this via restore/import, a cloud merge,
      // or discardUnreadableLibrary().
      return;
    }

    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      StorageService.showsKey,
      jsonEncode(_shows.map((show) => show.toJson()).toList()),
    );

    await _saveDeletedShowTombstones(prefs);
  }
}
