import 'dart:convert';
import 'dart:isolate';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:pointycastle/ecc/api.dart' show ECPoint;
import 'package:pointycastle/ecc/curves/secp256r1.dart';

/// What the scoreboard wrote in an encrypted push message.
typedef PushText = ({String title, String body, String type, String path});

/// A P-256 key pair and the secret shared with the scoreboard, base64url.
typedef PushKeys = ({String private, String public, String secret});

/// This phone's keys for push messages, so that Google and Apple cannot read
/// them (RFC 8291). See docs/ai/09_ACCOUNT.md.
///
/// The curve arithmetic runs in its own isolate: in pure Dart it would
/// otherwise hold up the repeated START/STOP frames.
class PushCrypto {
  PushCrypto({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              iOptions: IOSOptions(
                  groupId: _keychainGroup,
                  accessibility:
                      KeychainAccessibility.first_unlock_this_device),
            );

  // The iPhone's NotificationService extension reads the same item: change
  // these and the stored JSON there too.
  static const _keychainGroup = 'HZ38Z2FWCN.com.robocup.rcjScoreboard.push';
  static const _storageKey = 'account_push_keys';

  static const _keyLength = 65;
  static const _headerLength = 16 + 4 + 1 + _keyLength;
  static const _tagLength = 16;

  final FlutterSecureStorage _storage;
  Future<void> _last = Future.value();

  /// The keys for the scoreboard, made on the first call. Null when secure
  /// storage is unavailable.
  Future<Map<String, String>?> publicKeys() => _inOrder(() async {
        try {
          final keys = await _read() ?? await _create();
          return {'key': keys.public, 'secret': keys.secret};
        } catch (e) {
          debugPrint('PushCrypto: keys unavailable (${e.runtimeType})');
          return null;
        }
      });

  Future<void> forget() => _inOrder(() => _storage.delete(key: _storageKey));

  /// Null for anything that is not a message for this phone.
  Future<PushText?> decrypt(String encrypted) async {
    try {
      final keys = await _read();
      if (keys == null) return null;
      final json = jsonDecode(await open(keys, encrypted));
      return switch (json) {
        {
          'title': final String title,
          'body': final String body,
          'type': final String type,
          'path': final String path,
        } =>
          (title: title, body: body, type: type, path: path),
        _ => null,
      };
    } catch (e) {
      debugPrint('PushCrypto: message not readable (${e.runtimeType})');
      return null;
    }
  }

  // Turning off while the keys are being made must delete them afterwards.
  Future<T> _inOrder<T>(Future<T> Function() action) {
    final result = _last.then((_) => action());
    _last = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<PushKeys> _create() async {
    final keys = await Isolate.run(_newKeys);
    await _storage.write(
        key: _storageKey,
        value: jsonEncode({
          'private': keys.private,
          'public': keys.public,
          'secret': keys.secret,
        }));
    return keys;
  }

  Future<PushKeys?> _read() async {
    final stored = await _storage.read(key: _storageKey);
    if (stored == null) return null;
    try {
      if (jsonDecode(stored)
          case {
            'private': final String private,
            'public': final String public,
            'secret': final String secret,
          }) {
        return (private: private, public: public, secret: secret);
      }
    } on FormatException {
      // Not ours: made anew.
    }
    return null;
  }

  /// The text of a message. Throws when it is not a valid one for [keys].
  @visibleForTesting
  static Future<String> open(PushKeys keys, String encrypted) =>
      Isolate.run(() => _open(keys, _decode(encrypted)));

  static Future<String> _open(PushKeys keys, Uint8List message) async {
    if (message.length <= _headerLength + _tagLength ||
        message[20] != _keyLength) {
      throw const FormatException('header');
    }
    final recordSize = ByteData.sublistView(message).getUint32(16);
    final sealed = Uint8List.sublistView(message, _headerLength);
    if (sealed.length > recordSize) throw const FormatException('record size');
    final salt = Uint8List.sublistView(message, 0, 16);
    final sender = Uint8List.sublistView(message, 21, _headerLength);

    final shared = _point(sender) * _toInt(_decode(keys.private));
    final both = await _derive(
        _toBytes(shared!.x!.toBigInteger()!),
        _decode(keys.secret),
        [
          ...utf8.encode('WebPush: info\x00'),
          ..._decode(keys.public),
          ...sender,
        ],
        32);
    final key = await _derive(
        both, salt, utf8.encode('Content-Encoding: aes128gcm\x00'), 16);
    final nonce = await _derive(
        both, salt, utf8.encode('Content-Encoding: nonce\x00'), 12);
    final split = sealed.length - _tagLength;
    final record = await AesGcm.with128bits().decrypt(
        SecretBox(Uint8List.sublistView(sealed, 0, split),
            nonce: nonce, mac: Mac(Uint8List.sublistView(sealed, split))),
        secretKey: SecretKeyData(key));

    // The text, the byte 2 and zeros as padding.
    final end = record.lastIndexWhere((byte) => byte != 0);
    if (end < 0 || record[end] != 2) throw const FormatException('padding');
    return utf8.decode(record.sublist(0, end));
  }

  static Future<List<int>> _derive(
          List<int> key, List<int> salt, List<int> info, int length) async =>
      (await Hkdf(hmac: Hmac.sha256(), outputLength: length).deriveKey(
              secretKey: SecretKeyData(key), nonce: salt, info: info))
          .bytes;

  static PushKeys _newKeys() {
    final domain = ECCurve_secp256r1();
    BigInt number;
    do {
      number = _toInt(SecretKeyData.random(length: 32).bytes);
    } while (number == BigInt.zero || number >= domain.n);
    return (
      private: _encode(_toBytes(number)),
      public: _encode((domain.G * number)!.getEncoded(false)),
      secret: _encode(SecretKeyData.random(length: 16).bytes),
    );
  }

  /// The uncompressed [bytes] as a point. pointycastle does not check that it
  /// is on the curve, and another point would give away the private key.
  static ECPoint _point(Uint8List bytes) {
    final curve = ECCurve_secp256r1().curve;
    final p = BigInt.parse(
        'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
        radix: 16);
    final x = _toInt(Uint8List.sublistView(bytes, 1, 33));
    final y = _toInt(Uint8List.sublistView(bytes, 33));
    final a = curve.a!.toBigInteger()!;
    final b = curve.b!.toBigInteger()!;
    if (bytes[0] != 4 ||
        x >= p ||
        y >= p ||
        (y * y - (x * x + a) * x - b) % p != BigInt.zero) {
      throw const FormatException('point');
    }
    return curve.createPoint(x, y);
  }

  static BigInt _toInt(List<int> bytes) => bytes.fold(
      BigInt.zero, (number, byte) => (number << 8) | BigInt.from(byte));

  static Uint8List _toBytes(BigInt number) {
    final bytes = Uint8List(32);
    for (var i = 31; i >= 0; i--) {
      bytes[i] = number.toUnsigned(8).toInt();
      number >>= 8;
    }
    return bytes;
  }

  static Uint8List _decode(String text) =>
      base64Url.decode(base64Url.normalize(text));

  static String _encode(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}
