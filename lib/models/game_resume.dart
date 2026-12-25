// Part of game.dart: cold-resume snapshot build and restore (#45).
part of 'game.dart';

/// What a match clock showed at one moment. If it was [running] it has moved on
/// since, also from the first half into the break.
class ClockReading {
  const ClockReading({
    required this.stage,
    required this.remaining,
    required this.at,
    required this.running,
    required this.half,
    required this.halfTime,
  });

  final MatchStage stage;
  final int remaining;
  final DateTime at;
  final bool running;

  /// Lengths of a half and of the break, in seconds.
  final int half;
  final int halfTime;

  bool get inHalf =>
      stage == MatchStage.firstHalf || stage == MatchStage.secondHalf;

  /// What the clock shows at [time], under the rules of [Game._tickTimer].
  ({MatchStage stage, int remaining, bool running}) readAt(DateTime time) {
    if (!running) return (stage: stage, remaining: remaining, running: false);
    var left = remaining - math.max<int>(0, time.difference(at).inSeconds);
    var stageNow = stage;
    if (stageNow == MatchStage.firstHalf && left <= 0) {
      stageNow = MatchStage.halfTime;
      left += halfTime;
    }
    if (left > 0) return (stage: stageNow, remaining: left, running: true);
    return stageNow == MatchStage.halfTime
        ? (stage: MatchStage.secondHalf, remaining: half, running: false)
        : (stage: MatchStage.fullTime, remaining: 0, running: false);
  }
}

/// Snapshot build/restore: a killed app re-offers the match on the next launch.
extension GameResume on Game {
  MatchSnapshot _buildSnapshot() {
    // Nothing may replace the saved match before the referee decided about it.
    if (_pendingResume case final pending?) return pending;
    final config = scoreboardResultService.matchConfig;
    // For a resumed match the bound fixture is authoritative: a different
    // fixture opened mid-match must not redefine the persisted binding.
    final configUsable = config != null &&
        config.matchCode.isNotEmpty &&
        (!_sb.isBoundToResumed || config.matchCode == _sb.resumedMatchCode);
    final liveReferee = configUsable && _sb.homeTeamId != null;
    // A resumed match whose config hasn't surfaced yet is still a referee match.
    final pendingReferee = _sb.isBoundToResumed && _sb.homeTeamId != null;
    final isReferee = liveReferee || pendingReferee;
    return MatchSnapshot(
      stage: currentStage.name,
      remainingTime: _remainingTime,
      isTimeRunning: isTimeRunning,
      inGame: inGame,
      timerButtonText: timerButtonText,
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
      isRefereeMatch: isReferee,
      scoreboardMatchCode: isReferee
          ? (liveReferee ? config.matchCode : _sb.resumedMatchCode)
          : null,
      scoreboardVersion: isReferee
          ? (liveReferee ? config.version : _sb.resumedVersion)
          : null,
      scoreboardHomeTeamId: isReferee ? _sb.homeTeamId : null,
      scoreboardAwayTeamId: isReferee ? _sb.awayTeamId : null,
      liveRunId: liveEvents.currentRunId,
      clockStartedAtMs: _runClockStartedAt?.millisecondsSinceEpoch,
      clockStartRemaining: _runClockStartRemainingTime,
      noShowScoringTeamId: _noShowScoringTeamId,
      teams: teams
          .map((t) => TeamSnapshot(id: t.id, name: t.name, score: t.score))
          .toList(),
      modules: modules.map((m) => m.toSnapshot()).toList(),
    );
  }

  void _restoreTeamOrderAndInfo(List<TeamSnapshot> snaps) {
    // Game() builds [A, B]; a swapped match reversed the list. Reverse first,
    // then assign by id so names/scores land on the correct physical side.
    if (snaps.isNotEmpty && snaps.first.id == 'B' && teams.first.id == 'A') {
      teams = teams.reversed.toList();
    }
    for (final snap in snaps) {
      final team = _teamById(snap.id);
      if (team == null) continue;
      team.name = snap.name;
      team.score = snap.score;
    }
  }

  ClockReading savedClock(MatchSnapshot snapshot) {
    final startedAt = snapshot.clockStartedAtMs;
    final startRemaining = snapshot.clockStartRemaining;
    return ClockReading(
      stage: Game._stageFromName(snapshot.stage),
      remaining: snapshot.remainingTime,
      at: DateTime.fromMillisecondsSinceEpoch(
          startedAt == null || startRemaining == null
              ? snapshot.savedAtMs
              : startedAt + 1000 * (startRemaining - snapshot.remainingTime)),
      running: snapshot.isTimeRunning,
      half: periodTime,
      halfTime: halfTimeDuration,
    );
  }

  void _startClockFrom(ClockReading clock) {
    startTimer();
    _runClockStartedAt = clock.at;
  }

