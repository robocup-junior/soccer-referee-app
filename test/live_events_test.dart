// Live events from match actions to the batches handed to the sender (#114).
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rcj_scoreboard/main.dart';
import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/models/live_event.dart';
import 'package:rcj_scoreboard/models/module.dart';
import 'package:rcj_scoreboard/models/scoreboard_result.dart';
import 'package:rcj_scoreboard/services/device_identity.dart';
import 'package:rcj_scoreboard/services/live_event_service.dart';
import 'package:rcj_scoreboard/services/live_sender.dart';
import 'package:rcj_scoreboard/utils/ble_address.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Identity implements DeviceIdentity {
  bool available = true;
  bool _loaded = false;

  @override
  String? get publicKey => _loaded ? 'key' : null;

  @override
  Future<bool> load() async => _loaded = _loaded || available;

  @override
  Future<String> sign(String payload) async => 'sig';
}

class _Sender implements LiveSender {
  @override
  final ValueNotifier<DateTime?> lastAckAt = ValueNotifier(null);

  @override
  void wake() {}

  @override
  void dispose() => lastAckAt.dispose();
}

class _CountingStore extends InMemorySharedPreferencesStore {
  _CountingStore() : super.empty();
  int bytes = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    bytes += '$value'.length;
    return super.setValue(valueType, key, value);
  }
}

typedef _Json = Map<String, dynamic>;

_Json _payload(LiveEvent event) => jsonDecode(event.payload!) as _Json;

LiveEventService _service([_Identity? identity]) => LiveEventService(
    identity: identity ?? _Identity(), createSender: (_) => _Sender());

/// Signed events of the next batch; accepts them unless [answer] is false.
List<_Json> _take(LiveEventService service, {bool answer = true}) {
  final batch = service.nextBatch();
  if (batch == null) return [];
  if (answer) {
    service.applyResults(batch.runId, [
      for (final e in batch.events)
        LiveEventResult(id: e.id, status: 'accepted')
    ]);
  }
  return batch.events.map(_payload).toList();
}

List<String> _types(List<_Json> events) =>
    [for (final e in events) e['type'] as String];

final _baseUri = Uri.parse('https://scores.example');

Map<String, dynamic> _config({int? liveEvents = 1, _Json? live}) => {
      'match_code': 'M1',
      'home_team': 'Home',
      'away_team': 'Away',
      'home_is_left': true,
      'venue': 'Field 1',
      'scheduled_start': null,
      'duration_seconds': 600,
      'timezone': 'Europe/Prague',
      'version': 1,
      'status': 'SCHEDULED',
      if (liveEvents != null) 'live_events': liveEvents,
      if (live != null) 'live': live,
    };

/// 3:20 into the 1st half, 2:1 for the home team, one robot out.
_Json _live([_Json changes = const {}]) => {
      'key': 'other',
      'run': 'run-1',
      'seq': 7,
      'stage': 'first_half',
      'game_ms': 200000,
      'remaining_ms': 400000,
      'running': true,
      'home': 2,
      'away': 1,
      'age_ms': 0,
      'last_seen_ms': 1000,
      'robots_out': [
        {'side': 'away', 'robot': 2, 'game_ms': 180000, 'penalty_ms': 60000}
      ],
      ...changes,
    };

Future<Game> _game(WidgetTester tester,
    {int? liveEvents = 1, bool disposeLater = true}) async {
  final game = Game(liveEvents: _service());
  if (disposeLater) addTearDown(game.dispose);
  await _settle(tester);
  game.scoreboardResultService.debugApplyMatchConfig(
      ScoreboardMatchConfig.fromJson(_config(liveEvents: liveEvents)),
      token: 'token',
      baseUri: _baseUri);
  await _settle(tester);
  return game;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump();
  }
}

void _record(LiveEventService service, String type,
        {String match = 'M1', String token = 'token', int gameMs = 0}) =>
    service.record(
      matchCode: match,
      baseUrl: '$_baseUri',
      token: token,
      type: type,
      at: DateTime.now(),
      state: LiveState(
          stage: 'first_half',
          gameMs: gameMs,
          remainingMs: 600000 - gameMs,
          running: true,
          home: 0,
          away: 0),
      data: type.startsWith('goal')
          ? {'side': 'home', if (type == 'goal') 'automatic': false}
          : const {},
    );

