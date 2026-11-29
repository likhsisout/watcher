# Agent Governance & Engineering Directives — Watcher

Welcome to the **Watcher** codebase. All automated agents, LLM assistants, and contributors operating within this repository must strictly adhere to the policies, safety gates, and procedural directives documented herein.

---

## 🚨 MANDATORY RULE 1 — Pre-Execution Implementation Plan

> **CRITICAL DIRECTIVE**: Before applying **ANY** code modification, configuration edit, refactoring, or file creation—**NO MATTER HOW SMALL OR TRIVIAL** (even a 1-line fix, comment adjustment, or regex tweak)—the agent **MUST FIRST** output a structured Implementation Plan to the user and obtain explicit confirmation before modifying or writing files.

The plan must explicitly contain the following four sections:

1. **Target Files**: Absolute or workspace-relative paths of all files to be read, edited, created, or deleted.
2. **Technical Changes**: Precise functional and technical breakdown of intended logic, schemas, and state changes.
3. **Verification Commands**: Exact commands (test runners, linter checks, audit scripts) that will be executed post-modification.
4. **Safety & Invariant Assessment**: Evaluation of potential side effects, state integrity risks, version stability, and resource leaks.

---

## 🛡️ The Seven Pre-Confirmation Audit Gates

Before declaring any task complete or committing changes, all Seven Audit Gates must be satisfied. Full operational procedures are detailed in [Audit Gates Specification](docs/governance/audit_gates.md).

| Gate | Focus | Verification & Invariant Criteria |
| :--- | :--- | :--- |
| **Gate 1** | **Automated Test Suite** | `flutter test` must pass with exit code `0` and zero regressions. |
| **Gate 2** | **Process & Daemon Invariants** | Zero listener/stream leaks; explicit controller `dispose()`; 300–500ms debounce; clean SIGTERM teardown within 3s. |
| **Gate 3** | **Event & State Invariants** | Idempotent/deduplicated notifications; atomic state machine transitions in providers; structured audit logs. |
| **Gate 4** | **Resource Safeguards** | Streams & DB connections closed in `try/finally`; atomic `.tmp` file writes with rename; LRU cache limits. |
| **Gate 5** | **Notification & Payload Standards** | Deterministic JSON schema containing non-null `id`, ISO 8601 `timestamp`, and `schema_version`. |
| **Gate 6** | **Service Endpoint Availability** | HTTP 200 health-checks; defensive network timeouts (`<= 15s`); graceful offline degradation. |
| **Gate 7** | **Clean Repository Hygiene** | `git status --porcelain` clean; zero untracked scratch/temporary logs in repository root. |

---

## 📦 Watcher Project Invariants & Versioning Policies

1. **Permanent Version System**:
   - The authoritative source of version truth is [`.watcher_version`](file:///media/likhon/Pheeww/AppDev/watcher/.watcher_version) (e.g., `4.3.2+26`).
   - **NEVER** edit `pubspec.yaml` directly to bump versions.
   - Flutter receives the version during build compilation via `--build-name` and `--build-number` parameters (see [`build.bat`](file:///media/likhon/Pheeww/AppDev/watcher/build.bat)).

2. **Build Retention & Artifacts**:
   - Local build directories retain only the latest 2 builds; older builds are pruned automatically.
   - **Release Distribution Guard**: Never compile, tag, or distribute a release APK without explicit user authorization.

---

## 🤖 Automated Audit Cross-Check

Run the automated gate verifier at any time:
```bash
python3 scripts/audit_cross_check.py
```
This runner executes an end-to-end check across all gates and outputs an ASCII verification summary.

---

## 📚 Supplementary Documentation & Guides

- [Architecture Overview](file:///media/likhon/Pheeww/AppDev/watcher/docs/architecture/overview.md)
- [Audit Gates Specification](file:///media/likhon/Pheeww/AppDev/watcher/docs/governance/audit_gates.md)
- [Build, Versioning & Release Guide](file:///media/likhon/Pheeww/AppDev/watcher/docs/guides/build_and_release.md)
- [Tooling Scripts Catalog](file:///media/likhon/Pheeww/AppDev/watcher/scripts/README.md)

