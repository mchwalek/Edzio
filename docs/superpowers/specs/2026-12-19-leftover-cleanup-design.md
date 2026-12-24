# Leftover files cleanup (issue #27)

## Why

Earlier agent sessions left notes in the repo root. `decisions.md` is tracked although `AGENTS.md` and the owner's agent rules say decision scratch files are never committed. `progress.md` is stale (last entry 2026-07-16); the roadmap is now GitHub issues #13 to #26. Readers and agents should find status in issues, decisions in `docs/`, and local-only notes in one named folder.

## Goals

- `git ls-files` shows no `decisions.md`. The ADR log moves to `docs/architecture-decisions.md` with its content unchanged (owner decision).
- `AGENTS.md` names the one place for local-only notes: `docs/debug/`.
- No tracked file refers to the root `progress.md` as a source of status.
- `README.md`, `AGENTS.md` and the design spec that links the ADR log point to the new path.
- `.gitignore` drops the entries for files that no longer exist.
- The local-only leftovers in the main checkout are deleted after their content is checked.

## Non-goals

- No change to source code, `.csproj`, `.sln`/`.slnx`, `docs/superpowers/specs/` content beyond the link fixes below, or `docs/debug/`.
- No change to the `debugging-edzio` workflow. Its `docs/debug/<slug>/PROGRESS.md` files are the local-only notes this cleanup keeps.
- The tracked `.idea/` Rider files are out of scope.

## Approach

One approach fits: `git mv decisions.md docs/architecture-decisions.md` keeps the file history, then text edits fix every link. A rewrite of the ADRs into several files was ruled out by the owner ("move unchanged, as one file").

Changes:

1. `git mv decisions.md docs/architecture-decisions.md`.
2. `README.md:116` and `docs/superpowers/specs/2026-06-26-edzio-design.md:220,222` link `docs/architecture-decisions.md`.
3. `docs/superpowers/specs/2026-07-16-transfer-ui-improvements-design.md:92` no longer says the smoke test is recorded in `progress.md`. Issue #19 tracks that manual check now.
4. `AGENTS.md` "Do NOT commit" list: remove `progress.md`, say that `docs/superpowers/specs/` is committed and the rest of `docs/superpowers/` is not, name `docs/debug/` as the one place for local-only notes, and say where status (GitHub issues) and decisions (`docs/architecture-decisions.md`) live. Keep the edit small: another branch (#13) edits `AGENTS.md`.
5. `.gitignore`: remove `progress.md` and `.agent-decisions.md`. Keep `PROGRESS.md` and `DECISIONS.md`, because the owner's global agent rules still name those files as never-commit scratch files.
6. Main checkout (not in git): delete `progress.md`, `edzio-2026-08-29_remote.log`, `.agent-decisions.md` and `Edzio.sln.DotSettings.user`. Checked content:
   - `.agent-decisions.md` holds D-001 to D-007, all closed process decisions for the shipped 2026-07-16 feature. Nothing is open.
   - `progress.md` follow-ups are covered by issues: folders (#14), manual drag-and-drop check (#19), Android/iOS/macOS/web (#20 to #24). LAN send without a code shipped as ADR-021.
   - `Edzio.sln.DotSettings.user` holds two Rider-generated `ForceIncluded` entries for decompiled-cache files. No user settings.

## Verification

The `git grep` checks exclude this spec, which names the old files.

- `git ls-files | Select-String decisions` shows only `docs/architecture-decisions.md`.
- `git grep -n -i "progress.md"` shows only `docs/debug/<slug>/PROGRESS.md` references (debug workflow).
- `git grep -n "decisions.md"` shows only `docs/architecture-decisions.md` links.
- `git ls-files docs/superpowers/plans docs/debug` is empty.
- `dotnet build Edzio.slnx` has 0 errors and `dotnet test Edzio.slnx` passes.
