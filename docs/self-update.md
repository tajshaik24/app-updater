# Self-update from GitHub Releases

How `AppUpdater` works and what a release needs. For adopting the package, see the [README](../README.md).

The logic is `AppUpdater.swift` (state machine, check, download, install), `UpdateVerifier.swift`
(digest and signature), `Release.swift` (feed parsing, version compare) and `UpdateWindow.swift`
(the windows). Apps add a few lines for menus and quitting.

## The user's view

The windows are modeled on Sparkle 2's (sparkle-project.org). Their geometry was measured by driving
Sparkle.framework (`SPUStandardUserDriver`) and capturing its windows offscreen; the wording is
Sparkle's English.

- **The offer:** an untitled, resizable window, 573 × 370 content.
  - A 64pt icon, "A new version of *App* is available!" (13pt bold) and "*App* X is now available—you have Y. Would you like to download it now?" (11pt).
  - The release body as notes, styled like WebKit's defaults: 13pt body; headings at 2, 1.5 and 1.17em; list items 40pt in.
  - The small **Automatically download and install updates in the future** checkbox, and large **Skip This Version / Remind Me Later / Install Update** buttons. The two right-hand buttons are the same width.
- **Status:** titled "Software Update" while checking and "Updating *App*" afterwards, no close button, 400 × 114 content: a bold step title, a progress bar, a status line and one button at the bottom right.
  - "Checking for updates…", with Cancel;
  - "Downloading update…", with "1.3 MB of 3.1 MB" and Cancel;
  - "Extracting update…";
  - "Ready to Install", with **Install and Relaunch**;
  - "Installing update…".
