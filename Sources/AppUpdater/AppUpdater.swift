import AppKit
import os

/// Self-update from GitHub Releases: check `releases/latest`, download the app's zip, verify it
/// against the asset's SHA-256 digest and against this build's own signing team, then swap the
/// bundle in place and relaunch. Downloads only when the user asks, or in the background when
/// they've turned on automatic installs.
///
/// An app makes one (`AppUpdater(configuration:)`, kept for the life of the app), calls `start()`
/// at launch and `installOnQuit()` from `applicationShouldTerminate`, and offers
/// `checkForUpdates()` or `performMenuAction()` from its menus. See the README.
@MainActor
public final class AppUpdater: ObservableObject {
    public let configuration: Configuration

    @Published public private(set) var state: State = .idle

    /// "Check for updates automatically": gates the daily check. On unless the user turns it off.
    @Published public var automaticallyChecks: Bool {
        didSet { configuration.userDefaults.set(automaticallyChecks, forKey: configuration.autoCheckKey) }
    }

    /// "Automatically download and install updates in the future": the daily check then downloads
    /// quietly and the update installs when the app quits (`installOnQuit()`).
    @Published public var automaticallyInstalls: Bool {
        didSet { configuration.userDefaults.set(automaticallyInstalls, forKey: configuration.autoInstallKey) }
    }

    /// The version of the app that updates (`Configuration.appBundle`).
    public let currentVersion: String
    public var displayName: String { configuration.displayName }

    private var stagedApp: URL?
    private var timer: Timer?
    /// Whether the check under way reports nothing but a new version. Check for Updates… turns it off
    /// when it joins the daily check, so the person gets a full answer.
    private var checkIsQuiet = false
    /// When GitHub last answered.
    private var lastCheck: Date?
    private var progressObservation: NSKeyValueObservation?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadCancelled = false
    private var onUpdateFound: (() -> Void)?
    private let fileManager = FileManager.default
    private let logger = Logger(subsystem: "app-updater", category: "Updater")
    private lazy var windowController = UpdateWindowController(updater: self)

    public init(configuration: Configuration) {
        self.configuration = configuration
        currentVersion = configuration.appBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let defaults = configuration.userDefaults
        Self.migrate(from: configuration.legacyAutoCheckKey, to: configuration.autoCheckKey, in: defaults)
        Self.migrate(from: configuration.legacyAutoInstallKey, to: configuration.autoInstallKey, in: defaults)
        automaticallyChecks = defaults.object(forKey: configuration.autoCheckKey) as? Bool ?? true
        automaticallyInstalls = defaults.bool(forKey: configuration.autoInstallKey)
    }

    private static func migrate(from legacy: String?, to key: String, in defaults: UserDefaults) {
        guard let legacy, defaults.object(forKey: key) == nil, let value = defaults.object(forKey: legacy) as? Bool else { return }
        defaults.set(value, forKey: key)
    }

    /// The app that updates: the running one unless the configuration names another.
    var appURL: URL { configuration.appBundle.bundleURL }
    private var appBundleID: String { configuration.appBundle.bundleIdentifier ?? "" }

    var workDir: URL {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(configuration.appBundle.bundleIdentifier ?? displayName)
            .appendingPathComponent("Update")
    }

    /// Cross-volume installs copy the update here first so the swap stays a single rename.
    var incomingURL: URL {
        let name = configuration.appBundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? displayName
        return appURL.deletingLastPathComponent().appendingPathComponent(".\(name)-update")
    }

    // MARK: - Scheduling

