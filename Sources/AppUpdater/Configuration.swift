import Foundation

extension AppUpdater {
    /// What differs from one app to the next. Everything else (the team that must have signed an
    /// update, the bundle ID, the version) comes from the running app itself.
    public struct Configuration {
        /// The GitHub repository whose latest release is the feed, as "owner/name". It must be
        /// public: GitHub answers anonymous API requests for a private repository with 404. An app
        /// whose source is private publishes its releases to a separate public repository.
        public var feedRepository: String
        /// The release asset that holds the zipped app, for example "MyApp.zip". The zip's top level
        /// is the .app, and the release's tag is `vX.Y.Z` (or `X.Y.Z`), equal to the app's
        /// `CFBundleShortVersionString`.
        public var assetName: String
        /// How the windows and messages name the app. Defaults to `CFBundleDisplayName`, then
        /// `CFBundleName`.
        public var displayName: String
        /// Whether the daily background check runs (30 seconds after `start()`, then every 24
        /// hours). Defaults to release builds only: a debug build never checks on its own. A manual
        /// check works everywhere.
        public var checksInBackground: Bool
        /// Where the settings below live. Defaults to the app's own defaults, which are already
        /// per app, so the keys need no prefix.
        public var userDefaults: UserDefaults
        /// "Check for updates automatically" (on unless the user turns it off).
        public var autoCheckKey: String
        /// "Download and install updates automatically".
        public var autoInstallKey: String
        /// The version the user skipped; the daily check stays quiet about it.
        public var skippedVersionKey: String
        /// Keys another updater used for the same two settings. Their values are copied to the keys
        /// above, once, if the new ones have never been set (for example Sparkle's
        /// `SUEnableAutomaticChecks` and `SUAutomaticallyUpdate`).
        public var legacyAutoCheckKey: String?
        public var legacyAutoInstallKey: String?

        public init(
            feedRepository: String,
            assetName: String,
            displayName: String? = nil,
            checksInBackground: Bool? = nil,
            userDefaults: UserDefaults = .standard,
            autoCheckKey: String = "autoCheckForUpdates",
            autoInstallKey: String = "autoInstallUpdates",
            skippedVersionKey: String = "skippedUpdateVersion",
            legacyAutoCheckKey: String? = nil,
            legacyAutoInstallKey: String? = nil
        ) {
            let info = Bundle.main.infoDictionary
            self.feedRepository = feedRepository
            self.assetName = assetName
            self.displayName = displayName
                ?? info?["CFBundleDisplayName"] as? String
                ?? info?["CFBundleName"] as? String
                ?? ProcessInfo.processInfo.processName
            #if DEBUG
            self.checksInBackground = checksInBackground ?? false
            #else
            self.checksInBackground = checksInBackground ?? true
            #endif
            self.userDefaults = userDefaults
            self.autoCheckKey = autoCheckKey
            self.autoInstallKey = autoInstallKey
            self.skippedVersionKey = skippedVersionKey
            self.legacyAutoCheckKey = legacyAutoCheckKey
            self.legacyAutoInstallKey = legacyAutoInstallKey
        }

        var releasesURL: URL {
            URL(string: "https://api.github.com/repos/\(feedRepository)/releases/latest")!
        }
    }
}
