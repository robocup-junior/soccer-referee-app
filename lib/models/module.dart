import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/services/ble_ops.dart';
import 'package:rcj_scoreboard/services/error_messages.dart';
import 'package:rcj_scoreboard/services/match_state_store.dart';
import 'package:rcj_scoreboard/services/robot_sender.dart';
import 'package:rcj_scoreboard/utils/ble_address.dart';

enum ModuleState { play, stop, damage, halfTime, fullTime }

/// Message ids of the robot-module BLE protocol (first byte of every frame).
enum BleMsgId {
  ping,
  fwVersion,
  setName,
  setScore,
  play,
  stop,
  damage,
  halfBreak,
  gameOver,
  disconnect,
  askForPenalty,
}

/// One robot slot: its match state (play / stop / damage ...) and its BLE link.
///
/// Reconnection is owned by the OS: `connect(autoConnect: true)` is called once
/// and retries indefinitely on the same GATT client until `disconnect()`. The
/// connection-state handler only reflects status (CLAUDE.md invariant #5).
class Module with ChangeNotifier {
  Module(this._game, this._teamId, this.defaultName, this.moduleId);

  final Game _game;
  final String _teamId;
  final String defaultName;
  final int moduleId;

  static final Guid _serviceGuid = Guid.fromString(kNusServiceUuid);
  static final Guid _txGuid = Guid.fromString(kNusTxCharUuid);
  static final Guid _rxGuid = Guid.fromString(kNusRxCharUuid);

  // ---- match state ----
  String? _label;
  ModuleState _state = ModuleState.stop;
  ModuleState _lastState = ModuleState.stop;
  int _penaltyTime = 0;
  bool _isEnabled = true;
  bool _isPlaying = false;
  // Whether the module resumes play when its penalty clears: a penalty given to
  // a playing robot resumes play, one recorded on a stopped slot returns to stop.
  bool _resumeAfterPenalty = false;
  // One-shot armed by a cold-resume restore: the first reconnect after it sends
  // at most STOP, so a restored damage/play robot can't auto-run while the match
  // clock is frozen. Cleared by any START path.
  bool _suppressNextRestoreNotify = false;

  // ---- BLE link ----
  /// Connection id: the MAC on Android, a per-phone CoreBluetooth UUID on iOS.
  String macAddress = '';
  String _hardwareMac = '';
  String bleStatus = 'Disconnected';
  bool _isConnected = false;
  bool _connectIntent = false;
  bool _isSearching = false;
  BluetoothDevice? bleDevice;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  // Cancelling only drops the Dart listener (so reconnects don't stack
  // duplicates); it never turns the characteristic notification off.
  StreamSubscription<List<int>>? _rxSub;
  RobotSender? _sender;

  /// Counts the connections, so work for an earlier one stops.
  int _link = 0;

  /// A START, STOP or penalty came before this connection was set up.
  bool _missedCommand = false;
  BluetoothCharacteristic? _rx;

  // ---- getters ----
  String get name => hasCustomLabel ? _label! : defaultName;
  bool get hasCustomLabel => _label?.isNotEmpty ?? false;
  String get currentPenalty => _penaltyTime > 0 ? '$_penaltyTime' : '';
  int get penaltyTime => _penaltyTime;
  ModuleState get state => _state;
  bool get isEnabled => _isEnabled;
  bool get isPlaying => _isPlaying;
  bool get isConnected => _isConnected;

  /// Connected, and confirming what it is sent.
  bool get isAnswering => _isConnected && (_sender?.isAnswering ?? false);
  bool get isConnecting => _connectIntent && !_isConnected;
  bool get isSearching => _isSearching;

  /// The permanent hardware MAC (uppercase, '' if unknown): the identity the
  /// scoreboard knows. Equals [macAddress] on Android; on iOS it is recovered
  /// from the QR code, the advertised name `RCJs-m_<MAC>`, or the resolver.
  String get hardwareMac => _hardwareMac;
  set hardwareMac(String value) => _hardwareMac = value.trim().toUpperCase();

  @visibleForTesting
  ModuleState get lastState => _lastState;
  @visibleForTesting
  bool get suppressNextRestoreNotify => _suppressNextRestoreNotify;
  @visibleForTesting
  set debugIsConnected(bool value) => _isConnected = value;

  // ---- enable / labels ----

  void init() {
    _enter(ModuleState.stop);
    _penaltyTime = 0;
    _lastState = ModuleState.stop;
    _resumeAfterPenalty = false;
  }

