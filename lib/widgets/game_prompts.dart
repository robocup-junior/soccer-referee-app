import 'dart:async';

import 'package:flutter/material.dart';
import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/models/live_event.dart';
import 'package:rcj_scoreboard/models/scoreboard_result.dart';
import 'package:rcj_scoreboard/screens/scoreboard_result_review.dart';
import 'package:rcj_scoreboard/services/match_state_store.dart';
import 'package:rcj_scoreboard/services/scoreboard_result_service.dart';
import 'package:rcj_scoreboard/utils/format.dart';
import 'package:rcj_scoreboard/widgets/app_dialogs.dart';
import 'package:rcj_scoreboard/widgets/inspection_robot_list.dart';

/// The dialogs Game asks Home to raise: half-time side switch, cold-resume,
/// "Load match?" for a deep link, and the full-time result review.
///
/// Every prompt is deferred to a post-frame callback (Game's draining setters
/// may fire synchronously during install) and re-entrancy guarded. The
/// closures are kept so [uninstall] only clears callbacks this instance set.
class GamePrompts {
  GamePrompts(this.game, this.context);

  final Game game;
  final BuildContext context;
  bool _confirmOpen = false;
  bool _reviewOpen = false;
  Future<void>? _resumeDecided;

  void install() {
    game.onRequestSwitchTeamOrderDialog = _switchOrder;
    game.onRequestResumeMatch = _resume;
    game.onRequestConfirmScoreboardMatch = _confirmLoad;
    game.onRequestReviewScoreboardResult = _review;
  }

  // `==`, not identical(): each evaluation of a method tear-off is a new
  // object, but tear-offs of the same method on the same receiver are equal.
  void uninstall() {
    if (game.onRequestSwitchTeamOrderDialog == _switchOrder) {
      game.onRequestSwitchTeamOrderDialog = null;
    }
    if (game.onRequestResumeMatch == _resume) {
      game.onRequestResumeMatch = null;
    }
    if (game.onRequestConfirmScoreboardMatch == _confirmLoad) {
      game.onRequestConfirmScoreboardMatch = null;
    }
    if (game.onRequestReviewScoreboardResult == _review) {
      game.onRequestReviewScoreboardResult = null;
    }
  }

