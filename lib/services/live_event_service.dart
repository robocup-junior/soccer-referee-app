import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:rcj_scoreboard/models/live_event.dart';
import 'package:rcj_scoreboard/services/device_identity.dart';
import 'package:rcj_scoreboard/services/live_sender.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// One playing of a match, with the events the scoreboard has not taken yet.
/// Holds its own token and address, so it can be delivered after the referee
/// moved on to another match.
class _LiveRun {
  _LiveRun({
    required this.id,
    required this.order,
    required this.created,
    required this.baseUrl,
    required this.token,
    required this.matchCode,
    this.key,
    this.nextSeq = 1,
    this.lastGameMs = 0,
    this.stopReason,
    Map<String, List<LiveGoal>>? openGoals,
    List<LiveEvent>? waiting,
    List<Map<String, dynamic>>? rejected,
  })  : openGoals = openGoals ?? {'home': [], 'away': []},
        waiting = waiting ?? [],
        rejected = rejected ?? [];

  final String id;
  // Creation order; phone time can jump and cannot order the runs.
  int order;
  final DateTime created;
  final String baseUrl;
  String token;
  final String matchCode;
  // Key of the phone's events in this run; null until the first is signed.
  String? key;
  int nextSeq;
  int lastGameMs;
  LiveStopReason? stopReason;
  // The goals not removed yet, per side, latest last.
  final Map<String, List<LiveGoal>> openGoals;
  final List<LiveEvent> waiting;
  final List<Map<String, dynamic>> rejected;

  /// Without [waiting]: every event is saved under its own key.
  Map<String, dynamic> toJson() => {
        'id': id,
        'order': order,
        'created': created.toUtc().toIso8601String(),
        'base_url': baseUrl,
        'token': token,
        'match_code': matchCode,
        'key': key,
        'next_seq': nextSeq,
        'last_game_ms': lastGameMs,
        'stop_reason': stopReason?.name,
        'open_goals': {
          for (final MapEntry(:key, :value) in openGoals.entries)
            key: [for (final g in value) g.toJson()],
        },
        'rejected': rejected,
      };

  factory _LiveRun.fromJson(Map<String, dynamic> json) => _LiveRun(
        id: json['id'] as String,
        order: json['order'] as int,
        created: DateTime.parse(json['created'] as String),
        baseUrl: json['base_url'] as String,
        token: json['token'] as String,
        matchCode: json['match_code'] as String,
        key: json['key'] as String?,
        nextSeq: json['next_seq'] as int,
        lastGameMs: json['last_game_ms'] as int,
        stopReason: LiveStopReason.forReason(json['stop_reason'] as String?),
        openGoals: {
          for (final side in ['home', 'away'])
            side: [
              for (final g in json['open_goals'][side] as List)
                LiveGoal.fromJson(g as Map<String, dynamic>),
            ],
        },
        rejected: [...(json['rejected'] as List).cast<Map<String, dynamic>>()],
      );
}

/// Records match actions as live events, keeps them on the phone until the
/// scoreboard has answered for them, and tells the referee how that is going.
///
/// [record] only adds to memory. Saving, signing and sending follow later, so
/// it can be called on the START/STOP path without holding up a robot command.
class LiveEventService with ChangeNotifier implements LiveEventSource {
  LiveEventService({
    DeviceIdentity? identity,
    LiveSender Function(LiveEventSource source)? createSender,
  }) : _identity = identity ?? DeviceIdentity() {
    _sender = (createSender ?? LiveSender.new)(this);
    _sender.lastAckAt.addListener(_changed);
  }

  static const _runKeyPrefix = 'live_run_';
  static const _eventKeyPrefix = 'live_event_';
  static String _runKey(_LiveRun run) => '$_runKeyPrefix${run.id}';
  static String _eventKey(_LiveRun run, LiveEvent event) =>
      '$_eventKeyPrefix${run.id}_${event.seq}';
  static const _keepRuns = Duration(days: 14);
  // Five missed HTTPS heartbeats: long enough that one slow request over venue
  // Wi-Fi does not flicker the status.
  static const _connectedFor = Duration(seconds: 15);
  static const _uuid = Uuid();

