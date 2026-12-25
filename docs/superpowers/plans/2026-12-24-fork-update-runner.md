# Fork Update Runner Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `just update` brings this fork to current upstream, proves it builds, and safely replaces the installed VoiceInk.

**Architecture:** Zsh scripts in `scripts/fork/`, called by a root `justfile`. The sync scripts are ported from darkreader-aw. `update.sh` runs preflight, engine, sync, verify, adopt, and install, and undoes the engine swap on failure.

**Tech Stack:** zsh, just 1.60, git worktrees, `xcodebuild`, macOS `security`/`codesign`, whisper.cpp.

**Spec:** `docs/superpowers/specs/2026-12-24-fork-update-runner-design.md`

## Global Constraints

- Add files only. Never edit app code, the Xcode project, `.gitignore`, `Makefile`, or upstream's `scripts/*`.
- Every build passes `LOCAL_CODESIGN_IDENTITY=<SHA-1>`. Never fall back to ad-hoc signing.
- Never run `git push`; print the command for `origin`.
- Certificate name: `VoiceInk Local Signing`. Bundle ID: `com.prakashjoshipax.VoiceInk`. Installed app: `/Applications/VoiceInk.app`.
- Unit tests run in Debug only, with `-only-testing:VoiceInkTests`.
- Scripts start with `#!/usr/bin/env zsh` and `set -uo pipefail` plus the `ZERR` trap in `lib.sh` (in zsh 5.9, `set -e` skips `EXIT` traps when it stops inside a function; the ported sync scripts keep `set -euo pipefail`), and overwrite with `>|` (the owner's shell sets noclobber).
- Call external tools by bare name (`security`, `codesign`, `open`, `osascript`, `pgrep`, `log`, `make`, `xcodebuild`, `xcrun`) so tests can stub them on `PATH`.
- Automated tests never touch the real `/Applications`, keychain, app data, or `~/VoiceInk-Dependencies`.
- The fork is public: no personal paths, names, or email addresses in committed files.
- Deferred: `default.profraw` is an upstream-tracked empty file; leave it.

## Review Focus

1. The app falls back to an in-memory database when it can't open the real one, so a running process isn't proof of health. Treat it as a failed start (Task 5).
2. Interrupted mid-update (Ctrl-C, sleep, crash): the next run must recover the old engine and app (Tasks 3, 5).
3. VoiceInk won't quit, for example mid-recording: stop with a message, never force-kill (Task 5).
4. No network, or the GitHub release lookup fails: stop before changing anything (Tasks 3, 6).
5. The primary checkout is dirty or on another branch: stop before the long build (Task 6).

## Files

| File | Responsibility |
|---|---|
| `justfile`, `just.env` | Recipes and settings |
| `scripts/fork/lib.sh` | Logging, shared paths, install record |
| `scripts/fork/sync-lib.sh`, `sync-via-worktree.sh`, `sync-abort.sh` | Ported sync |
| `scripts/fork/signing.sh` | Certificate creation and lookup |
| `scripts/fork/engine.sh` | whisper.cpp build, swap, restore |
| `scripts/fork/verify.sh` | Test, build, check, stage |
| `scripts/fork/install.sh` | App swap, health check, rollback |
| `scripts/fork/doctor.sh`, `status.sh`, `update.sh` | Preflight, report, orchestration |
| `scripts/fork/test-sync.sh`, `test-update.sh` | Tests |
| `docs/fork-updates.md` | Usage and recovery |

State lives in `STATE_DIR`, default `$HOME/Library/Application Support/VoiceInk-fork`. It isn't in `~/VoiceInk-Dependencies` because upstream's `make clean` deletes that folder.

---

### Task 1: Signing, and proof that it works

Everything else depends on this, so it comes first.

**Files:** Create `scripts/fork/lib.sh`, `scripts/fork/signing.sh`, `scripts/fork/test-update.sh`

**Interfaces — produces:**
- `lib.sh`: `log_info MSG`, `log_ok MSG`, `die MSG` (stderr, exit 1). Overridable variables: `STATE_DIR`, `APP_PATH`, `APP_DATA_DIR` (default `$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk`), `DEPS_DIR` (default `$HOME/VoiceInk-Dependencies`), `SIGNING_NAME`, `BUNDLE_ID`.
- `signing.sh setup` creates the certificate. `signing.sh identity` prints its 40-character SHA-1, or exits 1 with "Run: just setup-signing".
- `test-update.sh`: the runner and assertion helpers from darkreader-aw's `test-sync.sh`, plus `stub NAME BODY` (writes an executable into the fixture's `bin/`, first on `PATH`; every call is appended to `calls.log`). `test-update.sh NAME...` runs only those scenarios.

