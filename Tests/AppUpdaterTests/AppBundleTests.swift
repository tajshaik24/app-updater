import Foundation
import Testing
@testable import AppUpdater

/// An updater hosted by a helper inside another app updates that app, not itself.
@MainActor @Suite struct AppBundleTests {
    /// A made-up app on disk: Info.plist only, which is all the updater reads before a download.
    private func makeApp(named name: String, id: String, version: String, in dir: URL) throws -> Bundle {
        let app = dir.appendingPathComponent("\(name).app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version,
                                  "CFBundleExecutable": name, "CFBundleDisplayName": name, "CFBundlePackageType": "APPL"]
        info.write(to: contents.appendingPathComponent("Info.plist"), atomically: true)
        return try #require(Bundle(url: app))
    }

    @Test func theRunningAppByDefault() {
        let updater = AppUpdater(configuration: .init(feedRepository: "o/r", assetName: "App.zip",
                                                      userDefaults: UserDefaults(suiteName: UUID().uuidString)!))
        #expect(updater.configuration.appBundle == .main)
        #expect(updater.appURL == Bundle.main.bundleURL)
    }

    @Test func aContainingAppIsTheOneThatUpdates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let outer = try makeApp(named: "Outer", id: "com.example.outer", version: "2.3", in: dir)
        var called = false
        let updater = AppUpdater(configuration: .init(feedRepository: "o/r", assetName: "Outer.zip",
                                                      userDefaults: UserDefaults(suiteName: UUID().uuidString)!,
                                                      appBundle: outer, willInstall: { called = true }))
        #expect(updater.currentVersion == "2.3")
        #expect(updater.displayName == "Outer")
        #expect(updater.appURL.lastPathComponent == "Outer.app")
        // The swap's staging copy sits beside the app that updates, and the downloads under its bundle ID.
        #expect(updater.incomingURL.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(updater.incomingURL.lastPathComponent == ".Outer-update")
        #expect(updater.workDir.path.contains("com.example.outer"))
        // The temporary folder is writable, so nothing stands in the way of installing there.
        #expect(updater.installProblem == nil)
        updater.configuration.willInstall?()
        #expect(called)
    }
}
