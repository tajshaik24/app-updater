import Foundation
import Testing
@testable import AppUpdater

@Suite struct VersionTests {
    @Test func comparesNumerically() {
        #expect(AppUpdater.isVersion("1.10", newerThan: "1.9"))
        #expect(!AppUpdater.isVersion("1.9", newerThan: "1.10"))
        #expect(AppUpdater.isVersion("2.0", newerThan: "1.99.99"))
    }

    @Test func missingComponentsAreZero() {
        #expect(!AppUpdater.isVersion("1.2", newerThan: "1.2.0"))
        #expect(!AppUpdater.isVersion("1.2.0", newerThan: "1.2"))
        #expect(AppUpdater.isVersion("1.2.1", newerThan: "1.2"))
    }

    @Test func equalIsNotNewer() {
        #expect(!AppUpdater.isVersion("1.5.1", newerThan: "1.5.1"))
    }
}

@Suite struct ReleaseParsingTests {
    private func json(tag: String = "v1.6.0", assets: String) -> Data {
        Data("""
        {"tag_name": "\(tag)", "html_url": "https://github.com/o/r/releases/tag/\(tag)",
         "body": "## Changed\\n- Faster", "assets": [\(assets)]}
        """.utf8)
    }

    private let asset = """
        {"name": "App.zip", "browser_download_url": "https://github.com/o/r/releases/download/v1.6.0/App.zip",
         "digest": "sha256:abc123", "size": 3100000}
        """

    @Test func readsTheNamedAsset() throws {
        let release = try AppUpdater.parseRelease(json(assets: asset), assetName: "App.zip")
        #expect(release.version == "1.6.0")
        #expect(release.digest == "sha256:abc123")
        #expect(release.size == 3_100_000)
        #expect(release.notes == "## Changed\n- Faster")
        #expect(release.downloadURL.lastPathComponent == "App.zip")
        #expect(release.notesURL.absoluteString.hasSuffix("/v1.6.0"))
    }

    @Test func aTagWithoutVIsKept() throws {
        let release = try AppUpdater.parseRelease(json(tag: "2.0", assets: asset), assetName: "App.zip")
        #expect(release.version == "2.0")
    }

    @Test func aMissingAssetIsAnError() {
        #expect(throws: (any Error).self) {
            try AppUpdater.parseRelease(json(assets: asset), assetName: "Other.zip")
        }
    }

    @Test func anAssetWithoutADigestIsRefused() {
        let noDigest = """
            {"name": "App.zip", "browser_download_url": "https://example.com/App.zip", "digest": null, "size": 1}
            """
        #expect(throws: (any Error).self) {
            try AppUpdater.parseRelease(json(assets: noDigest), assetName: "App.zip")
        }
    }

    @Test func aDigestOfAnotherKindIsRefused() {
        let md5 = """
            {"name": "App.zip", "browser_download_url": "https://example.com/App.zip", "digest": "md5:abc", "size": 1}
            """
        #expect(throws: (any Error).self) {
            try AppUpdater.parseRelease(json(assets: md5), assetName: "App.zip")
        }
    }

    @Test func aMissingBodyIsEmptyNotes() throws {
        let data = Data("""
        {"tag_name": "v1.0", "html_url": "https://example.com", "body": null, "assets": [\(asset.replacingOccurrences(of: "App.zip", with: "App.zip"))]}
        """.utf8)
        #expect(try AppUpdater.parseRelease(data, assetName: "App.zip").notes == "")
    }

    @Test func garbageIsAnError() {
        #expect(throws: (any Error).self) {
            try AppUpdater.parseRelease(Data("not json".utf8), assetName: "App.zip")
        }
    }
}

@Suite struct DigestTests {
    private func temporaryFile(_ contents: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: url)
        return url
    }

    @Test func matchesKnownValues() throws {
        let abc = try temporaryFile(Data("abc".utf8))
        defer { try? FileManager.default.removeItem(at: abc) }
        #expect(try UpdateVerifier.sha256(of: abc) == "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let empty = try temporaryFile(Data())
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(try UpdateVerifier.sha256(of: empty) == "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func readsFilesLargerThanOneChunk() throws {
        let big = try temporaryFile(Data(repeating: 0x61, count: (1 << 20) * 2 + 5))
        defer { try? FileManager.default.removeItem(at: big) }
        let digest = try UpdateVerifier.sha256(of: big)
        #expect(digest.hasPrefix("sha256:") && digest.count == 71)
    }

    @Test func aMissingFileThrows() {
        #expect(throws: (any Error).self) {
            try UpdateVerifier.sha256(of: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)"))
        }
    }
}

@Suite struct VerificationTests {
    /// A bundle with an Info.plist and a trivial executable, optionally signed ad hoc.
    private func makeApp(identifier: String = "com.example.App", version: String = "1.6.0", adHocSign: Bool = false) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("App.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": identifier, "CFBundleShortVersionString": version,
            "CFBundleExecutable": "App", "CFBundlePackageType": "APPL",
        ]
        try (plist as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: macOS.appendingPathComponent("App"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macOS.appendingPathComponent("App").path)
        if adHocSign {
            let codesign = Process()
            codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            codesign.arguments = ["--force", "--sign", "-", app.path]
            codesign.standardError = FileHandle.nullDevice
            try codesign.run()
            codesign.waitUntilExit()
        }
        return app
    }

