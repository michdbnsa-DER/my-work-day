#!/usr/bin/env python3
"""Compact ActivityWatch aggregate (read-only).

  aw-summary.py [MINUTES]          last N minutes (default 60) as one block  -> hourly log
  aw-summary.py --day YYYY-MM-DD   one full day, broken into per-hour blocks  -> daily synthesis

Durations are clipped to not-afk (active) periods so time reflects when you were actually
present, not just when a window was frontmost. Exit 2 if there was no active window activity.
AW keeps data locally, so --day works for any past date the machine was on (backfill).
"""
import sys, re, json, urllib.request, datetime, collections
from urllib.parse import urlparse, quote

# Window/page titles carry arbitrary Unicode (e.g. Claude Code's "✳" spinner glyph). Windows
# Python defaults stdout to the locale codec (cp1252), which can't encode them and crashes mid-run;
# force UTF-8 so the aggregate is encodable everywhere (no-op on macOS/Linux, already UTF-8).
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8")
    except Exception:
        pass

API = "http://localhost:5600/api/0"

def get(p):
    return json.load(urllib.request.urlopen(API + p, timeout=10))

def parse_args():
    a = sys.argv[1:]
    now = datetime.datetime.now().astimezone()
    if a and a[0] == "--day":
        d = datetime.date.fromisoformat(a[1])
        start = datetime.datetime.combine(d, datetime.time.min).astimezone()
        end = min(start + datetime.timedelta(days=1), now)
        return "day", start, end
    mins = int(a[0]) if a else 60
    return "mins", now - datetime.timedelta(minutes=mins), now

mode, start, end = parse_args()

try:
    buckets = list(get("/buckets/").keys())
except Exception as e:
    print(f"ActivityWatch API unreachable: {e}", file=sys.stderr)
    sys.exit(2)

def ts(e):
    return datetime.datetime.fromisoformat(e['timestamp'])

def events(substr):
    """Events in [start, end) from the matching bucket with the most events. Time-filtered
    server-side so backfill works for any past date — a client-side limit would silently drop
    old dates (AW returns newest-first), breaking --day once a bucket exceeds the cap."""
    qs = f"start={quote(start.isoformat())}&end={quote(end.isoformat())}&limit=-1"
    best = []
    for b in buckets:
        if substr not in b:
            continue
        try:
            evs = [e for e in get(f"/buckets/{b}/events?{qs}") if start <= ts(e) < end]
        except Exception:
            evs = []
        if len(evs) > len(best):
            best = evs
    return best

win, web, tmux, afk = events("window"), events("web"), events("tmux"), events("afk")

# Build sorted not-afk (active) intervals; durations get clipped to these.
notafk = sorted((ts(e), ts(e) + datetime.timedelta(seconds=e.get('duration', 0)))
                for e in afk if e['data'].get('status') == "not-afk")

def active_dur(e):
    """Seconds of event e overlapping not-afk periods (falls back to raw if no afk data)."""
    raw = e.get('duration', 0)
    if not notafk:
        return raw
    s = ts(e); en = s + datetime.timedelta(seconds=raw); tot = 0.0
    for a, b in notafk:
        if b <= s:
            continue
        if a >= en:
            break
        lo, hi = max(s, a), min(en, b)
        if hi > lo:
            tot += (hi - lo).total_seconds()
    return tot

if not win or sum(active_dur(e) for e in win) < 60:
    print("No active window activity in range.")
    sys.exit(2)

def fmt(sec):
    m = int(sec // 60)
    return f"{m // 60}h{m % 60:02d}m" if m >= 60 else f"{m}m"

def top(evs, keyfn, n=8):
    agg = collections.defaultdict(float)
    for e in evs:
        k = keyfn(e)
        if k:
            agg[k] += active_dur(e)
    return [(k, s) for k, s in sorted(agg.items(), key=lambda x: -x[1])[:n] if s >= 30]

def domain(u):
    try:
        return urlparse(u).netloc or None
    except Exception:
        return None

def clean(s):  # strip leading glyphs/spinner chars (e.g. Claude Code's "✳ ") from titles
    s = re.sub(r'^[\W_]+', '', s or '').strip()
    return s or None

def block(w, b, t):
    lines = [f"focused {fmt(sum(active_dur(e) for e in w))} (active)"]
    lines.append("apps: " + ", ".join(f"{a} {fmt(s)}" for a, s in top(w, lambda e: e['data'].get('app'), 6)))
    lines.append("windows: " + " | ".join(f"{ti[:60]} {fmt(s)}" for ti, s in top(w, lambda e: e['data'].get('title'))))
    if b:
        lines.append("web: " + ", ".join(f"{d} {fmt(s)}" for d, s in top(b, lambda e: domain(e['data'].get('url', '')), 6)))
        lines.append("pages: " + " | ".join(f"{ti[:60]} {fmt(s)}" for ti, s in top(b, lambda e: e['data'].get('title'), 6)))
    if t:
        titles = top(t, lambda e: clean(e['data'].get('pane_title', '')), 6)
        if titles:
            lines.append("tmux work (pane titles): " + " | ".join(f"{v[:60]} {fmt(s)}" for v, s in titles))
        sess = top(t, lambda e: e['data'].get('session_name'), 5)
        if sess:
            lines.append("tmux sessions: " + ", ".join(f"{v} {fmt(s)}" for v, s in sess))
        paths = top(t, lambda e: e['data'].get('pane_current_path'), 4)
        if paths:
            lines.append("tmux paths: " + ", ".join(f"{v} {fmt(s)}" for v, s in paths))
    return "\n".join(lines)

if mode == "mins":
    print(f"ACTIVITY {start:%Y-%m-%d %H:%M}-{end:%H:%M}")
    print(block(win, web, tmux))
else:
    print(f"DAY {start:%Y-%m-%d} — per-hour activity (active time)")
    hour = lambda e: ts(e).astimezone().hour
    for h in range(24):
        wh = [e for e in win if hour(e) == h]
        if not wh or sum(active_dur(e) for e in wh) < 60:  # skip idle/empty hours
            continue
        print(f"\n[{h:02d}:00]")
        print(block(wh, [e for e in web if hour(e) == h], [e for e in tmux if hour(e) == h]))
