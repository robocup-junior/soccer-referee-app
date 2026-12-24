// Part of game.dart: which match actions become live events (#114).
part of 'game.dart';

/// Live events of a scoreboard match, see docs/ai/08_LIVE_EVENTS.md. Robot
/// commands always go out before the event about them is recorded.
extension GameLive on Game {
  /// The loaded fixture, if this match sends live events to it.
  ScoreboardMatchConfig? get _liveConfig {
    final config = scoreboardResultService.matchConfig;
    return config != null &&
            config.liveEvents >= kLiveEventsVersion &&
            scoreboardResultService.hasToken &&
            _sb.canSubmit(config)
        ? config
        : null;
  }

  /// Play time over both halves; stands still in the break and after the end.
  int get _liveGameMs =>
      1000 *
      switch (currentStage) {
        MatchStage.firstHalf => periodTime - _remainingTime,
        MatchStage.halfTime => periodTime,
        MatchStage.secondHalf => 2 * periodTime - _remainingTime,
        MatchStage.fullTime => 2 * periodTime,
      };

  static String _liveStage(MatchStage stage) => LiveState.stages[stage.index];

  LiveState? _liveClock() {
    final config = _liveConfig;
    return config == null ? null : _liveState(config);
  }

  LiveState _liveState(ScoreboardMatchConfig config) {
    final (homeId, awayId) = _sideTeamIds(config);
    return LiveState(
      stage: _liveStage(currentStage),
      gameMs: _gameMsAtEnd ?? _liveGameMs,
      remainingMs: _remainingTime * 1000,
      running: isTimeRunning,
      home: _teamById(homeId)?.score ?? 0,
      away: _teamById(awayId)?.score ?? 0,
    );
  }

  void _recordLive(String type, [Map<String, dynamic> data = const {}]) {
    final config = _liveConfig;
    if (config == null) return;
    final run = liveEvents.currentRunId;
    liveEvents.record(
      matchCode: config.matchCode,
      baseUrl: scoreboardResultService.baseUri.toString(),
      token: scoreboardResultService.token!,
      type: type,
      at: _clockNow,
      state: _liveState(config),
      data: data,
    );
    // The snapshot names the run, so that "Resume" continues it.
    if (liveEvents.currentRunId != run) persistence.markDirtyAndFlush();
  }

  String _liveSide(Team team) =>
      team.id == _sideTeamIds(scoreboardResultService.matchConfig).$1
          ? 'home'
          : 'away';

  /// Change the score by one goal, from the panel, the editor or the no-show
  /// rule. [goalId] names the goal to remove when it is not the latest.
  void _changeScore(Team team, int delta,
      {bool stopRobots = false, bool automatic = false, String? goalId}) {
    final before = team.score;
    team.addScore(delta);
    _commandRobots(() {
      if (stopRobots) stopAll(true);
      notifyModulesScore();
    }, then: () {
      if (team.score == before) return;
      final side = _liveSide(team);
      delta > 0
          ? _recordLive('goal', {'side': side, 'automatic': automatic})
          : _recordLive('goal_removed', {'side': side, 'goal_id': goalId});
    });
  }

  /// Goals that may have been entered twice and still need the referee's
  /// decision. The result cannot be submitted before that.
  List<DoubleGoal> get doubleGoals =>
      _liveConfig == null ? const [] : liveEvents.doubleGoals;

  /// The team that scored both goals of [pair].
  Team doubleGoalTeam(DoubleGoal pair) {
    final (homeId, awayId) = _sideTeamIds(scoreboardResultService.matchConfig);
    return _teamById(pair.side == 'home' ? homeId : awayId)!;
  }

  /// Both goals of [pair] count. Does nothing once the pair is resolved.
  void confirmDoubleGoal(DoubleGoal pair) {
    if (!doubleGoals.contains(pair)) return;
    _recordLive('goals_confirmed', {
      'goal_ids': [pair.first.id, pair.second.id]
    });
  }

  /// Take back one [goal] of [pair]. Does nothing once the pair is resolved.
  void removeDoubleGoal(DoubleGoal pair, LiveGoal goal) {
    if (!doubleGoals.contains(pair)) return;
    _changeScore(doubleGoalTeam(pair), -1, goalId: goal.id);
  }

  /// Run robot [commands], record the event about them, then the robots they
  /// brought back on the field.
  void _commandRobots(VoidCallback commands, {required VoidCallback then}) {
    _robotEventsHeld = true;
    commands();
    then();
    _robotEventsHeld = false;
    _recordRobotChanges();
  }

