// Verify the exact enclosure with a client's SUPublicEDKey. No signing key,
// keychain access, package extraction or network connection is needed.
import CryptoKit
import Foundation

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Sparkle package check failed: \(reason)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 5 || args.count == 6 else {
    fail("expected CLIENT_INFO_PLIST PACKAGE ED_SIGNATURE LENGTH [RELEASED_KEY_SHA256_FILE]")
}
guard let info = try? Data(contentsOf: URL(fileURLWithPath: args[1])),
      let plist = try? PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
      let encodedKey = plist["SUPublicEDKey"] as? String,
      let keyBytes = Data(base64Encoded: encodedKey), keyBytes.count == 32,
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else {
    fail("missing or invalid SUPublicEDKey")
}
// Inspecting one historical client needs only its plist. The release tools
// also supply an independent pin from the previously shipped clients so a
// simultaneous edit to the signer, app and feed cannot strand those clients.
if args.count == 6 {
    let digest = SHA256.hash(data: keyBytes).map { String(format: "%02x", $0) }.joined()
    guard let pin = try? String(contentsOfFile: args[5], encoding: .utf8),
          pin.trimmingCharacters(in: .whitespacesAndNewlines) == digest else {
        fail("the app key must match the released clients until a tested bridge ships")
    }
}
guard let signature = Data(base64Encoded: args[3]), signature.count == 64 else {
    fail("invalid edSignature")
}
guard let package = try? Data(contentsOf: URL(fileURLWithPath: args[2])),
      !package.isEmpty, String(package.count) == args[4] else {
    fail("cannot read package or enclosure length differs")
}
guard key.isValidSignature(signature, for: package) else {
    fail("client SUPublicEDKey did not authenticate this package")
}
