import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:rcj_scoreboard/models/live_event.dart';

typedef LiveSocketConnector = Future<WebSocket> Function(
    Uri uri, Map<String, String> headers);

/// Shortened in tests only.
class LiveSenderTiming {
  const LiveSenderTiming({
    this.socketHeartbeat = const Duration(seconds: 2),
    this.httpsHeartbeat = const Duration(seconds: 3),
    this.replyTimeout = const Duration(seconds: 5),
    this.httpsEventsTimeout = const Duration(seconds: 15),
    this.minGap = const Duration(seconds: 1),
    this.backoffStart = const Duration(seconds: 1),
    this.backoffMax = const Duration(seconds: 30),
    this.socketRetry = const Duration(seconds: 30),
  });

  final Duration socketHeartbeat;
  final Duration httpsHeartbeat;

  /// For a reply on the socket, opening it, and a heartbeat over HTTPS.
  final Duration replyTimeout;
  final Duration httpsEventsTimeout;

  /// Between two attempts when only [LiveSender.wake] asks for the second.
  final Duration minGap;
  final Duration backoffStart;
  final Duration backoffMax;

  /// Average; spread by a sixth either way.
  final Duration socketRetry;
}

/// Sends the batches of a [LiveEventSource] to the scoreboard, one at a time,
/// over the WebSocket when it is open and over HTTPS otherwise. See
/// docs/ai/08_LIVE_EVENTS.md.
class LiveSender {
  LiveSender(
    LiveEventSource source, {
    http.Client? httpClient,
    LiveSocketConnector? connectSocket,
    Random? random,
    @visibleForTesting LiveSenderTiming timing = const LiveSenderTiming(),
  })  : _source = source,
        _httpClient = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null,
        _connectSocket = connectSocket ??
            ((uri, headers) =>
                WebSocket.connect(uri.toString(), headers: headers)),
        _random = random ?? Random(),
        _timing = timing;

  static const _socketPath = '/api/v1/soccer/match/live/';
  static const _eventsPath = '/api/v1/soccer/match/events/';
  static const _limitRecovery = 5;
  static const _unusedSocketAge = Duration(seconds: 10);

  final LiveEventSource _source;
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final LiveSocketConnector _connectSocket;
  final Random _random;
  final LiveSenderTiming _timing;

  /// Time of the last ack from the scoreboard, null before the first.
  final ValueNotifier<DateTime?> lastAckAt = ValueNotifier(null);

  bool _disposed = false;
  bool _running = false;

  /// [wake] was called since the last send.
  bool _woken = false;
  _Wait? _wait;
  _Link? _link;

  /// Runs since the last send; stopped before the first one.
  final Stopwatch _sinceSend = Stopwatch();
  int _limit = LiveBatch.maxEvents;
  int _failures = 0;

