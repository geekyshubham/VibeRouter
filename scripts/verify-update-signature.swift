// Fails unless a file's Sparkle signature matches the public key that ships in the app.
// A release signed with the wrong key would leave every installed copy unable to update.
// usage: swift scripts/verify-update-signature.swift <file> <signature> <public key>
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let data = FileManager.default.contents(atPath: arguments[1]),
      let signature = Data(base64Encoded: arguments[2]), !signature.isEmpty,
      let keyData = Data(base64Encoded: arguments[3]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
      key.isValidSignature(signature, for: data)
else {
    FileHandle.standardError.write(Data("The update signature is missing or does not match SPARKLE_PUBLIC_ED_KEY.\n".utf8))
    exit(1)
}
print("Update signature matches the public key.")