  final DeviceIdentity _identity;
  late final LiveSender _sender;
  SharedPreferences? _prefs;
  final List<_LiveRun> _runs = [];
  _LiveRun? _current;
  // What to write under each key; null removes it.
  final Map<String, Map<String, dynamic> Function()?> _unsaved = {};
  bool _saving = false;
  bool _signing = false;
  bool _disposed = false;

  /// Clock of the match on the screen; null while it sends no live events.
  LiveState? Function()? clock;

  String? get currentRunId => _current?.id;

  /// This phone's name in the live events; null until it was read or made.
  String? get phoneKey => _identity.publicKey;

  /// Game time of the last event of the current run.
  int? get lastGameMs => _current?.lastGameMs;

  /// Goals of the current run that may have been entered twice, in the order
  /// they were entered.
  List<DoubleGoal> get doubleGoals => [
        for (final MapEntry(:key, :value)
            in _current?.openGoals.entries ?? const [])
          ...DoubleGoal.among(key, value),
      ]..sort((a, b) => a.second.at.compareTo(b.second.at));

  int get waitingCount => _runs.fold(0, (n, r) => n + r.waiting.length);
  int get rejectedCount => _runs.fold(0, (n, r) => n + r.rejected.length);

  // ---- recording ----

  /// Load the runs of earlier launches. Events recorded before this are kept.
  void attach(SharedPreferences prefs) {
    _prefs = prefs;
    final oldest = DateTime.now().subtract(_keepRuns);
    final stored = <_LiveRun>[];
    for (final key
        in prefs.getKeys().where((k) => k.startsWith(_runKeyPrefix)).toList()) {
      try {
        final run = _LiveRun.fromJson(
            jsonDecode(prefs.getString(key)!) as Map<String, dynamic>);
        if (run.created.isAfter(oldest)) {
          stored.add(run);
          continue;
        }
      } catch (e) {
        debugPrint(
            'LiveEventService: dropping unreadable run: ${e.runtimeType}');
      }
      _write(key, null);
    }
    _loadEvents(prefs, stored);
    stored.sort((a, b) => a.order.compareTo(b.order));
    if (stored.isNotEmpty) {
      for (final run in _runs) {
        run.order += stored.last.order;
        _saveRun(run);
      }
    }
    _runs.insertAll(0, stored);
    _flush();
    retry();
    _changed();
  }

  void _loadEvents(SharedPreferences prefs, List<_LiveRun> stored) {
    final runs = {for (final run in stored) run.id: run};
    for (final key in prefs
        .getKeys()
        .where((k) => k.startsWith(_eventKeyPrefix))
        .toList()) {
      final run =
          runs[key.substring(_eventKeyPrefix.length, key.lastIndexOf('_'))];
      try {
        run!.waiting.add(LiveEvent.fromJson(
            jsonDecode(prefs.getString(key)!) as Map<String, dynamic>));
      } catch (e) {
        debugPrint(
            'LiveEventService: dropping event without a run: ${e.runtimeType}');
        _write(key, null);
      }
    }
    for (final run in stored.where((r) => r.waiting.isNotEmpty)) {
      run.waiting.sort((a, b) => a.seq.compareTo(b.seq));
      run.nextSeq = max(run.nextSeq, run.waiting.last.seq + 1);
    }
  }

  /// Add an event to the current run. A `goal_removed` without a `goal_id`
  /// takes that side's latest goal.
  void record({
    required String matchCode,
    required String baseUrl,
    required String token,
    required String type,
    required DateTime at,
    required LiveState state,
    required Map<String, dynamic> data,
  }) {
    final run = _runFor(matchCode, baseUrl, token);
    final id = _uuid.v4();
    switch (type) {
      case 'goal':
        run.openGoals[data['side']]!.add(LiveGoal(
          id: id,
          at: DateTime.parse(liveTimestamp(at)),
          gameMs: state.gameMs,
          home: state.home,
          away: state.away,
          automatic: data['automatic'] as bool,
        ));
      case 'goal_removed':
        final goals = run.openGoals[data['side']]!;
        final goalId = data['goal_id'] ?? goals.lastOrNull?.id;
        goals.removeWhere((g) => g.id == goalId);
        data = {...data, 'goal_id': goalId};
      case 'goals_confirmed':
        final [first, second] = data['goal_ids'] as List<String>;
        run.openGoals.values
            .expand((goals) => goals)
            .where((g) => g.id == second)
            .firstOrNull
            ?.confirmedAfter = first;
    }
    final seq = run.nextSeq++;
    run.lastGameMs = state.gameMs;
    final event = LiveEvent(id: id, seq: seq, body: {
      'v': kLiveEventsVersion,
      'id': id,
      'match_code': matchCode,
      'run': run.id,
      'seq': seq,
      'type': type,
      'at': liveTimestamp(at),
      ...state.toJson(),
      'user_id': null,
      'data': data,
    });
    run.waiting.add(event);
    _saveEvent(run, event);
    _saveRun(run);
    unawaited(_sign());
    _changed();
  }

