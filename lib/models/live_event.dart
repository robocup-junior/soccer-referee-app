import 'dart:convert';

/// Data types of the live event format v1. The format itself, shared with the
/// scoreboard, is described in docs/ai/08_LIVE_EVENTS.md.

/// The `live_events` version this app speaks.
const int kLiveEventsVersion = 1;

String liveTimestamp(DateTime time) {
  final utc = time.toUtc();
  return DateTime.fromMillisecondsSinceEpoch(utc.millisecondsSinceEpoch,
          isUtc: true)
      .toIso8601String();
}

/// Match state as sent with every event (after it) and every heartbeat.
class LiveState {
  const LiveState({
    required this.stage,
    required this.gameMs,
    required this.remainingMs,
    required this.running,
    required this.home,
    required this.away,
  });

  static const fullTime = 'full_time';

  /// In the order of `MatchStage`.
  static const stages = ['first_half', 'half_time', 'second_half', fullTime];

  final String stage;
  final int gameMs;
  final int remainingMs;
  final bool running;
  final int home;
  final int away;

  Map<String, dynamic> toJson() => {
        'stage': stage,
        'game_ms': gameMs,
        'remaining_ms': remainingMs,
        'running': running,
        'home': home,
        'away': away,
      };
}

/// A robot off the field: [gameMs] is the play time it was taken off at.
class LiveRobotOut {
  const LiveRobotOut({
    required this.side,
    required this.robot,
    required this.gameMs,
    required this.penaltyMs,
  });

  final String side;
  final int robot;
  final int gameMs;

  /// Null when the scoreboard does not know the length of the penalty.
  final int? penaltyMs;

  static LiveRobotOut? _tryParse(Object? json) => switch (json) {
        {
          'side': final String side,
          'robot': final int robot && >= 1 && <= 5,
          'game_ms': final int gameMs && >= 0,
          'penalty_ms': final int? penaltyMs,
        }
            when side == 'home' || side == 'away' =>
          LiveRobotOut(
              side: side, robot: robot, gameMs: gameMs, penaltyMs: penaltyMs),
        _ => null,
      };

  Map<String, dynamic> toJson() => {
        'side': side,
        'robot': robot,
        'game_ms': gameMs,
        'penalty_ms': penaltyMs,
      };
}

/// The match in progress at a fixture as the scoreboard knows it, so that
/// another phone can continue it (`live` in `GET match/`).
class LiveMatch {
  const LiveMatch._({
    required this.key,
    required this.run,
    required this.seq,
    required this.state,
    required this.at,
    required this.lastSeenAt,
    required this.robotsOut,
  });

  // A team score has to fit the modules' one-byte field and two digits.
  static const _maxScore = 99;
  static const _maxAgeMs = Duration.millisecondsPerDay;

  final String key;
  final String run;
  final int seq;
  final LiveState state;

  /// When [state] was true.
  final DateTime at;

  /// When the scoreboard last heard from the phone.
  final DateTime lastSeenAt;
  final List<LiveRobotOut> robotsOut;

  /// Null for anything but a complete object: a match is never continued from
  /// half of its state. [receivedAt] is what the ages in it count from.
  static LiveMatch? tryParse(Object? json, DateTime receivedAt) {
    if (json
        case {
          'key': final String key,
          'run': final String run,
          'seq': final int seq && >= 1,
          'stage': final String stage,
          'game_ms': final int gameMs && >= 0,
          'remaining_ms': final int remainingMs && >= 0,
          'running': final bool running,
          'home': final int home && >= 0 && <= _maxScore,
          'away': final int away && >= 0 && <= _maxScore,
          'age_ms': final int ageMs && >= 0,
          'last_seen_ms': final int lastSeenMs && >= 0,
          'robots_out': final List<Object?> robots,
        } when LiveState.stages.contains(stage)) {
      final robotsOut =
          robots.map(LiveRobotOut._tryParse).nonNulls.toList(growable: false);
      if (robotsOut.length != robots.length) return null;
      DateTime before(int ms) =>
          receivedAt.subtract(Duration(milliseconds: ms.clamp(0, _maxAgeMs)));
      return LiveMatch._(
        key: key,
        run: run,
        seq: seq,
        state: LiveState(
            stage: stage,
            gameMs: gameMs,
            remainingMs: remainingMs,
            running: running,
            home: home,
            away: away),
        at: before(ageMs),
        lastSeenAt: before(lastSeenMs),
        robotsOut: robotsOut,
      );
    }
    return null;
  }
}

/// One recorded event. [body] is the payload without `key` until the event is
/// signed; from then on [payload] holds the exact signed text.
class LiveEvent {
  LiveEvent({required this.id, required this.seq, required this.body});

  final String id;
  final int seq;
  Map<String, dynamic>? body;
  String? payload;
  String? sig;

  bool get isSigned => payload != null && sig != null;

  Map<String, dynamic> toWire() => {'payload': payload, 'sig': sig};

  Map<String, dynamic> toJson() => {
        'id': id,
        'seq': seq,
        if (isSigned) ...toWire() else 'body': body,
      };

