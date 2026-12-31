import CryptoKit
import Foundation
import Security
import UserNotifications

/// Puts the real text into the scoreboard's messages. They are encrypted for
/// this phone (RFC 8291), and Apple sees only that there is news.
/// The counterpart in Dart is lib/services/push_crypto.dart.
final class NotificationService: UNNotificationServiceExtension {
  override func didReceive(
    _ request: UNNotificationRequest,
    withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    // If this takes too long, iOS shows the original, neutral text by itself.
    contentHandler(Self.decrypted(request.content) ?? request.content)
  }

  private struct Message: Decodable {
    let title: String
    let body: String
    let type: String
    let path: String
  }

  private struct Keys: Decodable {
    let `private`: String
    let secret: String
  }

  private static func decrypted(_ original: UNNotificationContent) -> UNNotificationContent? {
    guard let encrypted = original.userInfo["encrypted"] as? String,
      let data = decode(encrypted),
      let keys = storedKeys(),
      let text = try? unseal(data, with: keys),
      let message = try? JSONDecoder().decode(Message.self, from: text),
      let content = original.mutableCopy() as? UNMutableNotificationContent
    else { return nil }
    content.title = message.title
    content.body = message.body
    // Where the app looks when the notification is tapped.
    content.userInfo["path"] = message.path
    return content
  }

  /// The item flutter_secure_storage writes for PushCrypto: its default
  /// service name, not synchronized, readable after the first unlock.
  private static func storedKeys() -> Keys? {
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: "flutter_secure_storage_service",
      kSecAttrAccount: "account_push_keys",
      kSecAttrAccessGroup: "HZ38Z2FWCN.com.robocup.rcjScoreboard.push",
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
      kSecAttrSynchronizable: false,
      kSecMatchLimit: kSecMatchLimitOne,
      kSecReturnData: true,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data
    else { return nil }
    return try? JSONDecoder().decode(Keys.self, from: data)
  }

  private struct Invalid: Error {}

  /// salt (16) | record size (4) | key length (1) | sender's key (65) | sealed
  private static func unseal(_ message: Data, with keys: Keys) throws -> Data {
    guard message.count > 86 + 16, message[20] == 65,
      let privateBytes = decode(keys.private), let secret = decode(keys.secret)
    else { throw Invalid() }
    let salt = message[0..<16]
    let recordSize = message[16..<20].reduce(0) { $0 << 8 | Int($1) }
    let sender = message[21..<86]
    let sealed = message[86...]
    guard sealed.count <= recordSize else { throw Invalid() }

    let ours = try P256.KeyAgreement.PrivateKey(rawRepresentation: privateBytes)
    // Refuses a point that is not on the curve.
    let theirs = try P256.KeyAgreement.PublicKey(x963Representation: sender)
    let both = try ours.sharedSecretFromKeyAgreement(with: theirs).hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: secret,
      sharedInfo: Data("WebPush: info\0".utf8) + ours.publicKey.x963Representation + sender,
      outputByteCount: 32)
    let key = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: both, salt: salt,
      info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
    let nonce = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: both, salt: salt,
      info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
    let record = try AES.GCM.open(
      AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: nonce.withUnsafeBytes { Data($0) }),
        ciphertext: sealed.dropLast(16),
        tag: sealed.suffix(16)),
      using: key)

    // The text, the byte 2 and zeros as padding.
    guard let end = record.lastIndex(where: { $0 != 0 }), record[end] == 2 else {
      throw Invalid()
    }
    return Data(record[..<end])
  }

  private static func decode(_ base64url: String) -> Data? {
    let text = base64url.replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4))
  }
}
