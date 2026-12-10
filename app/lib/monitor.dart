// Everything shared by the app screen and the 15-minute background check:
// talking to the PowerGray server, the home-screen widget, and alerts.
import 'dart:convert';
import 'dart:ui' show Color;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:home_widget/home_widget.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

const defaultUrl = 'https://id04.taild9f0c5.ts.net';
const widgetClass = 'com.powergray.powergray.PowerWidget';

/// Stored settings and alert state (SharedPreferences keys).
class K {
  static const url = 'url';
  static const socLimit = 'alertSoc'; // 0 = off
  static const alertGrid = 'alertGrid';
  static const alertFaults = 'alertFaults';
  static const alertWarnings = 'alertWarnings';
  static const alertLink = 'alertLink';
  // state between checks
  static const lastEvent = 'lastEvent';
  static const lastGrid = 'lastGrid';
  static const socAlerted = 'socAlerted';
  static const linkAlerted = 'linkAlerted';
  static const notified = 'notified';
  static const pushOn = 'pushOn'; // the server confirmed it sends this phone instant alerts
  static const pushInfo = 'pushInfo'; // last registration result, shown in settings
}

const defaultSocLimit = 30;

String baseUrl(SharedPreferences p) {
  final u = (p.getString(K.url) ?? '').trim();
  return (u.isEmpty ? defaultUrl : u).replaceAll(RegExp(r'/+$'), '');
}

