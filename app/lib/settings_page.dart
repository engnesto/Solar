// App settings: server address and alert options (the dashboard has its own settings).
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'monitor.dart';

const _bg = Color(0xFF0B1220);
const _muted = Color(0xFF9AA4B2);
const _solar = Color(0xFFFBBF24);

// ======================================================================= settings

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  SharedPreferences? _p;
  final _url = TextEditingController();
  String? _test;
  String? _pushTest;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      setState(() {
        _p = p;
        _url.text = p.getString(K.url) ?? defaultUrl;
      });
    });
  }

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  void _saveUrl() => _p?.setString(K.url, _url.text.trim());

  Future<void> _testUrl() async {
    _saveUrl();
    setState(() => _test = 'Testing…');
    try {
      final s = await fetchStatus(baseUrl(_p!));
      setState(() => _test = s.connected ? '✓ Connected · battery ${s.soc ?? '--'}%' : '✓ Server OK, inverter not responding');
    } catch (e) {
      setState(() => _test = '✗ $e');
    }
  }

  Widget _switch(String key, String title, String sub) => SwitchListTile(
        title: Text(title),
        subtitle: Text(sub, style: const TextStyle(color: _muted)),
        value: _p!.getBool(key) ?? true,
        onChanged: (v) => setState(() => _p!.setBool(key, v)),
      );

  @override
  Widget build(BuildContext context) {
    final p = _p;
    final soc = p?.getInt(K.socLimit) ?? defaultSocLimit;
    return Scaffold(
      appBar: AppBar(backgroundColor: _bg, title: const Text('App alerts & server')),
      body: p == null
          ? const SizedBox()
          : ListView(padding: const EdgeInsets.symmetric(vertical: 8), children: [
              const _Section('Server'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  controller: _url,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: 'PowerGray address',
                    helperText: 'Needs Tailscale running on this phone',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      tooltip: 'Reset',
                      icon: const Icon(Icons.restore),
                      onPressed: () => setState(() {
                        _url.text = defaultUrl;
                        _saveUrl();
                      }),
                    ),
                  ),
                  onChanged: (_) => _saveUrl(),
                  onSubmitted: (_) => _testUrl(),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Row(children: [
                  OutlinedButton(onPressed: _testUrl, child: const Text('Test connection')),
                  const SizedBox(width: 12),
                  if (_test != null) Expanded(child: Text(_test!, style: const TextStyle(color: _muted))),
                ]),
              ),
              const _Section('Alerts'),
              ListTile(
                title: const Text('Low battery'),
                subtitle: Text(soc == 0 ? 'Off' : 'Alert at $soc% or below',
                    style: const TextStyle(color: _muted)),
              ),
              Slider(
                value: soc.toDouble(),
                min: 0,
                max: 80,
                divisions: 16,
                label: soc == 0 ? 'Off' : '$soc%',
                onChanged: (v) => setState(() {
                  p.setInt(K.socLimit, v.round());
                  p.setBool(K.socAlerted, false);
                }),
              ),
              _switch(K.alertGrid, 'Grid lost / back', 'When utility power goes off or returns'),
              _switch(K.alertFaults, 'Inverter faults', 'Fault codes reported by the inverter'),
              _switch(K.alertWarnings, 'Inverter warnings', 'Low battery, overload, over-temperature…'),
              _switch(K.alertLink, 'Inverter not responding', 'Server is up but can\'t read the inverter'),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Row(children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.notifications_active_outlined),
                    label: const Text('Send test alert'),
                    onPressed: () async {
                      await requestNotificationPermission();
                      setState(() => _pushTest = 'Sending…');
                      await registerPush(); // make sure the server has the latest switches
                      if (p.getBool(K.pushOn) ?? false) {
                        final r = await sendTestPush();
                        setState(() => _pushTest = r);
                      } else {
                        await notify(9, 'PowerGray test', 'Notifications work (push is off, see below).');
                        setState(() => _pushTest = 'Shown by the app itself: instant push is off.');
                      }
                    },
                  ),
                ]),
              ),
              if (_pushTest != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Text(_pushTest!, style: const TextStyle(color: _muted)),
                ),
              ListTile(
                leading: Icon(
                  (p.getBool(K.pushOn) ?? false) ? Icons.bolt : Icons.schedule,
                  color: (p.getBool(K.pushOn) ?? false) ? const Color(0xFF4ADE80) : _muted,
                ),
                title: const Text('Instant alerts (push)'),
                subtitle: Text(p.getString(K.pushInfo) ?? 'Not registered yet',
                    style: const TextStyle(color: _muted)),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Text(
                  'With push on, the server sends alerts the moment the inverter reports them, even when '
                  'the app is closed. Your switches above are saved on the server when you leave this page. '
                  'If push is off, Android checks about every 15 minutes instead, so alerts can be late. '
                  'Don\'t force-stop the app, and allow it to auto-start if your phone asks.',
                  style: TextStyle(color: _muted, fontSize: 13),
                ),
              ),
            ]),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Text(text.toUpperCase(),
            style: const TextStyle(color: _solar, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1)),
      );
}
