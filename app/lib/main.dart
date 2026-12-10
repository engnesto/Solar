// PowerGray app: the full dashboard in a WebView, plus native alerts and a home-screen widget.
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:workmanager/workmanager.dart';

import 'monitor.dart';
import 'settings_page.dart';

/// Runs in the background roughly every 15 minutes (Android decides the exact time).
@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, _) async {
    try {
      await runCheck();
    } catch (_) {}
    return true;
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Workmanager().initialize(callbackDispatcher);
  await Workmanager().registerPeriodicTask(
    'powergray-check',
    'check',
    frequency: const Duration(minutes: 15),
    constraints: Constraints(networkType: NetworkType.connected),
    existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
  );
  runApp(const PowerGrayApp());
}

class PowerGrayApp extends StatelessWidget {
  const PowerGrayApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'PowerGray',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: Brightness.dark,
          colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFFBBF24), brightness: Brightness.dark),
          scaffoldBackgroundColor: const Color(0xFF0B1220),
        ),
        home: const DashboardPage(),
      );
}

// Injected into the dashboard (app only): follows the theme colour for the status bar,
// and adds Refresh + bell (app alert settings) buttons beside the Demo/Live switch.
const _inject = r'''
(function () {
  if (window.__pgApp) return; window.__pgApp = true;
  var meta = document.querySelector('meta[name="theme-color"]');
  function send() { if (meta) PG.postMessage('theme:' + meta.getAttribute('content')); }
  if (meta) new MutationObserver(send).observe(meta, { attributes: true });
  send();
  // Refresh + bell, in a box styled like the theme switcher, right after Demo/Live.
  var demo = document.getElementById('demoModeBtn');
  var theme = document.querySelector('[data-theme-set]');
  if (demo && theme && !document.getElementById('pgAppAlerts')) {
    var box = document.createElement('div');
    box.className = theme.parentElement.className;
    function btn(id, title, icon, msg) {
      var b = document.createElement('button');
      b.id = id;
      b.title = title;
      b.className = 'theme-btn px-2 sm:px-2.5 py-1.5 rounded-lg text-sm';
      b.innerHTML = '<i class="fas ' + icon + '"></i>';
      b.onclick = function () { PG.postMessage(msg); };
      box.appendChild(b);
    }
    btn('pgAppRefresh', 'Refresh', 'fa-rotate-right', 'refresh');
    btn('pgAppAlerts', 'App alerts', 'fa-bell', 'alerts');
    var toggle = demo.parentElement;
    toggle.parentElement.insertBefore(box, toggle.nextSibling);
  }
})();
''';

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});
  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  late final WebViewController _web;
  late final AppLifecycleListener _life;
  String _base = defaultUrl;
  Color _bar = const Color(0xFF0B1418); // dashboard's theme-color
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(_bar)
      ..addJavaScriptChannel('PG', onMessageReceived: (m) => _onMessage(m.message))
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (r) {
          // Stay on the PowerGray server; anything else opens in the browser.
          if (r.url.startsWith(_base) || r.url.startsWith('about:')) return NavigationDecision.navigate;
          launchUrl(Uri.parse(r.url), mode: LaunchMode.externalApplication);
          return NavigationDecision.prevent;
        },
        onPageStarted: (_) => setState(() => _loading = true),
        onPageFinished: (_) {
          _web.runJavaScript(_inject);
          setState(() => _loading = false);
        },
        onWebResourceError: (e) {
          if (e.isForMainFrame ?? true) {
            setState(() {
              _error = e.description;
              _loading = false;
            });
          }
        },
      ));
    _life = AppLifecycleListener(onResume: () => runCheck()); // refresh widget + alerts
    _boot();
  }

  Future<void> _boot() async {
    // The dashboard first, always: nothing below may keep it from showing.
    await _load();
    // Then the extras, each on its own, so one failing or hanging can't block the next.
    await _quietly(requestNotificationPermission);
    await _quietly(listenForPushes); // no Firebase: the 15-minute check still raises alerts
    await _quietly(registerPush);
    _quietly(runCheck);
  }

  static Future<void> _quietly(Future<Object?> Function() f) async {
    try {
      await f().timeout(const Duration(seconds: 20));
    } catch (e) {
      debugPrint('startup step failed: $e');
    }
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    _base = baseUrl(p);
    setState(() {
      _error = null;
      _loading = true;
    });
    await _web.loadRequest(Uri.parse('$_base/'));
  }

  void _onMessage(String m) {
    if (m == 'alerts') {
      _openSettings();
    } else if (m == 'refresh') {
      _web.reload();
      runCheck(); // widget + alerts too
    } else if (m.startsWith('theme:')) {
      final h = m.substring(6).trim().replaceFirst('#', '');
      final v = int.tryParse(h.length == 6 ? 'FF$h' : h, radix: 16);
      if (v != null) setState(() => _bar = Color(v));
    }
  }

  Future<void> _openSettings() async {
    final before = _base;
    await Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsPage()));
    final p = await SharedPreferences.getInstance();
    if (baseUrl(p) != before || _error != null) _load();
    await registerPush(); // send the (maybe changed) alert switches to the server
    runCheck();
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lightBar = _bar.computeLuminance() > 0.4;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: lightBar ? Brightness.dark : Brightness.light,
        systemNavigationBarColor: _bar,
        systemNavigationBarIconBrightness: lightBar ? Brightness.dark : Brightness.light,
      ),
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          if (await _web.canGoBack()) {
            _web.goBack();
          } else {
            SystemNavigator.pop();
          }
        },
        child: Scaffold(
          backgroundColor: _bar,
          body: SafeArea(
            child: Stack(children: [
              WebViewWidget(controller: _web),
              if (_loading && _error == null)
                const LinearProgressIndicator(minHeight: 2, color: Color(0xFF10B981)),
              if (_error != null) _Offline(base: _base, detail: _error!, onRetry: _load, onSettings: _openSettings),
            ]),
          ),
        ),
      ),
    );
  }
}

class _Offline extends StatelessWidget {
  const _Offline({required this.base, required this.detail, required this.onRetry, required this.onSettings});
  final String base, detail;
  final VoidCallback onRetry, onSettings;

  @override
  Widget build(BuildContext context) => Container(
        color: const Color(0xFF0B1418),
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          const Icon(Icons.cloud_off, size: 56, color: Color(0xFFF87171)),
          const SizedBox(height: 16),
          const Text('Can\'t reach PowerGray', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Text(base, style: const TextStyle(color: Color(0xFF9AA4B2))),
          const SizedBox(height: 4),
          const Text('Is Tailscale on, and does this phone have internet?',
              textAlign: TextAlign.center, style: TextStyle(color: Color(0xFF9AA4B2))),
          const SizedBox(height: 4),
          Text(detail, textAlign: TextAlign.center, style: const TextStyle(color: Color(0xFF6B7280), fontSize: 12)),
          const SizedBox(height: 24),
          FilledButton.icon(onPressed: onRetry, icon: const Icon(Icons.refresh), label: const Text('Retry')),
          const SizedBox(height: 8),
          TextButton(onPressed: onSettings, child: const Text('Server & alerts')),
        ]),
      );
}
