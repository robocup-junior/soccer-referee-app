import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart'
    show RemoteMessage, RemoteNotification;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rcj_scoreboard/models/calendar_item.dart';
import 'package:rcj_scoreboard/screens/schedule_screen.dart';
import 'package:rcj_scoreboard/services/account_service.dart';
import 'package:rcj_scoreboard/services/notification_service.dart';
import 'package:rcj_scoreboard/services/push_service.dart';
import 'package:rcj_scoreboard/services/referee_link.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'push_keys.dart';

/// Decrypting takes real time in another isolate.
Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 500 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _NoStorage extends Fake implements FlutterSecureStorage {
  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw PlatformException(code: 'no storage');
}

class _FakePush extends PushService {
  int stops = 0;
  late ValueChanged<PushMessage> arrive;
  late ValueChanged<String> renew;

  @override
  Future<String?> start(PushConfig config,
      {required onToken,
      required onMessage,
      required onOpenPath,
      required onBackground}) async {
    arrive = onMessage;
    renew = onToken;
    return 'fcm-${config.projectId}';
  }

  @override
  Future<void> showWhileOpen(bool show) async {}

  @override
  Future<void> stop() async => stops++;
}

AccountSession _session(String? user, {bool push = true}) =>
    AccountSession.tryParse({
      'signed_in': user != null,
      'user_key': user,
      'csrf_token': 'csrf',
      'push': push
          ? {
              for (final platform in ['android', 'ios'])
                platform: {
                  'api_key': 'k',
                  'app_id': 'a',
                  'project_id': 'p',
                  'sender_id': 's'
                }
            }
          : null,
    })!;

