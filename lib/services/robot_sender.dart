import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:rcj_scoreboard/services/ble_ops.dart';

class _Message {
  _Message(this.frame, {this.burst = 1});

  /// Built at each send, so a repeated countdown carries the current time.
  final List<int> Function() frame;

  /// Sends that go out whether or not the robot has confirmed.
  int burst;
  bool confirmed = false;

  /// Steps since this message became the one to send.
  int steps = 0;
  final settled = Completer<void>();

  void settle() {
    if (!settled.isCompleted) settled.complete();
  }
}

/// Sends to one robot for the length of one connection (CLAUDE.md invariant 1).
///
/// The first frame of a command leaves at once and waits for nothing, least of
/// all for another robot. A command the robot does not confirm is repeated
/// until it confirms, the link drops or a newer command replaces it. Only the
/// newest command is ever sent, so an old STOP cannot follow a newer PLAY.
/// Name and score wait for the command.
class RobotSender {
  RobotSender(this._tx, {required this.onAnsweringChanged}) {
    _written = FlutterBluePlus.events.onCharacteristicWritten
        .where((e) =>
            e.device.remoteId == _tx.remoteId &&
            e.characteristic.characteristicUuid == _tx.characteristicUuid)
        .listen((e) => _onWritten(e.error == null));
  }

  static const _every = Duration(milliseconds: 100);
  static const _patienceSteps = 5;
  static const _lostAfterSteps = 20;

  /// Frames without an answer at a time: Android refuses a second one. An
  /// iPhone lines them up, and a long line would hold up the newest command once
  /// the robot is back.
  static int get _mostOutstanding =>
      defaultTargetPlatform == TargetPlatform.iOS ? 4 : 1;

  /// A robot that takes longer counts as not answering.
  static const patience = Duration(milliseconds: 500);

  final BluetoothCharacteristic _tx;
  final VoidCallback onAnsweringChanged;
  late final StreamSubscription<OnCharacteristicWrittenEvent> _written;

  _Message? _command;
  final _info = <String, _Message>{};

  /// Messages the phone has taken or is being offered, oldest first: robots
  /// confirm in this order, and a confirmation does not say what it is for.
  final _outstanding = <_Message>[];
  Timer? _timer;
  int _stepsSinceSend = 0;
  bool _closed = false;
  bool _answering = true;

  bool get isAnswering => _answering;
  bool get hasCommand => _command != null;

  /// The robot's new state. [burst] frames follow each other every 100 ms.
  void command(List<int> Function() frame, {int burst = 1}) {
    if (_closed) return;
    _command?.settle();
    _command = _Message(frame, burst: burst);
    _step();
  }

  /// A name or score; a newer one of the same [kind] replaces it. Completes
  /// once the robot has it, at the latest after [patience].
  Future<void> info(String kind, List<int> Function() frame) {
    if (_closed) return Future.value();
    _info[kind]?.settle();
    final message = _info[kind] = _Message(frame);
    if (_timer == null) _step();
    return message.settled.future.timeout(patience, onTimeout: () {});
  }

  _Message? get _next {
    final command = _command;
    if (command != null && (!command.confirmed || command.burst > 0)) {
      return command;
    }
    return _info.values.where((m) => !m.confirmed).firstOrNull;
  }

  void _step() {
    _timer?.cancel();
    _timer = null;
    if (_closed) return;
    final message = _next;
    if (message == null) return;
    _timer = Timer(_every, () {
      message.steps++;
      _stepsSinceSend++;
      _step();
    });
    final due =
        message.burst > 0 || !_outstanding.any((m) => identical(m, message));
    // While the robot owes answers, sending more helps nobody, and its answer
    // brings the newest command at once. After 2 s the answer may be lost.
    if (due && _outstanding.length < _mostOutstanding ||
        _stepsSinceSend >= _lostAfterSteps) {
      _send(message);
    }
    if (!message.confirmed && message.steps >= _patienceSteps) {
      _setAnswering(false);
    }
  }

  Future<void> _send(_Message message) async {
    message.burst--;
    _stepsSinceSend = 0;
    _outstanding.add(message);
    try {
      await launchBle(() => _tx.write(message.frame(), timeout: 0));
      // Android takes a frame only when the ones before it are answered.
      final i = _outstanding.lastIndexOf(message);
      if (_mostOutstanding == 1 && i > 0) _outstanding.removeRange(0, i);
    } catch (_) {
      // Refused. The next step tries again.
      final i = _outstanding.lastIndexOf(message);
      if (i >= 0) _outstanding.removeAt(i);
    }
  }

  void _onWritten(bool success) {
    if (_outstanding.isEmpty) return;
    final message = _outstanding.removeAt(0);
    if (!success) return;
    message.confirmed = true;
    message.settle();
    _setAnswering(true);
    if (!identical(_next, message)) _step();
  }

  void _setAnswering(bool value) {
    if (_answering == value) return;
    _answering = value;
    onAnsweringChanged();
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    unawaited(_written.cancel());
    _command?.settle();
    for (final m in _info.values) {
      m.settle();
    }
  }
}
