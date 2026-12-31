# Runtime Architecture

## State management overview

All state lives in a tree of `ChangeNotifier` objects registered in `MultiProvider` at app start:
```
MultiProvider
  ├── Game (root state)
  ├── Team (teams[0])
  ├── Team (teams[1])
  ├── Module × 5 (teams[0].modules)
  └── Module × 5 (teams[1].modules)
```

`Consumer<Game>`, `Consumer<Team>`, and `Consumer<Module>` widgets rebuild selectively. Widgets call `notifyListeners()` to trigger UI updates.

No dependency injection framework. `Game` directly instantiates `MqttService` and `MatchDataService` in its constructor. `ModuleSettingsScreen` reads the app-wide `BleAdapterMonitor` from Provider.

## UI flow

```
App start
  → main() creates Game
  → Game constructor creates 2 Teams × 5 Modules + MqttService + MatchDataService
  → MultiProvider wraps MaterialApp
  → Home screen shown

Home screen (portrait, double-tap to prevent accidents)
  → AppBar → Settings icon → navigates to SettingsScreen
  → Team container (long-press → TeamSettingsWidget bottom sheet)
  → Module buttons (double-tap → play/stop/penalty; long-press → ModuleSettingsScreen)
  → Timer area (double-tap → toggleTimer)
  → "START/STOP ALL ROBOTS" button (double-tap → toggleAllModules)

ModuleSettingsScreen (per robot)
  → Shows BLE status
  → MAC address text field (masked)
  → Connect/Disconnect button (calls module.setBleDevice + module.bleConnect)
  → Scan BLE button (calls FlutterBluePlus.startScan)
  → Scan QR button → navigates to BarcodeScannerSimple → returns MAC string

SettingsScreen
  → Match Data section (URL, match ID, Load button)
  → Current Game section (switch order, reset, disconnect all)
  → MQTT section (server, port, user, pass, secure, field, connect/disconnect)
  → Game section (duration, halftime duration — locked during game)
  → Player section (number of players, penalty time — locked during game)
```

## BLE architecture

### Connection model
Each `Module` owns its own BLE connection. There is no central BLE manager. Up to 10 modules can be connected simultaneously (limited by Android OS BLE connection count).

BLE connection lifecycle per module:
```
1. User enters MAC (typed or via scan/QR) in ModuleSettingsScreen
2. module.setBleDevice(BluetoothDevice.fromId(mac)) — creates device from MAC
3. module.bleConnect()
   ├── 100ms delay (comment: fixes >5 simultaneous connections)
   ├── subscribes to connectionState (Module._onConnectionState)
   └── device.connect(autoConnect:true, mtu:null)
4. On connected event:
   ├── _isConnected = true
   └── _initLink() — discovers the NUS service, binds TX/RX, subscribes to RX
       notifications, then bleNotify() (match state first) + bleSendName() + bleSendScore()
5. On disconnected event:
   ├── _isConnected = false
   └── bleStatus = _connectIntent ? 'Connecting...' : 'Disconnected'
       (status only — reconnection is owned by the OS autoConnect; see policy)
```

### Auto-reconnect policy (autoConnect-only) — issues #34/#38

Reconnection is delegated entirely to the OS. `bleConnect()` calls
`bleDevice.connect(autoConnect: true, mtu: null)` **once**; the platform then
keeps retrying on the **same GATT client**, unbounded, until `disconnect()` is
called. The `disconnected`-event handler in `Module._onConnectionState` therefore
only reflects status — it shows `"Connecting..."` while `_connectIntent` is true
(the user did not disconnect) and `"Disconnected"` otherwise. **It does not
schedule any reconnect.**

- **During a match** (`_game.currentStage` is `firstHalf` / `halfTime` /
  `secondHalf`, plus pre-match setup): reconnection is **unbounded** — the OS
  retries forever until the module returns. This is essential: a penalised robot
  is powered off ~1 min and the halftime break is ~5 min, and the module must
  reconnect the instant it comes back with no referee action. A genuinely-dead
  module mid-match is dismissed via the manual **Cancel** button.
- **At full time** (`MatchStage.fullTime`): `Game.disconnectInactiveModules()`
  runs once at the `secondHalf → fullTime` transition and calls `bleDisconnect()`
  on every module that is still off (`isConnecting`), tearing down the OS
  autoConnect so it stops chasing a unit powered down for good. Connected
  modules are left alone (they show game-over until the referee disconnects).

