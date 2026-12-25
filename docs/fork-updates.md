# Updating this fork

This fork adds only the runners that build VoiceInk from source and keep it current. The app's code is upstream's.

## First-time setup

1. Install Xcode, `just` and `cmake`.
2. Run `just setup-signing`. macOS asks for your login password so it can trust a certificate used only for signing
   code on this Mac.
3. Run `just doctor`, and fix anything it reports.
4. Run `just update`.

The first install under the new certificate needs microphone, accessibility and any other permissions granted once
more. macOS may also ask for access to saved API keys. Later updates should not ask again.

## Routine update

```sh
just status   # optional: what is installed, and what is available
just update
```

Run it from this checkout, on `main`, with nothing uncommitted. It merges upstream, builds the latest stable
whisper.cpp if it is newer, runs the unit tests, builds and signs the app, then replaces and reopens VoiceInk. A new
Xcode version also triggers a rebuild. If nothing changed, it says so and stops.

In a terminal, each slow step shows a bar, the time so far and how long that step took last time. The percentage is an
estimate from that time, so a step that has never finished on this Mac shows only the time so far. `quiet for 45s`
means the step has printed nothing for that long. Quiet spells of about a minute are normal while compiling. If one
lasts for several minutes and the step is well past its last time, it is probably stuck: press Ctrl-C and run
`just update` again.

Nothing is pushed. When `main` has moved, the last lines show the command that backs it up to your fork.

If a step fails before the install, the installed app, speech engine and `main` stay as they were. Fix the reported
problem and run `just update` again; finished work is reused. Only one update, rollback or verify runs at a time. Logs,
the staged app and the previous version are in `~/Library/Application Support/VoiceInk-fork`.

If the new version does not start, or cannot open its database, the old app and databases are put back. A warning
message in the new app can stop it from quitting. If so, close the message, quit VoiceInk and run `just update` again.

If an install
is cut off, for example by a power loss, the next `just update` checks the app that is in place. It keeps that app if
it works, and otherwise puts the old one back.

## Resolving a merge conflict

The merge happens in a separate folder under `.sync-worktrees/`, which the output names.

1. Open that folder, fix the conflicts, then run `git add -A` there. The next step completes the merge.
2. Return to this checkout and run `just update`.

If the merge worked but verification failed, commit the fix in the same folder. The update stops rather than discard
anything uncommitted there.

A paused merge is always finished first, for the upstream version it was started with. If upstream has moved on, the
same `just update` then brings in the rest. To give up on a paused merge, for example because upstream has since fixed
the problem, run `just sync-abort`, then `just update`.

## Going back a version

`just rollback` restores the app and databases from before the last install. Only one earlier version is kept. If the
rollback cannot start, for example because macOS refuses to move the app, nothing changes and you can try again.

- Dictations made since the update leave the history. Their databases are kept in the `set-aside` folder beside the
  logs; nothing deletes them automatically.
- App preferences, models and recordings are not part of the backup.
- `main` and the speech engine stay on the newer version, so the next `just update` installs the newer app again.

## Database snapshots

Every install first copies the history, dictionary and statistics databases to a dated folder in
`~/Library/Application Support/VoiceInk-fork/snapshots`, and checks the copy. If that fails, the install stops. The
newest 10 are kept. They are on the same disk as the originals, so they do not replace a backup such as Time Machine.

To restore one:

1. Quit VoiceInk.
2. In `~/Library/Application Support/com.prakashjoshipax.VoiceInk`, move every file whose name starts with
   `default.store`, `dictionary.store` or `stats.store` to another folder. Leaving any behind can damage the restored
   database.
3. Copy all the files from the snapshot folder into that folder.
4. Reopen VoiceInk.

A snapshot is safe with the app version that made it, or a newer one. An older app may not be able to open it.

## Pinning the speech engine

If a whisper.cpp release does not work with VoiceInk, set a tag such as `WHISPER_REF="v1.9.6"` in `just.env`, commit it,
and run `just update`. Set it back to `""` to follow the latest stable release.

If `just update` then says that the sync branch does not include `main`, run `just sync-abort orphans`, then
`just update` again.

## If macOS asks for permissions again

Permissions belong to the signing certificate. If they reset after an update:

1. Run `just doctor` to check that the certificate is still there and trusted. If not, run `just setup-signing`.
2. In System Settings > Privacy & Security, remove VoiceInk from the affected lists, then add it again.
3. Reopen VoiceInk.

macOS 27.3 renamed the Accessibility permission to **System & App Protection Override**. VoiceInk needs it for its
shortcuts and for pasting into other apps. To add it:

1. Click **+** and choose VoiceInk from Applications.
2. Choose **Override System Protections**. With **Choose Apps**, VoiceInk's shortcuts receive no key presses.
3. Check that the warning names **VoiceInk.app**. Click every **OK**, then **Allow System & App Protection Override**.
   The warning lists everything the permission makes possible, so allow it only if you trust the app.

"VoiceInk Dev" is the app that runs the unit tests. `just verify` and `just update` delete it when the tests end, and
it never needs a permission. If it is in a list, remove it.

## Changing the runners

`just test-tools` tests them against throwaway repositories and fake apps. `just sync` and `just verify` run those two
parts of an update on their own.