  _LiveRun _runFor(String matchCode, String baseUrl, String token) {
    final current = _current;
    if (current != null &&
        current.matchCode == matchCode &&
        current.baseUrl == baseUrl &&
        _isOwn(current)) {
      return current;
    }
    // An earlier run is finished for good once the next one begins.
    for (final run in _runs.where((r) => r.waiting.isEmpty).toList()) {
      if (run.rejected.isEmpty) _drop(run);
    }
    final run = _LiveRun(
      id: _uuid.v4(),
      order: _runs.isEmpty ? 1 : _runs.last.order + 1,
      created: DateTime.now(),
      baseUrl: baseUrl,
      token: token,
      matchCode: matchCode,
    );
    _runs.add(run);
    return _current = run;
  }

  /// False when the phone's key pair was replaced since the run began: the
  /// numbering has no gaps only within one key and run.
  bool _isOwn(_LiveRun run) =>
      run.key == null ||
      _identity.publicKey == null ||
      run.key == _identity.publicKey;

  /// The match is over or replaced: the next event begins a new run.
  void endRun() {
    if (_current == null) return;
    _current = null;
    _changed();
  }

  /// Continue the run of a match resumed after the app was closed. False when
  /// it is not known any more; the next event then begins a new run.
  bool resumeRun(String? runId) {
    final run = _runs.where((r) => r.id == runId && _isOwn(r)).firstOrNull;
    if (run == null) return false;
    _current = run;
    _sender.wake();
    _changed();
    return true;
  }

  /// The referee opened a link for this match: its waiting events go out with
  /// the new token.
  void adoptToken(String matchCode, String baseUrl, String token) {
    for (final run in _runs.where((r) =>
        r.matchCode == matchCode && r.baseUrl == baseUrl && r.token != token)) {
      run
        ..token = token
        ..stopReason = null;
      _saveRun(run);
      _sender.wake();
      _changed();
    }
  }

  /// Forget all runs, including events that were never delivered.
  void clear() {
    _current = null;
    _runs.toList().forEach(_drop);
    _changed();
  }

  /// Try again what had to wait, after the app came back to the front.
  void retry() {
    unawaited(_sign());
    // Nothing is sent before the key pair is known.
    unawaited(_identity.load().then((loaded) {
      if (loaded && !_disposed) _sender.wake();
    }));
  }

  // ---- saving and signing ----

  void _drop(_LiveRun run) {
    _runs.remove(run);
    _write(_runKey(run), null);
    for (final event in run.waiting) {
      _write(_eventKey(run, event), null);
    }
  }

  void _saveRun(_LiveRun run) => _write(_runKey(run), run.toJson);

  void _saveEvent(_LiveRun run, LiveEvent event) =>
      _write(_eventKey(run, event), event.toJson);

  void _write(String key, Map<String, dynamic> Function()? json) {
    _unsaved[key] = json;
    _flush();
  }

  /// Write in a microtask, so a burst of events is written once. This runs
  /// while robot commands leave: it must not grow with the waiting events.
  void _flush() {
    if (_saving) return;
    _saving = true;
    scheduleMicrotask(() {
      _saving = false;
      final prefs = _prefs;
      if (prefs == null) return;
      for (final MapEntry(:key, value: json) in _unsaved.entries) {
        unawaited(json == null
            ? prefs.remove(key)
            : prefs.setString(key, jsonEncode(json())));
      }
      _unsaved.clear();
    });
  }

