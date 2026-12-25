# Fork update runner: design

Status: approved 2026-12-24

## Intent

VoiceInk's maintainers sell a signed build and also let people build the open-source version themselves. This fork
exists to do the latter. One command, `just update`, brings in the latest upstream code, speech engine, and toolchain
requirements, proves the result builds, and replaces the installed app, without babysitting each update.

## Goals

- One command takes the installed app from any older version to current upstream.
- A failure before adoption leaves the installed app and local `main` as they were; a failed install leaves the installed
  app as it was, with `main` already advanced.
- macOS permissions survive rebuilds, through a stable self-signed certificate.
- whisper.cpp follows its latest stable release.
- Missing or outdated Apple tools are found before a long build, not during it.

## Non-goals

- Changing VoiceInk's app code, project file, or upstream's `Makefile`.
- Scheduled or background updates.
- Notarization, or distributing the app to other people.
- Updating Xcode or macOS. The runner only reports when they are too old.

## Anti-goals

- Silently falling back to ad-hoc signing, which resets permissions.
- Pushing anywhere. Commands to push to `origin` are printed, never run.
- Tests touching the real app's settings, history, or models.

## Constraints and findings

| Finding | Consequence |
|---|---|
| The fork has no commits of its own; `main` was 365 behind upstream on 2026-12-24. | The first update is large, but has no fork changes to conflict with. |
| The project hard-codes `$(HOME)/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework`. | A new engine must be swapped in at that path, with the old one kept for restore. |
| Upstream's `make whisper` skips the build when the framework exists, so it never updates. | The runner manages the engine and `make` finds it already built. |
| The local whisper.cpp is 81 commits past v1.9.1; the latest release is v1.9.6. | The first update rebuilds the engine. |
| Upstream needs macOS 15, Swift 6.2, and the Metal Toolchain. Only the last is missing here. | Preflight checks all three. |
| `make local` picks only "Apple Development" identities automatically. | The runner always passes `LOCAL_CODESIGN_IDENTITY`. |
| `main` predates upstream's fix for a chosen identity being ignored (`2c9f0824`). | Signed builds start with the synced tree, never the old one. |
| Unit tests launch the app as their host. Release uses the real bundle ID; Debug uses `.dev` with its own data. | Unit tests run in Debug only. |
| The `upstream` remote is pushable, and the sync script refuses that. | Setup disables its push URL. |

## Approaches

- **A. Port the darkreader-aw sync, with one command on top (chosen).** Runners live on `main`; upstream is merged in a
  separate worktree. Reuses proven scripts and their tests. Costs a merge commit per update.
- **B. Keep `main` an exact upstream mirror, with runners on their own branch.** No merges, but most sync scripts would be
  rewritten and there would be two branches to manage.
- **Scheduled updates** were ruled out: failures and password prompts would go unseen, and the app could restart
  during dictation.

## Commands

| Command | Does |
|---|---|
| `just update` | The whole routine below |
| `just setup-signing` | One-time: creates and trusts the certificate |
| `just doctor` | Checks tools, versions, certificate, and remotes; changes nothing |
| `just status` | Shows installed, local, and upstream versions, plus the engine and Xcode versions |
| `just sync` / `just sync-abort` | Merge and verify only / discard, as in darkreader-aw |
| `just verify` | Build, unit-test, and check the current tree |
| `just rollback` | Puts the previous app back |
| `just test-tools` | Tests the runner scripts against throwaway repos and fake apps |

## How `just update` works

1. **Preflight.** Require a clean primary checkout on `main`, the signing certificate, and adequate tools. Download the
   Metal Toolchain if missing. Stop here if anything else is wrong.
2. **Speech engine.** Find the latest stable whisper.cpp release. If it is newer, build it in a separate folder, then
   swap in the framework and keep the old one.
3. **Sync.** Merge upstream into a `sync/main-<sha>` branch in a worktree and list the incoming commits.
4. **Verify, in that worktree.** Run the Debug unit tests and `make local` with the certificate. Then check the app's
   signature, certificate, bundle ID, and version, and stage it.
5. **Adopt.** Fast-forward local `main` to the verified branch.
6. **Install.** Quit VoiceInk, back up the current app and its database files, move the new app into `/Applications`, and
   reopen it. If the new app doesn't start, restore the old app and database. Before any change, also save a dated
   snapshot of the databases that neither the undo nor `just rollback` reads or deletes. Keep the newest 10.
7. **Report.** Print old and new versions and the push command for `origin`.

A small record of the last install (commit, whisper.cpp release, Xcode version) decides whether there is work to do. If
only the engine, Xcode or `main` itself changed, the current `main` is rebuilt without a sync. If nothing changed, it
exits.

**Failures.** If step 2, 3, or 4 fails, the old engine is restored, and the app and `main` are untouched. The worktree
is kept for inspection. After a conflict is resolved, re-running `just update` resumes that sync, even if upstream has
moved on, then updates again to the newest upstream commit. Uncommitted changes in the worktree stop the update.
`WHISPER_REF` in `just.env` pins the engine if a release is incompatible.

**Safety.** Only one update, install, rollback, or verify runs at a time. Unit tests run only if the source gives Debug
builds their own data folder, so they can't open the real databases. A rollback that can't start changes nothing.

## Signing

`just setup-signing` creates a 10-year, code-signing-only certificate named "VoiceInk Local Signing" in the login
keychain and trusts it for code signing for this user only. The temporary key files are deleted. It does nothing if
the certificate already exists. macOS will ask for the login password, and again the first time the key is used.

The first install under the certificate needs permissions granted once more, and macOS may ask again for access to saved
API keys. Later builds should need neither. Losing the certificate only means repeating this.

## Files

- `justfile`, `just.env`: recipes and settings, following darkreader-aw's conventions, without the Node parts.
- `scripts/fork/`: the ported sync scripts, plus signing, engine, verify, and install scripts, and their tests. The
  subfolder keeps them apart from upstream's `scripts/`.
- `docs/fork-updates.md`: short usage and recovery guide.
- `.sync-worktrees/` is ignored through `.git/info/exclude`, so upstream's `.gitignore` stays unmodified.

## Accepted risks

- **Upstream code is trusted.** Updates list incoming commits but don't pause for review.
- **Rollback loses newer data.** A new version may change the database format, so rolling back restores the database from
  before the update; anything dictated since is missing from history. The newer database is set aside, not deleted.
- **Upstream has few unit tests.** Verification proves the app builds, is signed, and starts, not that dictation works.
  UI tests are skipped because they take over the screen.
- **The signing key is usable by this account.** Any process running as this user can sign with the trusted identity
  through `codesign` and so inherit VoiceInk's permissions.

## Testing

- Port the darkreader-aw sync tests, minus Node cases.
- Add tests for: engine swap and restore, a missing certificate, failed verification, an app that won't start, rollback, a
  no-op run, and an engine-only rebuild.
- Prove early, before building the rest, that `xcodebuild` accepts the self-signed certificate and that two different
  builds have the same designated requirement, which is what macOS permissions are tied to.
- Finish with a real `just update` on this Mac, with the owner present for the password and permission prompts.

## Left to the builder

Script boundaries, message wording, the format of the install record, and how app startup is detected.
