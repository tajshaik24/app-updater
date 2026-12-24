# app-updater

A Swift package that lets a notarized, Developer ID signed Mac app update itself from GitHub
Releases, with no framework to embed, no appcast and no signing keys beyond the app's own
certificate.

The update windows are modeled on Sparkle 2's (layout measured from Sparkle.framework, and its
English wording). No Sparkle code is included. Credit to [Sparkle](https://sparkle-project.org); its
MIT notice is in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

macOS 13 or later. SwiftUI and AppKit; CryptoKit and Security for the checks.

## What it does

- Checks the latest release of a GitHub repository (public, or private with the user's own token), once a day in release builds and on demand.
- Shows the update offer with the release notes, a progress window, and standard alerts for "up to date" and errors.
- Downloads the app's zip and checks its SHA-256 against the digest GitHub reports for the asset.
- Checks the app inside: same bundle ID, the version in the tag, and an Apple-issued signature by
  the same team as the running app. An unsigned or ad hoc build can't update.
- Swaps the new bundle in with one atomic rename, then relaunches (or installs when the app quits).

How it works, and why each step is the way it is: [docs/self-update.md](docs/self-update.md).

## Adopting it

Add the package (`https://github.com/tajshaik24/app-updater`, exact `1.2.0`), link the `AppUpdater`
product, then:

```swift
import AppUpdater

extension AppUpdater {
    static let shared = AppUpdater(configuration: .init(
        feedRepository: "owner/releases-repo",   // public; holds the releases
        assetName: "MyApp.zip"))                 // the zip's name on each release
}

// applicationDidFinishLaunching:
AppUpdater.shared.start()

// applicationShouldTerminate (or applicationWillTerminate), before anything slow:
AppUpdater.shared.installOnQuit()

// A menu item, titled from the state (SwiftUI: observe AppUpdater.shared):
//   title:   AppUpdater.shared.menuTitle        action: AppUpdater.shared.performMenuAction()
//   enabled: AppUpdater.shared.isMenuItemEnabled
// "Check Now": AppUpdater.shared.checkForUpdates()

// Settings: Toggle("Check for updates automatically", isOn: $updater.automaticallyChecks)
//           Toggle("Download and install updates automatically", isOn: $updater.automaticallyInstalls)
```

`Configuration` also takes the display name (default `CFBundleDisplayName`), whether the background
check runs (default: release builds only), the `UserDefaults` and key names for the settings, and
legacy keys to copy from when switching from another updater.

The app must not be sandboxed (it replaces its own bundle) and must be signed with a Developer ID
certificate in release. Each release needs:

- the tag `vX.Y.Z` (or `X.Y.Z`), equal to the app's `CFBundleShortVersionString`;
- an asset named `assetName`, a zip with the `.app` at its top level;
- notes in the release body (Markdown; the offer window shows them).

`tools/publish-release.sh` checks all of that and publishes. Never move a pushed tag: if a tagged
build is bad, bump the version.

### A private repository

Pass `accessToken:`, a closure that returns this user's GitHub token (fine-grained, read-only *Contents* of that one
repository), or nil when they haven't given one: a check then says so. Keep it in the keychain, and never build a token into
the app, since anyone can read it out. It goes only to `https://api.github.com`: GitHub redirects the download to its storage
servers, and the token is taken off first.

### Quitting to update

`restartToUpdate()` quits with `NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)`.
If your `applicationShouldTerminate` returns `.terminateLater` and replies from the main queue, don't
call `NSApp.terminate` yourself from a `Task` or a main-queue block: the reply can never run and the
app hangs on "Restarting…".

### A helper that updates the app around it

A login item or other helper inside an app (`Contents/Library/LoginItems/Helper.app`) can host the updater for the
whole app: pass `appBundle:` the containing app's `Bundle`. Its bundle ID, version and team are what the release is
checked against, it's the bundle swapped in place and reopened, and `willInstall:` runs just before the swap, to quit
the containing app so nothing keeps running from the old copy. The helper itself quits as usual.

## Tests

```
swift test
```

Covers version comparison, release JSON parsing, the digest, the signature checks that fail
(wrong bundle ID, wrong version, unsigned, ad hoc, no team) and the settings. The install and
relaunch path needs a real app and is tested by hand (see the design doc).

## License

MIT, © Taj Shaik. See [LICENSE](LICENSE) and [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
