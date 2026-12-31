# Live events to the scoreboard (format v1)

The app sends goals, the match clock and robots leaving or entering the field to the scoreboard while a match runs. This file is the shared text for both sides: the app (`robocup-junior/soccer-referee-app`) and the scoreboard (`robocup-junior/rcj-scoreboard`). Change it before either side changes the format.

Only matches opened from a scoreboard link send live events. The confirmed result still goes through `POST match/result/` and is the one that counts.

## Rules for the app

- START and STOP never wait for live events. The robot commands go out first; the event is encoded, saved, signed and sent afterwards.
- An event is saved on the phone before it is sent and stays there until the scoreboard answers for it. It survives a restart and goes out later, in order, with the phone's original time.
- The result is never held back for waiting events.

## Is it on?

`GET /api/v1/soccer/match/` returns `"live_events": 1` when the server accepts events in this format. If the field is missing in a 200, live events are off: the app records and sends nothing. The app keeps the value with the match. A 401 on this request means that the link expired, not that live events are off, and the app does not ask again before it sends waiting events.

### Match in progress

The same reply has `live`, the match in progress as the server knows it from the events, so that another phone can continue it:

```json
"live": {
  "key": "<public key of the phone>", "run": "<uuid>", "seq": 7,
  "stage": "first_half", "game_ms": 200000, "remaining_ms": 400000,
  "running": true, "home": 2, "away": 1,
  "age_ms": 1200, "last_seen_ms": 900,
  "robots_out": [{"side": "away", "robot": 2, "game_ms": 180000, "penalty_ms": 60000}]
}
```

- `live` is `null` when the match has a result, when no run exists, or when the state does not come from a phone.
- `age_ms` is how long ago the state was true and `last_seen_ms` how long ago the server heard from the phone, both by the server's clock. The phones' clocks need not agree. With `running` true, `remaining_ms - age_ms` is left now, never less than 0.
- `game_ms` of a robot is the play time it was taken off at. `penalty_ms` is `null` when the length of the penalty is unknown; the app then uses its own setting. `robots_out` is empty at full time.
- The app ignores a `live` that is incomplete or out of range.

### Servers

The link names the server: `rcjrefmate://r/<token>?base_url=<percent-encoded http(s) origin>`. Without `base_url` it is `https://scoreboard.junior.robocup.org`. Events and results always go to the server of the link they belong to. The same reply may carry `tournament_name` (string). The app shows it and asks the referee before it switches to another server or tournament.

## Endpoints

| Path (under `/api/v1/soccer/`) | Transport |
|---|---|
| `POST match/events/` | HTTPS, one batch per request, one reply per response |
| `match/live/` | WebSocket (`wss`), one batch or reply per text message |

Both use `Authorization: Bearer <token>` with the token of the referee link. The token is never in the URL. There is no challenge on connect.

The app prefers the socket and uses one path at a time. When the socket cannot be opened or gives no reply for 5 s, the app closes it, sends the unanswered events over HTTPS and tries the socket again about every 30 s, with some randomness. A server without the socket endpoint works.

## Event

```json
{"payload": "<JSON string>", "sig": "<signature>"}
```

`sig` is the Ed25519 signature over the UTF-8 bytes of `payload`, base64url without padding. An event is signed once. Phone and server keep the exact bytes of `payload`.

Fields of the payload:

| Field | Meaning |
|---|---|
| `v` | `1` |
| `id` | UUID of the event |
| `key` | public key of the phone that recorded the event, base64url without padding |
| `match_code` | code of the match |
| `run` | UUID of the run, see below |
| `seq` | 1, 2, 3, ... without gaps for one `key` and `run` |
| `type` | see below |
| `at` | phone time, UTC, ISO 8601 with milliseconds, for example `2026-06-30T09:14:03.120Z` |
| `stage` | `first_half`, `half_time`, `second_half`, `full_time` |
| `game_ms` | play time so far over both halves, a multiple of 1000. The second half starts at the length of a half. It stands still in the break. |
| `remaining_ms` | the countdown the referee sees |
| `running` | whether the countdown of the current stage runs |
| `home`, `away` | score of the scoreboard's home and away team, never of the left or right side |
| `user_id` | `null` until the app has a sign-in |
| `data` | object, depends on `type` |

