# Sign-in, "My schedule" and scoreboard notifications

The app shows the scoreboard's own "My schedule" page. The referee signs in there, opens a match from it and can turn on notifications. The app stays usable without a sign-in. This file is the shared text for both sides: the app (`robocup-junior/soccer-referee-app`) and the scoreboard (`robocup-junior/rcj-scoreboard`). Change it before either side changes the format.

## App files

| File | Purpose |
|---|---|
| `lib/screens/schedule_screen.dart` | The scoreboard page in a web view, link handling, the question about notifications |
| `lib/services/account_service.dart` | Server setting, this phone's token, calendar refresh |
| `lib/services/push_service.dart` | Firebase Cloud Messaging |
| `lib/services/push_crypto.dart` | This phone's keys for push messages, and decrypting |
| `ios/NotificationService/` | iPhone extension that decrypts a message before iOS shows it |
| `lib/services/notification_service.dart` | Shows messages and the permanent "next item" notification |
| `lib/models/calendar_item.dart` | Calendar items, and when the permanent notification moves on |
| `lib/widgets/account_settings.dart` | Settings section |

## Rules for the app

- The sign-in lives only in the web view's cookies. The app never sees the e-mail address or the code.
- The web view stays on the chosen scoreboard. Other https links open in the browser.
- A match link (`/r/<token>/` or `rcjrefmate://r/…`) closes the page and goes through the same path as a link from outside the app, so its questions about other servers and tournaments still apply.
- Nothing of Firebase starts before the referee turns notifications on.
- The keys for push messages are made when the phone first registers for push and deleted when notifications are turned off or the scoreboard has ended the token. They stay in secure storage on this phone. Keys, tokens and message texts are never logged.
- A message that cannot be decrypted is shown as "News from the scoreboard" / "Open the app to read it."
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
| `PATCH device/` `{"push_token": string or null, "encryption": {"key", "secret"}}` | Bearer device token | 204, or 400 when a value is not valid |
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
- `encryption` holds the phone's P-256 public key (65 bytes, uncompressed) and a secret of 16 random bytes, both base64url without padding. The app sends them with every push token. If secure storage fails, it leaves `encryption` out, and the scoreboard then sends this phone only the neutral sentence.
- The device token outlives the page's sign-in. It reads the calendar and sets the push token, nothing else. Signing out on the page ends it; the app learns this from the 401.
- The app turns notifications off without internet too. It keeps the token as "to end" and sends the `DELETE` later.
- When another person signs in on the phone, the app ends the first person's token.

A calendar item:

```json
{"key": "…", "title": "…", "location": "…", "start": "2027-05-01T10:00:00+02:00", "end": null, "url": "/…"}
```

Items of every tournament and kind, not over and not cancelled, sorted by start, 100 at most. `url` is a path on the same server or `null`.

## Push message

Messages are encrypted for the phone as in browser push (RFC 8291, with `aes128gcm` of RFC 8188), so Google and Apple cannot read them. They still see which phone gets a message, and when.

- `data.encrypted` is base64url of: salt (16 bytes), record size (4), key length (1, always 65), the sender's public key (65), ciphertext. There is one record.
- The plain text is UTF-8 JSON `{"title", "body", "type", "path"}`, all strings, then the byte 2, then zeros as padding. A tap opens `path` in the app.
- `data.path` outside the encrypted part is always `/app/`.
- Android with keys: data only, priority high. The app decrypts and shows the message in the channel `scoreboard`, also in the background and after it was closed. It does so before it reads the calendar.
- iPhone with keys: the notification "News from the scoreboard" / "Open the app to read it.", default sound, `content-available: 1` and `mutable-content: 1`. The extension replaces title, body and `path`. If it fails or takes too long, iOS shows the notification as it came.
- Without keys: the same neutral notification and no `encrypted`.
- A push also makes the app read the calendar again. On Android this works while the app is closed.

### Keys on the iPhone

The app writes the keys with `flutter_secure_storage`, and the extension reads the same keychain item:

| Attribute | Value |
|---|---|
| Class | generic password |
| Service | `flutter_secure_storage_service` |
| Account | `account_push_keys` |
| Access group | `HZ38Z2FWCN.com.robocup.rcjScoreboard.push` |
| Accessible | after first unlock, this device only |
| Synchronized | no |
| Value | JSON `{"private", "public", "secret"}`, base64url |

- The access group starts with the team ID, in `push_crypto.dart` and in `NotificationService.swift`. A build signed by another team cannot write the item, so its messages stay neutral.
- In `Runner.entitlements` the app's own group has to stay first: the app's other secrets go into the first group, and the extension must not be able to read them.
- After a restart of the iPhone, messages stay neutral until it is unlocked once.

## Permanent notification (Android)

It shows the next item from a day before its start until ten minutes after it, or until its end if that is earlier, and then the one after it. The phone plans up to 40 items ahead and needs no internet for the change.

- The change can come a few minutes late while the phone sleeps.
- After a restart of the phone it comes back with the next push or when the app is opened.
- From Android 14 the user can swipe it away.
- iPhones have no permanent notifications.

## Setting up push

The app contains no Firebase configuration; it comes from the scoreboard with `session/`. Needed once:

1. A Firebase project with an Android app `com.robocup.rcj_soccer` and an iOS app `com.robocup.rcjScoreboard`.
2. An Apple push key (APNs, `.p8`) uploaded to that project under Cloud Messaging.
3. The Apple setup below.
4. A service account of the project and the values above in the scoreboard's settings. Enter them only on a scoreboard that encrypts its messages.

The keys never go into this repository.

### Apple developer account

Team `HZ38Z2FWCN`:

1. App ID `com.robocup.rcjScoreboard`: turn on Push Notifications. The entitlement is in `ios/Runner/Runner.entitlements`; signing for the App Store switches it to production.
2. New App ID `com.robocup.rcjScoreboard.NotificationService` for the extension. It needs no capability, not even Push Notifications.
3. Keychain Sharing: nothing to turn on, since it is not a setting of an App ID. Check that both App IDs have the prefix `HZ38Z2FWCN`; with another prefix the two cannot share the keys.
4. Provisioning profiles: one for each App ID. The app's profile has to be made again after step 1. With automatic signing Xcode does steps 1, 2 and 4 itself, if the Apple account may create App IDs and profiles.

To check it on an iPhone: a message on the lock screen shows its real text. If it shows "News from the scoreboard" although the phone was unlocked since its last restart, the extension or the shared keychain group does not work.
