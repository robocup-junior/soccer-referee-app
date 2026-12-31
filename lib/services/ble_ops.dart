import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

/// Bluetooth operations that never hold up another device.
///
/// flutter_blue_plus runs one operation at a time for ALL devices and keeps its
/// queue until the device answers or a limit of whole seconds is over, so one
/// silent device would delay STOP for every robot. With the limit 0 the queue
/// is free as soon as the phone has taken the operation; the answer is awaited
/// here instead, per device.

/// Hand [operation], called with a limit of 0, to the phone. True: the phone
/// took it, and the answer comes as an event. False: it is finished. Throws when
/// the phone refused it.
Future<bool> launchBle(Future<void> Function() operation) async {
  try {
    await operation();
    return false;
  } on FlutterBluePlusException catch (e) {
    // An error of the platform here is an answer, and possibly that of an
    // earlier operation: this one was taken all the same.
    if (e.platform != ErrorPlatform.fbp ||
        e.code == FbpErrorCode.timeout.index) {
      return true;
    }
    rethrow;
  }
}

/// [launchBle] and wait for the first of [answers]. Throws on a disconnect and
/// after [limit].
Future<T?> _launchAndWait<T>(
  BluetoothDevice device,
  Stream<T> answers,
  Future<void> Function() operation, {
  Duration limit = const Duration(seconds: 15),
}) async {
  final answer = Completer<T?>();
  void fail(Object error) {
    if (!answer.isCompleted) answer.completeError(error);
  }

  final subscriptions = <StreamSubscription<Object?>>[
    answers.listen((a) {
      if (!answer.isCompleted) answer.complete(a);
    }),
    device.connectionState.listen((s) {
      if (s == BluetoothConnectionState.disconnected) {
        fail(StateError('disconnected'));
      }
    }),
  ];
  final timer = Timer(limit, () => fail(TimeoutException(null, limit)));
  unawaited(launchBle(operation).then((running) {
    // Nothing more to come, for example a robot without that setting.
    if (!running && !answer.isCompleted) {
      Timer.run(() {
        if (!answer.isCompleted) answer.complete(null);
      });
    }
  }, onError: fail));
  try {
    return await answer.future;
  } finally {
    timer.cancel();
    for (final s in subscriptions) {
      unawaited(s.cancel());
    }
  }
}

Future<List<BluetoothService>> discoverServices(BluetoothDevice device) async {
  final event = await _launchAndWait(
      device,
      FlutterBluePlus.events.onDiscoveredServices
          .where((e) => e.device.remoteId == device.remoteId),
      () => device.discoverServices(
          subscribeToServicesChanged: false, timeout: 0));
  if (event?.error case final error?) throw StateError('$error');
  return event?.services ?? const [];
}

/// Android only. The pause lets a robot or bridge that announces its own MTU
/// finish first, as flutter_blue_plus does while it holds its queue.
Future<void> requestMtu(BluetoothDevice device, int mtu) async {
  await Future.delayed(const Duration(milliseconds: 350));
  await _launchAndWait(
      device,
      FlutterBluePlus.events.onMtuChanged
          .where((e) => e.device.remoteId == device.remoteId),
      () => device.requestMtu(mtu, predelay: 0, timeout: 0));
}

Future<void> enableNotifications(BluetoothCharacteristic characteristic) async {
  final event = await _launchAndWait(
      characteristic.device,
      FlutterBluePlus.events.onDescriptorWritten
          .where((e) => e.descriptor.remoteId == characteristic.remoteId),
      () => characteristic.setNotifyValue(true, timeout: 0));
  if (event?.error case final error?) throw StateError('$error');
}

/// Write [value] and wait up to [limit] for the answer. A phone that still
/// waits for an earlier answer of this device refuses the write; it is offered
/// again until then.
Future<void> writeAndWait(BluetoothCharacteristic characteristic,
    List<int> value, Duration limit) async {
  final device = characteristic.device;
  var tries = limit.inMilliseconds ~/ 100;
  // An answer while the phone does not have this write is an earlier one's.
  var offered = false;
  final event = await _launchAndWait(
      device,
      FlutterBluePlus.events.onCharacteristicWritten
          .where((e) => offered && e.device.remoteId == device.remoteId),
      () async {
    while (true) {
      try {
        offered = true;
        return await characteristic.write(value, timeout: 0);
      } on PlatformException {
        offered = false;
        if (--tries <= 0 || device.isDisconnected) rethrow;
        await Future.delayed(const Duration(milliseconds: 100));
      }
    }
  }, limit: limit);
  if (event?.error case final error?) throw StateError('$error');
}

Future<void>? _lastSetup;

/// Run [setup] of a new link after the one started before it: phones handle one
/// service discovery at a time more reliably. A silent robot holds up the next
/// one for 1 s at most, and commands to robots that are set up not at all.
Future<void> afterOtherSetups(Future<void> Function() setup) {
  final before = _lastSetup;
  final mine = before == null
      ? setup()
      : before
          .timeout(const Duration(seconds: 1), onTimeout: () {})
          .then((_) => setup());
  late final Future<void> done;
  done = mine.then((_) {}, onError: (_) {}).whenComplete(() {
    if (identical(_lastSetup, done)) _lastSetup = null;
  });
  _lastSetup = done;
  return mine;
}
