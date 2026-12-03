// The Ed25519 key that signs release archives, kept in the login Keychain.
//
//   swift scripts/release-key.swift generate     create the key (once); prints the public key
//   swift scripts/release-key.swift public-key   print the public key (for UpdateSignature.publicKey)
//   swift scripts/release-key.swift sign FILE    write FILE.sig (base64 signature of FILE)
//
// Lite only installs updates whose .sig verifies against the public key built into it, so the
// private key never leaves the Keychain: it isn't printed or passed on a command line.
import CryptoKit
import Foundation
import Security

let service = "com.liamnewmarch.lite.release-signing"
let account = "ed25519"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("release-key: \(message)\n".utf8))
    exit(1)
}

func storedKey() -> Curve25519.Signing.PrivateKey? {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data else { fail("Keychain error \(status)") }
    guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else { fail("the stored key is invalid") }
    return key
}

func requireKey() -> Curve25519.Signing.PrivateKey {
    guard let key = storedKey() else { fail("no signing key in the Keychain; run `swift scripts/release-key.swift generate`") }
    return key
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "generate":
    if storedKey() != nil { fail("a signing key already exists; replacing it would stop installed copies updating") }
    let key = Curve25519.Signing.PrivateKey()
    let attributes: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
        kSecAttrAccount as String: account, kSecAttrLabel as String: "Lite release signing key",
        kSecValueData as String: key.rawRepresentation,
    ]
    let status = SecItemAdd(attributes as CFDictionary, nil)
    guard status == errSecSuccess else { fail("couldn't add the key to the Keychain (\(status))") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "public-key":
    print(requireKey().publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard args.count == 2 else { fail("usage: sign FILE") }
    let file = URL(fileURLWithPath: args[1])
    guard let data = try? Data(contentsOf: file) else { fail("can't read \(args[1])") }
    let signature = try requireKey().signature(for: data).base64EncodedString()
    let out = file.appendingPathExtension("sig")
    do { try (signature + "\n").write(to: out, atomically: true, encoding: .utf8) } catch { fail("can't write \(out.path)") }
    print(out.path)
default:
    fail("usage: release-key.swift generate | public-key | sign FILE")
}