  void enable() => _isEnabled = true;

  void disable() {
    _isEnabled = false;
    _setPlaying(false);
    bleDisconnect();
  }

  void setLabel(String label) {
    _label = label.trim();
    notifyListeners();
    unawaited(bleSendName());
    _game.persistence.markDirtyAndFlush();
  }

  // ---- match-state transitions ----

  void _setPlaying(bool playing) {
    if (playing == _isPlaying) return;
    _isPlaying = playing;
    _game.onPlayingChanged();
  }

  /// Move to [next], push it to the robot and persist. [flush] schedules a
  /// write now (single-module actions off the START/STOP fan-out); otherwise
  /// only the dirty flag is set.
  void _enter(ModuleState next, {bool playing = false, bool flush = false}) {
    _setPlaying(playing);
    _state = next;
    bleNotify();
    notifyListeners();
    flush
        ? _game.persistence.markDirtyAndFlush()
        : _game.persistence.markDirty();
  }

  void play() {
    _suppressNextRestoreNotify = false;
    if (_state == ModuleState.damage && !_resumeAfterPenalty) {
      _penaltyTime = 0;
      _enter(ModuleState.stop);
      return;
    }
    _resumeAfterPenalty = false;
    _lastState = _state;
    _penaltyTime = 0;
    _enter(ModuleState.play, playing: true, flush: true);
  }

  void stop() {
    switch (_lastState) {
      case ModuleState.stop:
        _enter(ModuleState.stop);
      case ModuleState.halfTime:
        halfTime();
      case ModuleState.fullTime:
        gameOver();
      default:
        debugPrint('Wrong last ModuleState');
    }
  }

  void penalty(int seconds) {
    _resumeAfterPenalty = _isPlaying || _state == ModuleState.play;
    _penaltyTime = seconds;
    _enter(ModuleState.damage, flush: true);
  }

  void halfTime() {
    _penaltyTime = 0;
    _lastState = ModuleState.halfTime;
    _enter(ModuleState.halfTime);
  }

  void gameOver() {
    _lastState = ModuleState.fullTime;
    _enter(ModuleState.fullTime);
  }

  /// Re-send the half-time countdown so the robot's break clock stays in sync.
  void halfTimeSyncTime() {
    if (_state == ModuleState.halfTime) bleNotify();
  }

  /// Simultaneous START (CLAUDE.md invariant #1): three PLAY frames, never
  /// awaited. With [clearPenalty] false a penalised robot is (re)sent DAMAGE
  /// instead of PLAY.
  void playAll({required bool clearPenalty}) {
    _suppressNextRestoreNotify = false;
    _lastState = _state;
    if (!clearPenalty && _penaltyTime > 0) {
      _setPlaying(false);
      _state = ModuleState.damage;
      bleNotify();
      _game.persistence.markDirty();
      return;
    }
    _setPlaying(true);
    _penaltyTime = 0;
    _state = ModuleState.play;
    _command(() => [BleMsgId.play.index], burst: 3);
    _game.persistence.markDirty();
  }

  /// Simultaneous STOP (invariant #1). A module parked in half-time/full-time
  /// is re-sent that state instead of STOP unless [force] is set.
  void stopAll(bool removePenalty, {bool force = false}) {
    if (removePenalty) _penaltyTime = 0;
    if (force) _lastState = ModuleState.stop;
    switch (_lastState) {
      case ModuleState.halfTime:
        halfTime();
      case ModuleState.fullTime:
        gameOver();
      default:
        _setPlaying(false);
        _state = ModuleState.stop;
        _command(() => [BleMsgId.stop.index], burst: 3);
    }
    _game.persistence.markDirty();
  }

  /// One second of penalty countdown; re-sends DAMAGE every 10 s and releases
  /// the robot at zero.
  void notifyTimer() {
    if (_penaltyTime <= 0) return;
    _penaltyTime--;
    if (_penaltyTime <= 0) {
      play();
    } else if (_penaltyTime % 10 == 0) {
      _commandDamage();
    }
  }

  void _askForPenalty() {
    if (_game.isGameRunning && _state == ModuleState.play) {
      penalty(_game.penaltyTime);
    } else {
      debugPrint('Penalty not allowed in current state: $_state');
    }
  }

  // ---- BLE protocol ----

  static List<int> _millisFrame(BleMsgId id, int seconds) {
    // Robots take milliseconds; +1000 so they start exactly when 0 shows.
    final ms = seconds * 1000 + 1000;
    return [
      id.index,
      (ms >> 24) & 0xFF,
      (ms >> 16) & 0xFF,
      (ms >> 8) & 0xFF,
      ms & 0xFF
    ];
  }

