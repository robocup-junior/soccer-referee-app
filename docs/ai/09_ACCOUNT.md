# Sign-in, "My schedule" and scoreboard notifications

The app shows the scoreboard's own "My schedule" page. The referee signs in there, opens a match from it and can turn on notifications. The app stays usable without a sign-in. This file is the shared text for both sides: the app (`robocup-junior/soccer-referee-app`) and the scoreboard (`robocup-junior/rcj-scoreboard`). Change it before either side changes the format.

## App files

| File | Purpose |
|---|---|
| `lib/screens/schedule_screen.dart` | The scoreboard page in a web view, link handling, the question about notifications |
| `lib/services/account_service.dart` | Server setting, this phone's token, calendar refresh |
| `lib/services/push_service.dart` | Firebase Cloud Messaging |
| `lib/services/notification_service.dart` | Shows messages and the permanent "next item" notification |
| `lib/models/calendar_item.dart` | Calendar items, and when the permanent notification moves on |
| `lib/widgets/account_settings.dart` | Settings section |

## Rules for the app

- The sign-in lives only in the web view's cookies. The app never sees the e-mail address or the code.
- The web view stays on the chosen scoreboard. Other https links open in the browser.
- A match link (`/r/<token>/` or `rcjrefmate://r/…`) closes the page and goes through the same path as a link from outside the app, so its questions about other servers and tournaments still apply.
- Nothing of Firebase starts before the referee turns notifications on.
- While the app is open and the match clock runs, messages arrive without sound and without covering the controls. They wait in the phone's notification list. While the app is in the background, the phone shows them as usual.
- A path from a notification opens only on the chosen scoreboard, because another app can imitate a notification.
- If the scoreboard did not accept this phone's push address, the app says so in Settings and tries again whenever it is opened.
- START and STOP know nothing of all this.

## Endpoints

All under `/api/v1/app/`.

| Request | Authorization | Answer |
|---|---|---|
| `GET session/` | page cookie | always 200, see below |
| `POST devices/` `{"platform": "android" or "ios", "app_version"}` | page cookie and `X-CSRFToken` | 201 `{"device_token"}` |
| `PATCH device/` `{"push_token": string or null}` | Bearer device token | 204 |
| `DELETE device/` | Bearer device token | 204, the token ends |
| `GET calendar/` | Bearer device token | 200 `{"items": […]}` |

```json
{
  "signed_in": true,
  "user_key": "…",
  "csrf_token": "…",
  "push": {
    "android": {"api_key": "…", "app_id": "…", "project_id": "…", "sender_id": "…"},
    "ios": {"api_key": "…", "app_id": "…", "project_id": "…", "sender_id": "…", "bundle_id": "…"}
  }
}
```

- `push` is `null` when the scoreboard sends no push. The app then shows only the permanent notification and updates it when it is opened.
- The device token outlives the page's sign-in. It reads the calendar and sets the push token, nothing else. Signing out on the page ends it; the app learns this from the 401.
- The app turns notifications off without internet too. It keeps the token as "to end" and sends the `DELETE` later.
- When another person signs in on the phone, the app ends the first person's token.

A calendar item:

```json
{"key": "…", "title": "…", "location": "…", "start": "2027-05-01T10:00:00+02:00", "end": null, "url": "/…"}
```

Items of every tournament and kind, not over and not cancelled, sorted by start, 100 at most. `url` is a path on the same server or `null`.

## Push message

- Notification with `title` and `body`; data with `type` and `path`, both strings. A tap opens `path` in the app.
- Android: channel `scoreboard`, priority high. iPhone: default sound, `content-available: 1`.
- A push also makes the app read the calendar again. On Android this works while the app is closed.

## Permanent notification (Android)

It shows the next item from a day before its start until ten minutes after it, or until its end if that is earlier, and then the one after it. The phone plans up to 40 items ahead and needs no internet for the change.

- The change can come a few minutes late while the phone sleeps.
- After a restart of the phone it comes back with the next push or when the app is opened.
- From Android 14 the user can swipe it away.
- iPhones have no permanent notifications.

## Setting up push

**Not before the messages are encrypted:** Google and Apple can read the text of a message today. Encryption follows in a separate change on both sides. Until then, do not enter the Firebase values on the live scoreboard and do not put this version into the stores. `release.yml` publishes a signed app on GitHub with every push to `main`.

The app contains no Firebase configuration; it comes from the scoreboard with `session/`. Needed once:

1. A Firebase project with an Android app `com.robocup.rcj_soccer` and an iOS app `com.robocup.rcjScoreboard`.
2. An Apple push key (APNs, `.p8`) uploaded to that project under Cloud Messaging.
3. The Push Notifications capability on the App ID in the Apple developer account. The entitlement is in `ios/Runner/Runner.entitlements`; signing for the App Store switches it to production.
4. A service account of the project and the values above in the scoreboard's settings.

The keys never go into this repository.
