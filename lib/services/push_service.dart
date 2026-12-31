import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

/// The Firebase project a scoreboard sends from, for this phone's platform.
/// These values identify the project and are public.
class PushConfig {
  const PushConfig({
    required this.apiKey,
    required this.appId,
    required this.projectId,
    required this.senderId,
    this.bundleId,
  });

  final String apiKey;
  final String appId;
  final String projectId;
  final String senderId;
  final String? bundleId;

  static PushConfig? tryParse(Object? json) {
    if (json is! Map) return null;
    String? text(String key) => switch (json[key]) {
          final String s when s.isNotEmpty => s,
          _ => null,
        };
    final apiKey = text('api_key');
    final appId = text('app_id');
    final projectId = text('project_id');
    final senderId = text('sender_id');
    if (apiKey == null ||
        appId == null ||
        projectId == null ||
        senderId == null) {
      return null;
    }
    return PushConfig(
      apiKey: apiKey,
      appId: appId,
      projectId: projectId,
      senderId: senderId,
      bundleId: text('bundle_id'),
    );
  }

  Map<String, Object?> toJson() => {
        'api_key': apiKey,
        'app_id': appId,
        'project_id': projectId,
        'sender_id': senderId,
        'bundle_id': bundleId,
      };
}

/// A message as it arrived. [encrypted] holds its real text; the rest is what
/// Google and Apple may read.
typedef PushMessage = ({
  String? title,
  String? body,
  String? path,
  String? encrypted
});

/// Firebase Cloud Messaging. Nothing of Firebase runs before [start], so a
/// phone without notifications never contacts it.
///
/// Uses the token API although it is deprecated: its successor registers by
/// installation id, which the scoreboard would have to address differently.
class PushService {
  final _subscriptions = <StreamSubscription<Object?>>[];

  static bool get _isIos => defaultTargetPlatform == TargetPlatform.iOS;

  /// The phone's push token, or null when it has none yet; [onToken] reports
  /// later ones. Throws when Firebase cannot start.
  Future<String?> start(
    PushConfig config, {
    required ValueChanged<String> onToken,
    required ValueChanged<PushMessage> onMessage,
    required ValueChanged<String> onOpenPath,
    required Future<void> Function(RemoteMessage) onBackground,
  }) async {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
          options: FirebaseOptions(
        apiKey: config.apiKey,
        appId: config.appId,
        projectId: config.projectId,
        messagingSenderId: config.senderId,
        iosBundleId: config.bundleId,
      ));
    } else if (Firebase.app().options.appId != config.appId) {
      throw StateError('Firebase runs with another project until a restart');
    }
    final messaging = FirebaseMessaging.instance;
    if (_subscriptions.isEmpty) {
      _subscriptions.addAll([
        // ignore: deprecated_member_use
        messaging.onTokenRefresh.listen(onToken),
        FirebaseMessaging.onMessage.listen((m) => onMessage(messageOf(m))),
        FirebaseMessaging.onMessageOpenedApp
            .listen((m) => _open(m, onOpenPath)),
      ]);
      if (!_isIos) FirebaseMessaging.onBackgroundMessage(onBackground);
      final launch = await messaging.getInitialMessage();
      if (launch != null) _open(launch, onOpenPath);
    }
    await messaging.setAutoInitEnabled(true);
    if (_isIos && !await _hasAppleToken(messaging)) return null;
    // ignore: deprecated_member_use
    return messaging.getToken();
  }

  static PushMessage messageOf(RemoteMessage m) => (
        title: m.notification?.title,
        body: m.notification?.body,
        path: _data(m, 'path'),
        encrypted: _data(m, 'encrypted'),
      );

  // On an iPhone the NotificationService extension has put the decrypted path
  // in the place of the neutral one.
  static void _open(RemoteMessage m, ValueChanged<String> onOpenPath) =>
      onOpenPath(_data(m, 'path') ?? '/app/');

  static String? _data(RemoteMessage m, String key) => switch (m.data[key]) {
        final String text when text.isNotEmpty => text,
        _ => null,
      };

  // Firebase refuses a token until Apple's arrives, which takes a moment on
  // the first start and never happens on most simulators.
  static Future<bool> _hasAppleToken(FirebaseMessaging messaging) async {
    for (var i = 0; i < 20; i++) {
      if (await messaging.getAPNSToken() != null) return true;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return false;
  }

  /// On an iPhone the system shows messages while the app is open; off during
  /// a running clock.
  Future<void> showWhileOpen(bool show) async {
    if (!_isIos || Firebase.apps.isEmpty) return;
    await FirebaseMessaging.instance
        .setForegroundNotificationPresentationOptions(alert: show, sound: show);
  }

  Future<void> stop() async {
    if (Firebase.apps.isEmpty) return;
    for (final s in _subscriptions) {
      await s.cancel();
    }
    _subscriptions.clear();
    await FirebaseMessaging.instance.setAutoInitEnabled(false);
    // ignore: deprecated_member_use
    await FirebaseMessaging.instance.deleteToken();
  }
}