  List<int> _scoreFrame(BleMsgId id) => [
        id.index,
        _game.getScore(_teamId),
        _game.getScore(_teamId, oppositeTeam: true),
      ];

  /// Give the robot a new state. Never awaited: see [RobotSender].
  void _command(List<int> Function() frame, {int burst = 1}) {
    if (_sender case final sender?) {
      sender.command(frame, burst: burst);
    } else {
      _missedCommand = true;
    }
  }

  void _commandDamage() =>
      _command(() => _millisFrame(BleMsgId.damage, _penaltyTime));

  Future<void> bleSendName() async => _sender?.info(
      'name',
      () => [
            BleMsgId.setName.index,
            ...name.padRight(2).substring(0, 2).codeUnits
          ]);

  Future<void> bleSendScore() async {
    if (!_isConnected) return;
    await Future.delayed(const Duration(milliseconds: 200));
    await _sender?.info('score', () => _scoreFrame(BleMsgId.setScore));
  }

  /// Push the current match state to the robot.
  void bleNotify() {
    if (_suppressNextRestoreNotify) {
      _suppressNextRestoreNotify = false;
      _command(() => [BleMsgId.stop.index]);
      return;
    }
    switch (_state) {
      case ModuleState.play:
        _command(() => [BleMsgId.play.index]);
      case ModuleState.stop:
        _command(() => [BleMsgId.stop.index]);
      case ModuleState.damage:
        _commandDamage();
      case ModuleState.halfTime:
        _command(() => _millisFrame(BleMsgId.halfBreak, _game.remainingTime));
      case ModuleState.fullTime:
        _command(() => _scoreFrame(BleMsgId.gameOver));
    }
  }

  void _handleReceivedData(List<int> data) {
    if (data.isNotEmpty && data[0] == BleMsgId.askForPenalty.index) {
      _askForPenalty();
    } else {
      debugPrint('Unknown BLE message: $data');
    }
  }

  // ---- BLE link lifecycle ----

  void bleConnect() async {
    if (bleDevice == null || bleDevice!.isConnected) return;
    // Intent BEFORE the delay: a bleDisconnect() (Cancel / disconnectAll)
    // during it must be seen by the re-check below, or this in-flight connect
    // would revive autoConnect after the user asked to stop.
    _connectIntent = true;
    bleStatus = 'Connecting...';
    notifyListeners();

    // Without this delay more than ~5 simultaneous connects intermittently fail.
    await Future.delayed(const Duration(milliseconds: 100));
    if (!_connectIntent || (bleDevice?.isConnected ?? false)) return;

    _connSub?.cancel();
    final device = bleDevice!;
    _connSub =
        device.connectionState.listen((s) => _onConnectionState(device, s));
    try {
      await bleDevice?.connect(autoConnect: true, mtu: null);
    } catch (e) {
      _connectIntent = false;
      bleStatus = describeError(e);
      debugPrint('BLE connect error: $e');
      _connSub?.cancel();
      // iOS: the id itself is unconnectable (stale cached UUID or a MAC fed to
      // fromId). Hand the slot back to the resolver; this is identity
      // resolution on a failed connect() CALL, never a reconnect loop.
      if (useIosBleUuid && _isIosUnknownPeripheralError(e)) {
        _game.iosPairing.enroll(this);
      }
    }
    notifyListeners();
  }

  /// flutter_blue_plus' (darwin 7.0.3) internal strings for "this id can never
  /// connect". Re-verify against FlutterBluePlusPlugin.m when upgrading fbp.
  static bool _isIosUnknownPeripheralError(Object e) {
    final msg = e.toString();
    return msg.contains('Peripheral not found') ||
        msg.contains('invalid remoteId');
  }

  void _onConnectionState(
      BluetoothDevice device, BluetoothConnectionState state) {
    debugPrint('BLE $name: $state');
    if (state == BluetoothConnectionState.disconnected) {
      _isConnected = false;
      _link++;
      _closeSender();
      // Status only: the OS autoConnect keeps retrying on the same GATT client
      // (invariant #5). Teardown of modules powered down for good is a one-shot
      // at full time (Game.disconnectInactiveModules), never per-disconnect:
      // here it would also kill a fresh post-match connect on its initial
      // disconnected event.
      bleStatus = _connectIntent ? 'Connecting...' : 'Disconnected';
      notifyListeners();
    } else if (state == BluetoothConnectionState.connected) {
      _isConnected = true;
      _isSearching = false;
      bleStatus = 'Connected';
      // The advertised name is authoritative for the hardware MAC of THIS link.
      final parsed = _macFromDevice(device);
      if (parsed != null) hardwareMac = parsed;
      _game.iosPairing.record(hardwareMac, macAddress);
      notifyListeners();
      unawaited(_setUp(device, ++_link));
    }
  }

