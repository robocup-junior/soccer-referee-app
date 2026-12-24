import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class WakelockService with ChangeNotifier {
  // Null until the referee has used the switch.
  bool? _choice;
  bool _scoreboardMatchOpen = false;

  SharedPreferences? _prefs;

  WakelockService() {
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    final prefs = _prefs = await SharedPreferences.getInstance();
    _choice ??= prefs.getBool('wakelock_enabled');
    _applyWakelock();
    notifyListeners();
  }

  /// Without a choice by the referee, the screen stays on during a match opened
  /// from a scoreboard link: the phone sends the live scores only while awake.
  bool get enabled => _choice ?? _scoreboardMatchOpen;
  set enabled(bool value) {
    _choice = value;
    _prefs?.setBool('wakelock_enabled', value);
    _applyWakelock();
    notifyListeners();
  }

  set scoreboardMatchOpen(bool value) {
    if (_scoreboardMatchOpen == value) return;
    final before = enabled;
    _scoreboardMatchOpen = value;
    if (enabled == before) return;
    _applyWakelock();
    notifyListeners();
  }

  Future<void> _applyWakelock() async {
    if (kIsWeb) return;
    // WakelockPlus.toggle returns a Future whose PlatformException surfaces
    // asynchronously, so it must be awaited inside the try to be caught.
    try {
      await WakelockPlus.toggle(enable: enabled);
    } catch (e) {
      debugPrint('WakelockService: toggle(enable: $enabled) failed: $e');
    }
  }

  @override
  void dispose() {
    if (!kIsWeb) {
      // dispose() can't be async/awaited, so attach catchError to swallow the
      // asynchronously-delivered PlatformException instead of a sync try/catch.
      WakelockPlus.disable().catchError(
        (e) => debugPrint('WakelockService: disable() on dispose failed: $e'),
      );
    }
    super.dispose();
  }
}
