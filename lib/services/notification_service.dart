import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:rcj_scoreboard/models/calendar_item.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

/// Background timer alerts for a referee who leaves the app, and on Android
/// the scoreboard's messages and the next calendar item.
///
/// Timer alert ids are `base + threshold`: game 10000, break 30000, damage
/// 20000 + module*100, so co-scheduled alert sets never overwrite each other.
/// Ids from 50000 are the next calendar items, from 60000 scoreboard messages.
class NotificationService {
  static final _plugin = FlutterLocalNotificationsPlugin();
  static Future<void>? _initFuture;

  static bool _isTimerAlert(int id) => id >= 10000 && id < 50000;
  static const _nextItemBase = 50000;
  static bool _isNextItem(int id) => id >= _nextItemBase && id < _messageBase;
  static const _messageBase = 60000;
  static bool _isMessage(int id) => id >= _messageBase;

  /// Called with the scoreboard path of a tapped notification.
  static ValueChanged<String>? onOpenPath;

  // Cancelling reads the list of alerts first. In a queue it cannot remove
  // alerts scheduled right after it.
  static Future<void> _timerAlerts = Future.value();
  static Future<void> _nextItems = Future.value();

  static const _gameChannel = AndroidNotificationDetails(
    'game_timer_alerts',
    'Game Timer Alerts',
    importance: Importance.max,
    priority: Priority.high,
    playSound: false,
  );
  static const _damageChannel = AndroidNotificationDetails(
    'damage_timer_alerts',
    'Damage Timer Alerts',
    importance: Importance.max,
    priority: Priority.high,
    playSound: false,
  );
  static const _iosDetails = DarwinNotificationDetails(presentSound: true);
  static const _messageChannel = AndroidNotificationChannel(
    'scoreboard',
    'Scoreboard messages',
    description: 'Reminders and changes of your schedule',
    importance: Importance.high,
  );

  /// Idempotent init (call from main). Does not request permission, so the
  /// first frame is never blocked on an OS dialog.
  static Future<void> initialize() =>
      _initFuture ??= _guard('initialize', () async {
        tz_data.initializeTimeZones();
        await _plugin.initialize(
            const InitializationSettings(
              android: AndroidInitializationSettings('@mipmap/ic_launcher'),
              iOS: DarwinInitializationSettings(
                requestAlertPermission: false,
                requestBadgePermission: false,
                requestSoundPermission: false,
              ),
            ),
            onDidReceiveNotificationResponse: _opened);
        // Firebase posts to this channel while the app is closed.
        await _android?.createNotificationChannel(_messageChannel);
      });

  static AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  static void _opened(NotificationResponse? response) {
    final path = response?.payload;
    if (path != null && path.isNotEmpty) onOpenPath?.call(path);
  }

  /// Report the notification that started the app, if any, to [onOpenPath].
  static Future<void> reportLaunch() => _guard('reportLaunch', () async {
        await initialize();
        final launch = await _plugin.getNotificationAppLaunchDetails();
        if (launch?.didNotificationLaunchApp ?? false) {
          _opened(launch!.notificationResponse);
        }
      });

  /// Whether the phone may show notifications afterwards.
  static Future<bool> requestPermission() async {
    bool? allowed;
    await _guard('requestPermission', () async {
      await initialize();
      allowed = await _android?.requestNotificationsPermission() ??
          await _plugin
              .resolvePlatformSpecificImplementation<
                  IOSFlutterLocalNotificationsPlugin>()
              ?.requestPermissions(alert: true, badge: false, sound: true);
    });
    return allowed ?? false;
  }

  static Future<void> cancelTimerAlerts() => _timerAlerts = _timerAlerts.then(
      (_) => _guard('cancelTimerAlerts', () => _cancelWhere(_isTimerAlert)));

  static Future<void> _cancelWhere(bool Function(int id) test) async {
    final ids = {
      for (final n in await _plugin.pendingNotificationRequests()) n.id,
      for (final n in await _plugin.getActiveNotifications())
        if (n.id case final id?) id,
    };
    for (final id in ids.where(test)) {
      await _plugin.cancel(id);
    }
  }

  /// A scoreboard message. [quietly] keeps it from covering the match
  /// controls.
  static Future<void> showMessage(
          {required String title,
          required String body,
          String? path,
          bool quietly = false}) =>
      _guard('showMessage', () async {
        await initialize();
        await _plugin.show(
          // By time and not counted: Android also runs this without the app,
          // where a counter would start again and replace an earlier message.
          _messageBase + DateTime.now().microsecondsSinceEpoch % 2000000000,
          title,
          body,
          NotificationDetails(
              android: AndroidNotificationDetails(
                _messageChannel.id,
                _messageChannel.name,
                channelDescription: _messageChannel.description,
                importance: Importance.high,
                priority: Priority.high,
                silent: quietly,
                styleInformation: BigTextStyleInformation(body),
              ),
              iOS: DarwinNotificationDetails(
                presentAlert: !quietly,
                presentBanner: !quietly,
                presentList: true,
                presentSound: !quietly,
              )),
          payload: path,
        );
      });

