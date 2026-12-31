import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:rcj_scoreboard/services/push_crypto.dart';

/// The phone of the example in RFC 8291, section 5.
const PushKeys testKeys = (
  private: 'q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94',
  public: 'BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7'
      'Vd8pZGH6SRpkNtoIAiw4',
  secret: 'BTBZMqHH6r4Tts7J_aSIgg',
);

/// Made for that phone by `encrypt` in the scoreboard's
/// core/notifications/push/webpush.py.
final serverMessage =
    File('test/fixtures/push_message.txt').readAsStringSync().trim();
const PushText serverText = (
  title: 'Spielfeld geändert',
  body: 'Finale U14, Feld 2 → 3',
  type: 'change',
  path: '/soccer/my/?day=2',
);

Future<void> storeTestKeys() => const FlutterSecureStorage().write(
    key: 'account_push_keys',
    value: jsonEncode({
      'private': testKeys.private,
      'public': testKeys.public,
      'secret': testKeys.secret,
    }));