  /// Compare the penalised robots with those last reported.
  void _recordRobotChanges() {
    if (_robotEventsHeld) return;
    if (!inGame || currentStage == MatchStage.fullTime) {
      _robotsOut.clear();
      return;
    }
    for (final team in teams) {
      for (final (i, module) in team.modules.indexed) {
        final out = module.isEnabled && module.penaltyTime > 0;
        final changed = out
            ? _robotsOut.add(module.moduleId)
            : _robotsOut.remove(module.moduleId);
        if (!changed) continue;
        _recordLive(out ? 'robot_out' : 'robot_in', {
          'side': _liveSide(team),
          'robot': i + 1,
          if (out) 'penalty_ms': module.penaltyTime * 1000,
        });
      }
    }
  }

  /// Continue the saved run of a resumed match. Its penalised robots are
  /// already known to the scoreboard. [clockStopped]: the clock last reported
  /// as running no longer is.
  void _resumeLiveRun(MatchSnapshot snapshot, {bool clockStopped = false}) {
    _robotsOut
      ..clear()
      ..addAll([
        for (final m in _enabledModules)
          if (m.penaltyTime > 0) m.moduleId
      ]);
    if (!liveEvents.resumeRun(snapshot.liveRunId)) return;
    if (currentStage == MatchStage.fullTime) {
      _gameMsAtEnd = liveEvents.lastGameMs;
    } else if (clockStopped) {
      _recordLive('clock_stop');
    }
  }

  /// The match in progress that the scoreboard knows of at [config]'s fixture,
  /// unless it is the one on this screen.
  LiveMatch? matchToContinue(ScoreboardMatchConfig config) {
    final live = config.live;
    return live != null &&
            config.liveEvents >= kLiveEventsVersion &&
            live.run != liveEvents.currentRunId
        ? live
        : null;
  }

  ClockReading liveClock(LiveMatch live) {
    final stage = MatchStage.values[LiveState.stages.indexOf(live.state.stage)];
    return ClockReading(
      stage: stage,
      remaining: (live.state.remainingMs / 1000).ceil().clamp(
          0,
          stage == MatchStage.halfTime
              ? Game._scoreboardBreak
              : Game._scoreboardHalf),
      at: live.at,
      running: live.state.running,
      half: Game._scoreboardHalf,
      halfTime: Game._scoreboardBreak,
    );
  }

  /// Take over the confirmed fixture's match where another phone, or an
  /// earlier run of this one, left it. Robots stay STOPPED.
  void _continueLiveMatch(LiveMatch live, {required bool clockRanOn}) {
    final config = _liveConfig;
    if (config == null) return;
    final clock = liveClock(live);
    final runs = clock.running && (clockRanOn || !clock.inHalf);
    _applyScoreboardTiming();
    gameInit();
    final robotsOut = <LiveRobotOut>[];
    _robotEventsHeld = true;
    persistence.suppress(() {
      currentStage = clock.stage;
      inGame = true;
      _remainingTime = clock.remaining;
      final (homeId, awayId) = _sideTeamIds(config);
      _teamById(homeId)!.score = live.state.home;
      _teamById(awayId)!.score = live.state.away;
      for (final robot in live.robotsOut) {
        final module = _teamById(robot.side == 'home' ? homeId : awayId)!
            .modules[robot.robot - 1];
        final penaltyMs = robot.penaltyMs ?? penaltyTime * 1000;
        final left =
            ((penaltyMs - (live.state.gameMs - robot.gameMs)) / 1000).ceil();
        if (!module.isEnabled || left <= 0) continue;
        module.penalty(left);
        _robotsOut.add(module.moduleId);
        robotsOut.add(LiveRobotOut(
            side: robot.side,
            robot: robot.robot,
            gameMs: robot.gameMs,
            penaltyMs: penaltyMs));
      }
      if (runs) _startClockFrom(clock);
      if (currentStage == MatchStage.fullTime) {
        _gameMsAtEnd = live.state.gameMs;
      }
      broadcastScore();
    });
    _robotEventsHeld = false;

    if (runs) _replayNow = clock.at;
    _recordLive('takeover', {
      'from_key': live.key,
      'from_run': live.run,
      'from_seq': live.seq,
      'robots_out': [for (final r in robotsOut) r.toJson()],
    });
    _replayNow = null;
    if (clock.stage == MatchStage.fullTime) {
      _enterFullTimeResultReview();
      _persistOrClearAtFullTime();
    } else {
      runs ? _catchUpClock() : persistence.flushNow();
      // The other phone may have switched the sides for the second half.
      if (clock.stage != MatchStage.firstHalf &&
          currentStage != MatchStage.fullTime) {
        onRequestSwitchTeamOrderDialog?.call();
      }
    }
    _notify();
  }
}
