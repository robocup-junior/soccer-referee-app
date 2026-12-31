// The radio is part of flutter_blue_plus, which pins its version.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/models/module.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/fake_radio.dart';

/// START and STOP on a simulated radio below the real flutter_blue_plus: no
/// robot waits for another one (#126, CLAUDE.md invariant 1).

const _bridge = 'AA:BB:CC:DD:EE:99';
String _id(int robot) => 'AA:BB:CC:DD:EE:0$robot';
final _play = [BleMsgId.play.index];
final _stop = [BleMsgId.stop.index];

class _Field {
  _Field(this.tester, this.radio, this.game, this.now);
  final WidgetTester tester;
  final FakeRadio radio;
  final Game game;
  final int Function() now;

  List<Module> get robots => [for (final t in game.teams) ...t.modules.take(2)];

  Future<void> pass(int ms) async {
    for (var i = 0; i < ms; i++) {
      await tester.pump(const Duration(milliseconds: 1));
      // Lets cancelled streams finish, which happens outside the test's clock.
      if (i % 10 == 0) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }
  }

  /// When [robot] first got [frame] after [since], in ms after [since].
  int? delay(int robot, List<int> frame, int since) {
    for (final r in radio.received) {
      if (r.id == _id(robot) && r.ms >= since && _same(r.frame, frame)) {
        return r.ms - since;
      }
    }
    return null;
  }

  List<List<int>> got(int robot, int since) => [
        for (final r in radio.received)
          if (r.id == _id(robot) && r.ms >= since) r.frame
      ];

  int taken(int robot, int since) =>
      radio.taken.where((t) => t.id == _id(robot) && t.ms >= since).length;
}

bool _same(List<int> a, List<int> b) => a.join(',') == b.join(',');

void _onField(String what, Future<void> Function(_Field) body,
    {PhoneKind phone = PhoneKind.refuses, bool bridge = false}) {
  testWidgets(what,
      variant: TargetPlatformVariant.only(phone == PhoneKind.linesUp
          ? TargetPlatform.iOS
          : TargetPlatform.android), (tester) async {
    SharedPreferences.setMockInitialValues({
      'game_num_players': 2,
      'mqtt_enabled': false,
      'bridge_enabled': bridge,
      'bridge_mac_address': _bridge,
    });
    for (final channel in ['messages', 'events']) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          MethodChannel('com.llfbandit.app_links/$channel'), (_) async => null);
    }
    final start = tester.binding.clock.now();
    int now() => tester.binding.clock.now().difference(start).inMilliseconds;
    final radio = FakeRadio.instance..reset(now, phone);
    final field = _Field(tester, radio, Game(), now);
    await field.pass(20);
    for (final (i, robot) in field.robots.indexed) {
      robot.applyPresetConfig(_id(i + 1), 'R${i + 1}');
    }
    if (bridge) await field.game.bleBridgeService.connect();
    await field.pass(3000);
    try {
      await body(field);
    } finally {
      // Ends every wait, so nothing of this field reaches the next test.
      field.game.disconnectAll();
      unawaited(field.game.bleBridgeService.disconnect());
      field.game.scoreboardResultService.disposeService();
      await field.pass(3000);
    }
  });
}

