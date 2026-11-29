# Pre-Confirmation Audit Gates Specification

This document details the Seven Pre-Confirmation Audit Gates enforced across the **Watcher** codebase.

---

## 🛡️ The Seven Pre-Confirmation Audit Gates

```
+-------------------------------------------------------------------------------+
|                        SEVEN PRE-CONFIRMATION GATES                           |
+-------------------------------------------------------------------------------+
| Gate 1: Automated Test Suite           -> Unit & integration tests pass (0)   |
| Gate 2: Process & Daemon Invariants    -> Clean teardown, debounce, no leaks  |
| Gate 3: Event & State Invariants       -> Deduplication, atomic state changes |
| Gate 4: Resource Safeguards            -> Release file handles, sockets, db   |
| Gate 5: Notification & Payload Schema  -> Valid JSON, IDs, and timestamps     |
| Gate 6: Service Endpoint Availability  -> HTTP 200 health-check responses     |
| Gate 7: Clean Repository Hygiene       -> Zero untracked scratch/log files    |
+-------------------------------------------------------------------------------+
```

### Gate 1: Automated Test Suite
- **Requirement**: Full test suite must execute cleanly with exit code `0`.
- **Command**: `flutter test`
- **Policy**: Skips, disables, or commented-out tests to bypass failures are strictly prohibited.

### Gate 2: Process & Daemon Invariants
- **Requirement**: Zero dangling `StreamSubscription`s or un-disposed `ChangeNotifier` listeners.
- **Debounce**: High-frequency operations (search input, auto-backup trigger) must enforce 300–500ms debounce timers.
- **Teardown**: Any child daemon or background runner must complete graceful termination within 3 seconds of `SIGINT` or `SIGTERM`.

### Gate 3: Event Deduplication & State Invariants
- **Requirement**: Idempotency and deduplication across notification triggers and cloud backup routines.
- **State Machine**: Providers (`ShowProvider`, `CloudBackupProvider`) must enforce clean state transitions (`idle` &rarr; `syncing` &rarr; `success` / `error`) wrapped in safe `finally` blocks.
- **Audit Logs**: State migrations and sync events must emit structured log statements with timestamps and operation IDs.

### Gate 4: File Descriptor / Resource Safeguards
- **Requirement**: All file handles, database connections, and HTTP clients must be explicitly released in `try/finally` blocks.
- **Atomic Operations**: File writes (database backups, JSON dumps) must write to a `.tmp` file followed by an atomic rename (`os.replace` / `file.rename`).
- **Resource Bounds**: Memory and disk caches (e.g. `PosterCacheService`) must adhere to strict LRU bounds.

### Gate 5: Notification & Payload Standards
- **Requirement**: Payloads for notifications and backups must validate against strict JSON schemas:
  - Non-null unique identifier (`id` / `uuid`)
  - ISO-8601 or epoch millisecond timestamp (`timestamp`)
  - Explicit schema version (`schema_version`)
  - Valid data envelope (`data` / `payload`)

### Gate 6: Service & Endpoint Availability
- **Requirement**: External network endpoints (TMDB, OMDb, Google Drive) must be bounded by defensive timeouts (`<= 15s`).
- **Offline Mode**: Network disruptions must degrade gracefully without uncaught exceptions or UI freezes.

### Gate 7: Clean Repository Hygiene
- **Requirement**: Zero forbidden scratch or orphan files in repository root (`*.log`, `*.tmp`, `temp/`, `scratch/`).
- **Command**: `git status --porcelain`

---

## 🤖 Automated Cross-Check Runner
Execute all gates programmatically:
```bash
python3 scripts/audit_cross_check.py
```
A return code of `0` indicates full gate clearance.
