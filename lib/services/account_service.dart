import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:firebase_messaging/firebase_messaging.dart' show RemoteMessage;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:rcj_scoreboard/models/calendar_item.dart';
import 'package:rcj_scoreboard/services/notification_service.dart';
import 'package:rcj_scoreboard/services/push_crypto.dart';
import 'package:rcj_scoreboard/services/push_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Who is signed in on the scoreboard page in the app.
class AccountSession {
  const AccountSession(
      {required this.userKey, required this.csrfToken, required this.push});

  /// Null when nobody is signed in.
  final String? userKey;
  final String csrfToken;
  final PushConfig? push;

  static AccountSession? tryParse(Object? json) {
    if (json is! Map || json['signed_in'] is! bool) return null;
    final key = json['user_key'];
    final csrf = json['csrf_token'];
    final push = json['push'];
    return AccountSession(
      userKey: json['signed_in'] == true && key != null ? '$key' : null,
      csrfToken: csrf is String ? csrf : '',
      push: push is Map
          ? PushConfig.tryParse(push[AccountService.platform])
          : null,
    );
  }
}

/// This phone's registration for notifications at a scoreboard.
typedef _Device = ({Uri server, String userKey, String token});

/// The signed-in person's notifications. The sign-in itself lives in the
/// scoreboard page's cookies; this keeps the phone's own token, which outlives
/// it and only reads the calendar and sets the push token.
class AccountService extends ChangeNotifier with WidgetsBindingObserver {
  AccountService(
      {http.Client? client, FlutterSecureStorage? storage, PushService? push})
      : _client = client ?? http.Client(),
        _storage = storage ??
            const FlutterSecureStorage(
              iOptions: IOSOptions(
                  accessibility:
                      KeychainAccessibility.first_unlock_this_device),
            ),
        _crypto = PushCrypto(storage: storage),
        _push = push ?? PushService();

  static final officialServer =
      Uri.parse('https://scoreboard.junior.robocup.org');
  static const _serverKey = 'account_server';
  static const _pushKey = 'account_push_config';
  static const _askedKey = 'account_notifications_asked_by';
  static const _deviceKey = 'account_device';
  static const _revokeKey = 'account_revoke';
  static const _timeout = Duration(seconds: 15);

  static String get platform =>
      defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android';

  final http.Client _client;
  final FlutterSecureStorage _storage;
  final PushCrypto _crypto;
  final PushService _push;

  Uri _server = officialServer;
  _Device? _device;
  bool _loadFailed = false;
  PushConfig? _pushConfig;
  Set<String> _askedUsers = {};
  bool _pushWorks = false;
  Future<void>? _startingPush;
  bool _disposed = false;
  bool _matchRunning = false;

  /// A page a notification asked for, until a screen takes it.
  final openPath = ValueNotifier<String?>(null);

  Uri get server => _server;
  bool get notificationsOn => _device != null;

  /// False while the scoreboard sends no push: the phone then only shows the
  /// calendar read when the app opens.
  bool get hasPush => _pushConfig != null;

  /// Notifications are on, but the scoreboard has no push address of this
  /// phone. [refresh] tries again.
  bool get pushFailed => notificationsOn && hasPush && !_pushWorks;

  /// True when the referee has not answered for this person yet. An iPhone has
  /// nothing to turn on without push.
  bool shouldAsk(AccountSession session) =>
      session.userKey != null &&
      !notificationsOn &&
      (session.push != null || platform == 'android') &&
      !_askedUsers.contains(session.userKey);

  late final Future<void> ready = _load();

  Future<void> _load() async {
    try {
      WidgetsBinding.instance.addObserver(this);
      NotificationService.onOpenPath = _open;
      final prefs = await SharedPreferences.getInstance();
      _server =
          parseServer(prefs.getString(_serverKey) ?? '') ?? officialServer;
      _askedUsers = {...?prefs.getStringList(_askedKey)};
      _pushConfig = PushConfig.tryParse(_decode(prefs.getString(_pushKey)));
      _device = _parseDevice(_decode(await _storage.read(key: _deviceKey)));
      _notify();
    } catch (e) {
      _loadFailed = true;
      debugPrint('Account: cannot load (${e.runtimeType})');
    }
  }