  void _closeSender() {
    _sender?.close();
    _sender = null;
  }

  static String? _macFromDevice(BluetoothDevice device) =>
      macFromAdvertisedName(device.platformName) ??
      macFromAdvertisedName(device.advName);

  /// Make a new connection usable. Repeated while it lasts: without this the
  /// robot gets no command.
  Future<void> _setUp(BluetoothDevice device, int link) async {
    _missedCommand = false;
    while (link == _link) {
      try {
        return await afterOtherSetups(() => _initLink(device, link));
      } catch (e) {
        if (link != _link) return;
        debugPrint('BLE $name: setup failed: $e');
        _onAnsweringChanged();
        await Future.delayed(const Duration(seconds: 1));
      }
    }
  }

  Future<void> _initLink(BluetoothDevice device, int link) async {
    bool gone() => link != _link;
    if (gone()) return;
    final services = await discoverServices(device);
    if (gone()) return;
    final service = services.where((s) => s.uuid == _serviceGuid).firstOrNull;
    if (service == null) {
      bleDisconnect(reason: "Couldn't find robot service");
      return;
    }
    final hasChars = service.characteristics
        .any((c) => c.uuid == _txGuid || c.uuid == _rxGuid);
    if (!hasChars) {
      bleDisconnect(reason: 'Robot is missing expected data channel');
      return;
    }
    final tx = BluetoothCharacteristic(
        remoteId: device.remoteId,
        serviceUuid: _serviceGuid,
        characteristicUuid: _txGuid);
    _rx = BluetoothCharacteristic(
        remoteId: device.remoteId,
        serviceUuid: _serviceGuid,
        characteristicUuid: _rxGuid);
    try {
      await enableNotifications(_rx!);
      // Replace the listener so reconnects don't stack duplicate handlers.
      await _rxSub?.cancel();
      _rxSub = _rx!.onValueReceived.listen(_handleReceivedData);
    } catch (e) {
      debugPrint('Error enabling RX notifications: $e');
    }
    if (gone()) return;
    _sender = RobotSender(tx, onAnsweringChanged: _onAnsweringChanged);
    _onAnsweringChanged();
    unawaited(_greet(_sender!));
  }

  /// Name, score, then the match state. A START or STOP from the time of the
  /// setup goes first, and a later one is newer than what this would send.
  Future<void> _greet(RobotSender sender) async {
    if (_missedCommand) bleNotify();
    await bleSendName();
    await bleSendScore();
    if (!identical(_sender, sender)) return;
    if (!sender.hasCommand) bleNotify();
    _suppressNextRestoreNotify = false;
  }

  void _onAnsweringChanged() {
    if (!_isConnected) return;
    bleStatus = isAnswering ? 'Connected' : 'Connected, no answer';
    notifyListeners();
  }

  @override
  void dispose() {
    _closeSender();
    super.dispose();
  }

  /// Cancel connecting / disconnect. Also cancels the OS autoConnect retry loop
  /// and a pending iOS resolver search, so a stuck slot always has a way out.
  void bleDisconnect({String? reason}) async {
    _game.iosPairing.cancel(this);
    _isSearching = false;
    _connectIntent = false;
    _isConnected = false;
    final status = reason ?? 'Disconnected';
    if (bleDevice == null && bleStatus == status) return;
    bleStatus = status;
    notifyListeners();
    if (bleDevice == null) return;
    _cancelLinkListeners();
    try {
      // Not queued: the library would hold its queue for up to 2 s.
      await bleDevice?.disconnect(queue: false);
    } catch (e) {
      debugPrint('bleDisconnect error: $e');
    }
  }

  void _cancelLinkListeners() {
    _link++;
    _closeSender();
    _connSub?.cancel();
    _rxSub?.cancel();
    _rxSub = null;
  }

