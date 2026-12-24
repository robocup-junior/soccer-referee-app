import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rcj_scoreboard/models/live_event.dart';
import 'package:rcj_scoreboard/services/live_sender.dart';

const _noHeaders = <String, String>{};

const _replyTimeout = Duration(seconds: 30);

const _timing = LiveSenderTiming(
  socketHeartbeat: Duration(milliseconds: 40),
  httpsHeartbeat: Duration(milliseconds: 60),
  replyTimeout: _replyTimeout,
  httpsEventsTimeout: Duration(seconds: 2),
  minGap: Duration(milliseconds: 100),
  backoffStart: Duration(milliseconds: 100),
  backoffMax: Duration(milliseconds: 400),
);

class _Run {
  _Run(this.id, this.baseUrl,
      {this.token = 'secret-token', int events = 0, this.open = true}) {
    add(events);
  }

  final String id;
  final String baseUrl;
  final String token;
  bool open;
  LiveStopReason? stopped;
  final waiting = <LiveEvent>[];
  int _seq = 0;

  List<String> add(int count) {
    final added = [
      for (var i = 0; i < count; i++)
        LiveEvent(id: '$id-${++_seq}', seq: _seq, body: null)
          ..payload = '{"id":"$id-$_seq"}'
          ..sig = 'sig'
    ];
    waiting.addAll(added);
    return [for (final e in added) e.id];
  }
}

class _Source implements LiveEventSource {
  _Source(this.runs);

  final List<_Run> runs;
  int calls = 0;

  @override
  LiveBatch? nextBatch({int limit = LiveBatch.maxEvents}) {
    calls++;
    final active = runs.where((r) => r.stopped == null);
    final run = active.where((r) => r.waiting.isNotEmpty).firstOrNull ??
        active.where((r) => r.open).lastOrNull;
    if (run == null) return null;
    return LiveBatch(
      runId: run.id,
      baseUrl: run.baseUrl,
      token: run.token,
      key: 'key',
      clock: run.open
          ? const LiveState(
              stage: 'first_half',
              gameMs: 1000,
              remainingMs: 599000,
              running: true,
              home: 0,
              away: 0)
          : null,
      events: run.waiting.take(limit).toList(),
    );
  }

  @override
  void applyResults(String runId, List<LiveEventResult> results) {
    calls++;
    final settled = {for (final r in results) r.id};
    runs
        .firstWhere((r) => r.id == runId)
        .waiting
        .removeWhere((e) => settled.contains(e.id));
  }

  @override
  void stopRun(String runId, LiveStopReason reason) {
    calls++;
    runs.firstWhere((r) => r.id == runId).stopped = reason;
  }
}

class _Received {
  _Received(this.viaSocket, this.token, Map<String, dynamic> batch)
      : ids = [
          for (final e in batch['events'] as List)
            jsonDecode(e['payload'] as String)['id'] as String
        ];

  final DateTime at = DateTime.now();
  final bool viaSocket;
  final String? token;
  final List<String> ids;
}

Map<String, dynamic> _ack(List<String> ids) => {
      'type': 'ack',
      'ok': true,
      'server_time': '2026-06-30T09:14:03.500Z',
      'results': [
        for (final id in ids) {'id': id, 'status': 'accepted'}
      ],
    };

/// A scoreboard on a local port. Replies with an ack unless told otherwise.
class _Server {
  HttpServer? _server;
  final received = <_Received>[];
  final upgrades = <({Uri uri, String? auth})>[];
  final sockets = <WebSocket>[];
  int closedSockets = 0;

  bool hasSocket = false;

  /// The answer on the socket, or null for none.
  Map<String, dynamic>? Function(_Received) onSocket = (r) => _ack(r.ids);

  FutureOr<(int, Map<String, String>, Object)> Function(_Received) onPost =
      (r) => (200, _noHeaders, _ack(r.ids));

  String get url => 'http://127.0.0.1:$port';
  late int port;

  Iterable<_Received> get withEvents => received.where((r) => r.ids.isNotEmpty);
  List<String> get ids => [for (final r in received) ...r.ids];

