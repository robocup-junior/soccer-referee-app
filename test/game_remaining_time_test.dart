// Tests for the manual remaining-time correction added for issue #21.
//
// parseMmSs is a top-level pure function, so it uses plain test(). The
// setRemainingTime cases use testWidgets (like the app smoke test): the Game
// constructor stands up the wakelock/notification/MQTT/bridge services, whose
// platform-channel calls reject asynchronously in the headless test VM. The
// widget test binding tolerates those pending platform replies; a bare test()
// reports them as "pending async work" and fails after completion.

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/utils/format.dart';

void main() {
  group('parseMmSs', () {
    test('parses mm:ss', () {
      expect(parseMmSs('02:03'), 123);
      expect(parseMmSs('10:00'), 600);
      expect(parseMmSs('0:30'), 30);
    });

    test('parses plain seconds', () {
      expect(parseMmSs('123'), 123);
    });

    test('rejects more than 59 seconds after the colon', () {
      expect(parseMmSs('5:59'), 359);
      expect(parseMmSs('5:60'), isNull);
      expect(parseMmSs('5:99'), isNull);
    });

    test('rejects negative times', () {
      expect(parseMmSs('-1:00'), isNull);
      expect(parseMmSs('1:-30'), isNull);
      expect(parseMmSs('-30'), isNull);
    });

    test('rejects malformed input', () {
      expect(parseMmSs(''), isNull);
      expect(parseMmSs('   '), isNull);
      expect(parseMmSs('1:2:3'), isNull);
      expect(parseMmSs(':30'), isNull);
      expect(parseMmSs('1:'), isNull);
      expect(parseMmSs('ab:cd'), isNull);
      expect(parseMmSs('abc'), isNull);
    });
  });

  group('Game.setRemainingTime', () {
    Game makeGame() {
      final game = Game();
      game.periodTime = 600;
      game.halfTimeDuration = 300;
      return game;
    }

    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    testWidgets('floors at 1 second (never parks an active half at 0:00)',
        (tester) async {
      final game = makeGame();
      await tester.pump();
      game.setRemainingTime(0);
      expect(game.remainingTime, 1);
      game.setRemainingTime(-10);
      expect(game.remainingTime, 1);
    });

    testWidgets('listeners see the corrected time', (tester) async {
      final game = makeGame();
      await tester.pump();
      int? shown;
      game.addListener(() => shown = game.remainingTime);
      game.setRemainingTime(42);
      expect(shown, 42);
    });

    testWidgets('clamps above periodTime to periodTime', (tester) async {
      final game = makeGame();
      await tester.pump();
      game.currentStage = MatchStage.firstHalf;
      game.setRemainingTime(9999);
      expect(game.remainingTime, 600);
    });
  });
}