  factory LiveEvent.fromJson(Map<String, dynamic> json) => LiveEvent(
        id: json['id'] as String,
        seq: (json['seq'] as num).toInt(),
        body: json['body'] as Map<String, dynamic>?,
      )
        ..payload = json['payload'] as String?
        ..sig = json['sig'] as String?;
}

/// A goal of the current run that was not removed, as it was when entered.
class LiveGoal {
  LiveGoal({
    required this.id,
    required this.at,
    required this.gameMs,
    required this.home,
    required this.away,
    required this.automatic,
    this.confirmedAfter,
  });

  final String id;
  final DateTime at;
  final int gameMs;

  /// Score after this goal.
  final int home;
  final int away;

  /// Given by the no-show rule, not entered by the referee.
  final bool automatic;

  /// Id of the goal before this one, once the referee said that both count.
  String? confirmedAfter;

  Map<String, dynamic> toJson() => {
        'id': id,
        'at': liveTimestamp(at),
        'game_ms': gameMs,
        'home': home,
        'away': away,
        'automatic': automatic,
        'confirmed_after': confirmedAfter,
      };

  factory LiveGoal.fromJson(Map<String, dynamic> json) => LiveGoal(
        id: json['id'] as String,
        at: DateTime.parse(json['at'] as String),
        gameMs: json['game_ms'] as int,
        home: json['home'] as int,
        away: json['away'] as int,
        automatic: json['automatic'] as bool,
        confirmedAfter: json['confirmed_after'] as String?,
      );
}

/// Two goals of one side so close together that one may be a mistake. Both
/// count until the referee removes one.
class DoubleGoal {
  const DoubleGoal(
      {required this.side, required this.first, required this.second});

  static const maxGap = Duration(milliseconds: 5000);

  /// `home` or `away`.
  final String side;
  final LiveGoal first;
  final LiveGoal second;

  Duration get gap => second.at.difference(first.at).abs();

  @override
  bool operator ==(Object other) =>
      other is DoubleGoal &&
      other.first.id == first.id &&
      other.second.id == second.id;

  @override
  int get hashCode => Object.hash(first.id, second.id);

  /// The unresolved pairs in one side's [goals], which are in order.
  static Iterable<DoubleGoal> among(String side, List<LiveGoal> goals) sync* {
    LiveGoal? previous;
    for (final goal in goals.where((g) => !g.automatic)) {
      if (previous != null && goal.confirmedAfter != previous.id) {
        final pair = DoubleGoal(side: side, first: previous, second: goal);
        if (pair.gap <= maxGap) yield pair;
      }
      previous = goal;
    }
  }
}

/// Why the scoreboard takes no more events for a run.
enum LiveStopReason {
  unauthorized,
  closed,
  archived,
  invalid;

  /// The stop reason for an HTTP status, or null when sending should go on.
  static LiveStopReason? forStatus(int status) => switch (status) {
        401 => unauthorized,
        410 => closed,
        423 => archived,
        422 => invalid,
        _ => null,
      };

  /// The stop reason for the `reason` of a socket error message.
  static LiveStopReason? forReason(String? reason) =>
      values.where((r) => r.name == reason).firstOrNull;
}

/// The scoreboard's answer for one event.
class LiveEventResult {
  const LiveEventResult({required this.id, required this.status, this.reason});

  final String id;
  final String status;
  final String? reason;

  bool get isDelivered => status == 'accepted' || status == 'duplicate';
  bool get isRejected => status == 'rejected';

  static LiveEventResult? tryParse(Object? json) => switch (json) {
        {'id': final String id, 'status': final String status} =>
          LiveEventResult(
              id: id, status: status, reason: json['reason']?.toString()),
        _ => null,
      };
}

/// What to send next: up to 100 signed events of one run, or none for a
/// heartbeat.
class LiveBatch {
  const LiveBatch({
    required this.runId,
    required this.baseUrl,
    required this.token,
    required this.key,
    required this.clock,
    required this.events,
  });

  static const maxEvents = 100;

  final String runId;
  final String baseUrl;
  final String token;
  final String key;

  /// Current clock, null when [runId] is not the match open on this phone.
  final LiveState? clock;
  final List<LiveEvent> events;

  String encode(DateTime sentAt) => jsonEncode({
        'type': 'events',
        'key': key,
        'sent_at': liveTimestamp(sentAt),
        'clock': clock == null ? null : {'run': runId, ...clock!.toJson()},
        'events': [for (final e in events) e.toWire()],
      });
}

/// Where the sender gets its batches and reports what became of them.
abstract interface class LiveEventSource {
  /// The next batch: the oldest run with signed waiting events, else a
  /// heartbeat for a match in progress, else null (nothing to send).
  LiveBatch? nextBatch({int limit = LiveBatch.maxEvents});

  /// Settle events. Events without a result stay waiting.
  void applyResults(String runId, List<LiveEventResult> results);

  /// The scoreboard refuses this run; its events are kept but not sent.
  void stopRun(String runId, LiveStopReason reason);
}
