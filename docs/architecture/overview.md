# Watcher — Architecture Overview

## 1. System Philosophy & Design Principles
Watcher is an offline-first movie and TV show tracking mobile application built with Flutter. It combines seamless local state persistence with remote metadata discovery (TMDB and OMDb) and cloud backup resilience (Google Drive AppData folder).

---

## 2. Layered Architecture

```
+-------------------------------------------------------------+
|                     PRESENTATION LAYER                      |
|  Screens (lib/screens/)  |  Reusable Widgets (lib/widgets/) |
+-------------------------------------------------------------+
                              |
                              v
+-------------------------------------------------------------+
|                     STATE MANAGEMENT                        |
|  ShowProvider  |  SettingsProvider  |  CloudBackupProvider  |
+-------------------------------------------------------------+
                              |
                              v
+-------------------------------------------------------------+
|                      SERVICE LAYER                          |
|  StorageService (SQLite) |  TMDBService  |  OMDbService    |
|  GoogleDriveBackupService | NotificationService             |
+-------------------------------------------------------------+
                              |
                              v
+-------------------------------------------------------------+
|                      DATA & MODELS                          |
|  Show  |  SeasonInfo  |  TMDBEpisodeDetail  |  TMDBVideo    |
+-------------------------------------------------------------+
```

### Presentation Layer (`lib/screens/` & `lib/widgets/`)
- Pure Flutter UI declarative components.
- Responsive layout with Material 3 styling, custom themes, and glassmorphic containers (`GlassContainer`, `AmbientBackground`).
- Listens to providers via `Provider.of` or `Consumer` without managing raw persistence or network calls directly.

### State Management (`lib/providers/`)
- Built using `ChangeNotifier` and the `provider` package.
- **`ShowProvider`**: Core state machine for user watchlist, library filtering, episode incrementing, and statistics calculations.
- **`SettingsProvider`**: Handles theme modes (Dark/Light/AMOLED), accent colors, notification reminders, and API preference flags.
- **`CloudBackupProvider`**: Manages manual and automated Google Drive synchronization states (`idle`, `syncing`, `success`, `error`).

### Service Layer (`lib/services/`)
- **`StorageService`**: Offline-first relational database layer powered by `sqflite`. Implements strict atomic write safeguards and relational integrity.
- **`TmdbService` & `OmdbService`**: External metadata clients with defensive timeouts (`<= 15s`) and caching.
- **`GoogleDriveBackupService`**: Encrypted cloud synchronization into Google Drive application data spaces.
- **`NotificationService`**: Scheduled local alerts for upcoming movie releases and TV episode air dates.
- **`PosterCacheService`**: LRU-bounded memory and disk cache for high-resolution posters.

---

## 3. Storage & Data Persistence
- **Primary Database**: Local SQLite database storing shows, custom watchlists, viewing history, and episode progress.
- **Preferences**: SharedPreferences for lightweight configuration flags and auth tokens.
- **Backup Exports**: Structured JSON payloads serialized and written via atomic temporary file rename patterns.
