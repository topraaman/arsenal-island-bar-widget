#!/usr/bin/env python3
"""Stand-in for ESPN's soccer API, for rehearsing a live Arsenal match in ArsenalIsland.

Serves a made-up Arsenal v Leeds match that kicks off ~1 minute after the server
starts and plays out at SPEED real seconds per match-minute, with a short half-time.
The app polls it exactly as it polls ESPN, so this exercises the real live path:
fixture check -> pre-match strip -> kickoff -> 20s polling -> goal detection -> FT.

    python3 tools/mock_espn.py            # then launch the app with:
    open --env NOTCH_ESPN_BASE=http://127.0.0.1:8765 ArsenalIsland.app
"""
import json, time, datetime
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = 8765
SPEED = 3.0          # real seconds per match-minute
HALFTIME = 20.0      # real seconds of half-time
LOGO = "https://a.espncdn.com/i/teamlogos/soccer/500/{}.png"
HOME = dict(id="359", abbr="ARS", name="Arsenal", color="e20520")
AWAY = dict(id="357", abbr="LEE", name="Leeds", color="ffffff")
GOALS = [  # (minute, team id, scorer, ESPN play type) -- rehearsal data, not a real match
    (8, "357", "Joël Piroe", "Goal"),
    (21, "359", "Bukayo Saka", "Goal"),
    (38, "359", "Viktor Gyökeres", "Penalty - Scored"),
    (77, "359", "Declan Rice", "Goal"),
]

now = time.time()
KICKOFF = (int(now) // 60 + 2) * 60   # next whole minute at least 60s away (ESPN dates have no seconds)


def clock():
    """Returns (state, minute, status text) for the current moment."""
    e = time.time() - KICKOFF
    if e < 0:
        return "pre", 0, "Scheduled"
    if e < 45 * SPEED:
        m = int(e / SPEED) + 1
        return "in", m, f"{m}'"
    if e < 45 * SPEED + HALFTIME:
        return "in", 45, "HT"
    e -= 45 * SPEED + HALFTIME
    if e < 45 * SPEED:
        m = 46 + int(e / SPEED)
        return "in", m, f"{m}'"
    return "post", 90, "FT"


def team(t, scoreboard):
    d = dict(id=t["id"], abbreviation=t["abbr"], shortDisplayName=t["name"],
             displayName=t["name"], color=t["color"])
    if scoreboard:
        d["logo"] = LOGO.format(t["id"])
    else:
        d["logos"] = [dict(href=LOGO.format(t["id"]))]
    return d


def event(scoreboard):
    state, minute, text = clock()
    scored = [g for g in GOALS if state != "pre" and g[0] <= minute]
    competitors = []
    for side, t in (("home", HOME), ("away", AWAY)):
        c = dict(homeAway=side, team=team(t, scoreboard))
        if state != "pre":
            c["score"] = str(sum(1 for g in scored if g[1] == t["id"]))
        competitors.append(c)
    details = [dict(scoringPlay=True, type=dict(text=kind), clock=dict(displayValue=f"{m}'"),
                    team=dict(id=tid), athletesInvolved=[dict(displayName=who)])
               for m, tid, who, kind in scored]
    status = dict(displayClock=f"{minute}'",
                  type=dict(state=state, completed=state == "post",
                            shortDetail=text, name="STATUS_" + state.upper()))
    e = dict(id="rehearsal-1", name="Leeds at Arsenal",
             date=datetime.datetime.fromtimestamp(KICKOFF, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%MZ"),
             competitions=[dict(competitors=competitors, status=status, details=details)])
    if not scoreboard:
        e["league"] = dict(slug="eng.1", abbreviation="Premier League", name="English Premier League")
    return e, state, text, scored


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        scoreboard = "/scoreboard" in self.path
        if not scoreboard and "/schedule" not in self.path:
            self.send_response(404); self.end_headers(); return
        e, state, text, scored = event(scoreboard)
        body = json.dumps(dict(events=[e])).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
        score = f"{sum(g[1] == '359' for g in scored)}-{sum(g[1] == '357' for g in scored)}"
        kind = "scoreboard" if scoreboard else "schedule"
        print(f"{time.strftime('%H:%M:%S')} app polled {kind:10} -> {state:4} {text:9} ARS {score} LEE", flush=True)

    def log_message(self, *args):
        pass


ko = time.strftime("%H:%M:%S", time.localtime(KICKOFF))
print(f"Rehearsal: Arsenal v Leeds, kickoff {ko}, {SPEED:g}s per match-minute, serving on :{PORT}", flush=True)
HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