- **"You’re up to date!" and "Update Error!"** are standard `NSAlert`s: the window closes and the alert replaces it.
- **Menus:** `menuTitle` is "Check for Updates…", "Update Available: *App* X…", "Downloading Update… 42%" or "Restart to Update to X". A ready update installs straight from the menu (`performMenuAction()`); anything else opens the window.
- **The daily check** runs 30 s after `start()` and then once a day (looked at hourly, so sleep and failed checks don't push it back by days), unless the user turned off `automaticallyChecks`.
  - With automatic installs **off** (the default), a found update brings the offer up *without taking focus*. Nothing downloads until Install Update.
  - With it **on**, the update downloads quietly and installs when the app quits (`installOnQuit()`). Meanwhile the menus offer "Restart to Update".
  - A skipped version is only offered again by a manual check.
- Debug builds never check automatically (`Configuration.checksInBackground`). Manual checks work everywhere.

## How it works

```
check     GET api.github.com/repos/<owner>/<repo>/releases/latest   (skips drafts and prereleases)
          → tag vX.Y.Z, release page URL, the named asset + its "digest" (sha256:…)
          → numeric version compare with CFBundleShortVersionString (1.10 > 1.9)
          → 404 (no release yet) counts as up to date
download  URLSession download → Caches/<bundle id>/Update/<asset>
          → SHA-256 must equal the asset digest
verify    ditto -x -k → the .app inside
          → Info.plist: same CFBundleIdentifier, version == tag
          → SecStaticCodeCheckValidity(strict, all architectures, nested code) against
            anchor apple generic and identifier "<bundle id>"
                and certificate leaf[subject.OU] = "<team of the running build>"
install   renamex_np(staged, running bundle, RENAME_SWAP)   ← single atomic rename
          (different volume: copy next to the app as .<executable>-update first, then swap)
restart   /bin/sh helper: wait for our PID to exit (TERM at 10 s, KILL at 12 s if hung) → rm -rf old bundle → open app
          (install on quit: same swap, from installOnQuit(); the helper only removes the old bundle)
          → NSApp.terminate via a run-loop perform (normal quit path, so the app's cleanup still runs)
```

Why each piece is the way it is:

- **Digest *and* signature.** The digest comes from the same GitHub account as the zip, so on its own it only catches corrupted downloads. The signature requirement ties an update to the developer: a malicious release would also need the Developer ID private key.
- **The team ID is read from the running build** (`SecCodeCopySigningInformation` → `kSecCodeInfoTeamIdentifier`), not configured. Ad hoc or unsigned builds refuse to update, and the check keeps working when the certificate type changes (Apple Development → Developer ID).
- **The swap runs in the app itself, before quitting.** The app is replacing its own bundle, which avoids any question about whether a helper may modify `/Applications` after the app has exited (App Management). The running process keeps going from the moved bundle, whose files still exist. The helper only waits, deletes the old bundle and relaunches.
- **Atomic swap.** At any moment either the old app or the new one sits at the install path, never a half-copied bundle.
- **No quarantine handling.** Files downloaded by `URLSession` aren't quarantined unless the app sets `LSFileQuarantineEnabled`.
- **Permissions survive.** TCC grants (Accessibility, Input Monitoring, …) follow the designated requirement. An in-place swap with the same certificate type keeps them.
- **The install folder is checked before downloading.** A translocated app (run from a quarantined Downloads folder) or a folder the user can't write gets a message instead of a wasted download.
- **Leftovers are cleaned on launch.** `start()` deletes the Caches staging folder and any `.<executable>-update`.
- **A private source repo needs a public feed repo.** GitHub answers **404**, not 401, to anonymous API requests for a private repository, so installed apps couldn't see its releases. Publish releases to a public repository that holds only releases (`tools/publish-release.sh --source-repo … --feed-repo …`).

## Cutting a release

The app's own build produces a notarized, stapled zip with the `.app` at its top level. Then:

```
tools/publish-release.sh --tag vX.Y.Z --zip build/App.zip --notes build/release-notes-X.Y.Z.md \
    --feed-repo owner/releases-repo [--source-repo owner/source-repo] [--asset-name App.zip]
```

The script refuses to publish if the tag isn't `vX.Y.Z` or doesn't match the app's
`CFBundleShortVersionString`, the zip contains a different version (a stale build), the app isn't
signed with Developer ID, it has no stapled notarization ticket, or Gatekeeper rejects it. The
asset is uploaded under `--asset-name`, which must equal `Configuration.assetName`.

Never move a pushed tag. If a tagged build turns out bad, bump the version and release again.

Write the release notes in Markdown (`## Changed` plus `- ` bullets); the offer window renders them.

**Installs from a build signed by another team** (or an unsigned one) can't update themselves, since
every update must match the team of the build that's running. Install the first release by hand.

## Testing an update end to end

The app has to run for this, so it's manual:

1. Run the current release from `/Applications`, with permissions granted.
2. Publish the next version (a small maintenance release works).
3. In the running copy: Check for Updates… → Install Update → (progress) → Install and Relaunch. Expect the app to quit and reopen as the new version within a couple of seconds, keep its permissions and settings, and leave nothing behind in `~/Library/Caches/<bundle id>/Update`.
4. Check for Updates again: the "You’re up to date!" alert.
5. Negative checks:
   - run a copy from `~/Downloads` (translocated): the "Move *App* to the Applications folder" message;
   - a debug build doesn't check on its own.

`swift test` covers the parts that don't need a running app: versions, feed parsing, digests, the
signature failures and the settings.

## Gotchas found while building this

- **The ID in a certificate's name isn't the Team ID.** "Apple Development: Name (ABCDE12345)" shows that certificate's own ID. The team is the `OU` of the certificate, and `certificate leaf[subject.OU]` matches it. Check with `codesign -dv <app> 2>&1 | grep TeamIdentifier`.
- **Ship the updater in a Developer ID build first.** Every update must match the team of the build that's running.
- **Notarization needs `codesign --timestamp`** and the hardened runtime (`--options runtime`).
- **Never call `NSApp.terminate` from inside a `Task`** (or any main-queue block) when `applicationShouldTerminate` returns `.terminateLater` and replies from the main queue. The reply can't run while the job that called terminate is still on the serial main queue, so the app hangs on "Restarting…". `restartToUpdate()` quits with `NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)`, which starts the quit from the run loop.
- **The relaunch helper ends a hung old copy.** By the time it runs, the new version is already in place, so after 10 s it sends `TERM`, then `KILL`, and only then deletes the old bundle (the hung process runs from it) and opens the update.
- **`CFBundlePackageType = APPL` must be in Info.plist.** Without it, Gatekeeper rejects a notarized app with "the code is valid but does not seem to be an app". `tools/publish-release.sh` runs `spctl --assess` to catch this.
- **No self-signed or ad hoc release builds.** A local copy signed differently from the published builds has a different designated requirement, so TCC grants don't carry over between it and a downloaded update.
- **Matching Sparkle's UI:** measure Sparkle itself, not screenshots. Get Sparkle.framework from Sparkle's GitHub releases, copy it to a scratch folder and drive `SPUStandardUserDriver`. Its offer window needs an `SPUUserUpdateState`, whose `initWithStage:userInitiated:` is private; call it through the runtime. Dump each window's view frames and fonts, and compare offscreen renders of both.