  /// New events, a new match, or the app came back to the foreground: send
  /// now, unless the scoreboard asked for a pause. Cheap; never sends inside
  /// the caller's stack.
  void wake() {
    if (_disposed) return;
    _woken = true;
    if (_running) {
      _wait?.wake();
    } else {
      _running = true;
      scheduleMicrotask(_run);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _wait?.end();
    _dropLink();
    if (_ownsHttpClient) _httpClient.close();
    lastAckAt.dispose();
  }

  Future<void> _run() async {
    while (!_disposed) {
      try {
        final batch = _source.nextBatch(limit: _limit);
        if (batch == null) {
          _dropLink();
          _running = false;
          return;
        }
        await _step(batch);
      } catch (e, stack) {
        // Only the type: a message could quote a header.
        debugPrint('LiveSender: ${e.runtimeType}\n$stack');
        _sinceSend.start();
        await _backOff();
      }
    }
  }

  /// Sends [batch] and deals with the reply, or waits a while if it is a
  /// heartbeat that is not due.
  Future<void> _step(LiveBatch batch) async {
    final events = batch.events;
    final link = _openLinkFor(batch);
    if (events.isEmpty && _sinceSend.isRunning) {
      final interval = _woken
          ? _timing.minGap
          : link != null
              ? _timing.socketHeartbeat
              : _timing.httpsHeartbeat;
      final left = interval - _sinceSend.elapsed;
      if (left > Duration.zero) {
        await _sleep(left);
        return;
      }
    }

    _woken = false;
    _sinceSend
      ..reset()
      ..start();
    final reply =
        await (link != null ? _viaSocket(link, batch) : _viaHttps(batch));
    if (_disposed) return;
    // Acks name no batch, so after a missing one the socket is of no use. The
    // server closes it after an error.
    if (link != null && reply?.results == null) link.drop();

    if (reply?.results case final results?) {
      _source.applyResults(batch.runId, results);
      if (_disposed) return;
      lastAckAt.value = DateTime.now();
      _limit = min(LiveBatch.maxEvents, _limit + _limitRecovery);
      final settled = {
        for (final r in results)
          if (r.isDelivered || r.isRejected) r.id
      };
      if (events.isEmpty || events.any((e) => settled.contains(e.id))) {
        _failures = 0;
      } else {
        await _backOff();
      }
    } else if (reply?.stop case final stop?) {
      _source.stopRun(batch.runId, stop);
    } else if (reply?.retryAfter case final pause?) {
      await (_wait = _Wait(pause, wakeable: false)).done;
    } else if (reply != null && reply.tooLarge && events.length > 1) {
      _limit = events.length ~/ 2;
    } else if (link == null) {
      await _backOff();
    }
    // A failure on the socket goes on over HTTPS at once.
  }

  Future<void> _sleep(Duration time) =>
      (_wait = _Wait(time, wakeable: true)).done;

  /// Waits longer after each failure. [wake] shortens it, but not below
  /// [LiveSenderTiming.minGap] after the last attempt.
  Future<void> _backOff() async {
    final step = _timing.backoffStart * pow(2, min(_failures++, 16));
    final full = _sinceSend.elapsed +
        (step < _timing.backoffMax ? step : _timing.backoffMax) *
            (0.75 + _random.nextDouble() / 4);
    while (!_disposed) {
      final left = (_woken ? _timing.minGap : full) - _sinceSend.elapsed;
      if (left <= Duration.zero) return;
      await _sleep(left);
    }
  }

  Map<String, String> _headers(String token) =>
      {'Authorization': 'Bearer $token'};

  Future<_Reply?> _viaHttps(LiveBatch batch) {
    final wait = _Wait(
        batch.events.isEmpty
            ? _timing.replyTimeout
            : _timing.httpsEventsTimeout,
        wakeable: false);
    _wait = wait;
    Future<_Reply> post() async {
      final request = http.AbortableRequest(
          'POST', Uri.parse(batch.baseUrl).replace(path: _eventsPath),
          abortTrigger: wait.done)
        ..headers.addAll({
          ..._headers(batch.token),
          'Content-Type': 'application/json',
        })
        ..body = batch.encode(DateTime.now());
      return _Reply.fromHttp(
          await http.Response.fromStream(await _httpClient.send(request)));
    }

    post().then(wait.end, onError: (_) => wait.end());
    return wait.done;
  }

  Future<_Reply?> _viaSocket(_Link link, LiveBatch batch) async {
    final message = batch.encode(DateTime.now());
    final wait = _Wait(_timing.replyTimeout, wakeable: false);
    _wait = link.reply = wait;
    link.age.reset();
    try {
      link.socket!.add(message);
    } catch (_) {
      wait.end();
    }
    final reply = await wait.done;
    link.reply = null;
    return reply;
  }

  /// The link to use for [batch], or null for HTTPS. Starts connecting when
  /// there should be a socket and there is none.
  _Link? _openLinkFor(LiveBatch batch) {
    final link = _link;
    if (link != null && link.isFor(batch)) {
      if (link.socket != null) return link;
      if (!link.dropped || link.age.elapsed < link.retryIn) return null;
    } else if (link != null &&
        batch.clock == null &&
        batch.events.isNotEmpty &&
        link.age.elapsed < _unusedSocketAge) {
      // Leftovers of an earlier match; the socket stays with the open one.
      return null;
    }
    link?.drop();
    _connect(batch);
    return null;
  }

  void _connect(LiveBatch batch) {
    final base = Uri.parse(batch.baseUrl);
    final uri = Uri(
      scheme: base.isScheme('http') ? 'ws' : 'wss',
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: _socketPath,
    );
    final link = _link = _Link(batch.baseUrl, batch.token,
        retryIn: _timing.socketRetry * (5 / 6 + _random.nextDouble() / 3),
        timeout: _timing.replyTimeout);
    Future.sync(() => _connectSocket(uri, _headers(batch.token)))
        .then(link.opened, onError: (_) => link.drop());
  }

  void _dropLink() {
    _link?.drop();
    _link = null;
  }
}

/// One attempt at a socket for one server and token.
class _Link {
  _Link(this.baseUrl, this.token,
      {required this.retryIn, required Duration timeout}) {
    _connectTimer = Timer(timeout, drop);
  }