  void _afterFrame(Future<void> Function() body) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (context.mounted) body();
    });
  }

  Future<void> _switchOrder() async {
    final yes = await showChoiceDialog(
      context,
      title: 'Switch Team Order',
      body: 'Do you want to switch the team order for the second half?',
      cancelText: 'No',
      confirmText: 'Yes',
    );
    if (yes == true) game.toggleTeamOrder();
  }

  void _resume() {
    final decided = Completer<void>();
    _resumeDecided = decided.future;
    _afterFrame(() => _askResume().whenComplete(decided.complete));
  }

  /// Resume is the prominent default; Discard needs a second confirmation so a
  /// stray tap can never wipe an in-progress match.
  Future<void> _askResume() async {
    while (game.pendingResume != null) {
      if (!context.mounted) return;
      final saved = game.pendingResume!;
      final resume = await showChoiceDialog(
        context,
        title: 'Resume match in progress?',
        content: _EverySecond(() => _resumeBody(saved)),
        cancelText: 'Discard',
        confirmText: 'Resume',
        confirmColor: Colors.green[600],
      );
      if (!context.mounted) return;
      if (resume == true) {
        final clockRanOn = await _askClockRanOn(game.savedClock(saved));
        if (clockRanOn == null) continue;
        game.resumePendingMatch(clockRanOn: clockRanOn);
        return;
      }
      final discard = await showChoiceDialog(
        context,
        title: 'Discard match?',
        body: 'This permanently deletes the saved match and cannot be undone.',
        confirmText: 'Discard',
        confirmColor: Colors.red[600],
      );
      if (discard == true) {
        await game.discardPendingMatch();
        return;
      }
    }
  }

  /// Only the referee knows whether play went on while no phone counted it.
  /// Asked only when a half ended meanwhile, because then the clock cannot be
  /// corrected any more. Null when the dialog was closed without an answer.
  Future<bool?> _askClockRanOn(ClockReading clock) async {
    final now = clock.readAt(DateTime.now());
    if (!clock.inHalf || now.stage == clock.stage) return true;
    return showChoiceDialog(
      context,
      title: 'Did the match go on?',
      content: _EverySecond(() => 'The ${_stageName(clock.stage)} would be '
          'over by now.\n\n'
          'Yes: continue with ${_clockLine(clock.readAt(DateTime.now()))}.\n\n'
          'No: go back to ${_stageName(clock.stage)}, '
          '${formatClock(clock.remaining)} left, clock stopped.'),
      cancelText: 'No',
      confirmText: 'Yes',
    );
  }

  void _confirmLoad(ScoreboardMatchConfig config) => _afterFrame(() async {
        if (_confirmOpen) return;
        _confirmOpen = true;
        // Bind Load/Cancel to the fixture displayed, not a newer pending link.
        final signature = config.signature;
        final service = game.scoreboardResultService;
        try {
          if (_resumeDecided case final decided?) await decided;
          if (!context.mounted ||
              service.pendingMatchConfig?.signature != signature) {
            return;
          }
          final change = service.pendingSwitch;
          final load = await showChoiceDialog(
            context,
            title: switch (change?.serverChanged) {
              null => 'Load match?',
              true => 'Switch server?',
              false => 'Switch tournament?',
            },
            content: _LoadMatchDetails(
                config: config, change: change, replacesMatch: game.inGame),
            confirmText: change == null ? 'Load' : 'Switch',
            confirmColor:
                change == null ? Colors.green[600] : Colors.orange[800],
          );
          LiveMatch? takeOver;
          bool? clockRanOn = true;
          final live = load == true ? game.matchToContinue(config) : null;
          if (live != null) {
            if (!context.mounted) return;
            final goOn = await showChoiceDialog(
              context,
              title: 'Continue match in progress?',
              content: _EverySecond(() => _continueBody(config, live)),
              cancelText: 'Start new',
              confirmText: 'Continue',
              confirmColor: Colors.green[600],
            );
            if (!context.mounted) return;
            if (goOn == true) {
              takeOver = live;
              clockRanOn = await _askClockRanOn(game.liveClock(live));
            }
          }
          // The same fixture can exist on two servers. When a newer link
          // names another one, this answer was not for it: ask again.
          if (clockRanOn == null || service.pendingSwitch != change) return;
          if (load == true) {
            await game.confirmScoreboardMatch(
                expectedSignature: signature,
                takeOver: takeOver,
                clockRanOn: clockRanOn);
          } else {
            service.cancelPendingMatch(expectedSignature: signature);
          }
        } finally {
          _confirmOpen = false;
          game.onPendingMatchPromptClosed();
        }
      });

  void _review() => _afterFrame(() async {
        if (_reviewOpen || !game.needsScoreboardResultReview) return;
        _reviewOpen = true;
        try {
          await openScoreboardResultReview(context, game);
        } finally {
          _reviewOpen = false;
        }
      });

  String _resumeBody(MatchSnapshot snapshot) {
    final teams = snapshot.teams;
    final left = teams.elementAtOrNull(0);
    final right = teams.elementAtOrNull(1);
    final now = DateTime.now();
    final live = game.scoreboardResultService.matchConfig?.live;
    final phoneKey = game.liveEvents.phoneKey;
    return [
      '${left?.name ?? 'Team A'} ${left?.score ?? 0} – '
          '${right?.score ?? 0} ${right?.name ?? 'Team B'}',
      _clockLine(game.savedClock(snapshot).readAt(now)),
      'Saved ${_ago(now.difference(DateTime.fromMillisecondsSinceEpoch(snapshot.savedAtMs)))}.',
      if (live != null &&
          snapshot.liveRunId != null &&
          phoneKey != null &&
          live.run != snapshot.liveRunId &&
          live.key != phoneKey)
        '⚠ The scoreboard shows this match from another phone.',
    ].join('\n');
  }

  String _continueBody(ScoreboardMatchConfig config, LiveMatch live) {
    final now = DateTime.now();
    final silent = now.difference(live.lastSeenAt);
    final heard = 'The scoreboard last heard from its phone ${_ago(silent)}.';
    return [
      '${config.homeTeamName} ${live.state.home} – '
          '${live.state.away} ${config.awayTeamName}',
      _clockLine(game.liveClock(live).readAt(now)),
      if (silent < _maybeStillInUse)
        '⚠ $heard It may still be in use. Only one phone can run the match.'
      else
        heard,
    ].join('\n');
  }

  // A phone reports every 3 s; this allows for a short loss of signal.
  static const _maybeStillInUse = Duration(seconds: 30);

  static String _stageName(MatchStage stage) => switch (stage) {
        MatchStage.firstHalf => '1st half',
        MatchStage.halfTime => 'half-time',
        MatchStage.secondHalf => '2nd half',
        MatchStage.fullTime => 'full time',
      };

  static String _clockLine(
          ({MatchStage stage, int remaining, bool running}) clock) =>
      clock.stage == MatchStage.fullTime
          ? _stageName(clock.stage)
          : '${_stageName(clock.stage)}, ${formatClock(clock.remaining)} left, '
              'clock ${clock.running ? 'running' : 'stopped'}';

  static String _ago(Duration time) => time.inMinutes > 0
      ? '${time.inMinutes} min ago'
      : '${time.inSeconds.clamp(0, 59)} s ago';
}

