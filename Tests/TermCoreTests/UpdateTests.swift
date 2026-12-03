import CryptoKit
import Foundation
import Testing
@testable import TermCore

struct UpdateTests {
    @Test func parsesAndFormatsVersions() throws {
        let v = try #require(AppVersion("2026.12.2"))
        #expect(v.description == "2026.12.2" && v.buildNumber == "2026.12.2")
        let r = try #require(AppVersion("v2026.12.2-1"))
        #expect(r.description == "2026.12.2-1" && r.buildNumber == "2026.12.2.1")
        for bad in ["", "2026.12", "2026.13.1", "2026.12.2-0", "2026.12.2-x", "2026.12.2-1-2", "1.2.3.4", "x.y.z"] {
            #expect(AppVersion(bad) == nil, "\(bad)")
        }
    }

    @Test func comparesVersions() throws {
        let order = ["2026.11.30", "2026.12.2", "2026.12.2-1", "2026.12.2-2", "2026.12.10", "2027.1.1"]
        let versions = try order.map { try #require(AppVersion($0)) }
        #expect(versions == versions.sorted())
        #expect(AppVersion("v2026.12.2") == AppVersion("2026.12.2"))
    }

    @Test func parsesTheLatestRelease() throws {
        let json = """
        {"tag_name": "v2026.12.9-1", "html_url": "https://github.com/liamnewmarch/lite/releases/tag/v2026.12.9-1",
         "draft": false, "assets": [
           {"name": "Lite-2026.12.9-1.tgz", "browser_download_url": "https://example.com/Lite-2026.12.9-1.tgz"},
           {"name": "Lite-2026.12.9-1.tgz.sig", "browser_download_url": "https://example.com/Lite-2026.12.9-1.tgz.sig"},
           {"name": "Other.zip", "browser_download_url": "https://example.com/Other.zip"}]}
        """
        let release = try UpdateRelease.parse(Data(json.utf8))
        #expect(release.version == AppVersion("2026.12.9-1"))
        #expect(release.archiveURL?.lastPathComponent == "Lite-2026.12.9-1.tgz")
        #expect(release.signatureURL?.lastPathComponent == "Lite-2026.12.9-1.tgz.sig")
    }

    @Test func releaseWithoutSignatureHasNoArchive() throws {
        // Like v2026.12.2, published before the updater.
        let json = """
        {"tag_name": "v2026.12.2", "html_url": "https://github.com/liamnewmarch/lite/releases/tag/v2026.12.2",
         "assets": [{"name": "Lite-2026.12.2.tgz", "browser_download_url": "https://example.com/Lite-2026.12.2.tgz"}]}
        """
        let release = try UpdateRelease.parse(Data(json.utf8))
        #expect(release.archiveURL != nil && release.signatureURL == nil)
        #expect(throws: UpdateRelease.ParseError.self) { try UpdateRelease.parse(Data(#"{"message": "API rate limit exceeded"}"#.utf8)) }
    }

    @Test func verifiesSignatures() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let archive = Data("pretend this is a tgz".utf8)
        let sig = Data((try key.signature(for: archive).base64EncodedString() + "\n").utf8)
        #expect(UpdateSignature.isValid(signature: sig, for: archive, publicKey: publicKey))
        #expect(!UpdateSignature.isValid(signature: sig, for: archive + Data([0]), publicKey: publicKey))
        // Signed by someone else: fails against the built-in key.
        #expect(!UpdateSignature.isValid(signature: sig, for: archive))
        #expect(!UpdateSignature.isValid(signature: Data("garbage".utf8), for: archive, publicKey: publicKey))
        #expect(Data(base64Encoded: UpdateSignature.publicKey)?.count == 32)
    }

    @Test func throttlesChecksToOneAMinute() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdateCheckThrottle(lastCheck: nil).allows(at: t0))
        let throttle = UpdateCheckThrottle(lastCheck: t0)
        #expect(!throttle.allows(at: t0.addingTimeInterval(59)))
        #expect(throttle.allows(at: t0.addingTimeInterval(60)))
        #expect(throttle.allows(at: t0.addingTimeInterval(-10))) // clock set back
    }
}