CalendarItem _item(String title, DateTime start, {DateTime? end}) =>
    CalendarItem(title: title, location: 'T1', start: start, end: end);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('links on the scoreboard page', () {
    final server = Uri.parse('https://test.example.org');

    test('are sorted by where they lead', () {
      PageLink of(String url) => classifyLink(Uri.parse(url), server);
      expect(of('https://test.example.org/soccer/my/'), PageLink.stay);
      expect(of('https://test.example.org/r/abc.def/'), PageLink.match);
      expect(of('https://test.example.org/r/abc.def/more/'), PageLink.stay);
      expect(of('https://test.example.org:444/app/'), PageLink.outside);
      expect(of('http://test.example.org/app/'), PageLink.outside);
      expect(of('https://test.example.org.evil.org/r/a/'), PageLink.outside);
      expect(of('rcjrefmate://r/abc'), PageLink.match);
      expect(of('mailto:a@example.org'), PageLink.outside);
      expect(of('javascript:alert(1)'), PageLink.ignore);
      expect(of('intent://x#Intent;end'), PageLink.ignore);
      expect(of('https://test.example.org/a/%zz'), PageLink.stay);
    });

    test('a match link keeps its token and its server', () {
      final link = parseRefereeLink(
          matchLinkFor(
              Uri.parse('https://test.example.org/r/a_b-c.D9/'), server),
          defaultBase: AccountService.officialServer)!;
      expect(link.token, 'a_b-c.D9');
      expect(link.baseUri.origin, server.origin);
    });
  });

  test('only https servers without a login are accepted', () {
    expect(AccountService.parseServer(' test.example.org/app/?x=1'),
        Uri.parse('https://test.example.org'));
    expect(AccountService.parseServer('https://h.org:8443/')?.authority,
        'h.org:8443');
    for (final bad in ['', 'http://h.org', 'https://u:p@h.org', 'https://']) {
      expect(AccountService.parseServer(bad), isNull, reason: bad);
    }
  });

  group('next item plan', () {
    final now = DateTime.utc(2027, 5, 1, 9);
    DateTime at(int hour, [int minute = 0]) =>
        DateTime.utc(2027, 5, 1, hour, minute);

    test('moves on ten minutes after the start or at an earlier end', () {
      final plan = planNextItems([
        _item('C', at(12)),
        _item('A', at(10)),
        _item('B', at(11), end: at(11, 5)),
      ], now);
      expect(plan.map((n) => n.item.title), ['A', 'B', 'C']);
      expect(plan[0].from, now);
      expect(plan[0].until, at(10, 10));
      expect(plan[0].then?.title, 'B');
      expect(plan[1].from, at(10, 10));
      expect(plan[1].until, at(11, 5));
      expect(plan[2].then, isNull);
    });

    test('drops what is over and waits until a day before', () {
      final plan = planNextItems([
        _item('over', at(8, 50)),
        _item('running', at(8, 55)),
        _item('later', DateTime.utc(2027, 5, 4, 10)),
      ], now);
      expect(plan.map((n) => n.item.title), ['running', 'later']);
      expect(plan[1].from, DateTime.utc(2027, 5, 3, 10));
    });

    test('names the next item only within the same week', () {
      List<String?> next(int day) => [
            for (final n in planNextItems(
                [_item('A', at(10)), _item('B', DateTime.utc(2027, 5, day))],
                now))
              n.then?.title
          ];
      expect(next(6), ['B', null]);
      expect(next(8), [null, null]);
    });

    test('names the second of two items at the same time', () {
      final plan = planNextItems([_item('A', at(10)), _item('B', at(10))], now);
      expect(plan.single.then?.title, 'B');
    });
  });

  group('phone token', () {
    late List<http.Request> requests;
    late int status;
    late int patchStatus;
    late bool offline;
    late _FakePush push;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      requests = [];
      status = 200;
      patchStatus = 204;
      offline = false;
      push = _FakePush();
    });

    Future<AccountService> account() async {
      final account = AccountService(
        push: push,
        client: MockClient((r) async {
          if (offline) throw http.ClientException('offline');
          requests.add(r);
          return http.Response(jsonEncode({'items': []}),
              r.method == 'PATCH' ? patchStatus : status);
        }),
      );
      await account.ready;
      return account;
    }

    Future<AccountService> turnedOn() async {
      final a = await account();
      await a.sessionSeen(_session('u1'));
      await a.turnOn(_session('u1'), 'token-1');
      return a;
    }

    test('turning on sends the push token and survives a restart', () async {
      await turnedOn();
      final patch = requests.firstWhere((r) => r.method == 'PATCH');
      expect(patch.url.path, '/api/v1/app/device/');
      expect(patch.headers['Authorization'], 'Bearer token-1');
      final body = jsonDecode(patch.body) as Map<String, Object?>;
      expect(body['push_token'], 'fcm-p');
      final sent = body['encryption'] as Map<String, Object?>;
      final key = base64Url.decode(base64Url.normalize('${sent['key']}'));
      expect((key.length, key.first), (65, 4));
      expect(base64Url.decode(base64Url.normalize('${sent['secret']}')),
          hasLength(16));
      expect('${sent['key']}${sent['secret']}', isNot(contains('=')));

      // A new push address keeps the keys: messages on their way stay readable.
      requests.clear();
      push.renew('fcm-new');
      await _until(() => requests.isNotEmpty);
      expect(jsonDecode(requests.single.body),
          {'push_token': 'fcm-new', 'encryption': sent});
      final again = await account();
      expect(again.notificationsOn, isTrue);
      expect(again.hasPush, isTrue);
    });

    test('without secure storage the push address goes out alone', () async {
      final a = AccountService(
          push: push,
          storage: _NoStorage(),
          client: MockClient((r) async {
            requests.add(r);
            return http.Response('', 204);
          }));
      await a.sessionSeen(_session('u1'));
      await a.turnOn(_session('u1'), 'token-1');
      final patch = requests.firstWhere((r) => r.method == 'PATCH');
      expect(jsonDecode(patch.body), {'push_token': 'fcm-p'});
      expect(a.pushFailed, isFalse);
    });

    test('turning off deletes the keys and the next person gets others',
        () async {
      const storage = FlutterSecureStorage();
      Object? sent() => jsonDecode(
          requests.lastWhere((r) => r.method == 'PATCH').body)['encryption'];
      final a = await turnedOn();
      final first = sent();
      expect(await storage.read(key: 'account_push_keys'), isNotNull);
      await a.turnOff();
      expect(await storage.readAll(), isNot(contains('account_push_keys')));
      await a.turnOn(_session('u2'), 'token-2');
      expect(sent(), isNot(first));
    });

    test('keys still being made when it is turned off do not stay', () async {
      final a = await account();
      await a.sessionSeen(_session('u1'));
      final on = a.turnOn(_session('u1'), 'token-1');
      await pumpEventQueue();
      await a.turnOff();
      await on;
      expect(await const FlutterSecureStorage().readAll(),
          isNot(contains('account_push_keys')));
      expect(requests.where((r) => r.method == 'PATCH'), isEmpty);
    });

    test('a push address the scoreboard refused is offered again', () async {
      patchStatus = 503;
      final a = await turnedOn();
      expect(a.pushFailed, isTrue);
      patchStatus = 204;
      await a.refresh();
      expect(a.pushFailed, isFalse);
      requests.clear();
      await a.refresh();
      expect(requests.map((r) => r.method), ['GET']);

      offline = true;
      push.renew('fcm-new');
      await pumpEventQueue();
      expect(a.pushFailed, isTrue);
    });

    test('a path leads only to pages of the scoreboard', () async {
      final a = await account();
      final own = AccountService.officialServer;
      expect(a.pageUri('/soccer/my/?day=1'), own.resolve('/soccer/my/?day=1'));
      for (final path in [
        r'/\evil.example/login',
        '//evil.example/',
        'https://evil.example/',
        'http://${own.host}/',
        'javascript:alert(1)',
        'https://[',
      ]) {
        expect(a.pageUri(path), own.resolve('/app/'), reason: path);
      }
    });

    test('everybody on this phone is asked once', () async {
      final a = await account();
      await a.asked(_session('u1'));
      await a.asked(_session('u2'));
      final again = await account();
      expect([
        for (final user in ['u1', 'u2', 'u3']) again.shouldAsk(_session(user))
      ], [
        false,
        false,
        true
      ]);
    });

    test('an iPhone is not asked when the scoreboard has no push', () async {
      final a = await account();
      final session = _session('u1', push: false);
      expect(a.shouldAsk(session), isTrue);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      expect(a.shouldAsk(session), isFalse);
      debugDefaultTargetPlatformOverride = null;
    });

    test('a token counts as ended only when the scoreboard says so', () async {
      final a = await turnedOn();
      status = 404;
      await a.turnOff();
      status = 204;
      requests.clear();
      await a.refresh();
      expect(requests.map((r) => r.method), ['DELETE']);
    });

    test('turning off without internet ends the token later', () async {
      final a = await turnedOn();
      offline = true;
      await a.turnOff();
      expect(a.notificationsOn, isFalse);
      expect(push.stops, 1);
      offline = false;
      requests.clear();
      status = 204;
      final again = await account();
      expect(again.notificationsOn, isFalse);
      await again.refresh();
      await again.refresh();
      expect(requests.map((r) => '${r.method} ${r.headers['Authorization']}'),
          ['DELETE Bearer token-1']);
    });

    test('an expired sign-in keeps it, a sign-out elsewhere ends it', () async {
      final a = await turnedOn();
      await a.sessionSeen(_session(null));
      expect(a.notificationsOn, isTrue);
      status = 401;
      await a.sessionSeen(_session(null));
      expect(a.notificationsOn, isFalse);
    });

    test('a late refusal in the background spares the next person', () async {
      await turnedOn();
      final background = await account();
      final app = await account();
      await app.turnOff();
      await app.turnOn(_session('u2'), 'token-2');
      status = 401;
      await background.refreshCalendar();
      status = 204;
      final again = await account();
      expect(again.notificationsOn, isTrue);
      expect(await const FlutterSecureStorage().readAll(),
          contains('account_push_keys'));
    });

    test('another person does not inherit it', () async {
      final a = await turnedOn();
      requests.clear();
      status = 204;
      await a.sessionSeen(_session('u2'));
      expect(a.notificationsOn, isFalse);
      expect(a.shouldAsk(_session('u2')), isTrue);
      expect(requests.single.method, 'DELETE');
    });

    test('another server gets no token of the first', () async {
      final a = await turnedOn();
      requests.clear();
      status = 204;
      await a.setServer(Uri.parse('https://test.example.org'));
      expect(requests.single.url.host, AccountService.officialServer.host);
      expect(a.notificationsOn, isFalse);
      expect(a.server.host, 'test.example.org');
    });

    test('a scoreboard without push still gives the calendar', () async {
      final a = await account();
      await a.sessionSeen(_session('u1', push: false));
      await a.turnOn(_session('u1', push: false), 'token-1');
      expect(a.hasPush, isFalse);
      expect(requests.map((r) => r.url.path), ['/api/v1/app/calendar/']);
    });
  });

  test('an iPhone keeps a message that arrives while the clock runs', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    IOSFlutterLocalNotificationsPlugin.registerWith();
    final shown = <Map<Object?, Object?>>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dexterous.com/flutter/local_notifications'),
            (call) async {
      if (call.method == 'show') shown.add(call.arguments as Map);
      return call.method == 'initialize' ? true : null;
    });
    final push = _FakePush();
    final account = AccountService(
        push: push, client: MockClient((_) async => http.Response('', 204)));
    await account.sessionSeen(_session('u1'));
    await account.turnOn(_session('u1'), 'token');
    await storeTestKeys();
    final message = (
      title: 'News from the scoreboard',
      body: 'Open the app to read it.',
      path: '/app/',
      encrypted: serverMessage,
    );
    push.arrive(message);
    await pumpEventQueue();
    expect(shown, isEmpty);
    account.matchRunning = true;
    push.arrive(message);
    await _until(() => shown.isNotEmpty);
    expect((shown.single['title'], shown.single['payload']),
        (serverText.title, serverText.path));
    final ios = shown.single['platformSpecifics'] as Map;
    expect((ios['presentList'], ios['presentBanner'], ios['presentSound']),
        (true, false, false));
    debugDefaultTargetPlatformOverride = null;
  });

  group('notifications on Android', () {
    const channel = MethodChannel('dexterous.com/flutter/local_notifications');
    late List<MethodCall> calls;
    late List<int> pending;
    var active = <Map<String, Object?>>[];

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      calls = [];
      pending = [10000, 20130, 30000, 50000, 50003, 60001];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'initialize' => true,
          'pendingNotificationRequests' => [
              for (final id in pending) {'id': id}
            ],
          'getActiveNotifications' => active,
          _ => null,
        };
      });
    });
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    List<int> ids(String method) => [
          for (final c in calls)
            if (c.method == method) (c.arguments as Map)['id'] as int
        ];

    test('coming back to the app removes the timer alerts only', () async {
      await NotificationService.cancelTimerAlerts();
      expect(ids('cancel'), [10000, 20130, 30000]);
      debugDefaultTargetPlatformOverride = null;
    });

    test('signing out removes the messages for that person', () async {
      active = [
        {'id': 0, 'channelId': 'scoreboard', 'tag': 'FCM-Notification:1'},
        {'id': 60001, 'channelId': 'scoreboard'},
        {'id': 50000, 'channelId': 'next_item'},
      ];
      await NotificationService.cancelMessages();
      expect([
        for (final c in calls)
          if (c.method == 'cancel')
            ((c.arguments as Map)['id'], (c.arguments as Map)['tag'])
      ], [
        (0, 'FCM-Notification:1'),
        (60001, null)
      ]);
      active = [];
      debugDefaultTargetPlatformOverride = null;
    });

    List<(Object?, Object?, Object?)> shown() => [
          for (final c in calls)
            if (c.method == 'show')
              if (c.arguments case final Map<Object?, Object?> show)
                (show['title'], show['body'], show['payload'])
        ];
    final real = (serverText.title, serverText.body, serverText.path);
    const neutral =
        ('News from the scoreboard', 'Open the app to read it.', '/app/');

    test('an open app shows the decrypted message, quietly in a match',
        () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final push = _FakePush();
      final account = AccountService(
          push: push, client: MockClient((_) async => http.Response('', 204)));
      await account.sessionSeen(_session('u1'));
      await account.turnOn(_session('u1'), 'token');
      await storeTestKeys();
      PushMessage message(String encrypted) =>
          (title: null, body: null, path: '/app/', encrypted: encrypted);
      push.arrive(message(serverMessage));
      await _until(() => shown().isNotEmpty);
      account.matchRunning = true;
      push.arrive(message('broken'));
      await _until(() => shown().length > 1);
      expect(shown(), [real, neutral]);
      expect([
        for (final c in calls)
          if (c.method == 'show')
            ((c.arguments as Map)['platformSpecifics'] as Map)['silent']
      ], [
        false,
        true
      ]);
      debugDefaultTargetPlatformOverride = null;
    });

    group('without the app', () {
      Future<void> receive(Map<String, String> data) =>
          receiveInBackground(RemoteMessage(data: {'path': '/app/', ...data}));

      setUp(() async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({
          'account_device': jsonEncode({
            'server': 'https://test.example.org',
            'user_key': 'u1',
            'token': 'token'
          }),
        });
        await storeTestKeys();
      });

      test('a message is decrypted, each in its own notification', () async {
        await receive({'encrypted': serverMessage});
        await receive({'encrypted': serverMessage});
        expect(shown(), [real, real]);
        expect(ids('show').toSet(), hasLength(2));
        debugDefaultTargetPlatformOverride = null;
      });

      test('one that cannot be decrypted still says that there is news',
          () async {
        await const FlutterSecureStorage().delete(key: 'account_push_keys');
        await receive({'encrypted': serverMessage});
        expect(shown(), [neutral]);
        debugDefaultTargetPlatformOverride = null;
      });

      test('one the system has shown is not shown twice', () async {
        await receiveInBackground(const RemoteMessage(
            notification: RemoteNotification(
                title: 'News from the scoreboard',
                body: 'Open the app to read it.'),
            data: {'path': '/app/'}));
        expect(shown(), isEmpty);
        debugDefaultTargetPlatformOverride = null;
      });

      test('one that comes after turning off is not shown', () async {
        await const FlutterSecureStorage().delete(key: 'account_device');
        await receive({'encrypted': serverMessage});
        expect(shown(), isEmpty);
        debugDefaultTargetPlatformOverride = null;
      });
    });

    test('the item on show is updated and the others are planned', () async {
      final now = DateTime.now();
      await NotificationService.showNextItems(planNextItems([
        _item('A', now.add(const Duration(hours: 1))),
        _item('B', now.add(const Duration(hours: 2))),
      ], now));
      expect(ids('cancel'), [50003]);
      expect(ids('show'), [50000]);
      expect(ids('zonedSchedule'), [50001]);
      final shown = calls.firstWhere((c) => c.method == 'show').arguments
          as Map<Object?, Object?>;
      final android = shown['platformSpecifics'] as Map<Object?, Object?>;
      expect(android['ongoing'], isTrue);
      expect(android['timeoutAfter'], closeTo(70 * 60000, 5000));
      expect(shown['body'], 'T1');
      expect((android['styleInformation'] as Map)['bigText'],
          matches(RegExp(r'^T1\nThen .*B')));
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