  /// Remove the scoreboard's messages, also those Firebase showed while the
  /// app was closed: they were for the person who has just signed out.
  static Future<void> cancelMessages() => _guard('cancelMessages', () async {
        await initialize();
        for (final n in await _plugin.getActiveNotifications()) {
          final id = n.id;
          if (id == null) continue;
          if (n.channelId == _messageChannel.id || _isMessage(id)) {
            await _plugin.cancel(id, tag: n.tag);
          }
        }
      });

  /// Replace the permanent notification with [plan]. Android only: each
  /// notice replaces the one before it without the app running. iPhones have
  /// no permanent notifications.
  static Future<void> showNextItems(List<NextItemNotice> plan) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return Future.value();
    }
    return _nextItems = _nextItems.then((_) => _guard('showNextItems',
        () => initialize().then((_) => _replaceNextItems(plan))));
  }

  static Future<void> _replaceNextItems(List<NextItemNotice> plan) async {
    final now = DateTime.now();
    final showsNow = plan.isNotEmpty && !plan.first.from.isAfter(now);
    // The notice on show is updated in place, which does not flicker.
    await _cancelWhere(
        (id) => _isNextItem(id) && !(showsNow && id == _nextItemBase));
    for (final (i, notice) in plan.indexed) {
      final from = i == 0 && showsNow ? now : notice.from;
      final lines = [
        if (notice.item.location.isNotEmpty) notice.item.location,
        if (notice.then case final then?) then.asNext,
      ];
      final details = NotificationDetails(
          android: AndroidNotificationDetails(
        'next_item',
        'Next on your schedule',
        channelDescription:
            'Stays in the notification bar during the tournament',
        importance: Importance.low,
        priority: Priority.low,
        ongoing: true,
        autoCancel: false,
        onlyAlertOnce: true,
        showWhen: false,
        visibility: NotificationVisibility.private,
        timeoutAfter: notice.until.difference(from).inMilliseconds,
        styleInformation: BigTextStyleInformation(lines.join('\n')),
      ));
      final body = lines.firstOrNull;
      final payload = notice.item.url ?? '/app/';
      final id = _nextItemBase + (showsNow ? i : i + 1);
      if (i == 0 && showsNow) {
        await _plugin.show(id, notice.item.headline, body, details,
            payload: payload);
      } else {
        await _plugin.zonedSchedule(id, notice.item.headline, body,
            tz.TZDateTime.from(from, tz.UTC), details,
            payload: payload,
            androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle);
      }
    }
  }

  /// Game-clock alerts; at 0 s the text reads match-over in the final period.
  static Future<void> scheduleGameAlerts(
          int remainingSeconds, Set<int> thresholds,
          {bool isFinalPeriod = false}) =>
      _scheduleAll(
        base: 10000,
        title: 'Game Timer',
        remaining: remainingSeconds,
        thresholds: thresholds,
        channel: _gameChannel,
        atZero: isFinalPeriod
            ? 'Full time — match over'
            : 'Time is up! Open the app to start the next timer',
      );

  static Future<void> scheduleBreakAlerts(
          int remainingSeconds, Set<int> thresholds) =>
      _scheduleAll(
        base: 30000,
        title: 'Break Timer',
        remaining: remainingSeconds,
        thresholds: thresholds,
        channel: _gameChannel,
        atZero: 'Time is up! Open the app to start the second half timer',
      );

  static Future<void> scheduleDamageAlerts(int moduleId, String moduleName,
          int penaltySeconds, Set<int> thresholds) =>
      _scheduleAll(
        base: 20000 + moduleId * 100,
        title: 'Damage Timer – $moduleName',
        remaining: penaltySeconds,
        thresholds: thresholds,
        channel: _damageChannel,
        atZero: 'Penalty time is up!',
      );

  static Future<void> _scheduleAll({
    required int base,
    required String title,
    required int remaining,
    required Set<int> thresholds,
    required AndroidNotificationDetails channel,
    required String atZero,
  }) {
    final now = DateTime.now();
    return _timerAlerts = _timerAlerts.then((_) async {
      for (final threshold in thresholds) {
        final delay = remaining - threshold;
        if (delay <= 0) continue;
        await _guard(
            'schedule',
            () => _plugin.zonedSchedule(
                  base + threshold,
                  title,
                  threshold == 0 ? atZero : '$threshold seconds remaining',
                  tz.TZDateTime.from(
                      now.add(Duration(seconds: delay)), tz.local),
                  NotificationDetails(android: channel, iOS: _iosDetails),
                  androidScheduleMode:
                      AndroidScheduleMode.inexactAllowWhileIdle,
                ));
      }
    });
  }

  static Future<void> _guard(String what, Future<void> Function() body) async {
    if (kIsWeb) return;
    try {
      await body();
    } catch (e) {
      debugPrint('NotificationService: $what failed: $e');
    }
  }
}
