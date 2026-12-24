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

  static String _liveStage(MatchStage stage) => switch (stage) {
        MatchStage.firstHalf => 'first_half',
        MatchStage.halfTime => 'half_time',
        MatchStage.secondHalf => 'second_half',
        MatchStage.fullTime => LiveState.fullTime,
      };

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
  /// rule.
  void _changeScore(Team team, int delta,
      {bool stopRobots = false, bool automatic = false}) {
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
          : _recordLive('goal_removed', {'side': side});
    });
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
        _recordLive(out ? 'robot_out' : 'robot_in',
            {'side': _liveSide(team), 'robot': i + 1});
      }
    }
  }

  /// Continue the saved run of a resumed match. Its penalised robots are
  /// already known to the scoreboard.
  void _resumeLiveRun(MatchSnapshot snapshot) {
    _robotsOut
      ..clear()
      ..addAll([
        for (final m in _enabledModules)
          if (m.penaltyTime > 0) m.moduleId
      ]);
    if (!liveEvents.resumeRun(snapshot.liveRunId)) return;
    if (currentStage == MatchStage.fullTime) {
      _gameMsAtEnd = liveEvents.lastGameMs;
    } else if (snapshot.isTimeRunning && _inPlayHalf) {
      _recordLive('clock_stop');
    }
  }
}
