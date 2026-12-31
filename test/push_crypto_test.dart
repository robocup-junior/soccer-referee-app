import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rcj_scoreboard/services/push_crypto.dart';

import 'push_keys.dart';

const _rfcMessage =
    'DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml'
    'mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT'
    'pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN';

// Valid JSON sealed with the sender's key (5, 7), which is not on the curve.
const _offCurveMessage =
    'AAAAAAAAAAAAAAAAAAAAAAAAEABBBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAFAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAd6brv4wBg5SiYo'
    'Zc9WUMbhhjbcybHq6lykpQvYqSOSRb-9P0qUyo9A6kYt3gThCQWj0IhswCpwJzph'
    '0K9Ee0U';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('reads the example of RFC 8291, section 5', () async {
    expect(await PushCrypto.open(testKeys, _rfcMessage),
        'When I grow up, I want to be a watermelon');
  });

  test('reads a message the scoreboard made', () async {
    await storeTestKeys();
    expect(await PushCrypto().decrypt(serverMessage), serverText);
  });

  test('refuses everything else', () async {
    await storeTestKeys();
    final crypto = PushCrypto();
    final bytes = base64Url.decode(base64Url.normalize(serverMessage));
    String changed(int at) =>
        base64Url.encode([...bytes]..[at] = bytes[at] ^ 1);
    for (final (what, message) in [
      ('nothing', ''),
      ('no base64', 'News!'),
      ('the header only', base64Url.encode(bytes.sublist(0, 86))),
      ('a lost end', base64Url.encode(bytes.sublist(0, bytes.length - 1))),
      ('another salt', changed(0)),
      ('another key length', changed(20)),
      ('another sender', changed(30)),
      ('a changed text', changed(100)),
      ('a changed seal', changed(bytes.length - 1)),
      ('no JSON', _rfcMessage),
      ('a sender off the curve', _offCurveMessage),
    ]) {
      expect(await crypto.decrypt(message), isNull, reason: what);
    }
  });

  test('a message for another phone stays closed', () async {
    final crypto = PushCrypto();
    expect(await crypto.decrypt(serverMessage), isNull);
    await crypto.publicKeys();
    expect(await crypto.decrypt(serverMessage), isNull);
  });

  test('keys that cannot be read are replaced and work', () async {
    FlutterSecureStorage.setMockInitialValues({'account_push_keys': 'broken'});
    final keys = await PushCrypto().publicKeys();
    expect(keys, isNotNull);
    expect(await PushCrypto().publicKeys(), keys);
  });
}
