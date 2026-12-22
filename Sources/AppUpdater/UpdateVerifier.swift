import Foundation
import CryptoKit
import Security

enum UpdateVerifier {
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The digest only proves the zip is what GitHub served. The signature check is what ties the
    /// update to the developer: Apple-issued certificate, same bundle ID, same team as the running
    /// build. The team is read from the running build rather than hard-coded, so it holds across
    /// Apple Development → Developer ID, and an unsigned build can't update.
    static func verify(_ app: URL, bundleID: String, version: String, team: String?, displayName: String) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == bundleID,
              info["CFBundleShortVersionString"] as? String == version
        else { throw AppUpdater.UpdateError("The download isn't \(displayName) \(version).") }

        let system = ProcessInfo.processInfo.operatingSystemVersion
        if let needed = info["LSMinimumSystemVersion"] as? String,
           AppUpdater.isVersion(needed, newerThan: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)") {
            throw AppUpdater.UpdateError("\(displayName) \(version) needs macOS \(needed) or later.")
        }

        guard let team else {
            throw AppUpdater.UpdateError("This copy of \(displayName) isn't signed by a developer, so it can't verify updates.")
        }
        let requirementText = "anchor apple generic and identifier \"\(bundleID)\" and certificate leaf[subject.OU] = \"\(team)\""
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess, let requirement
        else { throw AppUpdater.UpdateError("Couldn't read the download's signature.") }

        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else {
            throw AppUpdater.UpdateError("The download isn't signed by \(displayName)'s developer (error \(status)).")
        }
    }

    /// The team of the running build, or nil when it's ad hoc or unsigned.
    static let runningTeamIdentifier: String? = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }()
}
