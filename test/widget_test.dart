// Smoke test: builds the full app under the test binding and asserts the Home
// screen renders. This exercises the Game constructor — which registers a
// WidgetsBindingObserver and stands up the notification/vibration/wakelock/
// bridge services — so the app startup path stays covered by `flutter test`.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:rcj_scoreboard/main.dart';
import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/screens/home.dart';
import 'package:rcj_scoreboard/screens/schedule_screen.dart';
import 'package:rcj_scoreboard/services/account_service.dart';

void main() {
  testWidgets('App builds and shows the Home screen',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});

    // The app is portrait-only; use a phone-shaped surface so the Home layout
    // lays out without spurious overflow on the default 800x600 test window.
    await tester.binding.setSurfaceSize(const Size(480, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final game = Game();
    await tester.pumpWidget(MyApp(game: game));
    await tester.pump();

    expect(find.byType(Home), findsOneWidget);
  });

  testWidgets('A tapped notification opens the schedule once, also over it',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(480, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MyApp(game: Game()));
    await tester.pump();
    final account = tester.element(find.byType(Home)).read<AccountService>();

    for (final path in ['/a/', '/b/']) {
      account.openPath.value = path;
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(ScheduleScreen, skipOffstage: false), findsOneWidget);
    }
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(ScheduleScreen, skipOffstage: false), findsNothing);
  });

  testWidgets('The first start deletes the MQTT settings of older versions',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'mqtt_server': 'broker.example',
      'mqtt_username': 'referee',
      'mqtt_password': 'secret',
      'mqtt_topic': 'field-1',
      'mqtt_port': 8883,
      'mqtt_enabled': true,
      'mqtt_secure_connection': true,
      'penalty_time_example': 45,
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    await tester.pumpWidget(MyApp(game: Game()));
    await tester.pump(const Duration(seconds: 1));

    await prefs.reload();
    expect(prefs.getKeys().where((k) => k.startsWith('mqtt_')), isEmpty);
    expect(prefs.getInt('penalty_time_example'), 45);
  });

  testWidgets(
      'Exit question: Exit on the left closes, Return on the right '
      'stays', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(480, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var closed = 0;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') closed++;
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(MyApp(game: Game()));
    await tester.pump();

    final exit = find.widgetWithText(ElevatedButton, 'Exit');
    final back = find.widgetWithText(ElevatedButton, 'Return');
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    await tester.binding.handlePopRoute();
    await settle();
    expect(tester.getCenter(exit).dx, lessThan(tester.getCenter(back).dx));

    await tester.tap(back);
    await settle();
    expect(back, findsNothing);
    expect(closed, 0);

    await tester.binding.handlePopRoute();
    await settle();
    await tester.tap(exit);
    await settle();
    expect(closed, 1);
  });
}