  /// Load, open what a notification asked for and refresh.
  Future<void> start() async {
    await ready;
    if (_disposed) return;
    await NotificationService.reportLaunch();
    await refresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  void _open(String path) => openPath.value = path;

  /// The page [path] of the scoreboard. A path can come from another app that
  /// imitates a notification, so anything that leads elsewhere opens the start.
  Uri pageUri(String path) {
    final start = _server.resolve('/app/');
    final relative = Uri.tryParse(path);
    if (relative == null) return start;
    final page = _server.resolveUri(relative);
    return page.scheme == _server.scheme && page.authority == _server.authority
        ? page
        : start;
  }

  /// Keep messages from covering the controls while the clock runs. Set from
  /// the game's own notifications, so the plugin is called only after the
  /// robots have been sent their command.
  set matchRunning(bool running) {
    if (running == _matchRunning) return;
    _matchRunning = running;
    scheduleMicrotask(() => unawaited(
        _quietly('presentation', () => _push.showWhileOpen(!_matchRunning))));
  }

  // ----- server ------------------------------------------------------------

  /// An https origin from what the referee typed, or null.
  static Uri? parseServer(String text) {
    var input = text.trim();
    if (input.isEmpty) return null;
    if (!input.contains('://')) input = 'https://$input';
    final uri = Uri.tryParse(input);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.host.contains('%') ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return Uri(
        scheme: 'https', host: uri.host, port: uri.hasPort ? uri.port : null);
  }

  Future<void> setServer(Uri server) async {
    await ready;
    if (server == _server) return;
    await turnOff();
    _server = server;
    _pushConfig = null;
    _askedUsers = {};
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_serverKey, '$server');
    await prefs.remove(_pushKey);
    await prefs.remove(_askedKey);
    _notify();
  }

  // ----- notifications -----------------------------------------------------

  /// Take over what the scoreboard page says about the signed-in person.
  Future<void> sessionSeen(AccountSession session) async {
    await ready;
    final user = session.userKey;
    if (user == null) {
      // An expired sign-in keeps the notifications; signing out on the
      // scoreboard ended the token, which the refresh finds out.
      if (_device != null) await refresh();
      return;
    }
    if (_device != null && _device!.userKey != user) await turnOff();
    if (jsonEncode(session.push?.toJson()) !=
        jsonEncode(_pushConfig?.toJson())) {
      _pushConfig = session.push;
      await _quietly('push config', () async {
        final prefs = await SharedPreferences.getInstance();
        if (session.push case final push?) {
          await prefs.setString(_pushKey, jsonEncode(push.toJson()));
        } else {
          await prefs.remove(_pushKey);
        }
      });
      _pushWorks = false;
      await _startPush();
      _notify();
    }
  }