/// A goal entered [ms] after the first of a test.
void _goalAt(LiveEventService service, int ms,
        {String side = 'home', bool automatic = false}) =>
    service.record(
      matchCode: 'M1',
      baseUrl: '$_baseUri',
      token: 'token',
      type: 'goal',
      at: DateTime.utc(2026, 6, 30, 9).add(Duration(milliseconds: ms)),
      state: LiveState(
          stage: 'first_half',
          gameMs: ms ~/ 1000 * 1000,
          remainingMs: 600000,
          running: true,
          home: 0,
          away: 0),
      data: {'side': side, 'automatic': automatic},
    );

/// Milliseconds of the goals in each open pair.
List<(int, int)> _pairs(LiveEventService service) {
  int ms(LiveGoal g) =>
      g.at.difference(DateTime.utc(2026, 6, 30, 9)).inMilliseconds;
  return [for (final p in service.doubleGoals) (ms(p.first), ms(p.second))];
}

/// Store the match as linked, so that the next [Game] opens with it.
Future<void> _storeMatch() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString('scoreboard_match_config', jsonEncode(_config()));
  await prefs.setString('scoreboard_token', 'token');
  await prefs.setString('scoreboard_base_url', '$_baseUri');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues(
      {'notif_permission_requested': true}));

  group('LiveEventService', () {
    test('keeps events across a restart and sends older runs first', () async {
      final prefs = await SharedPreferences.getInstance();
      final before = _service()..attach(prefs);
      _record(before, 'clock_start');
      _record(before, 'clock_stop');
      before.endRun();
      _record(before, 'clock_start', match: 'M2');
      await pumpEventQueue();

      final after = _service()..attach(prefs);
      await pumpEventQueue();
      final first = _take(after);
      final second = _take(after);
      expect([for (final e in first) (e['match_code'], e['seq'])],
          [('M1', 1), ('M1', 2)]);
      expect(
          [for (final e in second) (e['match_code'], e['seq'])], [('M2', 1)]);
      expect(after.nextBatch(), isNull);
    });

    test('an answered event is gone for good, a refused one is not sent again',
        () async {
      final prefs = await SharedPreferences.getInstance();
      final before = _service()..attach(prefs);
      for (final type in ['clock_start', 'clock_stop', 'clock_start']) {
        _record(before, type);
      }
      await pumpEventQueue();
      final batch = before.nextBatch()!;
      before.applyResults(batch.runId, [
        LiveEventResult(id: batch.events[0].id, status: 'accepted'),
        LiveEventResult(id: batch.events[1].id, status: 'rejected'),
      ]);
      await pumpEventQueue();

      final after = _service()..attach(prefs);
      expect((after.waitingCount, after.rejectedCount), (1, 1));
      await pumpEventQueue();
      expect(_take(after).single['seq'], 3);
      after.clear();
      await pumpEventQueue();
      expect(prefs.getKeys().where((k) => k.startsWith('live_')), isEmpty);
    });

    test('saving an event takes no longer when many are waiting', () async {
      final store = _CountingStore();
      SharedPreferencesStorePlatform.instance = store;
      SharedPreferences.resetStatic();
      final service = _service()..attach(await SharedPreferences.getInstance());
      Future<int> bytesOfOne() async {
        store.bytes = 0;
        _record(service, 'clock_start');
        await pumpEventQueue();
        return store.bytes;
      }

      final first = await bytesOfOne();
      for (var i = 0; i < 200; i++) {
        _record(service, 'clock_start');
      }
      await pumpEventQueue();
      expect(await bytesOfOne(), lessThan(2 * first));
    });

    test('a resumed run continues its numbering', () async {
      final prefs = await SharedPreferences.getInstance();
      final before = _service()..attach(prefs);
      _record(before, 'clock_start');
      await pumpEventQueue();
      _take(before);
      await pumpEventQueue();

      final after = _service()..attach(prefs);
      expect(after.resumeRun(before.currentRunId), isTrue);
      _record(after, 'clock_stop');
      await pumpEventQueue();
      final event = _take(after).single;
      expect(event['seq'], 2);
      expect(event['run'], before.currentRunId);
    });

    test(
        'events recorded before the stored ones are loaded go out last, '
        'also after another restart', () async {
      final prefs = await SharedPreferences.getInstance();
      final before = _service()..attach(prefs);
      _record(before, 'clock_start');
      await pumpEventQueue();

      final after = _service();
      _record(after, 'clock_start', match: 'M2');
      after.attach(prefs);
      await pumpEventQueue();

      final last = _service()..attach(prefs);
      await pumpEventQueue();
      expect([
        for (final e in [..._take(last), ..._take(last)]) e['match_code']
      ], [
        'M1',
        'M2'
      ]);
    });

    test('without a key pair events wait unsigned, then go out in order',
        () async {
      final identity = _Identity()..available = false;
      final service = _service(identity)
        ..attach(await SharedPreferences.getInstance());
      _record(service, 'clock_start');
      _record(service, 'clock_stop');
      await pumpEventQueue();
      expect(service.nextBatch(), isNull);

      identity.available = true;
      service.retry();
      await pumpEventQueue();
      expect(_types(_take(service)), ['clock_start', 'clock_stop']);
    });

    test('unanswered events are sent again unchanged, rejected ones are not',
        () async {
      final service = _service()..attach(await SharedPreferences.getInstance());
      _record(service, 'clock_start');
      _record(service, 'clock_stop');
      await pumpEventQueue();
      final batch = service.nextBatch()!;
      service.applyResults(batch.runId, [
        LiveEventResult(
            id: batch.events.first.id, status: 'rejected', reason: 'bad_event')
      ]);
      final again = service.nextBatch()!.events.single;
      expect(again.payload, batch.events.last.payload);
      expect(service.rejectedCount, 1);
      expect(service.needsAttention, isTrue);
    });

    test('a stopped run holds nothing else up and restarts with a new link',
        () async {
      final service = _service()..attach(await SharedPreferences.getInstance());
      _record(service, 'clock_start');
      service.endRun();
      _record(service, 'clock_start', match: 'M2');
      await pumpEventQueue();
      service.stopRun(service.nextBatch()!.runId, LiveStopReason.unauthorized);
      expect(_take(service).single['match_code'], 'M2');

      service.adoptToken('M1', '$_baseUri', 'new');
      final batch = service.nextBatch()!;
      expect(batch.token, 'new');
      expect(_payload(batch.events.single)['match_code'], 'M1');
    });

    test('goal_removed names the latest goal still standing', () async {
      final service = _service()..attach(await SharedPreferences.getInstance());
      for (final type in [
        'goal', 'goal', 'goal_removed', 'goal_removed', 'goal_removed', //
      ]) {
        _record(service, type);
      }
      await pumpEventQueue();
      final events = _take(service);
      expect([for (final e in events.skip(2)) (e['data'] as Map)['goal_id']],
          [events[1]['id'], events[0]['id'], null]);
    });

    test('a possible double goal is at most 5000 ms apart', () {
      final service = _service();
      _goalAt(service, 0);
      _goalAt(service, 5000);
      _goalAt(service, 10001);
      expect(_pairs(service), [(0, 5000)]);
    });

    test('goals of the other side and automatic goals are passed over', () {
      final service = _service();
      _goalAt(service, 0);
      _goalAt(service, 1000, side: 'away');
      _goalAt(service, 1500, automatic: true);
      _goalAt(service, 2000);
      _goalAt(service, 60000, automatic: true);
      _goalAt(service, 60001);
      expect(_pairs(service), [(0, 2000)]);
    });

    test('three quick goals are two pairs, and one after the middle is gone',
        () {
      final service = _service();
      for (final ms in [0, 2000, 4000]) {
        _goalAt(service, ms);
      }
      expect(_pairs(service), [(0, 2000), (2000, 4000)]);
      service.record(
        matchCode: 'M1',
        baseUrl: '$_baseUri',
        token: 'token',
        type: 'goal_removed',
        at: DateTime.now(),
        state: const LiveState(
            stage: 'first_half',
            gameMs: 0,
            remainingMs: 600000,
            running: true,
            home: 2,
            away: 0),
        data: {'side': 'home', 'goal_id': service.doubleGoals.first.second.id},
      );
      expect(_pairs(service), [(0, 4000)]);
    });
  });

  test('DeviceIdentity keeps its key and signs so that others can check',
      () async {
    FlutterSecureStorage.setMockInitialValues({});
    final identity = DeviceIdentity();
    expect(await identity.load(), isTrue);
    final again = DeviceIdentity();
    await again.load();
    expect(again.publicKey, identity.publicKey);

    List<int> bytes(String s) => base64Url.decode(base64Url.normalize(s));
    const payload = '{"team":"Žlutí"}';
    expect(
        await Ed25519().verify(utf8.encode(payload),
            signature: Signature(bytes(await again.sign(payload)),
                publicKey: SimplePublicKey(bytes(identity.publicKey!),
                    type: KeyPairType.ed25519))),
        isTrue);
  });

  group('Game', () {
    testWidgets('START, goal, STOP, removed goal', (tester) async {
      final game = await _game(tester);
      game.toggleTimer();
      await tester.pump(const Duration(seconds: 3));
      game.scoreGoal(game.teams.first);
      game.toggleTimer();
      game.correctScore(game.teams.first, -1);
      game.correctScore(game.teams.first, -1); // already 0: no event
      await _settle(tester);

      final events = _take(game.liveEvents);
      expect(_types(events),
          ['clock_start', 'goal', 'clock_stop', 'goal_removed']);
      expect(events[1], containsPair('game_ms', 3000));
      expect(events[1], containsPair('home', 1));
      expect(events[1]['data'], {'side': 'home', 'automatic': false});
      expect(events[1]['running'], isTrue);
      expect(events[2]['running'], isFalse);
      expect(events[3]['home'], 0);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('goals follow the team when the sides are switched',
        (tester) async {
      final game = await _game(tester);
      final home = game.teams.first;
      game.toggleTeamOrder();
      game.scoreGoal(home);
      await _settle(tester);
      expect(
          _take(game.liveEvents).single['data'], containsPair('side', 'home'));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('sends nothing when the scoreboard does not offer it',
        (tester) async {
      final game = await _game(tester, liveEvents: null);
      game.toggleTimer();
      game.toggleTimer();
      await _settle(tester);
      expect(game.liveEvents.nextBatch(), isNull);
      expect(game.liveEvents.waitingCount, 0);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('penalty: robot out once, back in when its time is over',
        (tester) async {
      final game = await _game(tester);
      game.toggleTimer();
      game.teams[1].modules[1].penalty(5);
      await tester.pump(const Duration(seconds: 7));
      game.toggleTimer();
      await _settle(tester);

      final events = _take(game.liveEvents);
      expect(_types(events),
          ['clock_start', 'robot_out', 'robot_in', 'clock_stop']);
      expect(
          events[1]['data'], {'side': 'away', 'robot': 2, 'penalty_ms': 5000});
      expect(events[2]['data'], {'side': 'away', 'robot': 2});
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a goal that clears a penalty comes before robot_in',
        (tester) async {
      final game = await _game(tester);
      game.toggleTimer();
      game.teams[0].modules[0].penalty(60);
      game.scoreGoal(game.teams.first);
      game.toggleTimer();
      await _settle(tester);
      expect(_types(_take(game.liveEvents)),
          ['clock_start', 'robot_out', 'goal', 'robot_in', 'clock_stop']);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('time spent in the background keeps the real times',
        (tester) async {
      final game = await _game(tester, disposeLater: false);
      game.setRemainingTime(1);
      game.halfTimeDuration = 1;
      game.toggleTimer();
      // Real time passes while the test's timers stand still, as when the
      // phone suspends the app.
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 3200)));
      game.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await _settle(tester);

      final events = _take(game.liveEvents);
      expect(_types(events),
          ['clock_set', 'clock_start', 'stage_change', 'stage_change']);
      expect(
          events[0]['data'], {'from_game_ms': 0, 'from_remaining_ms': 600000});
      final at = [for (final e in events) DateTime.parse(e['at'] as String)];
      // The clock's own start is a moment before the event about it.
      Duration sinceStart(int i) => at[i].difference(at[1]);
      expect(sinceStart(2).inMilliseconds, closeTo(1000, 100));
      expect(sinceStart(3).inMilliseconds, closeTo(2000, 100));
      expect((events[2]['stage'], events[2]['running']), ('half_time', true));
      expect(
          (events[3]['stage'], events[3]['running']), ('second_half', false));
      game.dispose();
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('ending early keeps the play time and stops the heartbeats',
        (tester) async {
      final game = await _game(tester);
      game.toggleTimer();
      game.teams[0].modules[0].penalty(60);
      await tester.pump(const Duration(seconds: 4));
      game.endMatchEarly();
      await _settle(tester);

      expect(game.liveEvents.nextBatch()!.clock!.gameMs, 4000);
      final events = _take(game.liveEvents);
      expect(_types(events), ['clock_start', 'robot_out', 'match_end']);
      expect(events.last['data'], {'reason': 'ended_early'});
      expect(events.last, containsPair('game_ms', 4000));
      expect(events.last, containsPair('stage', 'full_time'));
      expect(game.liveEvents.nextBatch(), isNull);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('REPEAT begins a new run', (tester) async {
      final game = await _game(tester);
      game.toggleTimer();
      game.endMatchEarly();
      await _settle(tester);
      final first = _take(game.liveEvents);
      game.toggleTimer(); // REPEAT
      game.toggleTimer(); // START
      game.toggleTimer();
      await _settle(tester);
      final second = _take(game.liveEvents);
      expect(second.first['run'], isNot(first.first['run']));
      expect(second.first['seq'], 1);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('no-show goals are automatic', (tester) async {
      final game = await _game(tester);
      game.startNoShowPenaltyGoals(game.teams[1]);
      await tester.pump(const Duration(seconds: 30));
      game.stopNoShowPenaltyGoals();
      await _settle(tester);
      final events = _take(game.liveEvents);
      expect(_types(events), ['clock_start', 'goal', 'clock_stop']);
      expect(events[1]['data'], {'side': 'away', 'automatic': true});
    });

    for (final clockRanOn in [true, false]) {
      testWidgets(
          'Resume after the app was closed: same run, no second robot_out, '
          '${clockRanOn ? 'clock runs on' : 'clock_stop'}', (tester) async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('scoreboard_match_config', jsonEncode(_config()));
        await prefs.setString('scoreboard_token', 'token');
        await prefs.setString('scoreboard_base_url', '$_baseUri');
        final closed = Game(liveEvents: _service());
        await _settle(tester);
        closed.toggleTimer();
        closed.teams[0].modules[0].penalty(60);
        await tester.pump(const Duration(seconds: 6));
        closed.persistence.flushNow();
        await _settle(tester);
        final before = _take(closed.liveEvents, answer: false);
        closed.dispose();
        await tester.pump(const Duration(seconds: 1));

        final game = Game(liveEvents: _service());
        addTearDown(game.dispose);
        await _settle(tester);
        game.resumePendingMatch(clockRanOn: clockRanOn);
        await _settle(tester);
        final events = _take(game.liveEvents);
        expect(_types(events),
            ['clock_start', 'robot_out', if (!clockRanOn) 'clock_stop']);
        expect({for (final e in events) e['run']}, {before.first['run']});
        expect([for (final e in events) e['seq']], [1, 2, if (!clockRanOn) 3]);
        expect(events.last['running'], clockRanOn);
        if (clockRanOn) game.toggleTimer();
        await tester.pump(const Duration(seconds: 1));
      });
    }

    group('takeover', () {
      Future<Game> takeOver(WidgetTester tester, _Json changes,
          {bool clockRanOn = true}) async {
        final game = Game(liveEvents: _service());
        await _settle(tester);
        final config =
            ScoreboardMatchConfig.fromJson(_config(live: _live(changes)));
        game.scoreboardResultService.debugApplyPendingMatchConfig(config,
            token: 'token', baseUri: _baseUri);
        final live = game.matchToContinue(config)!;
        await game.confirmScoreboardMatch(
            expectedSignature: config.signature,
            takeOver: live,
            clockRanOn: clockRanOn);
        await _settle(tester);
        return game;
      }

      (MatchStage, int, bool, int, int) state(Game game) => (
            game.currentStage,
            game.remainingTime,
            game.isTimeRunning,
            game.teams[0].score,
            game.teams[1].score
          );

      Future<void> close(WidgetTester tester, Game game) async {
        await tester.pump(const Duration(seconds: 1));
        game.dispose();
        await tester.pump(const Duration(seconds: 5));
      }

      testWidgets('a running half goes on, robots stay stopped',
          (tester) async {
        final start = DateTime.now();
        final game = await takeOver(tester, {'age_ms': 30200});
        expect(state(game), (MatchStage.firstHalf, 370, true, 2, 1));
        expect([
          for (final team in game.teams)
            for (final m in team.modules)
              if (m.state != ModuleState.stop) (m.moduleId, m.penaltyTime)
        ], [
          (game.teams[1].modules[1].moduleId, 10)
        ]);

        await tester.pump(const Duration(seconds: 11));
        game.toggleTimer();
        await _settle(tester);
        final events = _take(game.liveEvents);
        expect(_types(events), ['takeover', 'robot_in', 'clock_stop']);
        final first = events.first;
        expect(first['data'], {
          'from_key': 'other',
          'from_run': 'run-1',
          'from_seq': 7,
          'robots_out': [
            {'side': 'away', 'robot': 2, 'game_ms': 180000, 'penalty_ms': 60000}
          ]
        });
        expect((first['seq'], first['game_ms'], first['remaining_ms']),
            (1, 200000, 400000));
        expect((first['running'], first['home'], first['away']), (true, 2, 1));
        expect(
            start
                .difference(DateTime.parse(first['at'] as String))
                .inMilliseconds,
            closeTo(30200, 1000));
        await close(tester, game);
      });

      testWidgets('a stopped clock stays stopped; a penalty without a length',
          (tester) async {
        final game = await takeOver(tester, {
          'running': false,
          'age_ms': 90000,
          'robots_out': [
            {'side': 'home', 'robot': 1, 'game_ms': 190000, 'penalty_ms': null}
          ]
        });
        expect(state(game), (MatchStage.firstHalf, 400, false, 2, 1));
        expect(game.teams[0].modules[0].penaltyTime, game.penaltyTime - 10);
        final first = _take(game.liveEvents).single;
        expect(first['data']['robots_out'].single['penalty_ms'],
            game.penaltyTime * 1000);
        await close(tester, game);
      });

      testWidgets('over the end of the half, or back to it', (tester) async {
        var game = await takeOver(tester, {'age_ms': 450200});
        expect(state(game), (MatchStage.halfTime, 250, true, 2, 1));
        final events = _take(game.liveEvents);
        expect(_types(events), ['takeover', 'robot_in', 'stage_change']);
        expect(events.first['stage'], 'first_half');
        await close(tester, game);
        SharedPreferences.setMockInitialValues({});

        game = await takeOver(tester, {'age_ms': 450200}, clockRanOn: false);
        expect(state(game), (MatchStage.firstHalf, 400, false, 2, 1));
        expect(_take(game.liveEvents).single,
            allOf(containsPair('running', false), containsPair('seq', 1)));
        await close(tester, game);
      });

      testWidgets('at full time only the result is left to submit',
          (tester) async {
        final game = await takeOver(tester, {
          'stage': 'full_time',
          'game_ms': 1200000,
          'remaining_ms': 0,
          'running': false,
          'robots_out': <_Json>[],
        });
        expect(state(game), (MatchStage.fullTime, 0, false, 2, 1));
        expect(game.needsScoreboardResultReview, isTrue);
        expect(game.buildScoreboardResultReview().homeGoals, 2);
        expect(
            _take(game.liveEvents).single,
            allOf(containsPair('type', 'takeover'),
                containsPair('game_ms', 1200000)));
        await close(tester, game);
      });

      testWidgets('survives a crash of the second phone too', (tester) async {
        var game = await takeOver(tester, {'age_ms': 30200});
        final run = game.liveEvents.currentRunId;
        game.dispose();
        await tester.pump(const Duration(seconds: 1));
        game = Game(liveEvents: _service());
        await _settle(tester);
        game.resumePendingMatch();
        await _settle(tester);
        expect(state(game), (MatchStage.firstHalf, 370, true, 2, 1));
        expect(game.liveEvents.currentRunId, run);
        expect(_types(_take(game.liveEvents)), ['takeover']);
        await close(tester, game);
      });

      testWidgets('not offered for the match on this screen or without events',
          (tester) async {
        final game = await _game(tester);
        game.toggleTimer();
        game.toggleTimer();
        final run = game.liveEvents.currentRunId!;
        LiveMatch? offered(_Json config) =>
            game.matchToContinue(ScoreboardMatchConfig.fromJson(config));
        expect(offered(_config(live: _live())), isNotNull);
        expect(offered(_config(live: _live({'run': run}))), isNull);
        expect(offered(_config(liveEvents: null, live: _live())), isNull);
        expect(offered(_config()), isNull);
        await tester.pump(const Duration(seconds: 1));
      });
    });

    test('a damaged match in progress is none', () {
      final now = DateTime.now();
      final good = LiveMatch.tryParse(_live({'age_ms': 5000}), now)!;
      expect(good.at, now.subtract(const Duration(seconds: 5)));
      expect(LiveMatch.tryParse(null, now), isNull);
      expect(LiveMatch.tryParse('x', now), isNull);
      for (final key in _live().keys) {
        for (final bad in [
          null,
          'x',
          -1,
          1.5,
          double.nan,
          <int>[1]
        ]) {
          if (key == 'key' || key == 'run') {
            if (bad == 'x') continue;
          }
          expect(LiveMatch.tryParse(_live({key: bad}), now), isNull,
              reason: '$key: $bad');
        }
        expect(LiveMatch.tryParse(_live()..remove(key), now), isNull);
      }
      expect(LiveMatch.tryParse(_live({'home': 100}), now), isNull);
      for (final robot in [
        {'side': 'left', 'robot': 1, 'game_ms': 0, 'penalty_ms': 1},
        {'side': 'home', 'robot': 0, 'game_ms': 0, 'penalty_ms': 1},
        {'side': 'home', 'robot': 6, 'game_ms': 0, 'penalty_ms': 1},
        {'side': 'home', 'robot': 1, 'game_ms': 0, 'penalty_ms': 'x'},
      ]) {
        expect(
            LiveMatch.tryParse(
                _live({
                  'robots_out': [robot]
                }),
                now),
            isNull);
      }
    });

    testWidgets('possible double goal: both count', (tester) async {
      final game = await _game(tester);
      game.toggleTimer();
      game.scoreGoal(game.teams.first);
      game.scoreGoal(game.teams.first);
      final pair = game.doubleGoals.single;
      expect((pair.first.home, pair.second.home), (1, 2));
      game.confirmDoubleGoal(pair);
      expect(game.doubleGoals, isEmpty);
      game.removeDoubleGoal(pair, pair.first); // resolved: changes nothing
      await _settle(tester);

      final events = _take(game.liveEvents);
      expect(
          _types(events), ['clock_start', 'goal', 'goal', 'goals_confirmed']);
      expect(events.last['data'], {
        'goal_ids': [events[1]['id'], events[2]['id']]
      });
      expect((events.last['home'], events.last['away']), (2, 0));
      expect(events.last['running'], isTrue);
      game.toggleTimer();
      await tester.pump(const Duration(seconds: 1));
    });

    for (final first in [true, false]) {
      testWidgets(
          'possible double goal: the ${first ? 'earlier' : 'later'} one goes',
          (tester) async {
        final game = await _game(tester);
        game.toggleTimer();
        game.scoreGoal(game.teams.last);
        game.scoreGoal(game.teams.last);
        final pair = game.doubleGoals.single;
        game.removeDoubleGoal(pair, first ? pair.first : pair.second);
        expect(game.doubleGoals, isEmpty);
        expect(game.teams.last.score, 1);
        await _settle(tester);
        final events = _take(game.liveEvents);
        expect(events.last['data'],
            {'side': 'away', 'goal_id': events[first ? 1 : 2]['id']});
        expect(events.last['away'], 1);
        game.toggleTimer();
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets(
        'an open pair survives restarts and holds the result back until it is '
        'resolved', (tester) async {
      await _storeMatch();
      var game = await _game(tester, disposeLater: false);
      Future<void> restart() async {
        game.persistence.flushNow();
        await _settle(tester);
        _take(game.liveEvents); // delivered: only the pair keeps the run
        await tester.pump(const Duration(seconds: 2));
        game.dispose();
        await tester.pump(const Duration(seconds: 1));
        game = Game(liveEvents: _service());
        await _settle(tester);
      }

      Future<bool> submit() => game.submitScoreboardResult(
          expectedSignature: game.buildScoreboardResultReview().signature,
          homeGoals: game.teams.first.score,
          awayGoals: 0,
          homeConfirmed: true,
          awayConfirmed: true);

      game.toggleTimer();
      game.scoreGoal(game.teams.first);
      game.scoreGoal(game.teams.first);
      final pair = game.doubleGoals.single;
      final run = game.liveEvents.currentRunId;
      await restart();
      game.resumePendingMatch();
      expect(game.doubleGoals, [pair]);

      game.endMatchEarly();
      await restart();
      expect(game.needsScoreboardResultReview, isTrue);
      expect(game.doubleGoals, [pair]);
      expect(await submit(), isFalse);

      game.confirmDoubleGoal(game.doubleGoals.single);
      await _settle(tester);
      final event = _take(game.liveEvents).single;
      expect((event['type'], event['stage'], event['run']),
          ('goals_confirmed', 'full_time', run));
      await restart();
      expect(game.doubleGoals, isEmpty);
      expect(await submit(), isTrue);
      await _settle(tester);
      game.dispose();
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets(
        'the notice leaves the match controls usable; the review asks first '
        'and then shows the corrected score', (tester) async {
      tester.view.physicalSize = const Size(1080, 2700);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final game = await _game(tester);
      await tester.pumpWidget(MyApp(game: game));
      game.toggleTimer();
      game.scoreGoal(game.teams.first);
      game.scoreGoal(game.teams.first);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Possible double goal'), findsOneWidget);
      expect(find.byType(ModalBarrier).hitTestable(), findsNothing);

      await tester.tap(find.text('Possible double goal'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('1 : 0'), findsOneWidget);
      expect(find.text('2 : 0'), findsOneWidget);
      await tester.tap(find.text('Decide later'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(game.doubleGoals, hasLength(1));

      game.endMatchEarly();
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(find.text('Both goals count'), findsOneWidget);
      expect(find.textContaining('Submit'), findsNothing);
      await tester.tap(find.text('Remove one goal'));
      await tester.pump();
      await tester.tap(find.text('Remove earlier goal'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(game.teams.first.score, 1);
      expect(find.text('Both goals count'), findsNothing);
      expect(find.textContaining('Submit'), findsWidgets);
      expect(find.text('1'), findsWidgets);
      expect(find.text('2'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('resume on an iPhone continues the run, no second one begins',
        (tester) async {
      debugUseIosBleUuidOverride = true;
      addTearDown(() => debugUseIosBleUuidOverride = null);
      await _storeMatch();
      var game = await _game(tester, disposeLater: false);
      final [penalised, searching] =
          game.teams[0].modules.where((m) => m.isEnabled).take(2).toList();
      searching.applyPresetConfig('', '', hardwareMac: 'AA:BB:CC:DD:EE:FF');
      game.toggleTimer();
      penalised.penalty(60);
      await _settle(tester);
      await tester.pump(const Duration(seconds: 1));
      final run = game.liveEvents.currentRunId;
      expect(_types(_take(game.liveEvents)), ['clock_start', 'robot_out']);
      await tester.pump(const Duration(seconds: 1));
      game.dispose();
      await tester.pump(const Duration(seconds: 1));

      game = Game(liveEvents: _service());
      await _settle(tester);
      game.resumePendingMatch();
      await _settle(tester);
      expect(game.liveEvents.currentRunId, run);
      expect(_types(_take(game.liveEvents)), isEmpty);
      await tester.pump(const Duration(seconds: 1));
      game.dispose();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('robots get their commands before the event is recorded',
        (tester) async {
      final game = await _game(tester);
      final module = game.teams[0].modules[0];
      final states = <ModuleState>[];
      game.liveEvents.addListener(() => states.add(module.state));
      game.toggleTimer();
      expect(states, [ModuleState.play]);
      states.clear();
      game.scoreGoal(game.teams.first);
      expect(states, [ModuleState.stop]);
      game.toggleTimer();
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('keeps the screen on unless the referee chose otherwise',
        (tester) async {
      final game = await _game(tester);
      expect(game.wakelockService.enabled, isFalse);
      game.toggleTimer();
      expect(game.wakelockService.enabled, isTrue);
      game.wakelockService.enabled = false;
      game.toggleTimer();
      game.toggleTimer();
      expect(game.wakelockService.enabled, isFalse);
      game.toggleTimer();
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