> History: PR #42 (issue #38) first added a *fixed* 5-attempt manual reconnect
> cap, then made it *match-aware* (unbounded in-match, capped only at full time)
> after the fixed cap abandoned penalised/halftime modules after ~10 s. But the
> manual loop itself — re-calling `bleConnect()` → `connect(autoConnect:true)` on
> each drop — was then **device-verified** (Pixel 10, 3 physical modules) to leak
> ~1 GATT client per reconnect per module: each re-`connect()` registers a fresh
> `clientIf` without `close()`-ing the previous `BluetoothGatt`. Across 10 modules
> with repeated penalty/halftime power-cycling this exhausts Android's ~30-client
> ceiling within minutes (`status 133` / "max clients") and fails the whole field
> mid-match. `connect(autoConnect:true)` alone provides the same unbounded
> reconnect with a flat, single-client footprint, so the manual loop and the
> attempt cap were removed. **Do not re-introduce an app-level reconnect loop or
> a per-attempt cap.** The robot-stop safety guarantee does **not** depend on any
> of this; it lives in the module firmware's BLE supervision timeout (link-layer).

Implementation: `Module._onConnectionState` and `Module.bleConnect` in
`lib/models/module.dart`; post-match teardown in `Game.disconnectInactiveModules`
(`lib/models/game.dart`). The sibling `BleBridgeService` uses the same
autoConnect-only model.

### START/STOP command flow (LATENCY-CRITICAL)

**Play all modules (game start or post-penalty):**
```
User double-taps "START ALL ROBOTS" or timer START button
  → game.toggleAllModules() or game.toggleTimer()
  → game.playAll(clearPenalties: …)
  → for each enabled module (NOT awaited):
      module.playAll(clearPenalty: …)
        → state = play
        → RobotSender.command(PLAY, burst: 3): frames at 0, 100 and 200 ms
```

**Stop all modules:**
```
User double-taps "STOP ALL ROBOTS" or timer STOP button
  → game.stopAll(removePenalty)
  → for each enabled module (NOT awaited):
      module.stopAll()
        → RobotSender.command(STOP, burst: 3): frames at 0, 100 and 200 ms
```

**Key property**: All module send sequences are launched as concurrent unawaited Futures. BLE writes to different devices execute in parallel at the OS level. This is the designed approach for near-simultaneous delivery.

**Write semantics**:
- flutter_blue_plus runs one operation at a time for all devices and holds its queue until the device answers or the limit (whole seconds) is over. With `timeout: 0` the queue is free as soon as the phone has taken the frame. All frames use that (`lib/services/ble_ops.dart`).
- Every frame is a write with response. `RobotSender` hears the confirmations through `FlutterBluePlus.events.onCharacteristicWritten`, in the order in which the phone took the frames.
- Android refuses a frame while the robot's last confirmation is missing; an iPhone lines it up. So a robot has at most one open frame on Android. An iPhone gets up to four in a row, and then one more every 2 s. Its next answer brings the newest command at once; a refused frame is offered again after 100 ms, and after 2 s an answer counts as lost. This goes on until the robot confirms, the link ends or a newer command replaces it.
- Service discovery of a robot that joins goes through `ble_ops.dart` too, one robot after the other but at most 1 s behind another one, without holding the queue. It is repeated while the link lasts. Each connection has a number, so an earlier one's setup or sender cannot act on it.

### Incoming BLE data
Only one incoming message is handled:
- `BleMsgId.askForPenalty` (ID=10) → `_askForPenalty()` → `penalty(game.penaltyTime)` if game is running and module is playing

### BLE scan
`FlutterBluePlus.startScan(withKeywords: ['RCJ', 'soccer', 'module'], timeout: 3s)`
Results collected in `ModuleSettingsScreen.devices` list.

