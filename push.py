"""Instant phone alerts through Firebase Cloud Messaging (FCM).

The server already sees every inverter warning/fault within seconds (QPIWS + QPGS0 each poll);
this module sends them straight to the PowerGray app instead of waiting for the phone to ask.

Setup (on the server machine):
    pip install google-auth requests
    put the Firebase service-account key at  <PowerGray data dir>/firebase-key.json
    (or pass --firebase-key PATH). Without it the server runs as before, no pushes.

The app registers itself with POST /api/push/register {token, prefs}; devices are kept in
<data dir>/push-devices.json. Each device has its own alert switches and low-battery limit.
"""
import json, os, queue, threading, time
from datetime import datetime

FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging"

DEFAULT_PREFS = {"faults": True, "warnings": True, "grid": True, "link": True, "soc": 30}
WARNING_REPEAT_S = 30 * 60   # a flapping warning (e.g. Low battery) alerts once per 30 min
GRID_STABLE_S = 10           # grid must stay changed this long before "Grid lost/back"
LINK_DOWN_S = 30             # + STALE_S (30 s) in the server: ~1 min without a good reading -> "Inverter not responding"
SOC_REARM = 5                # low-battery alert re-arms after SOC climbs this far above the limit


def _watts(w):
    if not isinstance(w, (int, float)):
        return "--"
    return f"{w / 1000:.1f} kW" if abs(w) >= 1000 else f"{round(w)} W"


class Push:
    def __init__(self, key_path, devices_path):
        self.key_path, self.devices_path = key_path, devices_path
        self.lock = threading.Lock()
        self.devices = self._load_devices()
        self.q = queue.Queue()
        self.session = None
        self.project = None
        self.error = None
        self._setup()
        if self.enabled:
            threading.Thread(target=self._sender, daemon=True).start()

    # ---------------- setup / devices

    def _setup(self):
        if not os.path.exists(self.key_path):
            self.error = f"no Firebase key at {self.key_path}"
            return
        try:
            from google.oauth2 import service_account
            from google.auth.transport.requests import AuthorizedSession
        except ImportError:
            self.error = "missing packages: pip install google-auth requests"
            return
        try:
            creds = service_account.Credentials.from_service_account_file(self.key_path, scopes=[FCM_SCOPE])
            with open(self.key_path) as fh:
                self.project = json.load(fh)["project_id"]
            self.session = AuthorizedSession(creds)  # refreshes the access token by itself
        except Exception as e:
            self.error = f"bad Firebase key: {e}"

    @property
    def enabled(self):
        return self.session is not None

    def _load_devices(self):
        try:
            with open(self.devices_path) as fh:
                return json.load(fh)
        except (OSError, ValueError):
            return {}

    def _save_devices(self):
        os.makedirs(os.path.dirname(self.devices_path), exist_ok=True)
        tmp = self.devices_path + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(self.devices, fh, indent=1)
        os.replace(tmp, self.devices_path)

    def register(self, token, prefs, name=""):
        clean = dict(DEFAULT_PREFS)
        for k, v in (prefs or {}).items():
            if k == "soc" and isinstance(v, (int, float)):
                clean["soc"] = max(0, min(100, int(v)))
            elif k in DEFAULT_PREFS and isinstance(v, bool):
                clean[k] = v
        with self.lock:
            self.devices[token] = {"prefs": clean, "name": str(name)[:60],
                                   "updated": datetime.now().astimezone().isoformat(timespec="seconds")}
            self._save_devices()

    def unregister(self, token):
        with self.lock:
            if self.devices.pop(token, None) is not None:
                self._save_devices()

    def prefs_of(self, token):
        with self.lock:
            d = self.devices.get(token)
            return dict(d["prefs"]) if d else None

    # ---------------- sending

    def notify(self, pref, title, body, key, urgent=True, only=None):
        """Queue an alert for every device whose `pref` switch is on (or just `only`)."""
        if not self.enabled:
            return
        with self.lock:
            targets = [t for t, d in self.devices.items()
                       if (only is None or t == only) and (pref is None or d["prefs"].get(pref, True))]
        for t in targets:
            self.q.put((t, title, body, key, urgent))

    def _sender(self):
        url = f"https://fcm.googleapis.com/v1/projects/{self.project}/messages:send"
        while True:
            token, title, body, key, urgent = self.q.get()
            msg = {"message": {
                "token": token,
                # A "notification" message is shown by Android itself, even when the app is closed.
                "notification": {"title": title, "body": body},
                "data": {"key": key},
                "android": {
                    "priority": "HIGH" if urgent else "NORMAL",
                    "ttl": "3600s",
                    # No "tag": a tag makes Android replace the last alert with the same key.
                    # Untagged, each alert stays and Android bundles them under the app.
                    "notification": {"channel_id": "alerts", "icon": "ic_stat_bolt",
                                     "color": "#FBBF24"},
                },
            }}
            for attempt in range(3):
                try:
                    r = self.session.post(url, json=msg, timeout=15)
                except Exception as e:
                    print("push: send failed:", e)
                    time.sleep(5 * (attempt + 1))
                    continue
                if r.status_code == 200:
                    break
                text = r.text
                if r.status_code == 404 or "UNREGISTERED" in text or "registration-token-not-registered" in text:
                    print("push: device no longer registered, removing it")
                    self.unregister(token)
                    break
                print(f"push: FCM {r.status_code}: {text[:300]}")
                if r.status_code < 500 and r.status_code != 429:
                    break  # our mistake: retrying won't help
                time.sleep(5 * (attempt + 1))