  /// Restore the match the referee chose to resume, robots STOPPED. A clock
  /// that was running ran on while the app was closed, and penalties and
  /// no-show goals with it. With [clockRanOn] false play had stopped with the
  /// app: the half continues where it was saved, with the clock stopped.
  void resumePendingMatch({bool clockRanOn = true}) {
    final snapshot = _pendingResume;
    if (snapshot == null) return;
    _pendingResume = null;
    final clock = savedClock(snapshot);
    final runs = clock.running && (clockRanOn || !clock.inHalf);
    NotificationService.cancelTimerAlerts();
    // The scoreboard knows the penalties being restored.
    _robotEventsHeld = true;
    persistence.suppress(() {
      currentStage = clock.stage;
      inGame = true;
      _restoreTeamOrderAndInfo(snapshot.teams);
      _noShowScoringTeamId = snapshot.noShowScoringTeamId;

      final byId = {for (final m in snapshot.modules) m.moduleId: m};
      for (final module in modules) {
        final snap = byId[module.moduleId];
        if (snap != null) module.restoreFromSnapshot(snap);
      }
      _robotEventsHeld = false;
      if (useIosBleUuid) {
        // A slot saved while still awaiting its UUID: resume its resolution.
        for (final m in _enabledModules
            .where((m) => m.hardwareMac.isNotEmpty && m.macAddress.isEmpty)) {
          iosPairing.pairByMac(m, m.hardwareMac,
              label: m.hasCustomLabel ? m.name : '');
        }
      }
      _restoreScoreboardBinding(snapshot);

      _remainingTime = clock.remaining;
      runs ? _startClockFrom(clock) : _haltClock();
      broadcastScore();
    });
    _resumeLiveRun(snapshot, clockStopped: clock.running && !runs);
    runs ? _catchUpClock() : persistence.flushNow();
    _notify();
  }

  /// Re-arm the final-result POST for a resumed referee match (#53). Drift
  /// guard keys on match_code only: a version bump is the same fixture.
  void _restoreScoreboardBinding(MatchSnapshot snapshot) {
    final resumedCode = snapshot.scoreboardMatchCode;
    final config = scoreboardResultService.matchConfig;
    final sameOrUnknown = config == null || config.matchCode == resumedCode;
    if (!snapshot.isRefereeMatch ||
        resumedCode == null ||
        resumedCode.isEmpty ||
        !sameOrUnknown) {
      // Non-referee match, or a DIFFERENT fixture is loaded: never POST.
      _sb.bindResumed(
          homeTeamId: null, awayTeamId: null, matchCode: null, version: null);
      _sb.suppressFinalResult = snapshot.isRefereeMatch;
      return;
    }
    _sb.bindResumed(
      homeTeamId: snapshot.scoreboardHomeTeamId,
      awayTeamId: snapshot.scoreboardAwayTeamId,
      matchCode: resumedCode,
      version: snapshot.scoreboardVersion,
    );
    if (config == null) {
      // Config not loaded yet: keep the POST suppressed until it arrives.
      _sb.suppressFinalResult = true;
      return;
    }
    _sb.appliedSignature = config.signature;
    _sb.suppressFinalResult = false;
  }

  /// Referee chose Discard: fresh match, snapshot cleared (awaited so an
  /// immediate kill can't re-offer the match).
  Future<void> discardPendingMatch() async {
    _pendingResume = null;
    NotificationService.cancelTimerAlerts();
    if (scoreboardResultService.matchConfig == null) _loadTimingDefaults();
    gameInit();
    setTeamToDefaultOrder();
    await persistence.clearAndWait();
    _notify();
  }

  /// Cold-launch restore of a referee match killed at full time before its
  /// result was submitted (RAVF003): scores, names/order and the binding only
  /// (the robots are off), then the review is re-offered.
  void _restoreFullTimeResultReview(MatchSnapshot snapshot) {
    persistence.suppress(() {
      currentStage = MatchStage.fullTime;
      inGame = true;
      _remainingTime = snapshot.remainingTime;
      _haltClock();
      _restoreTeamOrderAndInfo(snapshot.teams);
      // Snapshot mapping: the fallback while the fixture config is not loaded.
      _sb.bindResumed(
        homeTeamId: snapshot.scoreboardHomeTeamId,
        awayTeamId: snapshot.scoreboardAwayTeamId,
        matchCode: snapshot.scoreboardMatchCode,
        version: snapshot.scoreboardVersion,
      );
      final config = scoreboardResultService.matchConfig;
      if (config != null && config.matchCode == snapshot.scoreboardMatchCode) {
        // The live config is authoritative for sides and names: an organizer
        // side-swap during the kill window must not post the wrong "home".
        _sb.deriveSides(config);
        _applyTeamNames(config);
        _sb.appliedSignature = config.signature;
        _sb.suppressFinalResult = false;
        // Arm the delivery reset directly: a RESTORED full-time match IS the
        // match its queued result belongs to, so the unresolved-result gate of
        // _enterFullTimeResultReview does not apply.
        if (_sb.canSubmit(config)) _sb.fullTimeSignature = config.signature;
        _requestScoreboardResultReview();
      } else {
        _sb.suppressFinalResult = true;
      }
      broadcastScore();
    });
    _resumeLiveRun(snapshot);
    _notify();
  }
}
