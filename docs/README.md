# Watcher Documentation

Welcome to the internal documentation repository for the **Watcher** Flutter application.

---

## 📚 Documentation Index

### 1. [Architecture Overview](file:///media/likhon/Pheeww/AppDev/watcher/docs/architecture/overview.md)
Comprehensive technical overview of Watcher's system design, state management (`Provider`), offline-first local storage (`sqflite`), TMDB/OMDb API integration, and Google Drive cloud backup synchronization.

### 2. [Governance & Audit Gates](file:///media/likhon/Pheeww/AppDev/watcher/docs/governance/audit_gates.md)
Specification of the Seven Pre-Confirmation Audit Gates, zero-leak invariants, payload schemas, and the operational verification procedures.

### 3. [Build, Versioning & Release Guide](file:///media/likhon/Pheeww/AppDev/watcher/docs/guides/build_and_release.md)
Detailed walkthrough of the Permanent Version System ([`.watcher_version`](file:///media/likhon/Pheeww/AppDev/watcher/.watcher_version)), automated local build retention, and release distribution safety gates.

---

## 🔗 Quick Reference Links
- Root Directives: [`AGENTS.md`](file:///media/likhon/Pheeww/AppDev/watcher/AGENTS.md)
- Automated Cross-Check Runner: [`scripts/audit_cross_check.py`](file:///media/likhon/Pheeww/AppDev/watcher/scripts/audit_cross_check.py)
- Auditor Subagent Definition: [`.agents/agents/audit_agent.md`](file:///media/likhon/Pheeww/AppDev/watcher/.agents/agents/audit_agent.md)
- Invariant Rules: [`.agents/rules/audit_verification_rules.md`](file:///media/likhon/Pheeww/AppDev/watcher/.agents/rules/audit_verification_rules.md)