- [ ] **Step 1: Write failing scenarios**

| Scenario | Stubbed state | Assertions |
|---|---|---|
| `identity_found` | `security find-identity -v` lists the named certificate | rc 0; output is exactly its SHA-1 |
| `identity_missing` | `0 valid identities found` | rc 1; contains `just setup-signing` |
| `identity_duplicate` | two certificates with the name | rc 1; contains both SHA-1s |
| `setup_is_idempotent` | certificate exists | rc 0; `calls.log` has no `security import` |
| `setup_cleans_up` | `security import` fails | rc 1; no key file left in the fixture's `TMPDIR` |

- [ ] **Step 2: Run `zsh scripts/fork/test-update.sh`.** Expected: 5 failed.
- [ ] **Step 3: Implement both scripts.** `setup` uses `/usr/bin/openssl` (LibreSSL, whose `.p12` files macOS can import): RSA 2048, 3650 days, `keyUsage=critical,digitalSignature`, `extendedKeyUsage=critical,codeSigning`, `basicConstraints=critical,CA:false`. Work in a `mktemp -d` folder with mode 700, removed by an `EXIT` trap. Import into the login keychain with `-T /usr/bin/codesign`, then run `security add-trusted-cert -r trustRoot -p codeSign` without `-d`, so trust applies to this user only.
- [ ] **Step 4: Run the tests.** Expected: 5 passed.
- [ ] **Step 5: Create the real certificate, with the owner present.** Run `zsh scripts/fork/signing.sh setup`, then `identity`. Expected: a SHA-1.
- [ ] **Step 6: Prove it on upstream's code.** Install the Metal Toolchain if `xcrun metal --version` fails (`xcodebuild -downloadComponent MetalToolchain`). Add a detached worktree of `upstream/main` in the scratchpad and run `make local LOCAL_CODESIGN_IDENTITY=<SHA-1>`. Save the output of `codesign -d -r- <app>`. Change one string in the scratch tree, rebuild, and compare. Expected: different CDHashes, identical designated requirements that name the certificate and not a `cdhash`.

  **Stop and report to the owner if this fails.** The design depends on it. If the compile fails only because the July engine is too old, do Task 3 first and return here.
- [ ] **Step 7: Remove the scratch worktree** and the `~/Downloads/VoiceInk.app` that `make local` created. Commit: `feat(fork): add stable local signing`

### Task 2: Port the sync scripts

**Files:** Create `scripts/fork/{sync-lib,sync-via-worktree,sync-abort,test-sync}.sh`, `justfile`, `just.env`

**Interfaces — produces:** `just sync` and `just sync-abort [orphans]`, behaving as in darkreader-aw. A verified branch is named `sync/main-<first 10 of upstream sha>` and has `branch.<name>.syncverified` set.

- [ ] **Step 1: Copy the four scripts from darkreader-aw.** In `test-sync.sh`, make the fixture copy into `scripts/fork/`, and drop `with-node.sh`, `SYNC_INSTALL`, `SYNC_LOCKFILE`, and the `.gitignore` line. Add one scenario, `worktree_dir_is_ignored`: after a conflicted sync, `git status --porcelain` in the fork is empty.
- [ ] **Step 2: Run `zsh scripts/fork/test-sync.sh`.** Expected: `worktree_dir_is_ignored` fails.
- [ ] **Step 3: Adapt the scripts.** Remove `link_node_modules`, `ensure_dependencies`, and the rebase strategy (`just update` can only fast-forward `main` to a merge). Add `/.sync-worktrees/` to the repo's `info/exclude` once, before the worktree is created.
- [ ] **Step 4: Write `justfile` and `just.env`.** Keep darkreader-aw's shell settings, log helpers, and `repo_root`/`tools_root` split. Settings: `FORK_REMOTE=origin`, `FORK_BRANCH=main`, `UPSTREAM_REMOTE=upstream`, `UPSTREAM_BRANCH=main`, `UPSTREAM_URL=https://github.com/Beingpax/VoiceInk.git`, `SYNC_VERIFY=verify`, `WHISPER_REF=""`. Recipes: `sync`, `sync-abort`, `test-tools` (runs both test files at once and fails if either does). Later tasks add their own.
- [ ] **Step 5: Run `just test-tools`.** Expected: all sync scenarios and 5 update scenarios pass.
- [ ] **Step 6: Commit:** `feat(fork): port worktree-based upstream sync`