`stage`, `game_ms`, `remaining_ms`, `running`, `home` and `away` are the state **after** the event.

While `running` is true the server may count `remaining_ms` down. It may count `game_ms` up only in the two halves.

### Types

| `type` | `data` | When |
|---|---|---|
| `clock_start` | `{}` | the referee starts the clock in a half |
| `clock_stop` | `{}` | the clock stops in a half. Also sent when a match is resumed after the app was closed and the referee says that play had stopped: it continues from the saved time. |
| `clock_set` | `{"from_game_ms", "from_remaining_ms"}` | the referee corrects the time |
| `stage_change` | `{"from"}` | half-time or second half. The break starts with `running: true` and has no `clock_start`. The second half starts stopped and a `clock_start` follows. |
| `goal` | `{"side": "home"\|"away", "automatic"}` | `automatic` is true for no-show penalty goals |
| `goal_removed` | `{"side", "goal_id"}` | the referee lowers a score. `goal_id` is the `id` of that team's latest `goal` not yet removed, or `null`. When the referee resolves a possible double goal it is the goal they chose, which may be the earlier one. The server lowers nothing itself; `home` and `away` are the score. |
| `goals_confirmed` | `{"goal_ids": ["<earlier goal id>", "<later goal id>"]}` | the referee says that both goals of a possible double goal count. Score and clock stay as they are. |
| `robot_out` | `{"side", "robot": 1-5, "penalty_ms"}` | a robot is taken off the field for the penalty time. `penalty_ms` is its length and optional. |
| `robot_in` | `{"side", "robot": 1-5}` | its penalty time ends or is cleared |
| `takeover` | `{"from_key", "from_run", "from_seq", "robots_out"}` | the first event (`seq` 1) of a run that continues the match in progress of `live`. `robots_out` has the form it has there, with the robots still off the field. State and `at` are those of `live` when the clock was running; with a stopped clock `at` is the moment of the takeover. |
| `match_end` | `{"reason": "time"\|"ended_early"}` | full time. Sent instead of a `stage_change`. No robot counts as off the field afterwards, and no `robot_in` is sent for it. |

An unknown `type` or `stage` is a `bad_event`. New ones need a higher `live_events` version.

### Runs

A run is one playing of the match on one phone. It is created with its first event. REPEAT, loading the match again and starting no-show penalty goals begin a new run. Closing the app and choosing "Resume" continues the same run and `seq`. What the clock did meanwhile (half-time, penalties that ended, no-show goals) is sent with the time at which it happened.

The app sends runs in the order in which they were created, and all waiting events of an older run before the first event of a newer one. The server treats the run that began last as the current one.

### Continuing on another phone

When a link is opened and `live` is not `null`, the app shows score, clock and when the server last heard from the phone, and asks the referee whether to continue. "Continue" loads the match with that state and starts a new run with a `takeover`. "Start new" loads the match at 0:0 without one. The app offers the same for an earlier run of its own that is no longer on its screen. After a takeover the robots are stopped until the referee starts them.

- Events that the first phone delivers later are kept but do not change the match in progress, because its run is no longer the current one. A goal it did not deliver before the takeover is missing on the second phone, and the referee has to add it.
- A `goal_removed` for a goal of the earlier run has `goal_id: null`. Possible double goals of the earlier run are not asked about on the second phone.
- No-show penalty goals do not go on by themselves on the second phone.

Two phones scoring the same match at the same time is not covered here.

### Possible double goals

Both sides look for goals that may have been entered twice, with the same rule. The app does it on its own, so it also works offline.

Two goals form a pair when all of this is true:

