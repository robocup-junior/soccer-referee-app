import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:rcj_scoreboard/services/account_service.dart';
import 'package:rcj_scoreboard/widgets/app_dialogs.dart';
import 'package:rcj_scoreboard/widgets/settings_widgets.dart';

/// Which scoreboard "My schedule" opens, and whether it notifies this phone.
class AccountSettingsSection extends StatelessWidget {
  const AccountSettingsSection({super.key});

  Future<void> _changeServer(
      BuildContext context, AccountService account) async {
    final text = await showTextInputDialog(
      context,
      title: 'Scoreboard server',
      label: 'Address',
      hint: AccountService.officialServer.host,
    );
    if (text == null) return;
    final server = text.trim().isEmpty
        ? AccountService.officialServer
        : AccountService.parseServer(text);
    if (server != null) return account.setServer(server);
    if (context.mounted) {
      await showInfoDialog(context,
          title: 'Address not valid', body: 'Enter an https address.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final account = context.watch<AccountService>();
    return SettingsSection(title: 'My schedule', settings: [
      SettingStatus(title: 'Server', status: account.server.authority),
      SettingStatus(
          title: 'Notifications',
          status: !account.notificationsOn
              ? 'Off'
              : !account.hasPush
                  ? 'Calendar only'
                  : account.pushFailed
                      ? 'Not connected yet'
                      : 'On'),
      SettingButton(
        title: 'Use another scoreboard',
        buttonText: 'Change',
        onPressed: () => _changeServer(context, account),
      ),
      if (account.notificationsOn)
        SettingButton(
          title: 'Stop notifications on this phone',
          buttonText: 'Turn off',
          onPressed: account.turnOff,
        ),
    ]);
  }
}