### Task 3: Speech engine

**Files:** Create `scripts/fork/engine.sh`. Modify `scripts/fork/test-update.sh`

**Interfaces — produces** (`FW` is `$DEPS_DIR/whisper.cpp/build-apple/whisper.xcframework`):
- `engine.sh target`: prints `WHISPER_REF` if set, else the newest `vX.Y.Z` tag from `git ls-remote --tags --refs https://github.com/ggml-org/whisper.cpp.git`. Exits 1 if the lookup fails or finds none.
- `engine.sh current`: prints the contents of `FW`'s sibling `.engine-ref`, or `unknown`.
- `engine.sh prepare REF`: builds `$DEPS_DIR/whisper.cpp-REF`; does nothing if its framework already exists.
- `engine.sh swap REF`: moves `FW` to `FW.previous`, copies the new one in, and writes `.engine-ref`. The old ref is kept as `.engine-ref.previous`.
- `engine.sh commit`: deletes the `.previous` copies and other `whisper.cpp-*` build folders.
- `engine.sh restore`: puts the `.previous` copies back; does nothing if there are none.

- [ ] **Step 1: Write failing scenarios**

| Scenario | Assertions |
|---|---|
| `engine_target_picks_newest_stable` (tags v1.9.6, v1.10.0, v1.11.0-rc1) | prints `v1.10.0` |
| `engine_target_honors_pin` (`WHISPER_REF=v1.9.5`) | prints `v1.9.5`; no `git` call |
| `engine_target_offline` | rc 1; `FW` unchanged |
| `engine_build_failure_keeps_old` | `prepare` rc 1; `FW` unchanged; no partial framework is reused next time |
| `engine_swap_restore` | after `swap`, `FW` is new; after `restore`, `FW` and `current` are the originals |
| `engine_first_install` (no `FW`) | `swap` works; `restore` leaves no `FW` |
| `engine_commit` | no `.previous` copies remain; `FW` is new |

- [ ] **Step 2: Run them.** Expected: 7 fail.
- [ ] **Step 3: Implement.** `prepare` shallow-clones the tag into a `.partial` folder, runs `./build-xcframework.sh`, checks that `macos-arm64_x86_64` exists in the framework, then renames the folder. For `engine_first_install`, `swap` records an empty `.engine-ref.previous` so `restore` knows to remove `FW`.
- [ ] **Step 4: Run the tests.** Expected: all pass.
- [ ] **Step 5: Run `prepare` for the real latest release** without swapping. Expected: the framework exists under `~/VoiceInk-Dependencies/whisper.cpp-<tag>`.
- [ ] **Step 6: Commit:** `feat(fork): manage whisper.cpp releases`

### Task 4: Verify and stage

**Files:** Create `scripts/fork/verify.sh`. Modify `justfile`, `scripts/fork/test-update.sh`

**Interfaces:**
- Consumes: `signing.sh identity`, `engine.sh current`.
- Produces: `verify.sh TREE`, called by `just verify` with `repo_root`. On success it leaves `$STATE_DIR/staged/VoiceInk.app` and `$STATE_DIR/staged/record`, which holds these `key=value` lines: `commit`, `engine`, `xcode` (build number, such as `27C47`), `version`, `cert`.

- [ ] **Step 1: Write failing scenarios** with stubbed `xcodebuild`, `make`, and `codesign`