  final String baseUrl;
  final String token;

  /// Time from [drop] to the next attempt.
  final Duration retryIn;
  late final Timer _connectTimer;

  /// Since the start, the last batch, or [drop].
  final Stopwatch age = Stopwatch()..start();

  /// Null while connecting and once [dropped].
  WebSocket? socket;
  bool dropped = false;

  /// The batch waiting for its reply.
  _Wait? reply;

  bool isFor(LiveBatch batch) =>
      baseUrl == batch.baseUrl && token == batch.token;

  void opened(WebSocket opened) {
    _connectTimer.cancel();
    opened.done.ignore();
    // Listening also lets a socket that came too late finish its close.
    opened.listen(_onMessage, onError: (_) => drop(), onDone: drop);
    if (dropped) {
      opened.close().ignore();
    } else {
      socket = opened;
    }
  }

  void _onMessage(dynamic message) {
    final parsed = _Reply.fromSocket(message);
    if (parsed != null) reply?.end(parsed);
  }

  void drop() {
    if (dropped) return;
    dropped = true;
    _connectTimer.cancel();
    age.reset();
    reply?.end();
    reply = null;
    socket?.close().ignore();
    socket = null;
  }
}

/// A wait for time to pass or for a reply, whichever comes first.
class _Wait {
  _Wait(Duration time, {required this.wakeable})
      : _until = DateTime.now().add(time) {
    _timer = Timer(time, end);
  }

  final bool wakeable;
  final DateTime _until;
  final Completer<_Reply?> _done = Completer();
  late final Timer _timer;

  Future<_Reply?> get done => _done.future;

  /// Timers stand still while the phone suspends the app, so a wait that is
  /// not [wakeable] may be over by the clock.
  void wake() {
    if (wakeable || !DateTime.now().isBefore(_until)) end();
  }

  void end([_Reply? reply]) {
    _timer.cancel();
    if (!_done.isCompleted) _done.complete(reply);
  }
}

/// A reply of the scoreboard. All fields empty: a failure to retry.
class _Reply {
  const _Reply({
    this.results,
    this.stop,
    this.retryAfter,
    this.tooLarge = false,
  });

  /// Set for an ack.
  final List<LiveEventResult>? results;
  final LiveStopReason? stop;
  final Duration? retryAfter;
  final bool tooLarge;

  static _Reply fromHttp(http.Response response) {
    final status = response.statusCode;
    if (status == 200) {
      return _ack(
          _decode(utf8.decode(response.bodyBytes, allowMalformed: true)));
    }
    return _Reply(
      stop: LiveStopReason.forStatus(status),
      retryAfter: status == 429
          ? _pause(int.tryParse(response.headers['retry-after']?.trim() ?? ''))
          : null,
      tooLarge: status == 413,
    );
  }

  /// Null for a message that is no reply.
  static _Reply? fromSocket(Object? message) {
    final json = message is String ? _decode(message) : null;
    if (json == null) return null;
    if (json['type'] == 'ack') return _ack(json);
    if (json['type'] != 'error') return null;
    final reason = json['reason']?.toString();
    final seconds = json['retry_after'];
    return _Reply(
      stop: LiveStopReason.forReason(reason),
      retryAfter: reason == 'rate_limited'
          ? _pause(seconds is num ? seconds : null)
          : null,
      tooLarge: reason == 'too_large',
    );
  }

  static _Reply _ack(Map<String, dynamic>? json) {
    final results = json?['results'];
    if (json?['ok'] != true || results is! List) return const _Reply();
    return _Reply(
        results: results
            .map(LiveEventResult.tryParse)
            .whereType<LiveEventResult>()
            .toList());
  }

  static Map<String, dynamic>? _decode(String text) {
    try {
      final json = jsonDecode(text);
      return json is Map<String, dynamic> ? json : null;
    } on FormatException {
      return null;
    }
  }

  static Duration _pause(num? seconds) =>
      Duration(seconds: (seconds ?? 10).clamp(1, 300).ceil());
}