  Future<void> asked(AccountSession session) async {
    _askedUsers.add(session.userKey ?? '');
    _notify();
    await _quietly('asked', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_askedKey, [..._askedUsers]);
    });
  }

  /// Turn notifications on with the token the scoreboard gave this phone.
  Future<void> turnOn(AccountSession session, String token) async {
    final device = (server: _server, userKey: session.userKey!, token: token);
    _device = device;
    await _quietly(
        'save device',
        () => _storage.write(
            key: _deviceKey,
            value: jsonEncode({
              'server': '${device.server}',
              'user_key': device.userKey,
              'token': device.token,
            })));
    _notify();
    await refresh();
  }

  /// Turn notifications off and end this phone's token. Works offline: the
  /// scoreboard hears of it at the next chance.
  Future<void> turnOff() async {
    final device = _device;
    if (device == null) return;
    await _quietly('save revocation', () async {
      final waiting = await _revocations();
      await _saveRevocations([...waiting, device]);
    });
    await _forgetDevice();
    await _revoke();
  }

  Future<void> _forgetDevice() async {
    _device = null;
    _pushWorks = false;
    _notify();
    // Both begin at once, so turning on again right after gets new keys.
    await Future.wait([
      _quietly('forget keys', _crypto.forget),
      _quietly('forget', () => _storage.delete(key: _deviceKey)),
    ]);
    await NotificationService.showNextItems(const []);
    await NotificationService.cancelMessages();
    await _quietly('stop push', _push.stop);
  }

  Future<void> _startPush() =>
      _startingPush ??= _start().whenComplete(() => _startingPush = null);

  Future<void> _start() async {
    final config = _pushConfig;
    if (_device == null || config == null) return;
    await _quietly('start push', () async {
      final token = await _push.start(
        config,
        onToken: (t) => unawaited(_sendPushToken(t)),
        onMessage: _received,
        onOpenPath: _open,
        onBackground: receiveInBackground,
      );
      await _push.showWhileOpen(!_matchRunning);
      if (token != null) await _sendPushToken(token);
    });
  }

  void _received(PushMessage message) {
    // An iPhone shows messages itself, except while the clock runs.
    if (platform == 'android' || _matchRunning) unawaited(_show(message));
    unawaited(refresh());
  }

  /// Show a message, or that there is one when it cannot be decrypted.
  Future<void> _show(PushMessage message) async {
    final encrypted = message.encrypted;
    if (encrypted == null && message.title == null) return;
    final text = encrypted == null ? null : await _crypto.decrypt(encrypted);
    // Turned off meanwhile: the message was for the person signed in before.
    if (_device == null && !_loadFailed) return;
    await NotificationService.showMessage(
      title: text?.title ?? message.title ?? 'News from the scoreboard',
      body: text?.body ?? message.body ?? 'Open the app to read it.',
      path: text?.path ?? message.path,
      quietly: _matchRunning,
    );
  }

  /// Android hands over a message without the app. One that is not encrypted
  /// has been shown by the system already.
  Future<void> _receivedInBackground(PushMessage message) async {
    await ready;
    if (message.encrypted != null) await _show(message);
    await refreshCalendar();
  }

  Future<void> _sendPushToken(String token) => _quietly('push token', () async {
        final device = _device;
        if (device == null) return;
        _pushWorks = false;
        // Without keys the scoreboard sends only that there is news.
        final keys = await _crypto.publicKeys();
        if (_device != device) return;
        final response = await _client
            .patch(_api(device, 'device'),
                headers: {
                  ..._authorization(device),
                  'Content-Type': 'application/json',
                },
                body: jsonEncode({
                  'push_token': token,
                  if (keys != null) 'encryption': keys,
                }))
            .timeout(_timeout);
        await _checkToken(device, response);
        if (_device != device) return;
        _pushWorks = response.statusCode == 204;
        _notify();
      });

  /// Read the calendar again, and catch up on what failed before.
  Future<void> refresh() async {
    await Future.wait([
      refreshCalendar(),
      if (!_pushWorks) _startPush(),
    ]);
    await _revoke();
  }

  /// Update the permanent notification from the scoreboard.
  Future<void> refreshCalendar() async {
    final device = _device;
    if (device == null) return;
    await _quietly('calendar', () async {
      final response = await _client
          .get(_api(device, 'calendar'), headers: _authorization(device))
          .timeout(_timeout);
      await _checkToken(device, response);
      if (response.statusCode != 200 || _device != device) return;
      final body = _decode(utf8.decode(response.bodyBytes));
      if (body is! Map || body['items'] is! List) return;
      final items = [
        for (final json in body['items'] as List)
          if (CalendarItem.tryParse(json) case final item?) item,
      ];
      await NotificationService.showNextItems(
          planNextItems(items, DateTime.now()));
    });
  }

  Future<void> _checkToken(_Device device, http.Response response) async {
    if (response.statusCode != 401 || _device != device) return;
    // In the background this can be the answer for the person before: the app
    // has stored the next one meanwhile.
    final stored = _parseDevice(_decode(await _storage.read(key: _deviceKey)));
    if (stored != null && stored != device) return;
    await _forgetDevice();
  }

  /// End tokens that could not be ended when the referee asked for it.
  Future<void> _revoke() => _quietly('revoke', () async {
        final waiting = await _revocations();
        for (final device in waiting) {
          final response = await _client
              .delete(_api(device, 'device'), headers: _authorization(device))
              .timeout(_timeout);
          final done = response.statusCode == 204 || response.statusCode == 401;
          if (!done) continue;
          await _saveRevocations([
            for (final d in await _revocations())
              if (d != device) d,
          ]);
        }
      });

  Future<List<_Device>> _revocations() async {
    final json = _decode(await _storage.read(key: _revokeKey));
    return [
      if (json is List)
        for (final entry in json)
          if (_parseDevice(entry) case final device?) device,
    ];
  }

  Future<void> _saveRevocations(List<_Device> devices) => devices.isEmpty
      ? _storage.delete(key: _revokeKey)
      : _storage.write(
          key: _revokeKey,
          value: jsonEncode([
            for (final d in devices)
              {'server': '${d.server}', 'user_key': d.userKey, 'token': d.token}
          ]));

  static Uri _api(_Device device, String name) =>
      device.server.replace(path: '/api/v1/app/$name/');

  static Map<String, String> _authorization(_Device device) =>
      {'Authorization': 'Bearer ${device.token}', 'Accept': 'application/json'};

  static _Device? _parseDevice(Object? json) {
    if (json is! Map) return null;
    final server = parseServer('${json['server']}');
    final token = json['token'];
    if (server == null || token is! String || token.isEmpty) return null;
    return (server: server, userKey: '${json['user_key']}', token: token);
  }

  static Object? _decode(String? text) {
    if (text == null) return null;
    try {
      return jsonDecode(text);
    } on FormatException {
      return null;
    }
  }

  static Future<void> _quietly(
      String what, Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      debugPrint('Account: $what failed (${e.runtimeType})');
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    openPath.dispose();
    _client.close();
    super.dispose();
  }
}

/// Android runs this without the app when a push arrives: it shows the message
/// and makes the permanent notification follow a changed schedule.
@pragma('vm:entry-point')
Future<void> receiveInBackground(RemoteMessage message) async {
  DartPluginRegistrant.ensureInitialized();
  final account = AccountService();
  await account._receivedInBackground(PushService.messageOf(message));
  account.dispose();
}
