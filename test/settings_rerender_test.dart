// Regression tests for the stateless Settings screen (PR #101 review): every
// control must redraw after the user changes it, and a rebuild while typing
// must not reset a masked address field.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/screens/settings.dart';
import 'package:rcj_scoreboard/services/mqtt.dart';
import 'package:rcj_scoreboard/utils/ble_address.dart';
import 'package:rcj_scoreboard/widgets/settings_widgets.dart';

Finder _fieldTitled(String title) => find.descendant(
    of: find.ancestor(
        of: find.text(title), matching: find.byType(SettingInputField)),
    matching: find.byType(TextField));

void main() {
  testWidgets(
      'a masked field keeps its text when the parent rebuilds on every '
      'keystroke with a fresh formatter', (tester) async {
    var stored = '';
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => SettingInputField(
            title: 'Bridge MAC',
            initialValue: stored,
            // A new formatter per build, exactly as SettingsScreen passes it.
            inputFormatters: [buildBleAddressMask()],
            onChanged: (v) => setState(() => stored = v),
          ),
        ),
      ),
    ));

    final field = find.byType(TextField);
    for (final ch in 'AABBCCDDEEFF'.split('')) {
      final current = tester.widget<TextField>(field).controller!.text;
      await tester.enterText(field, current + ch);
      await tester.pump();
    }

    expect(
        tester.widget<TextField>(field).controller!.text, 'AA:BB:CC:DD:EE:FF');
    expect(stored, 'AA:BB:CC:DD:EE:FF');
  });

  testWidgets(
      'an emptied field stays empty while the clock runs, and a value set '
      'elsewhere still shows', (tester) async {
    SharedPreferences.setMockInitialValues({'mqtt_enabled': false});
    final game = Game();
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(game: game)));
    await tester.pump();
    game.toggleTimer();
    Future<void> tick() => tester.pump(const Duration(milliseconds: 1100));

    // The data URL refuses '', so the app still holds the last character.
    final field = _fieldTitled('Data URL');
    String text() => tester.widget<TextField>(field).controller!.text;

    await tester.enterText(field, 'ht');
    await tick();
    await tester.enterText(field, 'h');
    await tester.enterText(field, '');
    // The clock may only tick after the referee has left the field.
    FocusManager.instance.primaryFocus!.unfocus();
    await tick();
    expect(text(), '');

    game.matchDataService.matchesUrl = 'https://example.org';
    await tick();
    expect(text(), 'https://example.org');

    // Also when it is a value the referee has just typed past.
    await tester.enterText(field, 'http://a');
    await tester.enterText(field, 'http://ab');
    game.matchDataService.matchesUrl = 'http://a';
    await tick();
    expect(text(), 'http://a');

    game.stopTimer();
    await tester.pumpWidget(const SizedBox());
    game.dispose();
  });

  testWidgets('Load with an emptied match ID loads nothing and says so',
      (tester) async {
    SharedPreferences.setMockInitialValues({'mqtt_enabled': false});
    final game = Game();
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(game: game)));
    await tester.pump();
    final teamName = game.teams[0].name;

    final field = _fieldTitled('Match ID');
    for (final text in ['12', '1', '']) {
      await tester.enterText(field, text);
    }
    await http.runWithClient(
        () => tester.tap(find.widgetWithText(ElevatedButton, 'Load')),
        () => MockClient((_) async => http.Response(
            '{"matches": [{"number": 1, "pitch": "Field 1", '
            '"team1": {"name": "Wrong A"}, "team2": {"name": "Wrong B"}}]}',
            200)));
    await tester.pump();

    expect(game.teams[0].name, teamName);
    expect(find.text('Enter a match ID'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    game.dispose();
  });

  testWidgets('Game timing setters notify so their dropdowns redraw',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final game = Game();
    await tester.pump();
    var notifications = 0;
    game.addListener(() => notifications++);

    game.periodTime = 300; // not at full time: used to be silent
    game.halfTimeDuration = 120;
    game.numberOfPlayers = 2;
    game.penaltyTime = 60;

    expect(notifications, 4);
  });

  testWidgets('MQTT switch setters bump switchesChanged', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final mqtt = MqttService();
    await tester.pump();
    var bumps = 0;
    mqtt.switchesChanged.addListener(() => bumps++);

    mqtt.isEnabled = !mqtt.isEnabled;
    mqtt.secureConnection = !mqtt.secureConnection;

    expect(bumps, 2);
  });
}