  /// Point this slot at [device] (or nothing). Tears down the previous link and
  /// keeps [hardwareMac] in step: explicit > MAC-shaped id > advertised name;
  /// a changed id with nothing derivable clears the stale MAC.
  void setBleDevice(BluetoothDevice? device, {String? hardwareMac}) {
    if (bleDevice != null) {
      unawaited(bleDevice!.disconnect(queue: false).catchError((Object e) {
        debugPrint('setBleDevice disconnect error: $e');
      }));
      _cancelLinkListeners();
    }
    _connectIntent = false;
    _isConnected = false;
    _isSearching = false;
    bleDevice = device;
    if (device == null) return;

    final previousId = macAddress;
    macAddress = device.remoteId.toString();
    if (hardwareMac != null && hardwareMac.isNotEmpty) {
      this.hardwareMac = hardwareMac;
    } else if (isMacFormat(macAddress)) {
      this.hardwareMac = macAddress;
    } else {
      final parsed = _macFromDevice(device);
      if (parsed != null) {
        this.hardwareMac = parsed;
      } else if (previousId.toUpperCase() != macAddress.toUpperCase()) {
        this.hardwareMac = '';
      }
    }
  }

  /// iOS resolver status: waiting for the match-load scan to learn the UUID.
  void markSearching() {
    if (_isConnected || _connectIntent) return;
    _isSearching = true;
    bleStatus = 'Searching...';
    notifyListeners();
  }

  /// iOS resolver stopped (kickoff) without finding this module.
  void markSearchGaveUp() {
    _isSearching = false;
    if (_isConnected || _connectIntent) return;
    bleStatus = 'Not found';
    notifyListeners();
  }

  /// Apply a stored pairing: label (always; '' restores the default name),
  /// identity, and a connect when enabled. Idempotent for a slot already live
  /// on the same module so re-pairs never churn a working link.
  void applyPresetConfig(String macAddress, String label,
      {String? hardwareMac}) {
    setLabel(label);
    final targetMac = (hardwareMac != null && hardwareMac.isNotEmpty)
        ? hardwareMac.toUpperCase()
        : (isMacFormat(macAddress) ? macAddress.toUpperCase() : '');

    if (macAddress.isEmpty) {
      // Hardware MAC only (iOS slot awaiting its UUID). A changed identity
      // retires the whole previous link, not just the MAC.
      if (targetMac.isEmpty) return;
      if (this.hardwareMac != targetMac &&
          (bleDevice != null || this.macAddress.isNotEmpty)) {
        setBleDevice(null);
        this.macAddress = '';
      }
      this.hardwareMac = targetMac;
      return;
    }

    final newId = macAddress.toUpperCase();
    if (_isConnected && this.macAddress.toUpperCase() == newId) {
      if (targetMac.isNotEmpty) this.hardwareMac = targetMac;
      return;
    }
    if (_isConnected &&
        this.hardwareMac.isNotEmpty &&
        this.hardwareMac == newId) {
      return;
    }
    setBleDevice(BluetoothDevice.fromId(newId), hardwareMac: targetMac);
    if (_isEnabled) bleConnect();
  }

  // ---- cold-resume snapshot ----

  ModuleSnapshot toSnapshot() => ModuleSnapshot(
        moduleId: moduleId,
        isEnabled: _isEnabled,
        macAddress: macAddress,
        hardwareMac: hardwareMac,
        customLabel: hasCustomLabel ? _label : null,
        state: _state.name,
        lastState: _lastState.name,
        penaltyTime: _penaltyTime,
      );

  /// Restore from a snapshot. play/halfTime/fullTime normalise to stop (a
  /// restored `play` would auto-PLAY on reconnect); damage is kept, with the
  /// restore-notify one-shot armed so the reconnect sends STOP only.
  void restoreFromSnapshot(ModuleSnapshot s) {
    s.isEnabled ? enable() : disable();
    _penaltyTime = s.penaltyTime;
    _state = _restoredState(s.state);
    _lastState = _restoredState(s.lastState);
    _suppressNextRestoreNotify = true;

    if (s.isEnabled && s.macAddress.isNotEmpty) {
      applyPresetConfig(s.macAddress, s.customLabel ?? '',
          hardwareMac: s.hardwareMac);
    } else {
      macAddress = s.macAddress;
      if (s.hardwareMac.isNotEmpty) {
        hardwareMac = s.hardwareMac;
      } else if (isMacFormat(s.macAddress)) {
        hardwareMac = s.macAddress;
      }
      setLabel(s.customLabel ?? '');
    }
    notifyListeners();
  }

  static ModuleState _restoredState(String name) =>
      name == ModuleState.damage.name ? ModuleState.damage : ModuleState.stop;
}