    /// Clears leftovers from a previous update and, when `checksInBackground` is on, schedules
    /// the daily background check. An update found there is announced with `onUpdateFound`
    /// (by default the update window, brought up without taking focus), or, with automatic
    /// installs on, downloaded for `installOnQuit()`.
    public func start(onUpdateFound: (() -> Void)? = nil) {
        self.onUpdateFound = onUpdateFound ?? { [weak self] in self?.windowController.announce() }
        try? fileManager.removeItem(at: workDir)
        try? fileManager.removeItem(at: incomingURL)
        guard configuration.checksInBackground else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            MainActor.assumeIsolated { self?.backgroundCheck() }
        }
        // Looks hourly whether a day has passed: a timer stands still while the Mac sleeps, and a check that
        // failed (no network yet after login, say) is tried again an hour later rather than a day.
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, Self.isCheckDue(last: self.lastCheck, now: Date()) else { return }
                self.backgroundCheck()
            }
        }
    }

    nonisolated static func isCheckDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        // A clock set back must not put checks off until it catches up.
        return now < last || now.timeIntervalSince(last) >= 24 * 60 * 60
    }

    private func backgroundCheck() {
        // The window belongs to whoever has it open. The next hour's look comes back to this.
        guard automaticallyChecks, !windowController.isVisible else { return }
        Task {
            // Joined by Check for Updates…, its result is already in the update window.
            guard let release = await check(quietly: true), checkIsQuiet else { return }
            // When this copy can't replace itself, offer the update instead: installing it says why.
            if automaticallyInstalls, installProblem == nil {
                await download(release)
                // Nobody saw it fail, so leave the update on offer.
                if case .failed = state { state = .available(release) }
            } else {
                onUpdateFound?()
            }
        }
    }

    // MARK: - Check

    /// Returns the newer release, or nil when up to date or the check failed (see `state`).
    /// `quietly` keeps a failed background check from replacing the visible state.
    @discardableResult
    public func check(quietly: Bool = false) async -> Release? {
        guard let previous = beginCheck(quietly: quietly) else { return nil }
        return await finishCheck(from: previous)
    }

    /// Starts a check without waiting for it. `state` is `.checking` by the time this returns, so a
    /// window shown next never takes the last check's answer for this one's. Joins a check already under way.
    func startCheck() {
        if state == .checking { checkIsQuiet = false }
        guard let previous = beginCheck(quietly: false) else { return }
        Task { await finishCheck(from: previous) }
    }

    /// Moves to `.checking` and returns the state before it, or nil when a check can't start now.
    private func beginCheck(quietly: Bool) -> State? {
        switch state {
        case .checking, .downloading, .ready, .installing: return nil
        case .idle, .upToDate, .available, .failed: break
        }
        let previous = state
        checkIsQuiet = quietly
        state = .checking
        return previous
    }

    @discardableResult
    private func finishCheck(from previous: State) async -> Release? {
        do {
            let token = try accessToken()
            let request = Self.request(configuration.releasesURL, accept: "application/vnd.github+json", token: token)
            let (data, response) = try await URLSession.shared.data(for: request, delegate: TokenStaysHome())
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if token != nil, let problem = Self.accessProblem(status: status) { throw UpdateError(problem) }
            // `releases/latest` is 404 until the first release is published.
            if status == 404 {
                lastCheck = Date()
                state = .upToDate
                return nil
            }
            guard status == 200 else { throw UpdateError("GitHub answered with status \(status).") }
            let release = try Self.parseRelease(data, assetName: configuration.assetName, privately: token != nil)
            lastCheck = Date()
            let skipped = configuration.userDefaults.string(forKey: configuration.skippedVersionKey)
            guard Self.isVersion(release.version, newerThan: currentVersion),
                  !(checkIsQuiet && release.version == skipped)
            else {
                state = .upToDate
                return nil
            }
            logger.info("\(release.version, privacy: .public) available (have \(self.currentVersion, privacy: .public))")
            state = .available(release)
            return release
        } catch {
            logger.error("Check failed: \(String(describing: error), privacy: .public)")
            // An update already found is still worth offering when looking for a newer one fails.
            if case .available = previous {
                state = previous
            } else {
                state = checkIsQuiet ? previous : .failed(Self.describe(error))
            }
            return nil
        }
    }

    /// "Skip This Version": the daily check won't announce it again.
    public func skip(_ release: Release) {
        configuration.userDefaults.set(release.version, forKey: configuration.skippedVersionKey)
        if case .available = state { state = .upToDate }
    }

    // MARK: - Download

    public func download(_ release: Release) async {
        switch state {
        case .downloading, .ready, .installing: return
        default: break
        }
        state = .downloading(release, progress: 0)
        downloadCancelled = false
        do {
            if let problem = installProblem { throw UpdateError(problem) }
            try? fileManager.removeItem(at: workDir)
            try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)

            let zip = workDir.appendingPathComponent(configuration.assetName)
            let request = Self.request(release.downloadURL, accept: "application/octet-stream", token: try accessToken())
            try await fetch(request, to: zip) { [weak self] fraction in
                guard let self, case .downloading = self.state else { return }
                self.state = .downloading(release, progress: fraction)
            }
            if downloadCancelled { throw CancellationError() }
            // Hashing and checking signatures take a while for a big app, so they stay off the main thread.
            let matches = try await Task.detached { try UpdateVerifier.sha256(of: zip) == release.digest }.value
            guard matches else { throw UpdateError("The download doesn't match its checksum.") }

            let extracted = workDir.appendingPathComponent("Extracted")
            try await Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, extracted.path])
            guard let app = try fileManager.contentsOfDirectory(at: extracted, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "app" })
            else { throw UpdateError("The download has no app in it.") }
            try await Task.detached { [displayName, appBundleID] in try Self.verify(app, release, displayName, appBundleID) }.value
            try? fileManager.removeItem(at: zip)
            if downloadCancelled { throw CancellationError() }

            stagedApp = app
            state = .ready(release)
            logger.info("\(release.version, privacy: .public) staged at \(app.path, privacy: .public)")
        } catch {
            try? fileManager.removeItem(at: workDir)
            if downloadCancelled {
                state = .available(release)
            } else {
                logger.error("Download failed: \(String(describing: error), privacy: .public)")
                state = .failed(Self.describe(error))
            }
        }
    }

    nonisolated private static func verify(_ app: URL, _ release: Release, _ displayName: String, _ bundleID: String) throws {
        try UpdateVerifier.verify(app, bundleID: bundleID, version: release.version,
                                  team: UpdateVerifier.runningTeamIdentifier, displayName: displayName)
    }

    /// Stops a download in progress; the release is offered again.
    public func cancelDownload() {
        guard case .downloading = state else { return }
        downloadCancelled = true
        downloadTask?.cancel()
    }

    /// The user's token for a private feed, nil for a public one; throws when a private feed has none.
    private func accessToken() throws -> String? {
        guard let provider = configuration.accessToken else { return nil }
        guard let token = provider(), !token.isEmpty else { throw UpdateError("Updates need a GitHub access token.") }
        return token
    }

    private func fetch(_ request: URLRequest, to destination: URL, progress: @escaping (Double) -> Void) async throws {
        defer {
            progressObservation = nil
            downloadTask = nil
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let task = URLSession.shared.downloadTask(with: request) { location, response, error in
                if let error { return continuation.resume(throwing: error) }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard let location, status == 200 else {
                    return continuation.resume(throwing: UpdateError("The download failed with status \(status)."))
                }
                // The temporary file is deleted when this handler returns.
                do {
                    try FileManager.default.moveItem(at: location, to: destination)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            var lastPercent = -1
            progressObservation = task.progress.observe(\.fractionCompleted) { observed, _ in
                let percent = Int(observed.fractionCompleted * 100)
                guard percent != lastPercent else { return }
                lastPercent = percent
                DispatchQueue.main.async { progress(Double(percent) / 100) }
            }
            task.delegate = TokenStaysHome()
            downloadTask = task
            task.resume()
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: UpdateError("\(tool) exited with status \(process.terminationStatus)."))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    // MARK: - Install

    /// Why the running copy can't replace itself, if it can't.
    var installProblem: String? {
        let app = appURL
        if app.path.contains("/AppTranslocation/") {
            return "Move \(displayName) to the Applications folder to install updates."
        }
        let folder = app.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: folder.path), fileManager.isWritableFile(atPath: app.path) else {
            return "\(displayName) can't replace itself in \(folder.path)."
        }
        return nil
    }

    /// Swaps the staged update into place, hands the relaunch to a helper that waits for this
    /// process to exit, then quits through the normal path (so the app's own quit cleanup still
    /// runs). The swap happens here, while it's still this app modifying its own bundle, rather
    /// than in the helper after we've gone.
    public func restartToUpdate() {
        guard case .ready(let release) = state, let staged = stagedApp else { return }
        do {
            configuration.willInstall?()
            let old = try swapIntoPlace(staged, release)
            state = .installing
            try spawnHelper(removing: old, relaunch: true)
            // Never terminate from inside this call: a caller running in a Task is a main-queue
            // job, and terminate's .terminateLater wait would never see the main-queue reply
            // (an app hung on "Restarting…" this way). A run-loop perform starts the quit outside
            // any dispatch job.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        } catch {
            logger.error("Install failed: \(String(describing: error), privacy: .public)")
            state = .failed(Self.describe(error))
        }
    }

    /// "Install on Quit": a downloaded update is swapped in while the app quits (call it from
    /// `applicationShouldTerminate`, or `applicationWillTerminate`). The helper only removes the
    /// old bundle once we've exited; it doesn't reopen the app.
    public func installOnQuit() {
        guard case .ready(let release) = state, let staged = stagedApp else { return }
        do {
            configuration.willInstall?()
            let old = try swapIntoPlace(staged, release)
            state = .installing
            try spawnHelper(removing: old, relaunch: false)
            logger.info("Installed on quit")
        } catch {
            logger.error("Install on quit failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Exchanges the running bundle with `staged` in one rename; returns where the old bundle now is.
    private func swapIntoPlace(_ staged: URL, _ release: Release) throws -> URL {
        let app = appURL
        // Someone may have put a newer copy here by hand since this one started.
        if let installed = Self.version(of: app), !Self.isVersion(release.version, newerThan: installed) {
            throw UpdateError("\(displayName) \(installed) is already installed. Quit and reopen \(displayName) to use it.")
        }
        // The update may have waited in Caches for weeks, where macOS or a cleaner can delete parts of it.
        do {
            try Self.verify(staged, release, displayName, appBundleID)
        } catch {
            logger.error("Staged update: \(Self.describe(error), privacy: .public)")
            throw UpdateError("The downloaded update is damaged. Check for updates to download it again.")
        }
        if renamex_np(staged.path, app.path, UInt32(RENAME_SWAP)) == 0 { return staged }
        guard errno == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        try? fileManager.removeItem(at: incomingURL)
        try fileManager.copyItem(at: staged, to: incomingURL)
        guard renamex_np(incomingURL.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            let code = errno
            try? fileManager.removeItem(at: incomingURL)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return incomingURL
    }

    /// The version on disk now, which `Bundle` would answer from memory.
    nonisolated static func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    private func spawnHelper(removing old: URL, relaunch: Bool) throws {
        // $1 pid, $2 app, $3 old bundle, $4 1 to reopen the app. A normal quit takes about a second,
        // so after 10s the old copy is hung: the new version is already in place, so end it (TERM,
        // then KILL) rather than leave the user on it. The old bundle is only removed once the
        // process that runs from it is gone.
        let script = """
        i=0
        while /bin/kill -0 "$1" 2>/dev/null; do
          [ $i -eq 40 ] && /bin/kill -TERM "$1" 2>/dev/null
          [ $i -eq 48 ] && /bin/kill -KILL "$1" 2>/dev/null
          [ $i -ge 60 ] && exit 1
          /bin/sleep 0.25; i=$((i+1))
        done
        /bin/rm -rf "$3"
        [ "$4" = 1 ] || exit 0
        for _ in 1 2 3 4 5 6 7 8 9 10; do /usr/bin/open "$2" && exit 0; /bin/sleep 0.5; done
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh", String(getpid()), appURL.path, old.path, relaunch ? "1" : "0"]
        try process.run()
    }

    // MARK: - Windows and menus

    /// Check for Updates… from a menu: starts a check unless one is already under way or an
    /// update is waiting, then shows the update window either way.
    public func checkForUpdates() {
        windowController.checkForUpdates()
    }

    /// The one action for an update menu item: a ready update installs straight away
    /// ("Restart to Update"); every other state opens the update window.
    public func performMenuAction() {
        if case .ready = state {
            restartToUpdate()
            if case .failed = state { windowController.reportFailure() }
        } else {
            checkForUpdates()
        }
    }

    /// The title for an update menu item, from the current state.
    public var menuTitle: String { state.menuTitle(appName: displayName) }

    /// False only while installing. Checking and downloading still open the window, to show progress.
    public var isMenuItemEnabled: Bool { state.isActionable }
}

extension AppUpdater.State {
    public func menuTitle(appName: String) -> String {
        switch self {
        case .idle, .upToDate, .failed: "Check for Updates…"
        case .checking: "Checking for Updates…"
        case .available(let release): "Update Available: \(appName) \(release.version)…"
        case .downloading(_, let progress): "Downloading Update… \(Int(progress * 100))%"
        case .ready(let release): "Restart to Update to \(release.version)"
        case .installing: "Restarting…"
        }
    }

    public var isActionable: Bool {
        if case .installing = self { return false }
        return true
    }
}