| Scenario | Assertions |
|---|---|
| `verify_stages_app` | rc 0; all five record keys are set; `make` got `LOCAL_CODESIGN_IDENTITY=<SHA-1>` |
| `verify_tests_use_debug` | the `xcodebuild test` call has `-configuration Debug` and `-only-testing:VoiceInkTests` |
| `verify_test_failure` | rc 1; `make` not called; an existing staged app is unchanged |
| `verify_rejects_adhoc` (requirement names a `cdhash`) | rc 1; nothing newly staged |
| `verify_rejects_wrong_bundle_id` | rc 1; nothing newly staged |
| `verify_keeps_existing_download` | a `~/Downloads/VoiceInk.app` from before the run is still there afterward |

- [ ] **Step 2: Run them.** Expected: 6 fail.
- [ ] **Step 3: Implement**, in this order:
  1. Unit tests with `-derivedDataPath TREE/build/fork-tests` (already ignored by git), using the signing overrides from upstream's `make local` but `CODE_SIGN_IDENTITY=-`. Ad-hoc is fine for the throwaway test app.
  2. `make -C TREE local`. It always writes to `$HOME/Downloads`, so move any existing copy aside first and put it back on exit.
  3. `codesign --verify --deep --strict`, the certificate hash in the designated requirement, the bundle ID, and a version equal to the tree's `MARKETING_VERSION` for the app's Release configuration.
  4. Copy with `ditto` to `staged.partial`, then rename.
- [ ] **Step 4: Run the tests.** Expected: all pass.
- [ ] **Step 5: Commit:** `feat(fork): verify and stage signed builds`

### Task 5: Install and roll back

**Files:** Create `scripts/fork/install.sh`. Modify `justfile`, `scripts/fork/test-update.sh`

**Interfaces:**
- Consumes: `$STATE_DIR/staged/` from Task 4.
- Produces: `install.sh install`, `install.sh rollback`, `install.sh recover`. The installed record is `$STATE_DIR/installed`, in the staged record's format. The previous version is kept in `$STATE_DIR/previous/` as `VoiceInk.app`, `record`, and `data/`.

- [ ] **Step 1: Write failing scenarios** with a fake app folder and data folder

| Scenario | Assertions |
|---|---|
| `install_swaps_and_records` | new app at `APP_PATH`; old app and all `*.store*` files in `previous/`; `installed` equals the staged record |
| `install_backs_up_after_quit` | `calls.log` shows the quit before any database copy |
| `install_app_wont_quit` | rc 1 after the timeout; app and data unchanged; no `kill` call |
| `install_new_app_exits` | rc 1; old app and database restored, old app reopened |
| `install_in_memory_fallback` (log has `Failed to create persistent ModelContainer`) | same as above |
| `install_first_time` (no existing app) | rc 0; `previous/` has no app |
| `install_interrupted_then_recover` (marker present, `APP_PATH` missing) | `recover` restores the old app and database, and removes the marker |
| `rollback_restores_previous` | old app and database back; the newer database is in `$STATE_DIR/set-aside/<timestamp>/`; `installed` is the old record |
| `rollback_without_previous` | rc 1; nothing changed |

- [ ] **Step 2: Run them.** Expected: 9 fail.
- [ ] **Step 3: Implement.**
  - Quit with `osascript`, then poll `pgrep -x VoiceInk` for up to 30 seconds (`QUIT_TIMEOUT`).
  - Back up only `default.store*`, `dictionary.store*`, and `stats.store*`. Models and recordings are several gigabytes and aren't changed by a swap.
  - Write the marker `$STATE_DIR/installing` before the first move and delete it after the health check. `recover` acts only if it exists.
  - Copy the staged app beside `APP_PATH` first, so the final step is a rename.
  - Healthy means the process is still running 15 seconds after `open` (`HEALTH_SECONDS`), and `log show` for that process since launch lacks the failure text above.
  - If a move is refused, explain that the terminal needs App Management permission in System Settings > Privacy & Security.
- [ ] **Step 4: Add the `rollback` recipe and run the tests.** Expected: all pass.
- [ ] **Step 5: Commit:** `feat(fork): install with health check and rollback`

### Task 6: `just update`, `doctor`, and `status`

**Files:** Create `scripts/fork/{update,doctor,status}.sh`, `docs/fork-updates.md`. Modify `justfile`, `scripts/fork/test-update.sh`

**Interfaces — consumes:** every command above.