/// One reading from /api/status (or one /api/stream message).
class Status {
  Status(this.json)
      : connected = json['connected'] == true,
        m = (json['metrics'] as Map?)?.cast<String, dynamic>() ?? const {},
        events = ((json['events'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => e.cast<String, dynamic>())
            .toList();

  final Map<String, dynamic> json;
  final bool connected;
  final Map<String, dynamic> m;
  final List<Map<String, dynamic>> events; // newest first

  num? n(String k) => m[k] is num ? m[k] as num : null;
  int? get soc => n('batterySoc')?.round();
  num? get pv => n('pvPower');
  num? get load => n('loadPower');
  num? get grid => n('gridPower');
  bool? get gridPresent => m['gridPresent'] is bool ? m['gridPresent'] as bool : null;
  bool get charging => m['charging'] == true;
  String get mode => (m['invStatus'] as String?) ?? (connected ? '' : 'Inverter not responding');
  List<String> get warnings =>
      ((m['warnings'] as List?) ?? const []).map((w) => w is Map ? '${w['text'] ?? w}' : '$w').toList();
  String? get fault => m['faultText'] as String?;
  DateTime? get time => DateTime.tryParse('${m['timestamp'] ?? ''}');

  /// Battery power from the server: + charging, - discharging.
  num? get battery => n('batteryPower');
}

Future<Status> fetchStatus(String base, {http.Client? client}) async {
  final c = client ?? http.Client();
  try {
    final r = await c.get(Uri.parse('$base/api/status')).timeout(const Duration(seconds: 15));
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    return Status(jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>);
  } finally {
    if (client == null) c.close();
  }
}

String watts(num? w) {
  if (w == null) return '--';
  final a = w.abs();
  return a >= 1000 ? '${(w / 1000).toStringAsFixed(1)} kW' : '${w.round()} W';
}

String hhmm(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

String socColor(int? soc) => soc == null
    ? '#9AA4B2'
    : soc <= 20
        ? '#F87171'
        : soc <= 40
            ? '#FBBF24'
            : '#4ADE80';

// ---------------------------------------------------------------- widget

Future<void> updateWidget(Status s) async {
  final soc = s.soc;
  final b = s.battery;
  final g = s.gridPresent;
  final data = <String, String>{
    'soc': soc == null ? '--' : '$soc%',
    'socColor': socColor(soc),
    'pv': watts(s.pv),
    'load': watts(s.load),
    'batt': b == null ? '--' : '${b > 0 ? '+' : ''}${watts(b)}',
    'grid': g == null ? 'Grid ?' : (g ? 'Grid on' : 'Grid off'),
    'gridColor': g == false ? '#F87171' : '#9AA4B2',
    'mode': s.connected ? s.mode : 'Inverter not responding',
    'updated': hhmm(s.time?.toLocal() ?? DateTime.now()),
  };
  for (final e in data.entries) {
    await HomeWidget.saveWidgetData<String>(e.key, e.value);
  }
  await HomeWidget.updateWidget(qualifiedAndroidName: widgetClass);
}

/// Server unreachable: keep the last numbers but say so.
Future<void> markWidgetOffline() async {
  await HomeWidget.saveWidgetData<String>('mode', 'Server unreachable');
  await HomeWidget.updateWidget(qualifiedAndroidName: widgetClass);
}

// ---------------------------------------------------------------- notifications

final _notes = FlutterLocalNotificationsPlugin();
bool _notesReady = false;

Future<void> initNotifications() async {
  if (_notesReady) return;
  await _notes.initialize(
    settings: const InitializationSettings(android: AndroidInitializationSettings('ic_stat_bolt')),
  );
  // Create the channel up front: pushes from the server name it, and Android shows them
  // itself (app closed), so it must exist before the first one arrives.
  _notesReady = true;
  try {
    await _notes
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(const AndroidNotificationChannel(
          'alerts',
          'Inverter alerts',
          description: 'Faults, warnings, grid changes and low battery',
          importance: Importance.high,
        ));
  } catch (_) {} // the first notify() creates it anyway
}

Future<bool> requestNotificationPermission() async {
  await initNotifications();
  final android =
      _notes.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  return await android?.requestNotificationsPermission() ?? true;
}

/// Every alert gets its own id, so a new one never replaces the last: Android keeps them all
/// and bundles them under PowerGray, like pushes from the server (which carry no tag).
int _lastId = 0;
int _newId() {
  final t = DateTime.now().millisecondsSinceEpoch & 0x3fffffff;
  _lastId = t > _lastId ? t : _lastId + 1; // two alerts in the same millisecond
  return _lastId;
}

Future<void> notify(String title, String body) async {
  await initNotifications();
  await _notes.show(
    id: _newId(),
    title: title,
    body: body,
    notificationDetails: const NotificationDetails(
      android: AndroidNotificationDetails(
        'alerts',
        'Inverter alerts',
        channelDescription: 'Faults, warnings, grid changes and low battery',
        importance: Importance.high,
        priority: Priority.high,
        color: Color(0xFFFBBF24),
      ),
    ),
  );
}


// ---------------------------------------------------------------- push (FCM)
// The server watches the inverter and pushes alerts through Firebase the moment they happen.
// Android shows them even when the app is closed. The 15-minute check below only raises
// alerts itself while push isn't working (server has no Firebase key, or can't be reached).

// Uses the classic FCM registration token (getToken/onTokenRefresh): deprecated in
// firebase_messaging 17 in favour of the new FID register() API, but still supported, and it's
// what the server's HTTP v1 send (message.token) is documented for.
// ignore_for_file: deprecated_member_use

bool _fcmReady = false;

Future<void> initPush() async {
  if (_fcmReady) return;
  await Firebase.initializeApp(); // config comes from android/app/google-services.json
  _fcmReady = true;
}

Map<String, dynamic> alertPrefs(SharedPreferences p) => {
      'faults': p.getBool(K.alertFaults) ?? true,
      'warnings': p.getBool(K.alertWarnings) ?? true,
      'grid': p.getBool(K.alertGrid) ?? true,
      'link': p.getBool(K.alertLink) ?? true,
      'soc': p.getInt(K.socLimit) ?? defaultSocLimit,
    };

Future<Map<String, dynamic>> _post(String base, String path, Map<String, dynamic> body) async {
  final r = await http
      .post(Uri.parse('$base$path'), headers: {'Content-Type': 'application/json'}, body: jsonEncode(body))
      .timeout(const Duration(seconds: 15));
  if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
  return (jsonDecode(utf8.decode(r.bodyBytes)) as Map).cast<String, dynamic>();
}

/// Tell the server this phone's FCM token and alert switches. Safe to call often.
Future<void> registerPush() async {
  final p = await SharedPreferences.getInstance();
  try {
    await initPush();
    final token = await FirebaseMessaging.instance.getToken();
    if (token == null) throw Exception('no FCM token');
    final j = await _post(baseUrl(p), '/api/push/register', {'token': token, 'prefs': alertPrefs(p), 'name': 'Android'});
    final on = j['push'] == true;
    await p.setBool(K.pushOn, on);
    await p.setString(K.pushInfo, on ? 'On: alerts arrive within seconds' : 'Off: ${j['reason'] ?? 'not set up on the server'}');
  } catch (e) {
    // Server unreachable: keep the last known state (it still has our token if it had it before).
    await p.setString(K.pushInfo, "Couldn't reach the server to register (${e.toString().split('\n').first})");
  }
}

/// Ask the server to push a test alert to this phone (the whole path, not just this app).
Future<String> sendTestPush() async {
  final p = await SharedPreferences.getInstance();
  try {
    await initPush();
    final token = await FirebaseMessaging.instance.getToken();
    if (token == null) return 'No FCM token on this phone';
    final j = await _post(baseUrl(p), '/api/push/test', {'token': token});
    return j['ok'] == true ? 'Sent by the server. It should pop up in a second or two.' : 'Not sent: ${j['reason']}';
  } catch (e) {
    return 'Couldn\'t reach the server: $e';
  }
}

/// App open: re-register when the token changes, and show pushes that arrive while
/// the app is on screen (Android only shows them by itself when the app is in the background).
Future<void> listenForPushes() async {
  await initPush();
  await requestNotificationPermission();
  FirebaseMessaging.instance.onTokenRefresh.listen((_) => registerPush());
  FirebaseMessaging.onMessage.listen((m) {
    final n = m.notification;
    if (n == null) return;
    notify(n.title ?? 'PowerGray', n.body ?? '');
  });
}

// ---------------------------------------------------------------- the check

/// Fetch the latest reading, refresh the widget and raise any alerts.
/// Used by the background task every ~15 min and by the app when it opens.
Future<Status?> runCheck() async {
  final p = await SharedPreferences.getInstance();
  await p.reload(); // the other isolate may have changed settings
  Status s;
  try {
    s = await fetchStatus(baseUrl(p));
  } catch (_) {
    await markWidgetOffline();
    return null;
  }
  await updateWidget(s);
  await checkAlerts(p, s);
  return s;
}

Future<void> checkAlerts(SharedPreferences p, Status s) async {
  if (p.getBool(K.pushOn) ?? false) {
    // The server pushes alerts. Just keep our bookmarks current, so that if push ever
    // stops, this fallback doesn't replay everything that was already pushed.
    if (s.events.isNotEmpty) await p.setString(K.lastEvent, '${s.events.first['timestamp']}');
    if (s.gridPresent != null) await p.setBool(K.lastGrid, s.gridPresent!);
    return;
  }

  // 1. Fault / warning events logged by the server since the last check.
  //    Nothing is missed between checks; they just arrive late.
  final events = s.events;
  final last = DateTime.tryParse(p.getString(K.lastEvent) ?? '');
  if (events.isNotEmpty) {
    await p.setString(K.lastEvent, '${events.first['timestamp']}');
  }
  if (last != null) {
    final sent = (jsonDecode(p.getString(K.notified) ?? '{}') as Map).cast<String, dynamic>();
    final now = DateTime.now().millisecondsSinceEpoch;
    final fresh = events.where((e) {
      final t = DateTime.tryParse('${e['timestamp']}');
      return t != null && t.isAfter(last) && e['event'] == 'start';
    }).toList().reversed;
    for (final e in fresh) {
      final kind = e['kind'];
      final on = kind == 'fault'
          ? p.getBool(K.alertFaults) ?? true
          : kind == 'warning'
              ? p.getBool(K.alertWarnings) ?? true
              : false;
      if (!on) continue;
      final key = '${e['key']}';
      // Warnings like "Low battery" can flap on/off; one note per 30 min per warning.
      if (now - ((sent[key] as num?) ?? 0) < 30 * 60 * 1000) continue;
      sent[key] = now;
      final t = DateTime.tryParse('${e['timestamp']}')?.toLocal();
      final code = '${e['code'] ?? ''}'.isEmpty ? '' : ' (${e['code']})';
      await notify(
        kind == 'fault' ? 'Inverter fault$code' : 'Inverter warning$code',
        '${e['text']}${t == null ? '' : ' · ${hhmm(t)}'}',
      );
    }
    sent.removeWhere((_, v) => now - (v as num) > 24 * 3600 * 1000);
    await p.setString(K.notified, jsonEncode(sent));
  }

  // 2. Inverter link (server is up but the inverter isn't answering).
  if (!s.connected) {
    if ((p.getBool(K.alertLink) ?? true) && !(p.getBool(K.linkAlerted) ?? false)) {
      await notify('Inverter not responding', 'The server can\'t read the inverter. Check the cable.');
    }
    await p.setBool(K.linkAlerted, true);
    return; // the numbers below are stale
  }
  await p.setBool(K.linkAlerted, false);

  // 3. Grid lost / back.
  final g = s.gridPresent;
  if (g != null) {
    final prev = p.getBool(K.lastGrid);
    if (prev != null && prev != g && (p.getBool(K.alertGrid) ?? true)) {
      await notify(
        g ? 'Grid is back' : 'Grid lost',
        g ? 'Utility power restored.' : 'Running on battery/solar. Load ${watts(s.load)}, battery ${s.soc ?? '--'}%.',
      );
    }
    await p.setBool(K.lastGrid, g);
  }

  // 4. Low battery (once, re-armed after it recovers by 5%).
  final limit = p.getInt(K.socLimit) ?? defaultSocLimit;
  final soc = s.soc;
  if (limit > 0 && soc != null) {
    final alerted = p.getBool(K.socAlerted) ?? false;
    if (soc <= limit && !alerted) {
      await notify('Battery low: $soc%', 'Below your $limit% alert. Load ${watts(s.load)}, solar ${watts(s.pv)}.');
      await p.setBool(K.socAlerted, true);
    } else if (soc >= limit + 5 && alerted) {
      await p.setBool(K.socAlerted, false);
    }
  }
}
