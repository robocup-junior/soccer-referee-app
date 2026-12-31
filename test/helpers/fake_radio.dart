// The radio is part of flutter_blue_plus, which pins its version.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:rcj_scoreboard/utils/ble_address.dart';

/// How a phone treats a write to a device that has not confirmed the last one.
enum PhoneKind { refuses, linesUp }

typedef Sent = ({int ms, String id, List<int> frame});

/// A simulated Bluetooth radio below the real flutter_blue_plus, so its queue
/// and time limits are the real ones. A device confirms after 7 ms unless it is
/// [silent]; frames for a silent one reach it when it answers again.
///
/// flutter_blue_plus listens to the first radio it meets for as long as the
/// process runs, so all tests of a file share [instance].
final class FakeRadio extends FlutterBluePlusPlatform {
  FakeRadio._();
  static final instance = FakeRadio._();

  /// A radio without devices; [now] is the test's clock in ms.
  void reset(int Function() now, PhoneKind phone) {
    _now = now;
    this.phone = phone;
    silent.clear();
    failing.clear();
    slowToLeave.clear();
    received.clear();
    taken.clear();
    _up.clear();
    _away.clear();
    _wanted.clear();
    _waiting.clear();
    _discovering.clear();
  }

  late int Function() _now;
  late PhoneKind phone;
  final silent = <String>{};

  /// Devices whose link takes 5 s to end.
  final slowToLeave = <String>{};

  /// Devices that answer their next frame with an error.
  final failing = <String>{};

  /// Frames as they arrived at a device.
  final received = <Sent>[];

  /// Frames as the phone took them.
  final taken = <Sent>[];

  final _up = <String>{};
  final _away = <String>{};

  /// Devices the app wants connected. The library reconnects outside the test's
  /// clock, so such a connect can come due after a disconnect has ended it.
  final _wanted = <String>{};
  final _waiting = <String, List<List<int>>>{};
  final _discovering = <String>{};
  final _connection = StreamController<BmConnectionStateResponse>.broadcast();
  final _services = StreamController<BmDiscoverServicesResult>.broadcast();
  final _written = StreamController<BmCharacteristicData>.broadcast();
  final _descriptors = StreamController<BmDescriptorData>.broadcast();

  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      _connection.stream;
  @override
  Stream<BmDiscoverServicesResult> get onDiscoveredServices => _services.stream;
  @override
  Stream<BmCharacteristicData> get onCharacteristicWritten => _written.stream;
  @override
  Stream<BmCharacteristicData> get onCharacteristicReceived =>
      const Stream.empty();
  @override
  Stream<BmDescriptorData> get onDescriptorWritten => _descriptors.stream;

  @override
  Future<bool> isSupported(BmIsSupportedRequest r) async => true;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(
          BmBluetoothAdapterStateRequest r) async =>
      BmBluetoothAdapterState(adapterState: BmAdapterStateEnum.on);

  void _setUp(String id, bool up) {
    up ? _up.add(id) : _up.remove(id);
    _waiting.remove(id);
    _connection.add(BmConnectionStateResponse(
        remoteId: DeviceIdentifier(id),
        connectionState: up
            ? BmConnectionStateEnum.connected
            : BmConnectionStateEnum.disconnected,
        disconnectReasonCode: null,
        disconnectReasonString: null));
  }

  /// The link ends and stays gone, whatever tries to connect, until
  /// [returnToLink].
  void drop(String id) {
    _away.add(id);
    _setUp(id, false);
  }

  void returnToLink(String id) {
    _away.remove(id);
    _setUp(id, true);
  }

  void answerAgain(String id) {
    silent.remove(id);
    if (_discovering.remove(id)) _discovered(id);
    _deliver(id);
  }

  void _deliver(String id) {
    if (silent.contains(id) || (_waiting[id]?.isEmpty ?? true)) return;
    Timer(const Duration(milliseconds: 7), () {
      final waiting = _waiting[id];
      if (silent.contains(id) || waiting == null || waiting.isEmpty) return;
      final frame = waiting.removeAt(0);
      final success = !failing.remove(id);
      if (success) received.add((ms: _now(), id: id, frame: frame));
      _written.add(BmCharacteristicData(
          remoteId: DeviceIdentifier(id),
          primaryServiceUuid: null,
          serviceUuid: Guid(kNusServiceUuid),
          characteristicUuid: Guid(kNusTxCharUuid),
          instanceId: 0,
          value: frame,
          success: success,
          errorCode: success ? 0 : 133,
          errorString: ''));
      _deliver(id);
    });
  }

  @override
  Future<bool> connect(BmConnectRequest r) async {
    final id = r.remoteId.str;
    _wanted.add(id);
    Timer(const Duration(milliseconds: 40), () {
      if (_wanted.contains(id) && !_away.contains(id) && !_up.contains(id)) {
        _setUp(id, true);
      }
    });
    return true;
  }

  @override
  Future<bool> disconnect(BmDisconnectRequest r) async {
    _wanted.remove(r.remoteId.str);
    if (!_up.contains(r.remoteId.str)) return false;
    final id = r.remoteId.str;
    Timer(Duration(milliseconds: slowToLeave.remove(id) ? 5000 : 5),
        () => _setUp(id, false));
    return true;
  }

  void _discovered(String id) {
    final device = DeviceIdentifier(id);
    BmBluetoothCharacteristic characteristic(String uuid) =>
        BmBluetoothCharacteristic(
            remoteId: device,
            primaryServiceUuid: null,
            serviceUuid: Guid(kNusServiceUuid),
            characteristicUuid: Guid(uuid),
            instanceId: 0,
            descriptors: [],
            properties: BmCharacteristicProperties(
                broadcast: false,
                read: true,
                writeWithoutResponse: true,
                write: true,
                notify: true,
                indicate: false,
                authenticatedSignedWrites: false,
                extendedProperties: false,
                notifyEncryptionRequired: false,
                indicateEncryptionRequired: false));
    _services.add(BmDiscoverServicesResult(
        remoteId: device,
        services: [
          BmBluetoothService(
              remoteId: device,
              primaryServiceUuid: null,
              serviceUuid: Guid(kNusServiceUuid),
              characteristics: [
                characteristic(kNusTxCharUuid),
                characteristic(kNusRxCharUuid)
              ])
        ],
        success: true,
        errorCode: 0,
        errorString: ''));
  }

  @override
  Future<bool> discoverServices(BmDiscoverServicesRequest r) async {
    final id = r.remoteId.str;
    if (silent.contains(id)) {
      _discovering.add(id);
    } else {
      Timer(const Duration(milliseconds: 60), () => _discovered(id));
    }
    return true;
  }

  @override
  Future<bool> setNotifyValue(BmSetNotifyValueRequest r) async => false;

  @override
  Future<bool> writeCharacteristic(BmWriteCharacteristicRequest r) async {
    final id = r.remoteId.str;
    final waiting = _waiting[id] ??= [];
    if (waiting.isNotEmpty && phone == PhoneKind.refuses) {
      throw PlatformException(code: 'writeCharacteristic', message: 'busy');
    }
    taken.add((ms: _now(), id: id, frame: r.value));
    waiting.add(r.value);
    if (waiting.length == 1) _deliver(id);
    return true;
  }
}
