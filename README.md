# Arsenal Island Bar Widget

Live Arsenal scores in your MacBook's notch. It stays out of the way until matchday, then shows the score, the clock and every Arsenal goal as it happens.

![Live match](docs/live.png)

## Features

- **Live score in the notch:** both crests and the score, updated every 20 seconds during a match.
- **Full scoreboard on hover:** competition, score, goalscorers with minutes, and the match clock.
- **LED substitution-board clock:** green while playing, amber at half-time, red at full time.
- **Kickoff countdown:** HH:MM:SS on matchday. On other days, the next fixture with its date and time.
- **Goal celebration:** a 15-second animated drop-down with the scorer and minute, plus an "Arsenal! Arsenal! Arsenal!" crowd chant.
- **Referee's whistle:** at kickoff, half-time, the restart and full time.
- **Arsenal goals only:** opposition goals just update the score, with no animation or sound.
- **All competitions** in ESPN's Arsenal fixture list.
- **Demo mode:** right-click the notch → *Demo Live Match* to replay a real match.

| Goal | Countdown |
|---|---|
| ![Goal](docs/goal.png) | ![Countdown](docs/countdown.png) |

## Install

Needs macOS 14 or later and Apple's command line tools (`xcode-select --install`). No API key or account.

```bash
git clone https://github.com/topraaman/arsenal-island-bar-widget.git
cd arsenal-island-bar-widget
./build.sh
open ArsenalIsland.app
```

To start it at login, add `ArsenalIsland.app` in System Settings → General → Login Items. To quit, right-click the notch. On a Mac without a notch, it sits at the top centre of the screen.

## Good to know

- **Times are in IST.** To change that, edit `ist` and the "IST" label in `ArsenalIsland.swift`.
- **Your own chant:** save a recording as `goal-chant.mp3` in `~/Library/Application Support/Arsenal Island/`. The first 5 seconds play.
- **Rehearse a match:** `python3 tools/mock_espn.py` serves a made-up live match; the file explains how to point the app at it.
- Scores come from ESPN's public but unofficial feed, so they can lag or change without notice.

A fan project, not affiliated with Arsenal FC, the Premier League or ESPN. Crests and names belong to their owners.