void main() {
  // The library's own listeners must live outside a test's clock.
  setUpAll(() {
    FlutterBluePlusPlatform.instance = FakeRadio.instance;
    return FlutterBluePlus.isSupported;
  });

  for (final phone in PhoneKind.values) {
    for (final silent in [
      [2],
      [2, 3]
    ]) {
      _onField(
          'STOP reaches the others at once with ${silent.length} silent '
          '(phone ${phone.name})',
          phone: phone, (f) async {
        // Silent between the frames of START, with none of them unanswered: the
        // phone then takes the next message and waits for its answer.
        f.game.playAll(clearPenalties: true);
        await f.pass(280);
        f.radio.silent.addAll(silent.map(_id));
        await f.pass(100);
        for (final r in silent) {
          f.robots[r - 1].penalty(60);
        }
        await f.pass(2000);

        final pressed = f.now();
        f.game.stopAll(true);
        await f.pass(16000 * silent.length);
        final delays = [
          for (var r = 1; r <= 4; r++)
            if (!silent.contains(r)) f.delay(r, _stop, pressed)
        ];
        for (final d in delays) {
          expect(d, isNotNull);
          expect(d, lessThan(50));
        }
      });
    }

    _onField(
        'the newest command is the last one a silent robot gets '
        '(phone ${phone.name})',
        phone: phone, (f) async {
      for (final (first, then, last) in [
        (f.game.stopAll, 'PLAY', _play),
        (null, 'STOP', _stop),
      ]) {
        f.radio.silent.add(_id(2));
        final since = f.now();
        first == null ? f.game.playAll(clearPenalties: true) : first(true);
        await f.pass(1200);
        then == 'PLAY'
            ? f.game.playAll(clearPenalties: true)
            : f.game.stopAll(true);
        await f.pass(1200);
        f.radio.answerAgain(_id(2));
        await f.pass(2000);
        final got = f.got(2, since);
        expect(got.last, last);
        final change = got.indexWhere((g) => _same(g, last));
        expect(got.skip(change).every((g) => _same(g, last)), isTrue,
            reason: 'nothing older after the newest command: $got');
      }
    });
  }

  _onField('a STOP is repeated until the robot answers, then no more',
      (f) async {
    f.game.playAll(clearPenalties: true);
    await f.pass(1000);
    // The phone still waits for the score when STOP comes, so it refuses STOP.
    f.radio.silent.add(_id(2));
    f.robots[1].bleSendScore();
    await f.pass(300);
    final pressed = f.now();
    f.game.stopAll(true);
    await f.pass(3000);
    expect(f.delay(2, _stop, pressed), isNull);

    final back = f.now();
    f.radio.answerAgain(_id(2));
    await f.pass(500);
    expect(f.delay(2, _stop, back), lessThan(50));
    final afterwards = f.now();
    await f.pass(3000);
    expect(f.taken(2, afterwards), 0);
  });

  _onField('an iPhone lines up only a few frames for a silent robot',
      phone: PhoneKind.linesUp, (f) async {
    f.radio.silent.add(_id(2));
    final pressed = f.now();
    f.game.stopAll(true);
    await f.pass(10000);
    expect(f.taken(2, pressed), lessThan(9));
    // Many changes of mind do not make the line longer.
    for (var i = 0; i < 10; i++) {
      i.isEven ? f.game.playAll(clearPenalties: true) : f.game.stopAll(true);
      await f.pass(400);
    }
    expect(f.taken(2, pressed), lessThan(12));
    final back = f.now();
    f.radio.answerAgain(_id(2));
    await f.pass(1000);
    expect(f.got(2, back).last, _stop);
    expect(f.delay(1, _stop, pressed), lessThan(12));
  });

  for (final phone in PhoneKind.values) {
    _onField('a failed write counts as no confirmation (phone ${phone.name})',
        phone: phone, (f) async {
      f.radio.failing.add(_id(2));
      f.game.playAll(clearPenalties: true);
      await f.pass(1000);
      f.radio.failing.add(_id(2));
      f.robots[1].bleSendScore();
      await f.pass(202);
      final pressed = f.now();
      f.game.stopAll(true);
      await f.pass(1000);
      expect(f.delay(2, _stop, pressed), lessThan(150));
      expect(f.got(2, pressed).where((g) => _same(g, _play)), isEmpty);
      expect(f.robots[1].isAnswering, isTrue);
    });
  }

  _onField('a silent robot delays another one that joins by 1 s at most',
      (f) async {
    f.radio.drop(_id(2));
    f.radio.drop(_id(3));
    f.radio.silent.add(_id(2));
    await f.pass(50);
    f.radio.returnToLink(_id(2));
    f.radio.returnToLink(_id(3));
    f.game.playAll(clearPenalties: true);
    final joined = f.now();
    await f.pass(5000);
    expect(f.delay(3, _play, joined), lessThan(1500));
  });

  _onField(
      'a robot whose setup failed gets its commands later on the same link',
      (f) async {
    f.radio.drop(_id(2));
    f.radio.silent.add(_id(2));
    await f.pass(50);
    f.radio.returnToLink(_id(2));
    f.game.playAll(clearPenalties: true);
    await f.pass(16000);
    expect(f.robots[1].isAnswering, isFalse);
    expect(f.robots[1].bleStatus, 'Connected, no answer');
    f.radio.answerAgain(_id(2));
    await f.pass(2500);
    expect(f.robots[1].isAnswering, isTrue);
    final pressed = f.now();
    f.game.stopAll(true);
    await f.pass(200);
    expect(f.delay(2, _stop, pressed), lessThan(12));
  });

  _onField('a robot that comes and goes is set up once for each link',
      (f) async {
    f.radio.silent.add(_id(3));
    f.radio.drop(_id(3));
    f.radio.returnToLink(_id(3));
    for (var i = 0; i < 4; i++) {
      f.radio.drop(_id(2));
      await f.pass(50);
      f.radio.returnToLink(_id(2));
      await f.pass(50);
    }
    final back = f.now();
    await f.pass(4000);
    final names =
        f.got(2, back).where((g) => g.first == BleMsgId.setName.index);
    expect(names, hasLength(1));
  });

  _onField('a STOP while a robot is set up reaches it first', (f) async {
    f.game.playAll(clearPenalties: true);
    await f.pass(500);
    f.radio.drop(_id(2));
    await f.pass(50);
    final back = f.now();
    f.radio.returnToLink(_id(2));
    await f.pass(20);
    f.game.stopAll(true);
    await f.pass(1000);
    expect(f.got(2, back).first, _stop);
    expect(f.got(2, back).where((g) => _same(g, _play)), isEmpty);
  });

  _onField('a STOP while a robot is away reaches it first', (f) async {
    f.game.playAll(clearPenalties: true);
    await f.pass(500);
    f.radio.drop(_id(2));
    await f.pass(50);
    f.game.stopAll(true);
    await f.pass(1000);
    final back = f.now();
    f.radio.returnToLink(_id(2));
    await f.pass(2000);
    final frames = f.got(2, back);
    expect(frames.first, _stop);
    expect(f.delay(2, _stop, back), lessThan(150));
    expect(frames.map((g) => g.first),
        containsAll([BleMsgId.setName.index, BleMsgId.setScore.index]));
  });

  _onField('disconnecting a silent robot holds up no other', (f) async {
    f.game.playAll(clearPenalties: true);
    await f.pass(500);
    f.radio.slowToLeave.add(_id(2));
    f.robots[1].bleDisconnect();
    await f.pass(50);
    final pressed = f.now();
    f.game.stopAll(true);
    await f.pass(6000);
    expect(f.delay(1, _stop, pressed), lessThan(50));
  });

  _onField('repeats end with the link, and the return brings the state',
      (f) async {
    f.radio.silent.add(_id(2));
    f.game.playAll(clearPenalties: true);
    await f.pass(1000);
    f.radio.drop(_id(2));
    f.radio.silent.clear();
    await f.pass(100);
    final gone = f.now();
    f.game.stopAll(true);
    await f.pass(3000);
    expect(f.taken(2, gone), 0);

    final back = f.now();
    f.radio.returnToLink(_id(2));
    await f.pass(2000);
    expect(f.got(2, back).first, _stop);
    expect(f.got(2, back).where((g) => _same(g, _play)), isEmpty);
  });

  _onField('PLAY leaves for all robots together, three times', (f) async {
    final pressed = f.now();
    f.game.playAll(clearPenalties: true);
    await f.pass(1500);
    for (var robot = 1; robot <= 4; robot++) {
      expect([
        for (final t in f.radio.taken)
          if (t.id == _id(robot) && t.ms >= pressed) t.ms - pressed
      ], [
        inInclusiveRange(0, 2),
        inInclusiveRange(100, 104),
        inInclusiveRange(200, 206)
      ]);
      expect(f.delay(robot, _play, pressed), lessThan(12));
    }
  });

  _onField('a silent display bridge holds up no robot', bridge: true,
      (f) async {
    expect(f.game.bleBridgeService.isConnected, isTrue);
    f.radio.silent.add(_bridge);
    f.game.bleBridgeService.publishTopic('time', '09:59');
    await f.pass(100);
    final pressed = f.now();
    f.game.stopAll(true);
    await f.pass(6000);
    for (var robot = 1; robot <= 4; robot++) {
      expect(f.delay(robot, _stop, pressed), lessThan(50));
    }
  });

  _onField('a robot that goes silent while it rejoins holds up no other',
      (f) async {
    f.game.playAll(clearPenalties: true);
    await f.pass(500);
    f.radio.drop(_id(2));
    f.radio.silent.add(_id(2));
    f.radio.returnToLink(_id(2));
    await f.pass(200);
    final pressed = f.now();
    f.game.stopAll(true);
    await f.pass(16000);
    for (final robot in [1, 3, 4]) {
      expect(f.delay(robot, _stop, pressed), lessThan(50));
    }
  });

  _onField('the referee sees which robot does not confirm', (f) async {
    f.radio.silent.add(_id(2));
    f.game.playAll(clearPenalties: true);
    await f.pass(300);
    expect(f.robots.map((r) => r.isAnswering), everyElement(isTrue));
    await f.pass(400);
    expect(
        [for (final r in f.robots) r.isAnswering], [true, false, true, true]);
    expect(f.robots[1].bleStatus, 'Connected, no answer');
    f.radio.answerAgain(_id(2));
    await f.pass(100);
    expect(f.robots[1].isAnswering, isTrue);
    expect(f.robots[1].bleStatus, 'Connected');
  });
}