- They are goals of the same side in the same run, and one is that side's next goal after the other. Goals of the other side in between change nothing.
- Their `at` times are at most 5000 ms apart.
- Neither is `automatic` and neither was removed. Such goals are skipped when looking for the next goal. After a removal the goals left are compared again, so two of them can form a new pair.

Both goals count until the referee decides. Nothing is removed automatically. A repeated event (`duplicate`) is a resend and never a second goal.

A pair is resolved by a `goal_removed` with the `goal_id` of one of its goals, or by a `goals_confirmed` with both. Either may come after `match_end`, in the same run, with the state of the ended match.

During the match the app shows a small notice that blocks nothing. The app does not submit the result while a pair is open, and open pairs survive a restart. If an organizer dismisses a pair on the scoreboard, the phone is not told and still asks the referee.

## Batch (app to server)

```json
{
  "type": "events",
  "key": "<public key of the sending phone>",
  "sent_at": "2026-06-30T09:14:03.500Z",
  "clock": {"run": "<uuid>", "stage": "first_half", "game_ms": 63000,
            "remaining_ms": 537000, "running": true, "home": 1, "away": 0},
  "events": [{"payload": "...", "sig": "..."}]
}
```

- `events` holds up to 100 events of one run in `seq` order. With an empty list the batch is a heartbeat, sent every 2 s on the socket and every 3 s over HTTPS during a match, until the match has ended and nothing is waiting.
- `clock` is unsigned and only for display. The server takes the stage, times and running state from it but ignores its `home` and `away`: the score changes only with a signed, accepted event. A `clock` that names a run the server has not seen is ignored until the first event of that run. `clock` is `null` when the batch carries events of a run that is no longer open on the phone.
- `key` is the sending phone. Signatures are checked against the key in each payload, so that a phone can later forward another phone's events unchanged.

## Reply (server to app)

```json
{"type": "ack", "ok": true, "server_time": "...", "results": [{"id": "<event id>", "status": "accepted"}]}
```

`status` is `accepted`, `duplicate` or `rejected`. `rejected` has a `reason`: `bad_signature`, `bad_event`, `wrong_match`, `id_reused` or `match_full` (a match keeps at most 1000 events). All of them are final. The app deletes accepted and duplicate events, keeps rejected ones and shows them. An event missing from `results` is sent again.

Errors are `{"ok": false, "reason": "..."}` with the HTTP status. On the socket the message also has `"type": "error"`, and the server closes the socket after it.

| HTTP | `reason` | App |
|---|---|---|
| 401 | `unauthorized` | stops, keeps the events, tells the referee |
| 410 | `closed` | stops, keeps the events |
| 413 | `too_large` | sends smaller batches |
| 422 | `invalid`, with `errors` | stops, keeps the events |
| 423 | `archived` | stops, keeps the events |
| 429 | `rate_limited` | waits as long as `Retry-After` says |
| 5xx or no answer | | tries again, waiting longer each time |

A 429 always carries `Retry-After: 60`. The limits are 120 requests a minute per link and 3000 a minute per address.

Opening a new link for the same match on the same server gives waiting events the new token, and sending continues.

The server accepts late events until the end of the tournament's local day on which the link was made, or until the link itself expires if that is later.

## In the app

| File | Task |
|---|---|
| `lib/models/live_event.dart` | event, run, batch and reply |
| `lib/services/device_identity.dart` | key pair in the Keystore or Keychain, signing |
| `lib/services/live_event_service.dart` | saved runs and events, state for the referee |
| `lib/services/live_sender.dart` | socket, HTTPS, heartbeat, retries |
| `lib/models/game_live.dart` | which match actions become events |
| `lib/widgets/double_goal.dart` | notice, details and choice for possible double goals |

Runs are kept in `SharedPreferences`, one key per run and one per waiting event, so that saving takes no longer when many events wait. Runs with undelivered events are dropped after 14 days, and with "Clear linked match" in Settings.