- [ ] **Step 1: Write failing scenarios.** Use Task 2's git fixture, with `verify` stubbed to write a staged app and record.

| Scenario | Assertions |
|---|---|
| `update_full` | `main` contains upstream; new app installed; engine committed; output has `git push origin main`; no push was run |
| `update_noop` | a second run gives rc 0, `Already up to date`, and no build |
| `update_engine_only` | no sync branch; `main` unchanged; rebuilt and installed |
| `update_xcode_only` | as above, triggered by a new Xcode build number |
| `update_verify_fails` | rc 1; engine restored; `main` and app unchanged; worktree kept |
| `update_conflict_then_resume` | first run rc 1 with the engine restored; after resolving, the second run completes |
| `update_dirty_checkout`, `update_wrong_branch`, `update_offline` | rc 1; no build; nothing changed |
| `update_recovers_interrupted_run` | leftover `FW.previous` and `installing` marker are both resolved before new work |
| `update_disables_upstream_push` | the upstream push URL is `DISABLE` afterward |
| `doctor_reads_upstream_floors` (upstream needs macOS 99.0) | rc 1; names both the required and the installed version |
| `doctor_changes_nothing` | repo, state, and deps folders are identical before and after |

- [ ] **Step 2: Run them.** Expected: 13 fail.
- [ ] **Step 3: Implement `doctor.sh`.** Check git, just, cmake, Xcode, the Metal Toolchain, the certificate, and at least 20 GB free. Read the macOS floor from `MACOSX_DEPLOYMENT_TARGET` in `upstream/main`'s project file and the Swift floor from "Swift X.Y or later" in its `BUILDING.md`. If the wording no longer matches, warn and use macOS 15.0 and Swift 6.2. Report every problem at once, each with its fix.
- [ ] **Step 4: Implement `update.sh`** in this order:
  1. Take a lock (`mkdir "$STATE_DIR/lock"`, with the PID inside; replace it if that process is gone). `install.sh` and `verify.sh` take the same lock when run on their own.
  2. Run `install.sh recover` and `engine.sh restore`.
  3. Require a clean checkout on `main`, disable the upstream push URL, fetch, download the Metal Toolchain if missing, and run `doctor`.
  4. Compare `main`, the engine target, and the Xcode build with `$STATE_DIR/installed`. Exit if all match and `main` contains upstream.
  5. Engine `prepare` and `swap`, with an `EXIT` trap that runs `restore` until step 8.
  6. Sync if `main` lacks upstream; otherwise verify `main`. A paused sync is finished for its own upstream commit, and the steps then repeat for newer commits. If the sync was already verified but the staged record's commit, engine, or Xcode doesn't match, verify again in a temporary worktree of that branch.
  7. `git merge --ff-only` the sync branch into `main`, then delete that branch.
  8. `engine.sh commit`, `install.sh install`, and the report.
- [ ] **Step 5: Implement `status.sh`, the remaining recipes, and the guide.** The guide covers first-time setup, the routine update, resolving a conflict, rolling back, pinning the engine, and what to do if permissions reset.
- [ ] **Step 6: Run `just test-tools`.** Expected: all pass. Then `just --list` shows exactly the spec's commands.
- [ ] **Step 7: Commit:** `feat(fork): add one-command update`

### Task 7: First real update

Needs the owner: it changes their local `main` and running app, and macOS will prompt.

- [ ] **Step 1: Ask the owner to approve** merging `fork-update-runner` into local `main`, and replacing the installed app.
- [ ] **Step 2: Run `just doctor`, then `just update`** from the primary checkout.
- [ ] **Step 3: Check the result.** `just status` shows upstream's current version. The owner re-grants permissions, dictates a sentence, and confirms that history and API keys are intact.
- [ ] **Step 4: Prove permissions persist.** Run `just verify`, then `zsh scripts/fork/install.sh install`. Expected: dictation works with no new permission prompts.
- [ ] **Step 5: Prove rollback.** Run `just rollback`, check that the app opens, then `zsh scripts/fork/install.sh install` to return to the current build.
- [ ] **Step 6: Run `just update` again.** Expected: `Already up to date`.
- [ ] **Step 7: Give the owner the push command.** Don't run it.
