# Build, Versioning & Release Guide

## 1. Permanent Version System
Watcher implements a decoupled version governance mechanism:
- **Authoritative Version File**: [`.watcher_version`](file:///media/likhon/Pheeww/AppDev/watcher/.watcher_version) (e.g. `4.3.2+26`).
- **`pubspec.yaml` Policy**: The `version:` field in `pubspec.yaml` is **NEVER** edited directly for version increments.
- **Flutter Build Parameterization**: Flutter derives version numbers at build time via compiler arguments:
  ```bash
  flutter build apk --release --no-pub --build-name=<VERSION_NAME> --build-number=<BUILD_NUMBER>
  ```

---

## 2. Compiling Release Builds

Use the automated build script:
```cmd
scripts\build.bat
```
*(Or via the root forwarder `build.bat`)*

### Build Sequence:
1. Validates that `flutter` is available on the system PATH.
2. Reads the current version from `.watcher_version`.
3. Auto-increments patch version and build number:
   - `4.3.2+26` &rarr; `4.3.3+27`
   - Handles rollover (e.g. `4.3.9` &rarr; `4.4.0`).
4. Executes `flutter build apk --release --no-pub`.
5. Renames the output artifact to `Release/Watcher-v<VERSION>-build<NUMBER>.apk`.
6. Enforces local build retention: **prunes older builds to keep only the latest 2 APKs**.
7. Updates `.watcher_version` with the newly compiled version upon complete build success.

---

## 3. Release Safety Guardrail
- **Distribution Prohibition**: Under no circumstances should an automated agent compile or distribute a release APK without explicit user authorization.
- **Git Push Protection**: Local test builds are not pushed to GitHub release assets automatically.