    private func message(for work: () throws -> Void) -> String? {
        do { try work() } catch { return AppUpdater.describe(error) }
        return nil
    }

    @Test func aDifferentBundleIdentifierFails() throws {
        let app = try makeApp(identifier: "com.example.Other")
        let text = message { try UpdateVerifier.verify(app, bundleID: "com.example.App", version: "1.6.0", team: "TEAM123456", displayName: "Example") }
        #expect(text == "The download isn't Example 1.6.0.")
    }

    @Test func aDifferentVersionFails() throws {
        let app = try makeApp(version: "1.5.9")
        let text = message { try UpdateVerifier.verify(app, bundleID: "com.example.App", version: "1.6.0", team: "TEAM123456", displayName: "Example") }
        #expect(text == "The download isn't Example 1.6.0.")
    }

    @Test func aRunningBuildWithoutATeamCannotVerify() throws {
        let app = try makeApp()
        let text = message { try UpdateVerifier.verify(app, bundleID: "com.example.App", version: "1.6.0", team: nil, displayName: "Example") }
        #expect(text?.contains("isn't signed by a developer") == true)
    }

    @Test func anUnsignedAppFails() throws {
        let app = try makeApp()
        let text = message { try UpdateVerifier.verify(app, bundleID: "com.example.App", version: "1.6.0", team: "TEAM123456", displayName: "Example") }
        #expect(text?.contains("isn't signed by Example's developer") == true)
    }

    @Test func anAdHocSignedAppFailsTheAppleCertificateRequirement() throws {
        let app = try makeApp(adHocSign: true)
        let text = message { try UpdateVerifier.verify(app, bundleID: "com.example.App", version: "1.6.0", team: "TEAM123456", displayName: "Example") }
        #expect(text?.contains("isn't signed by Example's developer") == true)
    }

    @Test func aMissingInfoPlistFails() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("App.app")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let text = message { try UpdateVerifier.verify(empty, bundleID: "com.example.App", version: "1.6.0", team: "TEAM123456", displayName: "Example") }
        #expect(text == "The download isn't Example 1.6.0.")
    }
}

@MainActor @Suite struct SettingsTests {
    private func defaults() -> UserDefaults {
        let name = "app-updater-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func updater(_ defaults: UserDefaults, legacyCheck: String? = nil, legacyInstall: String? = nil) -> AppUpdater {
        AppUpdater(configuration: .init(feedRepository: "o/r", assetName: "App.zip", displayName: "Example",
                                        userDefaults: defaults, legacyAutoCheckKey: legacyCheck, legacyAutoInstallKey: legacyInstall))
    }

    @Test func defaultsAreCheckOnInstallOff() {
        let updater = updater(defaults())
        #expect(updater.automaticallyChecks)
        #expect(!updater.automaticallyInstalls)
    }

    @Test func settingsPersistUnderMouseMastersOriginalKeys() {
        let store = defaults()
        let first = updater(store)
        first.automaticallyChecks = false
        first.automaticallyInstalls = true
        #expect(store.object(forKey: "autoCheckForUpdates") as? Bool == false)
        #expect(store.object(forKey: "autoInstallUpdates") as? Bool == true)
        let second = updater(store)
        #expect(!second.automaticallyChecks)
        #expect(second.automaticallyInstalls)
    }

    @Test func legacyKeysAreCopiedOnce() {
        let store = defaults()
        store.set(false, forKey: "SUEnableAutomaticChecks")
        store.set(true, forKey: "SUAutomaticallyUpdate")
        let migrated = updater(store, legacyCheck: "SUEnableAutomaticChecks", legacyInstall: "SUAutomaticallyUpdate")
        #expect(!migrated.automaticallyChecks)
        #expect(migrated.automaticallyInstalls)
        // The new keys win once set.
        migrated.automaticallyChecks = true
        #expect(updater(store, legacyCheck: "SUEnableAutomaticChecks").automaticallyChecks)
    }

    @Test func menuTitlesFollowTheState() {
        let release = AppUpdater.Release(version: "2.0", notesURL: URL(string: "https://example.com")!,
                                         downloadURL: URL(string: "https://example.com/a.zip")!, digest: "sha256:0", size: 1, notes: "")
        #expect(AppUpdater.State.idle.menuTitle(appName: "Example") == "Check for Updates…")
        #expect(AppUpdater.State.available(release).menuTitle(appName: "Example") == "Update Available: Example 2.0…")
        #expect(AppUpdater.State.downloading(release, progress: 0.42).menuTitle(appName: "Example") == "Downloading Update… 42%")
        #expect(AppUpdater.State.ready(release).menuTitle(appName: "Example") == "Restart to Update to 2.0")
        #expect(!AppUpdater.State.installing.isActionable)
    }
}

@MainActor
@Suite struct CheckTests {
    /// The window reads `state` as soon as it opens; if that were still the last check's answer, it would
    /// say "You’re up to date!" while the new check was finding an update.
    @Test func startingACheckLeavesNoOldAnswerBehind() {
        let updater = AppUpdater(configuration: .init(feedRepository: "o/r", assetName: "App.zip", checksInBackground: false,
                                                      userDefaults: UserDefaults(suiteName: "AppUpdaterTests")!))
        updater.startCheck()
        #expect(updater.state == .checking)
    }
}