  Future<void> start([int onPort = 0]) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, onPort);
    _server = server;
    port = server.port;
    server.listen(_handle);
  }

  Future<void> stop() async => _server?.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final auth = request.headers.value('authorization');
    if (request.uri.path == '/api/v1/soccer/match/live/') {
      upgrades.add((uri: request.uri, auth: auth));
      if (!hasSocket) {
        request.response.statusCode = 404;
        await request.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((message) {
        final batch = _Received(true, auth, jsonDecode(message as String));
        received.add(batch);
        final reply = onSocket(batch);
        if (reply != null && socket.readyState == WebSocket.open) {
          socket.add(jsonEncode(reply));
        }
      }, onDone: () => closedSockets++);
      return;
    }
    expect(request.method, 'POST');
    expect(request.uri.toString(), '/api/v1/soccer/match/events/');
    final batch =
        _Received(false, auth, jsonDecode(await utf8.decodeStream(request)));
    received.add(batch);
    final (status, headers, body) = await onPost(batch);
    final response = request.response..statusCode = status;
    headers.forEach(response.headers.set);
    response.write(body is String ? body : jsonEncode(body));
    await response.close().catchError((_) => response);
  }
}

Future<void> _until(bool Function() condition, String what) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 5)) fail('Timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Holds back the timers for a reply or a connect; tests fire them by hand.
class _HeldTimeouts {
  _HeldTimeouts([this.timeout = _replyTimeout]);

  final Duration timeout;
  final _callbacks = <void Function()>[];

  void fireLast() => _callbacks.last();

  T run<T>(T Function() body) =>
      runZoned(body, zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
        if (duration != timeout) {
          return parent.createTimer(zone, duration, callback);
        }
        _callbacks.add(callback);
        return parent.createTimer(zone, const Duration(hours: 1), () {});
      }));
}

Future<void> _pause(int ms) => Future.delayed(Duration(milliseconds: ms));

