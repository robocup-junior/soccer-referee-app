import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:rcj_scoreboard/services/account_service.dart';
import 'package:rcj_scoreboard/services/notification_service.dart';
import 'package:rcj_scoreboard/utils/colors.dart';
import 'package:rcj_scoreboard/widgets/app_dialogs.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

enum PageLink { stay, match, outside, ignore }

/// What a link on the scoreboard page does in the app.
PageLink classifyLink(Uri uri, Uri server) {
  if (uri.scheme == 'rcjrefmate') return PageLink.match;
  if (uri.toString() == 'about:blank') return PageLink.stay;
  if (uri.scheme == 'https' &&
      uri.host == server.host &&
      uri.port == server.port) {
    final segments = _segments(uri);
    return segments.length == 2 && segments.first == 'r'
        ? PageLink.match
        : PageLink.stay;
  }
  const outside = {'https', 'http', 'mailto', 'tel', 'geo', 'webcal'};
  return outside.contains(uri.scheme) ? PageLink.outside : PageLink.ignore;
}

// Not decoded: `pathSegments` throws on a broken percent sign.
List<String> _segments(Uri uri) =>
    uri.path.split('/').where((s) => s.isNotEmpty).toList();

/// The link in the form the result service reads, naming the server it
/// belongs to.
Uri matchLinkFor(Uri uri, Uri server) => uri.scheme == 'rcjrefmate'
    ? uri
    : Uri(
        scheme: 'rcjrefmate',
        host: 'r',
        path: '/${_segments(uri).last}',
        queryParameters: {'base_url': '$server'},
      );

/// The scoreboard's own pages: signing in and "My schedule". A match link
/// closes the screen and returns the link to the caller.
class ScheduleScreen extends StatefulWidget {
  const ScheduleScreen({super.key, this.path = '/app/'});
  final String path;

  @override
  State<ScheduleScreen> createState() => _ScheduleScreenState();
}

class _ScheduleScreenState extends State<ScheduleScreen> {
  late final AccountService _account = context.read<AccountService>();
  late final Uri _server = _account.server;
  WebViewController? _controller;
  final _calls = <String, Completer<(int, String)>>{};
  AccountSession? _session;
  bool _loading = true;
  bool _busy = false;
  bool _left = false;
  String? _error;
  Uri? _started;

  @override
  void initState() {
    super.initState();
    _account.openPath.addListener(_openRequested);
    if (WebViewPlatform.instance == null) {
      _loading = false;
      _error = 'My schedule opens on an Android phone or an iPhone.';
      return;
    }
    unawaited(_open());
  }

  @override
  void dispose() {
    _account.openPath.removeListener(_openRequested);
    super.dispose();
  }

