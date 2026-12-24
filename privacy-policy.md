# Privacy Policy for Soccer Referee App

**Last updated:** 2026-12-24

This Privacy Policy describes how the RoboCup Junior Soccer Referee App (“we”, “us”, “our”) collect, use, share and protect information in the mobile application *RCJ Soccer RefMate* (the “App”), available for iOS.

## 1. Information We Collect

### 1.1 Bluetooth & Device Identifiers  
- The App uses Bluetooth Low Energy (BLE) to discover, pair with and control robot modules.  
- We may access Bluetooth device identifiers or ephemeral peripheral identifiers necessary for the pairing/communication.  
- Purpose: to enable the core functionality of controlling the robot modules and synchronising match state.

### 1.2 Match Data & User-Provided Information  
- You can enter team names, table numbers, match IDs, and start/stop match phases.  
- If you open a match from a scoreboard link, the App sends live match events to the scoreboard server named in that link while the match runs: goals, clock start and stop, robots leaving and entering the field, and the end of the match.  
- Each event contains the code of the match, the score, the game time, the robot number if a robot is concerned, the time on your phone, and a public key.  
- The App makes a key pair on your phone when it is first opened. The public key identifies this installation of the App. The private key signs the events and never leaves the phone's secure storage.  
- Purpose: to show the running match on the scoreboard and to let the server check which installation sent an event.

### 1.3 Network & Server Communication
- The App may fetch match metadata from remote tournament servers when a match ID is entered (HTTP/HTTPS).
- If you open a scoreboard link, the App loads the match from the server named in the link and sends the live match events and the result you confirm to that server. The App asks you to confirm before it switches to another server. The connection is encrypted unless the App warns you in that confirmation that it is not.
- Purpose: to load match info and to show the running match and its result on the scoreboard.

### 1.4 Third-Party SDKs / Crash & Analytics
- The App does *not* integrate any third-party analytics, advertising, or crash-reporting SDKs.

## 2. How We Use Your Information
- Bluetooth/identifier data: exclusively for pairing and communication with the robot modules; not used for marketing.
- Match and user-provided data: used to load match info, control robots, and send live match events and the result to the scoreboard server named in the link you open.
- Network data: used to communicate with the tournament and scoreboard servers you use.

## 3. Sharing & Disclosure
- We do *not* sell your data to third parties.
- Data is shared only with the servers you choose:
  - When you enter a tournament server URL and a match ID, the App requests the match from that server.
  - When you open a scoreboard link, the live match events described in Section 1.2 and the result you confirm are sent to the server named in the link.
  - Bluetooth identifiers remain local between your device and the robot module; we do not send them off-device.
- If in the future the App uses a third-party analytics/crash service, data shared with that service will be described here.

## 4. Data Retention & Deletion  
- Match data entered and stored locally remains on your device unless you clear it.
- Live match events are kept on the phone until the scoreboard server has received them. Events that could not be delivered are deleted after 14 days, or earlier if you clear the linked match in the settings.  
- The scoreboard server may retain the events and results it receives according to its own policy — we recommend you review that policy.  
- If you stop using the App, local data remains unless you delete/uninstall the App; no automatic remote purge initiated by us.

## 5. Children’s Privacy  
- The App is not specifically directed to children under the age of 13 (or applicable local age).  
- We do not knowingly collect personal information from children under the applicable age.  
- If you believe we have collected data from a child in violation of local law, please contact us (see Section 7) to request deletion.

## 6. Transfers & International Use  
- The App runs on devices worldwide and may communicate with servers located in various countries.  
- By using the App with a tournament or scoreboard server, you agree to such transfers.  
- If you are located in the European Economic Area (EEA), please note this may involve cross-border data transfers; you should ensure any server you use has appropriate safeguards.

## 7. Your Rights & Contact Information  
- You have the right to access, correct, export or request deletion of your data stored by us (if applicable).  
- If you wish to exercise any of these rights, or if you have questions about this policy, please contact us at:  
  **privacy-rcj-refmate@f-wllr.de**  
- Effective date of this policy: 2026-12-24. We may update this policy from time to time. We will post any material changes here with a new “Last updated” date.

## 8. Changes to This Policy  
- We reserve the right to update this Privacy Policy at any time.  
- Your continued use of the App after changes means you accept the updated policy.

---

**Thank you for using Soccer Referee App.**  