class Alerter:
    """Turns the server's own view of the inverter into pushes. Runs in its own thread."""

    def __init__(self, inv, push):
        self.inv, self.push = inv, push
        self.last_sent = {}        # event key -> time of last push (warning de-dupe)
        self.grid = None           # confirmed grid state
        self.grid_seen = None      # (state, since) of a change not yet confirmed
        self.link_down_since = None
        self.link_alerted = False
        self.soc_alerted = set()   # device tokens already told about low battery

    # Called by Inverter.add_event for every logged warning/fault start/clear.
    def on_event(self, ev):
        kind, key = ev["kind"], ev["key"]
        if kind not in ("fault", "warning"):
            return
        code = f" ({ev['code']})" if ev.get("code") else ""
        at = ev["timestamp"][11:16]
        if ev["event"] == "start":
            now = time.time()
            if kind == "warning" and key in self.last_sent and now - self.last_sent[key] < WARNING_REPEAT_S:
                return
            self.last_sent[key] = now
            title = f"Inverter fault{code}" if kind == "fault" else f"Inverter warning{code}"
            self.push.notify(kind + "s", title, f"{ev['text']} · {at}", key, urgent=True)
        elif kind == "fault":
            self.push.notify("faults", f"Fault cleared{code}", f"{ev['text']} · {at}", key, urgent=False)

    def run(self):
        while True:
            try:
                self.check()
            except Exception as e:
                print("push: alert check failed:", e)
            time.sleep(3)

    def check(self):
        inv = self.inv
        with inv.lock:
            m = inv.latest
            connected = inv.connected()
        now = time.time()

        # Inverter link
        if not connected:
            self.link_down_since = self.link_down_since or now
            if not self.link_alerted and now - self.link_down_since >= LINK_DOWN_S:
                self.link_alerted = True
                self.push.notify("link", "Inverter not responding",
                                 "The server can't read the inverter. Check the cable.", "link")
            return  # the numbers below are stale
        self.link_down_since = None
        if self.link_alerted:
            self.link_alerted = False
            self.push.notify("link", "Inverter reading again", "The server is reading the inverter again.",
                             "link", urgent=False)

        # Grid lost / back (must hold for GRID_STABLE_S, so a brief flicker isn't reported)
        g = m.get("gridPresent")
        if isinstance(g, bool):
            if self.grid is None:
                self.grid = g
            elif g == self.grid:
                self.grid_seen = None
            elif self.grid_seen is None or self.grid_seen[0] != g:
                self.grid_seen = (g, now)
            elif now - self.grid_seen[1] >= GRID_STABLE_S:
                self.grid, self.grid_seen = g, None
                soc = m.get("batterySoc")
                soc = f"{round(soc)}%" if isinstance(soc, (int, float)) else "--"
                if g:
                    self.push.notify("grid", "Grid is back", "Utility power restored.", "grid", urgent=False)
                else:
                    self.push.notify("grid", "Grid lost",
                                     f"Running on battery/solar. Load {_watts(m.get('loadPower'))}, battery {soc}.",
                                     "grid")

        # Low battery: each device has its own limit
        soc = m.get("batterySoc")
        if isinstance(soc, (int, float)):
            soc = round(soc)
            with self.push.lock:
                devices = {t: d["prefs"].get("soc", 0) for t, d in self.push.devices.items()}
            self.soc_alerted &= set(devices)
            for token, limit in devices.items():
                if limit <= 0:
                    continue
                if soc <= limit and token not in self.soc_alerted:
                    self.soc_alerted.add(token)
                    self.push.notify(None, f"Battery low: {soc}%",
                                     f"Below your {limit}% alert. Load {_watts(m.get('loadPower'))}, "
                                     f"solar {_watts(m.get('pvPower'))}.", "soc", only=token)
                elif soc >= limit + SOC_REARM:
                    self.soc_alerted.discard(token)