  Future<void> _open() async {
    final controller = WebViewController();
    _controller = controller;
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.setBackgroundColor(AppColors.background);
    await controller.addJavaScriptChannel('RefMate',
        onMessageReceived: (m) => _answered(m.message));
    await controller.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: _navigate,
      onPageStarted: (url) {
        final uri = _started = Uri.tryParse(url);
        if (uri != null && classifyLink(uri, _server) == PageLink.match) {
          _loadMatch(uri);
          return;
        }
        if (mounted) {
          setState(() {
            _loading = true;
            _error = null;
          });
        }
      },
      onPageFinished: (_) => unawaited(_loaded()),
      onWebResourceError: (e) {
        // -999 and WebKit's 102 report a navigation this screen stopped.
        if (e.isForMainFrame != true ||
            e.errorCode == -999 ||
            e.errorCode == 102) {
          return;
        }
        _fail('The scoreboard cannot be reached. Check the internet '
            'connection.');
      },
      onHttpError: (e) {
        // iPhones do not say which page it was.
        final uri = e.response?.uri ?? e.request?.uri ?? _started;
        if (uri?.path == '/app/' && e.response?.statusCode == 404) {
          _fail('${_server.host} has no sign-in for the app yet.');
        }
      },
    ));
    await controller.loadRequest(_resolve(widget.path));
  }

  Uri _resolve(String path) => _account.pageUri(path);

  void _openRequested() {
    final path = _account.openPath.value;
    if (path == null || _left) return;
    _account.openPath.value = null;
    unawaited(_controller?.loadRequest(_resolve(path)));
  }

  void _fail(String message) {
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = message;
    });
  }

  NavigationDecision _navigate(NavigationRequest request) {
    if (!request.isMainFrame) return NavigationDecision.navigate;
    final uri = Uri.tryParse(request.url);
    if (uri == null) return NavigationDecision.prevent;
    switch (classifyLink(uri, _server)) {
      case PageLink.stay:
        return NavigationDecision.navigate;
      case PageLink.match:
        _loadMatch(uri);
      case PageLink.outside:
        unawaited(_launch(uri));
      case PageLink.ignore:
    }
    return NavigationDecision.prevent;
  }

  Future<void> _launch(Uri uri) async {
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      _say('No app on this phone opens this link.');
    }
  }

  void _loadMatch(Uri uri) {
    if (_left || !mounted) return;
    _left = true;
    Navigator.of(context).pop(matchLinkFor(uri, _server));
  }

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  // ----- the page's session ------------------------------------------------

  Future<void> _loaded() async {
    if (!mounted) return;
    setState(() => _loading = false);
    if (_error != null) return;
    final session = await _readSession();
    if (session == null || !mounted) return;
    setState(() => _session = session);
    await _account.sessionSeen(session);
  }

  Future<AccountSession?> _readSession() async {
    final reply = await _call('GET', '/api/v1/app/session/');
    if (reply == null || reply.$1 != 200) return null;
    try {
      return AccountSession.tryParse(jsonDecode(reply.$2));
    } on FormatException {
      return null;
    }
  }

  /// A request the page makes, so it carries the page's sign-in. Null when
  /// there is no answer.
  Future<(int, String)?> _call(String method, String path,
      {String? csrf, Object? body}) async {
    final controller = _controller;
    if (controller == null) return null;
    final current = Uri.tryParse(await controller.currentUrl() ?? '');
    if (current == null || current.origin != _server.origin) return null;
    // Frames in the page reach the channel too; only this call knows its id.
    final random = Random.secure();
    final id = List.generate(16, (_) => random.nextInt(256).toRadixString(16))
        .join('-');
    final options = {
      'method': method,
      'credentials': 'same-origin',
      'cache': 'no-store',
      'headers': {
        'Accept': 'application/json',
        if (body != null) 'Content-Type': 'application/json',
        if (csrf != null) 'X-CSRFToken': csrf,
      },
      if (body != null) 'body': jsonEncode(body),
    };
    final answer = _calls[id] = Completer<(int, String)>();
    try {
      await controller.runJavaScript('''
(function () {
  var send = function (status, body) {
    RefMate.postMessage(JSON.stringify({id: ${jsonEncode(id)}, status: status, body: body}));
  };
  fetch(${jsonEncode(path)}, ${jsonEncode(options)})
    .then(function (r) { return r.text().then(function (t) { send(r.status, t); }); })
    .catch(function () { send(0, ''); });
})();
''');
      return await answer.future.timeout(const Duration(seconds: 20));
    } catch (e) {
      debugPrint('Schedule: page call failed (${e.runtimeType})');
      return null;
    } finally {
      _calls.remove(id);
    }
  }

  void _answered(String message) {
    try {
      final json = jsonDecode(message);
      if (json
          case {
            'id': final String id,
            'status': final int status,
            'body': final String body
          }) {
        _calls.remove(id)?.complete((status, body));
      }
    } on FormatException {
      return;
    }
  }

  // ----- actions -----------------------------------------------------------

  Future<void> _exclusively(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _turnOn() => _exclusively(() async {
        final session = await _readSession();
        if (session?.userKey == null) {
          _say('Sign in first.');
          return;
        }
        await _account.asked(session!);
        await _account.sessionSeen(session);
        if (!await NotificationService.requestPermission()) {
          _say('Allow notifications for this app in the phone\'s settings, '
              'then try again.');
          return;
        }
        final version = (await PackageInfo.fromPlatform()).version;
        final reply = await _call('POST', '/api/v1/app/devices/',
            csrf: session.csrfToken,
            body: {
              'platform': AccountService.platform,
              'app_version': version,
            });
        final token = _deviceToken(reply);
        if (token == null) {
          _say('The scoreboard did not turn notifications on. Try again.');
          return;
        }
        await _account.turnOn(session, token);
        _say(!_account.hasPush
            ? 'This scoreboard sends no messages to phones yet.'
            : _account.pushFailed
                ? 'This phone cannot receive messages yet. The app tries '
                    'again when you open it.'
                : 'Notifications are on.');
      });

  static String? _deviceToken((int, String)? reply) {
    if (reply == null || reply.$1 != 201) return null;
    try {
      final token = (jsonDecode(reply.$2) as Map)['device_token'];
      return token is String && token.isNotEmpty ? token : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _turnOff() => _exclusively(() async {
        await _account.turnOff();
        _say('Notifications are off.');
      });

  Future<void> _signOut() => _exclusively(() async {
        final session = _session;
        if (session != null) {
          await _call('POST', '/accounts/logout/', csrf: session.csrfToken);
        }
        await WebViewCookieManager().clearCookies();
        await _controller?.clearLocalStorage();
        await _controller?.clearCache();
        await _account.turnOff();
        if (!mounted) return;
        setState(() => _session = null);
        await _controller?.loadRequest(_resolve('/app/'));
      });

  Future<void> _back(NavigatorState navigator) async {
    if (await _controller?.canGoBack() ?? false) {
      await _controller!.goBack();
    } else if (mounted) {
      navigator.pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final account = context.watch<AccountService>();
    final session = _session;
    final signedIn = session?.userKey != null;
    final canNotify = signedIn || account.notificationsOn;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_back(Navigator.of(context)));
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(
          backgroundColor: AppColors.primary,
          foregroundColor: Colors.white,
          leading: IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Back to the match',
            onPressed: () => Navigator.of(context).pop(),
          ),
          title: const Text('My schedule'),
          actions: [
            if (canNotify)
              IconButton(
                icon: Icon(account.notificationsOn
                    ? Icons.notifications_active
                    : Icons.notifications_off_outlined),
                tooltip: account.notificationsOn
                    ? 'Turn notifications off'
                    : 'Turn notifications on',
                onPressed: _busy
                    ? null
                    : account.notificationsOn
                        ? _turnOff
                        : _turnOn,
              ),
            if (_controller != null)
              PopupMenuButton<Future<void> Function()>(
                onSelected: (action) => unawaited(action()),
                itemBuilder: (_) => [
                  PopupMenuItem(value: _reload, child: const Text('Reload')),
                  if (canNotify)
                    PopupMenuItem(
                        value: _signOut, child: const Text('Sign out')),
                ],
              ),
          ],
        ),
        body: SafeArea(
          child: Column(children: [
            if (_loading || _busy) const LinearProgressIndicator(minHeight: 3),
            Expanded(child: _body()),
            if (_error == null && session != null && account.shouldAsk(session))
              _question(session),
          ]),
        ),
      ),
    );
  }

  Future<void> _reload() async {
    final controller = _controller!;
    if (_error == null) return controller.reload();
    setState(() {
      _error = null;
      _loading = true;
    });
    await controller.loadRequest(_resolve(widget.path));
  }

  Widget _body() {
    final error = _error;
    if (error == null) {
      final controller = _controller;
      return controller == null
          ? const SizedBox()
          : WebViewWidget(controller: controller);
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(error,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 16)),
          if (_controller != null) ...[
            const SizedBox(height: 16),
            AppButton(
                label: 'Try again', onPressed: () => unawaited(_reload())),
          ],
        ]),
      ),
    );
  }

  Widget _question(AccountSession session) => Material(
        color: AppColors.sheet,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(children: [
            const Text('Get reminders and schedule changes on this phone?',
                style: TextStyle(color: Colors.white, fontSize: 16)),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(
                  onPressed:
                      _busy ? null : () => unawaited(_account.asked(session)),
                  child: const Text('Not now')),
              const SizedBox(width: 8),
              TextButton(
                  onPressed: _busy ? null : _turnOn,
                  child: const Text('Turn on')),
            ]),
          ]),
        ),
      );
}
