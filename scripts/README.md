# Automation & Tooling Scripts

This directory contains build automation, governance, and utility scripts for the **Watcher** project.

---

## 📂 Catalog of Scripts

| Script | Runtime | Purpose |
| :--- | :--- | :--- |
| [`audit_cross_check.py`](file:///media/likhon/Pheeww/AppDev/watcher/scripts/audit_cross_check.py) | Python 3 | Pre-flight audit runner enforcing the Seven Pre-Confirmation Audit Gates. |
| [`build.bat`](file:///media/likhon/Pheeww/AppDev/watcher/scripts/build.bat) | Windows CMD | Permanent APK builder managing `.watcher_version` and local build retention. |
| [`backup.bat`](file:///media/likhon/Pheeww/AppDev/watcher/scripts/backup.bat) | Windows CMD | Archives the current `lib/` directory into a timestamped zip in `backup/`. |

---

## 🛠️ Usage Instructions

### 1. Audit Cross-Check Runner
Run this before committing changes or finalizing PRs:
```bash
python3 scripts/audit_cross_check.py
```
Options:
- `--verbose`: Enable detailed debug traces.
- `--fast`: Skip test suite execution for rapid invariant verification.

### 2. Permanent APK Builder
Builds release APK with incremental versioning and auto-pruning older builds in `Release/`:
```cmd
scripts\build.bat
```
*(Or via root forwarder: `build.bat`)*

### 3. Library Backup Archiver
Creates a compressed archive of `lib/`:
```cmd
scripts\backup.bat
```
*(Or via root forwarder: `backup.bat`)*