void main() {
  late _Server server;

  setUp(() async {
    server = _Server();
    await server.start();
  });
  tearDown(() => server.stop());

  LiveSender start(_Source source,
      {LiveSocketConnector? connectSocket, LiveSenderTiming timing = _timing}) {
    final sender =
        LiveSender(source, connectSocket: connectSocket, timing: timing);
    addTearDown(sender.dispose);
    sender.wake();
    return sender;
  }

  test('delivers over HTTPS when the server has no socket', () async {
    final run = _Run('a', server.url, events: 2);
    final source = _Source([run]);
    final sender = start(source);
    expect(source.calls, 0, reason: 'nothing runs inside wake()');
    expect(sender.lastAckAt.value, isNull);

    await _until(() => server.received.length >= 3, 'heartbeats');

    expect(server.ids, ['a-1', 'a-2']);
    expect(run.waiting, isEmpty);
    expect(sender.lastAckAt.value, isNotNull);
    expect(server.received.first.token, 'Bearer secret-token');
    expect(server.received.any((r) => r.viaSocket), isFalse);
    expect(server.upgrades, hasLength(1), reason: 'no retry for a while');
  });

  test('uses the socket when there is one, with the token in the header only',
      () async {
    server.hasSocket = true;
    final run = _Run('a', server.url);
    final sender = start(_Source([run]));
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');

    final ids = run.add(1);
    sender.wake();
    await _until(() => run.waiting.isEmpty, 'delivery');

    expect(server.withEvents.single.viaSocket, isTrue);
    expect(server.ids, ids);
    expect(server.upgrades.single.auth, 'Bearer secret-token');
    expect(server.upgrades.single.uri.toString(), '/api/v1/soccer/match/live/');
  });

  test('sends over HTTPS while the socket is still connecting', () async {
    final run = _Run('a', server.url, events: 1);
    start(_Source([run]),
        connectSocket: (_, __) => Completer<WebSocket>().future);
    await _until(() => run.waiting.isEmpty, 'delivery');
    expect(server.withEvents.single.viaSocket, isFalse);
  });

  test('closes a socket that connects after the timeout', () async {
    server.hasSocket = true;
    final timedOut = Completer<void>();
    final timeouts = _HeldTimeouts();
    final source = _Source([]);
    final sender =
        timeouts.run(() => start(source, connectSocket: (uri, headers) async {
              // The timer for connecting is the latest one at this point.
              timeouts.fireLast();
              await timedOut.future;
              return WebSocket.connect(uri.toString(), headers: headers);
            }));
    source.runs.add(_Run('a', server.url));
    sender.wake();
    await _until(() => server.received.isNotEmpty, 'heartbeat');
    timedOut.complete();
    await _until(() => server.closedSockets == 1, 'closed late socket');
    expect(server.received.any((r) => r.viaSocket), isFalse);
  });

  test('resends over HTTPS when the socket stays silent', () async {
    server.hasSocket = true;
    final run = _Run('a', server.url);
    final timeouts = _HeldTimeouts();
    final sender = timeouts.run(() => start(_Source([run])));
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');

    server.onSocket = (r) => r.ids.isEmpty ? _ack(r.ids) : null;
    final ids = run.add(3);
    sender.wake();
    await _until(() => server.withEvents.isNotEmpty, 'events on the socket');
    timeouts.fireLast();
    await _until(() => run.waiting.isEmpty, 'delivery');

    final sent = server.withEvents.toList();
    expect([for (final r in sent) r.viaSocket], [true, false]);
    expect([for (final r in sent) r.ids], [ids, ids]);
    await _until(() => server.closedSockets == 1, 'closed silent socket');
  });

  test('wake() after a suspension gives up a socket with an overdue reply',
      () async {
    server.hasSocket = true;
    final run = _Run('a', server.url);
    // A suspended app: the timer for the reply does not fire.
    const timeout = Duration(milliseconds: 400);
    final sender = _HeldTimeouts(timeout).run(() => start(_Source([run]),
        timing: const LiveSenderTiming(
            replyTimeout: timeout,
            socketHeartbeat: Duration(milliseconds: 40),
            httpsHeartbeat: Duration(milliseconds: 60))));
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');
    server.onSocket = (r) => null;
    run.add(1);
    sender.wake();
    await _until(() => server.withEvents.isNotEmpty, 'events on the socket');
    sender.wake();
    await _pause(450);
    expect(run.waiting, hasLength(1));

    sender.wake();
    await _until(() => run.waiting.isEmpty, 'delivery');
    expect([for (final r in server.withEvents) r.viaSocket], [true, false]);
  });

  test('goes on over HTTPS when the socket closes, then opens a new one',
      () async {
    server.hasSocket = true;
    final run = _Run('a', server.url);
    final delivered = Completer<void>();
    var attempts = 0;
    final sender = start(_Source([run]), connectSocket: (uri, headers) async {
      if (++attempts > 1) await delivered.future;
      return WebSocket.connect(uri.toString(), headers: headers);
    },
        timing: const LiveSenderTiming(
          socketHeartbeat: Duration(milliseconds: 40),
          httpsHeartbeat: Duration(milliseconds: 40),
          socketRetry: Duration(milliseconds: 100),
        ));
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');

    await server.sockets.single.close();
    await _until(() => server.closedSockets == 1, 'close');
    run.add(1);
    sender.wake();
    await _until(() => run.waiting.isEmpty, 'delivery');
    expect(server.withEvents.single.viaSocket, isFalse);

    delivered.complete();
    await _until(() => server.upgrades.length == 2, 'second socket');
    final before = server.received.length;
    await _until(() => server.received.skip(before).any((r) => r.viaSocket),
        'heartbeat on it');
  });

  test('keeps the order over several batches', () async {
    final run = _Run('a', server.url, events: 250);
    final all = [for (final e in run.waiting) e.id];
    start(_Source([run]));
    await _until(() => run.waiting.isEmpty, 'delivery');
    expect(server.ids, all);
    expect([for (final r in server.withEvents) r.ids.length], [100, 100, 50]);
  });

  test('sends an event without a result again', () async {
    var first = true;
    server.onPost = (r) {
      final ids = first ? [r.ids.first, r.ids.last] : r.ids;
      first = false;
      return (200, _noHeaders, _ack(ids));
    };
    final run = _Run('a', server.url, events: 3);
    start(_Source([run]));
    await _until(() => run.waiting.isEmpty, 'delivery');
    expect([
      for (final r in server.withEvents) r.ids
    ], [
      ['a-1', 'a-2', 'a-3'],
      ['a-2'],
    ]);
  });

  test('backs off when an ack settles nothing', () async {
    server.onPost = (r) => (200, _noHeaders, _ack(const []));
    start(_Source([_Run('a', server.url, events: 1)]));
    await _until(() => server.received.length >= 3, 'three attempts');
    expect(server.received[2].at.difference(server.received[0].at),
        greaterThan(const Duration(milliseconds: 150)));
  });

  test('401 stops that run only', () async {
    server.onPost = (r) => r.token == 'Bearer old'
        ? (401, _noHeaders, {'ok': false, 'reason': 'unauthorized'})
        : (200, _noHeaders, _ack(r.ids));
    final old = _Run('a', server.url, token: 'old', events: 2, open: false);
    final next = _Run('b', server.url, events: 1);
    start(_Source([old, next]));
    await _until(() => next.waiting.isEmpty, 'delivery');
    expect(old.stopped, LiveStopReason.unauthorized);
    expect(old.waiting, hasLength(2));
    expect(next.stopped, isNull);
    expect(server.withEvents.where((r) => r.ids.contains('a-1')), hasLength(1));
  });

  test('a stop reason on the socket stops the run', () async {
    server.hasSocket = true;
    final run = _Run('a', server.url);
    final sender = start(_Source([run]));
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');
    server.onSocket = (r) => {'type': 'error', 'ok': false, 'reason': 'closed'};
    run.add(1);
    sender.wake();
    await _until(() => run.stopped != null, 'stop');
    expect(run.stopped, LiveStopReason.closed);
    expect(run.waiting, hasLength(1));
  });

  test('413 sends smaller batches', () async {
    server.onPost = (r) => r.ids.length > 30
        ? (413, _noHeaders, '<html>too large</html>')
        : (200, _noHeaders, _ack(r.ids));
    final run = _Run('a', server.url, events: 100);
    final all = [for (final e in run.waiting) e.id];
    start(_Source([run]));
    await _until(() => run.waiting.isEmpty, 'delivery');
    final sizes = [for (final r in server.withEvents) r.ids.length];
    expect(sizes.take(3), [100, 50, 25]);
    expect([
      for (final r in server.withEvents)
        if (r.ids.length <= 30) ...r.ids
    ], all);
  });

  test('413 for a single event backs off', () async {
    server.onPost = (r) => (413, _noHeaders, '');
    start(_Source([_Run('a', server.url, events: 1)]));
    await _until(() => server.received.length >= 3, 'three attempts');
    expect(server.received[2].at.difference(server.received[0].at),
        greaterThan(const Duration(milliseconds: 150)));
  });

  test('429 pauses as long as asked, wake() or not', () async {
    var first = true;
    server.onPost = (r) {
      final limited = first;
      first = false;
      return limited
          ? (429, const {'Retry-After': '1'}, '')
          : (200, _noHeaders, _ack(r.ids));
    };
    final run = _Run('a', server.url, events: 1);
    final sender = start(_Source([run]));
    final waker =
        Timer.periodic(const Duration(milliseconds: 20), (_) => sender.wake());
    addTearDown(waker.cancel);
    await _until(() => run.waiting.isEmpty, 'delivery');
    final [limited, sent, ...] = server.received;
    expect(sent.at.difference(limited.at),
        greaterThan(const Duration(milliseconds: 950)));
  });

  test('rate_limited on the socket pauses HTTPS too', () async {
    server.hasSocket = true;
    final run = _Run('a', server.url);
    final sender = start(_Source([run]));
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');
    server.onSocket = (r) => {
          'type': 'error',
          'ok': false,
          'reason': 'rate_limited',
          'retry_after': 1,
        };
    run.add(1);
    sender.wake();
    await _until(() => run.waiting.isEmpty, 'delivery');
    final limited = server.received.lastWhere((r) => r.viaSocket);
    final next = server.received[server.received.indexOf(limited) + 1];
    expect(next.at.difference(limited.at),
        greaterThan(const Duration(milliseconds: 950)));
  });

  test('delivers in order once the server is back', () async {
    await server.stop();
    final run = _Run('a', server.url, events: 1);
    final sender = start(_Source([run]));
    await _pause(300);
    run.add(2);
    await server.start(server.port);
    sender.wake();
    await _until(() => run.waiting.isEmpty, 'delivery');
    expect(server.ids, ['a-1', 'a-2', 'a-3']);
  });

  test('wake() during a backoff tries soon, many calls do not flood', () async {
    server.onPost = (r) => (503, _noHeaders, '');
    final sender = start(_Source([_Run('a', server.url, events: 1)]),
        timing: const LiveSenderTiming(
          minGap: Duration(milliseconds: 200),
          backoffStart: Duration(seconds: 20),
        ));
    await _until(() => server.received.length == 1, 'first attempt');
    final waker =
        Timer.periodic(const Duration(milliseconds: 5), (_) => sender.wake());
    addTearDown(waker.cancel);
    await _until(() => server.received.length >= 4, 'more attempts');
    expect(server.received[3].at.difference(server.received[0].at),
        greaterThan(const Duration(milliseconds: 500)));
  });

  test('closes the socket and rests when there is nothing to send', () async {
    server.hasSocket = true;
    final run = _Run('a', server.url);
    final source = _Source([run]);
    final sender = start(source);
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');

    run.open = false;
    await _until(() => server.closedSockets == 1, 'closed socket');
    final calls = source.calls;
    await _pause(200);
    expect(source.calls, calls);

    run.add(1);
    sender.wake();
    await _until(() => run.waiting.isEmpty, 'delivery');
  });

  test('leftovers of another match leave the socket of the open one alone',
      () async {
    server.hasSocket = true;
    final old = _Run('a', server.url, token: 'old', open: false);
    final run = _Run('b', server.url);
    final sender = start(_Source([old, run]));
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');

    old.add(1);
    sender.wake();
    await _until(() => old.waiting.isEmpty, 'delivery');
    run.add(1);
    sender.wake();
    await _until(() => run.waiting.isEmpty, 'delivery');

    expect([for (final r in server.withEvents) (r.viaSocket, r.token)],
        [(false, 'Bearer old'), (true, 'Bearer secret-token')]);
    expect(server.upgrades, hasLength(1));
  });

  test('a new match gets its own socket', () async {
    server.hasSocket = true;
    final old = _Run('a', server.url, token: 'old');
    final source = _Source([old]);
    final sender = start(source);
    await _until(() => server.received.any((r) => r.viaSocket), 'socket');

    old.open = false;
    source.runs.add(_Run('b', server.url));
    sender.wake();
    await _until(
        () => server.received
            .any((r) => r.viaSocket && r.token == 'Bearer secret-token'),
        'second socket');
    await _until(() => server.closedSockets == 1, 'closed old socket');
    expect(server.upgrades, hasLength(2));
  });

  test('dispose during a request ends everything', () async {
    final reply = Completer<void>();
    server.onPost = (r) async {
      await reply.future;
      return (200, _noHeaders, _ack(r.ids));
    };
    final run = _Run('a', server.url, events: 1);
    final source = _Source([run]);
    final sender = start(source);
    await _until(() => server.received.isNotEmpty, 'request');

    sender.dispose();
    final calls = source.calls;
    reply.complete();
    sender.wake();
    await _pause(300);

    expect(source.calls, calls);
    expect(run.waiting, hasLength(1));
    expect(server.received, hasLength(1));
  });
}
