import CryptoKit
import Foundation

/// A Lite version: calendar versioning, `year.month.day` of the release, with `-N` for the
/// Nth extra release on the same day (`2026.12.2`, then `2026.12.2-1`). Tags may start with `v`.
public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let year: Int, month: Int, day: Int
    /// 0 for the day's first release.
    public let release: Int

    public init?(_ string: String) {
        var s = Substring(string)
        if s.hasPrefix("v") { s = s.dropFirst() }
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let date = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard date.count == 3, let y = date[0], let m = date[1], let d = date[2],
              y >= 0, (1...12).contains(m), (1...31).contains(d) else { return nil }
        var n = 0
        if parts.count == 2 {
            guard let r = Int(parts[1]), r >= 1 else { return nil }
            n = r
        }
        (year, month, day, release) = (y, m, d, n)
    }

    /// As shown and tagged: `2026.12.2` or `2026.12.2-1`.
    public var description: String {
        "\(year).\(month).\(day)" + (release > 0 ? "-\(release)" : "")
    }

    /// `CFBundleVersion`, which Apple wants as dot-separated numbers: `2026.12.2` or `2026.12.2.1`.
    public var buildNumber: String {
        "\(year).\(month).\(day)" + (release > 0 ? ".\(release)" : "")
    }

    public static func < (a: Self, b: Self) -> Bool {
        (a.year, a.month, a.day, a.release) < (b.year, b.month, b.day, b.release)
    }
}

/// The latest release, from GitHub's `GET /repos/{owner}/{repo}/releases/latest` (which skips
/// drafts and pre-releases).
public struct UpdateRelease: Sendable, Equatable {
    public let version: AppVersion
    /// The release's page, for when Lite can't update itself.
    public let pageURL: URL
    /// `Lite-<version>.tgz` and its signature, `Lite-<version>.tgz.sig`. Nil when the release
    /// doesn't have both (releases before the updater have no signature).
    public let archiveURL: URL?
    public let signatureURL: URL?

    public enum ParseError: Error { case invalidJSON, invalidVersion(String) }

    public static func parse(_ data: Data) throws -> UpdateRelease {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Release: Decodable { let tag_name: String; let html_url: URL; let assets: [Asset] }
        guard let r = try? JSONDecoder().decode(Release.self, from: data) else { throw ParseError.invalidJSON }
        guard let version = AppVersion(r.tag_name) else { throw ParseError.invalidVersion(r.tag_name) }
        let archive = archiveName(for: version)
        func url(_ name: String) -> URL? { r.assets.first { $0.name == name }?.browser_download_url }
        return UpdateRelease(version: version, pageURL: r.html_url,
                             archiveURL: url(archive), signatureURL: url(archive + ".sig"))
    }

    /// The release asset's file name (what `make release` uploads).
    public static func archiveName(for version: AppVersion) -> String { "Lite-\(version).tgz" }
}

/// Update archives are signed with an Ed25519 key that only the owner has (in their Keychain,
/// see scripts/release-key.swift); Lite has the public half and refuses archives it can't verify.
/// The `.sig` file is the 64-byte signature of the whole `.tgz`, base64-encoded.
public enum UpdateSignature {
    /// The release-signing public key (raw 32 bytes, base64).
    public static let publicKey = "YtjCBef/9tcrwnRB4hjc9kXfAcnMAJt5j/ww0LK3eP4="

    public static func isValid(signature: Data, for archive: Data, publicKey: String = publicKey) -> Bool {
        guard let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let text = String(data: signature, encoding: .utf8),
              let sig = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return false }
        return key.isValidSignature(sig, for: archive)
    }
}

/// At most one update check a minute (manual or at launch), so GitHub's API limit
/// (60 requests an hour per IP address) is never a problem.
public struct UpdateCheckThrottle: Sendable {
    public static let interval: TimeInterval = 60
    public var lastCheck: Date?

    public init(lastCheck: Date?) { self.lastCheck = lastCheck }

    public func allows(at now: Date) -> Bool {
        guard let lastCheck else { return true }
        // A clock set backwards shouldn't block checks for long.
        return now.timeIntervalSince(lastCheck) >= Self.interval || now < lastCheck
    }
}
