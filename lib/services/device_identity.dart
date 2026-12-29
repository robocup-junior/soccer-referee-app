import 'dart:convert';
import 'dart:isolate';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// This phone's Ed25519 key pair, made on first launch. The private key stays
/// in the platform's secure storage; events carry the public key.
class DeviceIdentity {
  DeviceIdentity({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              iOptions: IOSOptions(
                  accessibility:
                      KeychainAccessibility.first_unlock_this_device),
            );

  static const _seedKey = 'live_events_ed25519_seed';

  final FlutterSecureStorage _storage;
  Future<bool>? _loading;
  List<int>? _seed;
  String? _publicKey;

  /// base64url without padding, or null until [load] succeeded.
  String? get publicKey => _publicKey;

  /// Read or create the key pair. False when secure storage is unavailable;
  /// a later call tries again with the same key. A key that Android can no
  /// longer decrypt, for example after a restore, is replaced by a new one.
  Future<bool> load() async {
    if (_publicKey != null) return true;
    final loading = _loading ??= _load();
    try {
      return await loading;
    } finally {
      _loading = null;
    }
  }

  Future<bool> _load() async {
    try {
      final stored = await _storage.read(key: _seedKey);
      final List<int> seed;
      if (stored == null) {
        seed = SecretKeyData.random(length: 32).bytes;
        await _storage.write(key: _seedKey, value: _encode(seed));
      } else {
        seed = base64Url.decode(base64Url.normalize(stored));
      }
      final pair = await Ed25519().newKeyPairFromSeed(seed);
      _publicKey = _encode((await pair.extractPublicKey()).bytes);
      _seed = seed;
      return true;
    } catch (e) {
      debugPrint('DeviceIdentity: key pair unavailable: ${e.runtimeType}');
      return false;
    }
  }

  /// Signature over the UTF-8 bytes of [payload]. Runs in its own isolate:
  /// pure-Dart Ed25519 would otherwise hold up the repeated START/STOP frames.
  Future<String> sign(String payload) => _signInIsolate(_seed!, payload);

  // Static so the isolate message carries only the seed and the payload.
  static Future<String> _signInIsolate(List<int> seed, String payload) =>
      Isolate.run(() async {
        final algorithm = Ed25519();
        final signature = await algorithm.sign(utf8.encode(payload),
            keyPair: await algorithm.newKeyPairFromSeed(seed));
        return _encode(signature.bytes);
      });

  static String _encode(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}