  /// Sign waiting events one by one, in order. Without a key pair they stay
  /// unsigned until the next event or [retry].
  Future<void> _sign() async {
    if (_signing) return;
    _signing = true;
    try {
      while (true) {
        final next = _nextUnsigned();
        if (next == null || !await _identity.load()) return;
        final (run, event) = next;
        final key = _identity.publicKey!;
        final payload = jsonEncode({...event.body!, 'key': key});
        final sig = await _identity.sign(payload);
        if (_disposed) return;
        event
          ..payload = payload
          ..sig = sig
          ..body = null;
        final isFirst = run.key == null;
        run.key ??= key;
        if (_runs.contains(run)) {
          _saveEvent(run, event);
          if (isFirst) _saveRun(run);
        }
        _sender.wake();
      }
    } catch (e) {
      debugPrint('LiveEventService: signing failed: ${e.runtimeType}');
    } finally {
      _signing = false;
    }
  }

  (_LiveRun, LiveEvent)? _nextUnsigned() {
    for (final run in _runs) {
      for (final event in run.waiting) {
        if (!event.isSigned) return (run, event);
      }
    }
    return null;
  }

  // ---- LiveEventSource ----

  @override
  LiveBatch? nextBatch({int limit = LiveBatch.maxEvents}) {
    _checkStatus();
    final key = _identity.publicKey;
    if (key == null) return null;
    LiveBatch batch(_LiveRun run, List<LiveEvent> events) => LiveBatch(
          runId: run.id,
          baseUrl: run.baseUrl,
          token: run.token,
          key: key,
          clock: identical(run, _current) ? clock?.call() : null,
          events: events,
        );

    for (final run in _runs.where((r) => r.stopReason == null)) {
      final events =
          run.waiting.takeWhile((e) => e.isSigned).take(limit).toList();
      if (events.isNotEmpty) return batch(run, events);
    }
    final current = _current;
    if (current == null || current.stopReason != null) return null;
    final heartbeat = batch(current, const []);
    final state = heartbeat.clock;
    return state == null || state.stage == LiveState.fullTime
        ? null
        : heartbeat;
  }

  @override
  void applyResults(String runId, List<LiveEventResult> results) {
    final run = _runs.where((r) => r.id == runId).firstOrNull;
    if (run == null || results.isEmpty) return;
    for (final result in results) {
      final index = run.waiting.indexWhere((e) => e.id == result.id);
      if (index == -1 || !(result.isDelivered || result.isRejected)) continue;
      final event = run.waiting.removeAt(index);
      if (result.isRejected) {
        run.rejected.add({'event': event.toJson(), 'reason': result.reason});
        _saveRun(run);
      }
      _write(_eventKey(run, event), null);
    }
    _changed();
  }

  @override
  void stopRun(String runId, LiveStopReason reason) {
    final run = _runs.where((r) => r.id == runId).firstOrNull;
    if (run == null) return;
    run.stopReason = reason;
    _saveRun(run);
    _changed();
  }

  // ---- status for the referee ----

  /// Something the referee may want to act on.
  bool get needsAttention =>
      _current?.stopReason != null ||
      (_current?.rejected.isNotEmpty ?? false) ||
      (_current != null && !_isConnected && _expectsAnswers);

  bool get _isConnected {
    final last = _sender.lastAckAt.value;
    return last != null && DateTime.now().difference(last) < _connectedFor;
  }

  // After full time with nothing waiting there are no heartbeats to answer.
  bool get _expectsAnswers =>
      waitingCount > 0 || clock?.call()?.stage != LiveState.fullTime;

  /// Short line for the match screen; null when there is nothing to say.
  String? get status {
    final run = _current;
    if (run == null) return null;
    final waiting = waitingCount;
    return switch (run.stopReason) {
      LiveStopReason.unauthorized => 'Live scores stopped: link expired',
      LiveStopReason.closed ||
      LiveStopReason.archived =>
        'Live scores stopped: match closed',
      LiveStopReason.invalid => 'Live scores stopped: not accepted',
      null when run.rejected.isNotEmpty =>
        'Live scores: ${run.rejected.length} not accepted',
      null when _isConnected || !_expectsAnswers => 'Live scores sent',
      null when waiting > 0 => 'Live scores: $waiting waiting',
      null => 'Live scores: no connection',
    };
  }

  String? _notifiedStatus;

  /// A lost connection shows only as time passing without an answer; the sender
  /// asks for a batch before every attempt, which is often enough to look.
  void _checkStatus() {
    if (status != _notifiedStatus) _changed();
  }

  void _changed() {
    if (_disposed) return;
    _notifiedStatus = status;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _sender.dispose();
    super.dispose();
  }
}
