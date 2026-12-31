import 'package:flutter/material.dart';
import 'package:rcj_scoreboard/models/game.dart';
import 'package:rcj_scoreboard/models/live_event.dart';
import 'package:rcj_scoreboard/utils/colors.dart';
import 'package:rcj_scoreboard/utils/format.dart';

const _white = TextStyle(color: Colors.white);
const _muted = TextStyle(color: Colors.white70, fontSize: 13);

/// Small notice during the match; tapping it shows the two goals.
class DoubleGoalNotice extends StatelessWidget {
  const DoubleGoalNotice({super.key, required this.game});
  final Game game;

  @override
  Widget build(BuildContext context) => ActionChip(
        avatar: const Icon(Icons.info_outline, color: Colors.black),
        label: const Text('Possible double goal'),
        labelStyle: const TextStyle(
            color: Colors.black, fontSize: 14, fontWeight: FontWeight.w600),
        backgroundColor: Colors.orangeAccent,
        side: BorderSide.none,
        onPressed: () => _showDetails(context),
      );

  Future<void> _showDetails(BuildContext context) async {
    final pair = game.doubleGoals.firstOrNull;
    if (pair == null) return;
    await showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        backgroundColor: AppColors.sheet,
        title: const Text('Possible double goal', style: _white),
        scrollable: true,
        content: DoubleGoalDetails(
            game: game, pair: pair, onResolved: Navigator.of(dialog).pop),
        actions: [
          TextButton(
              onPressed: Navigator.of(dialog).pop,
              child: const Text('Decide later', style: _white)),
        ],
      ),
    );
  }
}

/// At full time: every open pair has to be resolved before the result.
class DoubleGoalsScreen extends StatelessWidget {
  const DoubleGoalsScreen({super.key, required this.game});
  final Game game;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(
          backgroundColor: AppColors.primary,
          iconTheme: const IconThemeData(color: Colors.white),
          title: const Text('Possible double goal', style: _white),
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const Text(
                  'Please decide before you submit the result. Until then '
                  'both goals count.',
                  style: _white),
              for (final pair in game.doubleGoals)
                Container(
                  key: ValueKey(pair),
                  margin: const EdgeInsets.only(top: 16),
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                      color: AppColors.sheet,
                      borderRadius: BorderRadius.circular(8)),
                  child: DoubleGoalDetails(game: game, pair: pair),
                ),
            ],
          ),
        ),
      );
}

/// What happened, and the referee's choice: both goals count, or which of the
/// two to remove.
class DoubleGoalDetails extends StatefulWidget {
  const DoubleGoalDetails(
      {super.key, required this.game, required this.pair, this.onResolved});
  final Game game;
  final DoubleGoal pair;
  final VoidCallback? onResolved;

  @override
  State<DoubleGoalDetails> createState() => _DoubleGoalDetailsState();
}

class _DoubleGoalDetailsState extends State<DoubleGoalDetails> {
  bool _choosing = false;

  bool _resolved = false;

  void _resolve(VoidCallback decide) {
    // A second tap while the dialog closes must not pop the screen below it.
    if (_resolved) return;
    _resolved = true;
    decide();
    widget.onResolved?.call();
  }

  @override
  Widget build(BuildContext context) {
    final DoubleGoalDetails(:game, :pair) = widget;
    final review = game.buildScoreboardResultReview();
    final seconds = (pair.gap.inMilliseconds / 1000).toStringAsFixed(1);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
            '${game.doubleGoalTeam(pair).name} got two goals within '
            '$seconds s.',
            style: _white.copyWith(fontSize: 16)),
        const SizedBox(height: 12),
        _goal('Earlier goal', pair.first),
        const SizedBox(height: 8),
        _goal('Later goal', pair.second),
        const SizedBox(height: 8),
        Text('Score: ${review.homeName} : ${review.awayName}', style: _muted),
        const SizedBox(height: 16),
        if (_choosing) ...[
          const Text('Which goal should be removed?', style: _white),
          const SizedBox(height: 8),
          _button('Remove earlier goal', AppColors.red,
              () => _resolve(() => game.removeDoubleGoal(pair, pair.first))),
          _button('Remove later goal', AppColors.red,
              () => _resolve(() => game.removeDoubleGoal(pair, pair.second))),
          _button('Back', AppColors.button,
              () => setState(() => _choosing = false)),
        ] else ...[
          _button('Both goals count', AppColors.green,
              () => _resolve(() => game.confirmDoubleGoal(pair))),
          _button('Remove one goal', AppColors.button,
              () => setState(() => _choosing = true)),
        ],
      ],
    );
  }

  Widget _goal(String label, LiveGoal goal) => Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: _white.copyWith(fontWeight: FontWeight.w600)),
                Text(
                    'Game time ${formatClock(goal.gameMs ~/ 1000)}, '
                    'at ${formatTimeOfDay(goal.at)}',
                    style: _muted),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text('${goal.home} : ${goal.away}',
              style: _white.copyWith(fontSize: 20)),
        ],
      );

  Widget _button(String label, Color color, VoidCallback onPressed) =>
      ElevatedButton(
        style: ElevatedButton.styleFrom(
            backgroundColor: color, foregroundColor: Colors.white),
        onPressed: onPressed,
        child: Text(label),
      );
}