/// Dialog text that follows a running clock.
class _EverySecond extends StatefulWidget {
  const _EverySecond(this.text);
  final String Function() text;

  @override
  State<_EverySecond> createState() => _EverySecondState();
}

class _EverySecondState extends State<_EverySecond> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Text(widget.text(), style: const TextStyle(color: Colors.white));
}

Future<void> openScoreboardResultReview(BuildContext context, Game game) async {
  if (!game.needsScoreboardResultReview) return;
  await Navigator.push(
    context,
    MaterialPageRoute(builder: (_) => ScoreboardResultReviewScreen(game: game)),
  );
}

class _LoadMatchDetails extends StatelessWidget {
  const _LoadMatchDetails(
      {required this.config,
      required this.change,
      required this.replacesMatch});
  final ScoreboardMatchConfig config;
  final ServerSwitch? change;
  final bool replacesMatch;

  static const _heading =
      TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 16);

  @override
  Widget build(BuildContext context) {
    final duration = formatMatchDuration(config.durationSeconds);
    final kickoff = formatLocalKickoff(config.scheduledStart);
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (change case final change?) ...[
            Text(
                change.serverChanged
                    ? 'You are switching to the server ${change.server}.'
                    : 'You are switching to another tournament on '
                        '${change.server}.',
                style: _heading),
            if (!change.official)
              _detail('⚠ This is not the official scoreboard server.',
                  warning: true),
            if (!change.encrypted)
              _detail('⚠ The connection is not encrypted.', warning: true),
            // Text of that server: one line and last, so that it cannot push
            // the address or the warnings out of sight.
            if (change.tournament.isNotEmpty)
              _detail(
                  'Tournament: '
                  '${change.tournament.replaceAll(RegExp(r'[\p{C}\p{Z}]+', unicode: true), ' ').trim()}',
                  maxLines: 1),
            const Divider(height: 24, color: Colors.white24),
          ],
          Text('${config.homeTeamName} vs ${config.awayTeamName}',
              style: _heading),
          _detail(config.venueShortName.isNotEmpty
              ? 'Field ${config.venueShortName} · $duration'
              : duration),
          if (kickoff != null) _detail('Kickoff $kickoff (local time)'),
          if (replacesMatch)
            _detail('⚠ This replaces the match in progress.', warning: true),
          const SizedBox(height: 12),
          _team(config.homeTeamName, config.homeInspectionRobots),
          const SizedBox(height: 10),
          _team(config.awayTeamName, config.awayInspectionRobots),
        ],
      ),
    );
  }

  Widget _detail(String line, {bool warning = false, int? maxLines}) => Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Text(line,
            maxLines: maxLines,
            overflow: maxLines == null ? null : TextOverflow.ellipsis,
            style: TextStyle(
              color: warning ? Colors.orangeAccent : Colors.white70,
              fontWeight: warning ? FontWeight.w600 : FontWeight.normal,
            )),
      );

  Widget _team(String name, List<InspectionRobot> robots) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(name,
              style: _heading.copyWith(decoration: TextDecoration.underline)),
          InspectionRobotList(robots: robots),
        ],
      );
}