**#82 adds a second, AUTOMATIC scan surface (iOS only):** `IosMacResolveController`
(`lib/services/ios_mac_resolver.dart`) batch-scans at match load to resolve
server-supplied hardware MACs to CoreBluetooth UUIDs (advertised name
`RCJs-m_<MAC>`), with a persisted MAC→UUID cache (`ios_mac_uuid_cache`). It
scans ONLY while no half is running, yields to any foreign (manual) scan, and
stops permanently at the first kickoff (invariant #1); resolution feeds exactly
one `connect(autoConnect:true)` per module (invariant #5). Manual scans (this
section, QR, typed-MAC resolve) remain referee-initiated and allowed anytime by
design.

### QR code flow
`BarcodeScannerSimple` uses `mobile_scanner` to read QR codes. Validates that scanned value matches MAC address regex (`^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$`). Returns MAC string via `Navigator.pop`. Caller sets `_controller.text = result` — user still presses Connect manually.

## Match timer and score flow

```
Timer tick (every 1 second, via Timer.periodic):
  _remainingTime--
  notifyAllModulesTimer() → for each damage-state module:
      module.notifyTimer()
        → _penaltyTime--
        → if penaltyTime == 0: module.play() [re-sends BLE PLAY]
        → if penaltyTime % 10 == 0: _commandDamage(penaltyTime) [update timer on robot]
  mqttService.publishTime(_remainingTime)
  if _remainingTime <= 0: stage transition

Stage transitions:
  firstHalf → halfTime: halfTimeAll(), startTimer() (half-time timer), dialog shown
  halfTime → secondHalf: stopAll(true, force:true), reset timer
  secondHalf → fullTime: stopAll(true), gameOverAll()
```

**Score flow:**
```
User double-taps team container
  → team.addScore(1)
  → game.stopAll(true) [stops all robots]
  → game.notifyModulesScore()
      → for each connected module: module.bleSendScore() [200ms delay then BLE write]
      → mqttService.publishScore(teams)
```

Score adjustment (long-press → bottom sheet → +/- buttons):
```
  → team.addScore(±1)
  → game.notifyModulesScore()
```

## MQTT publishing flow

`MqttService.publishCMMessage(message, topic)` builds full topic as:
`rcj_soccer/[field_N]/[subtopic]` (or `rcj_soccer/[subtopic]` if no field set)

Published events:
| Trigger | Topics published |
|---|---|
| gameInit | game_stage, time, team1_name, team2_name, team1_id, team2_id, team1_score, team2_score |
| Timer tick | time |
| Stage transition | game_stage, time |
| Score change | team1_score, team2_score |
| Match data load | team1_name, team2_name, team1_id, team2_id |
| Team order toggle | team1_name, team2_name, team1_id, team2_id, team1_score, team2_score |

MQTT publish is fire-and-forget. If not connected, messages are silently dropped. No queue.

MQTT reconnect: on unintentional disconnect, waits 5 seconds then loops calling `connect()` until success.

## Settings architecture

Settings are stored in `SharedPreferences` and directly mutated via setters on `MqttService` and `MatchDataService`. No separate settings model. Changes are persisted immediately on setter call.

Game parameters (`periodTime`, `halfTimeDuration`, `numberOfPLayers`, `penaltyTime`) are stored only in the `Game` object in memory — not persisted to disk. They reset to defaults when the app restarts.

## UI safety interactions

All critical actions on the home screen use `GestureDetector.onDoubleTap`:
- Timer toggle: `GestureDetector(onDoubleTap: game.toggleTimer)`
- All modules toggle: `GestureDetector(onDoubleTap: game.toggleAllModules)`
- Score a goal: `GestureDetector(onDoubleTap: team.addScore(1) + game.stopAll)`
- Individual module play/stop/penalty: `GestureDetector(onDoubleTap: ...)`

Long-press opens settings:
- Team long-press → bottom sheet with name edit + score adjust
- Module long-press → `ModuleSettingsScreen`

Back button: intercepted by `PopScope(canPop: false)` → exit confirmation dialog.

## Critical invariants

1. Robot START/STOP sends are non-awaited unawaited async calls — they fire in parallel.
2. `timeout: 0` on every flutter_blue_plus operation keeps its one queue free, so a silent device delays no other one.
3. The 100 ms between the 3 frames of a command are within each module's own sender, not between modules.
4. `Game.playAll()` and `Game.stopAll()` iterate synchronously but do NOT await module calls.
5. MQTT and score notifications must never be inserted into the robot command path.
6. `bleSendScore()` has an intentional 200ms delay — this is by design to avoid BLE write conflicts during reconnect initialization.
7. Half-time and game-over commands have a 1-second delay (`Future.delayed(1s)`) after the stop commands — this is intentional to ensure stop is delivered before the special command.
