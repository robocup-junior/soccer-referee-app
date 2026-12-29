// GamePrompts.uninstall must clear exactly the callbacks its install() set.
// Each evaluation of a method tear-off is a new object, so an identical()
// guard never matched and left a disposed Home's context on Game (PR #101).

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/models/scoreboard_result.dart';
import 'package:rcj_scoreboard/services/match_state_store.dart';
import 'package:rcj_scoreboard/widgets/game_prompts.dart';

void main() {
  Future<(Game, BuildContext)> setUp(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final game = Game();
    late BuildContext context;
    await tester.pumpWidget(Builder(builder: (c) {
      context = c;
      return const SizedBox();
    }));
    await tester.pump();
    return (game, context);
  }

  testWidgets('uninstall clears every callback install set', (tester) async {
    final (game, context) = await setUp(tester);
    final prompts = GamePrompts(game, context)..install();
    expect(game.onRequestSwitchTeamOrderDialog, isNotNull);

    prompts.uninstall();

    expect(game.onRequestSwitchTeamOrderDialog, isNull);
    expect(game.onRequestResumeMatch, isNull);
    expect(game.onRequestConfirmScoreboardMatch, isNull);
    expect(game.onRequestReviewScoreboardResult, isNull);
    game.dispose();
  });

  testWidgets('a confirmed switch never loads the match of another server',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final game = Game();
    addTearDown(game.dispose);
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const SizedBox();
    })));
    final service = game.scoreboardResultService;
    GamePrompts(game, context).install();

    // The same fixture on two servers, for example a copy of the database.
    Future<void> link(String server) async {
      service.debugApplyPendingMatchConfig(
          ScoreboardMatchConfig.fromJson(const {
            'match_code': 'M1',
            'home_team': 'Blue',
            'away_team': 'Red',
            'tournament_name': 'Worlds',
          }),
          token: 'token',
          baseUri: Uri.parse(server));
      await tester.pumpAndSettle();
    }

    await link('http://192.168.1.20:8017');
    expect(find.text('Switch server?'), findsOneWidget);
    expect(find.textContaining('to the server http://192.168.1.20:8017'),
        findsOneWidget);
    expect(find.text('Tournament: Worlds'), findsOneWidget);
    expect(find.textContaining('not encrypted'), findsOneWidget);
    await link('https://other.example');

    await tester.tap(find.text('Switch'));
    await tester.pumpAndSettle();
    expect(service.matchConfig, isNull);
    expect(find.textContaining('to the server https://other.example'),
        findsOneWidget);

    await tester.tap(find.text('Switch'));
    await tester.pumpAndSettle();
    expect(service.baseUri, Uri.parse('https://other.example'));
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('the name of a tournament cannot hide the address of its server',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final game = Game();
    addTearDown(game.dispose);
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      GamePrompts(game, c).install();
      return const SizedBox();
    })));
    game.scoreboardResultService.debugApplyPendingMatchConfig(
        ScoreboardMatchConfig.fromJson({
          'match_code': 'M1',
          'home_team': 'Blue',
          'away_team': 'Red',
          'tournament_name':
              'Worlds on scoreboard.junior.robocup.org.${'\n\u202e' * 60}x',
        }),
        token: 'token',
        baseUri: Uri.parse('http://evil.example'));
    await tester.pumpAndSettle();

    final name = find.textContaining('Tournament: Worlds');
    expect(tester.widget<Text>(name).data,
        'Tournament: Worlds on scoreboard.junior.robocup.org. x');
    final top = tester.getTopLeft(name).dy;
    for (final text in ['evil.example', 'not the official', 'not encrypted']) {
      expect(tester.getTopLeft(find.textContaining(text)).dy, lessThan(top));
    }
  });

  testWidgets(
      'a link during Resume waits for the answer, then offers to continue the '
      'match of the other phone', (tester) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({
      'match_state_snapshot': jsonEncode(MatchSnapshot(
        stage: 'firstHalf',
        remainingTime: 500,
        isTimeRunning: true,
        inGame: true,
        timerButtonText: 'STOP',
        savedAtMs: now - 700000,
        clockStartedAtMs: now - 800200,
        clockStartRemaining: 600,
        teams: const [
          TeamSnapshot(id: 'A', name: 'Reds', score: 4),
          TeamSnapshot(id: 'B', name: 'Blues', score: 3),
        ],
        modules: const [],
      ).toJson())
    });
    final game = Game();
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      GamePrompts(game, c).install();
      return const SizedBox();
    })));
    await tester.pumpAndSettle();
    expect(find.textContaining('Reds 4 – 3 Blues'), findsOneWidget);
    expect(find.textContaining('half-time, 01:40 left, clock running'),
        findsOneWidget);
    expect(find.textContaining('Saved 11 min ago'), findsOneWidget);

    game.scoreboardResultService.debugApplyPendingMatchConfig(
        ScoreboardMatchConfig.fromJson(const {
          'match_code': 'M1',
          'home_team': 'Blue',
          'away_team': 'Red',
          'live_events': 1,
          'live': {
            'key': 'other',
            'run': 'run-1',
            'seq': 7,
            'stage': 'first_half',
            'game_ms': 200000,
            'remaining_ms': 400000,
            'running': true,
            'home': 2,
            'away': 1,
            'age_ms': 10200,
            'last_seen_ms': 3000,
            'robots_out': <Object>[],
          },
        }),
        token: 'token',
        baseUri: Uri.parse('https://other.example'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.tap(find.text('Resume'));
    await tester.pumpAndSettle();
    expect(find.text('Did the match go on?'), findsOneWidget);
    expect(find.textContaining('1st half, 08:20 left, clock stopped'),
        findsOneWidget);
    await tester.tap(find.text('No'));
    await tester.pumpAndSettle();
    expect((game.remainingTime, game.isTimeRunning), (500, false));

    expect(find.text('Switch server?'), findsOneWidget);
    await tester.tap(find.text('Switch'));
    await tester.pumpAndSettle();
    expect(find.text('Continue match in progress?'), findsOneWidget);
    expect(find.textContaining('Blue 2 – 1 Red'), findsOneWidget);
    expect(find.textContaining('1st half, 06:30 left, clock running'),
        findsOneWidget);
    expect(find.textContaining('It may still be in use'), findsOneWidget);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect((game.getScore('A'), game.getScore('B')), (2, 1));
    expect(game.remainingTime, inInclusiveRange(380, 390));
    expect(game.isTimeRunning, isTrue);
    expect(find.byType(AlertDialog), findsNothing);
    game.stopTimer();
    game.dispose();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('uninstall keeps a callback a newer owner installed',
      (tester) async {
    final (game, context) = await setUp(tester);
    final stale = GamePrompts(game, context)..install();
    final fresh = GamePrompts(game, context)..install();

    stale.uninstall();

    expect(game.onRequestSwitchTeamOrderDialog, isNotNull,
        reason: "the old Home must not clear the new Home's callbacks");
    fresh.uninstall();
    expect(game.onRequestSwitchTeamOrderDialog, isNull);
    game.dispose();
  });
}
