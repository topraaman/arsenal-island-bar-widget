// Arsenal Island: turns the MacBook notch into an Arsenal live-score island.
// Hover the notch to expand it; right-click it for the menu.

import AppKit
import SwiftUI
import AVFoundation

// MARK: - Notch geometry

struct NotchMetrics {
    let width: CGFloat
    let height: CGFloat

    static func current(for screen: NSScreen) -> NotchMetrics {
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let w = screen.frame.width - left.width - right.width
            return NotchMetrics(width: w, height: screen.safeAreaInsets.top)
        }
        // No notch (external display / older Mac): fake a small island under the menu bar.
        return NotchMetrics(width: 190, height: NSStatusBar.system.thickness)
    }
}

// MARK: - Look

enum Theme {
    static let surface = Color(red: 0.067, green: 0.016, blue: 0.016)
    static let text = Color(red: 1.0, green: 0.88, blue: 0.87)
    static let secondary = Color(red: 0.72, green: 0.52, blue: 0.51)
    static let tertiary = Color(red: 0.60, green: 0.42, blue: 0.41)
    static let fill = Color(red: 0.11, green: 0.0, blue: 0.0)
    static let accent = Color(red: 1.0, green: 0.23, blue: 0.19)
    static let outline = accent.opacity(0.40)
}

/// Near-black with a red glow rising from below.
struct Backdrop: View {
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Theme.surface
                RadialGradient(colors: [Color(red: 0.67, green: 0.03, blue: 0.05).opacity(0.38), .clear],
                               center: UnitPoint(x: 0.5, y: 1.05), startRadius: 0, endRadius: max(geo.size.width * 0.7, 1))
            }
        }
    }
}

// MARK: - Arsenal live scores

/// Arsenal fixtures and live scores from ESPN's public JSON feed (no key needed).
/// The fixture list is checked every 30 minutes. From 10 minutes before kickoff
/// until full time, that match's scoreboard is polled every 20 seconds.
final class ArsenalFeed: ObservableObject {
    struct Side: Equatable {
        var id: String
        var name: String
        var abbr: String
        var logo: URL?
        var score: Int?
        var colorHex: String?     // ESPN team colour, e.g. "e20520"
        var isArsenal: Bool { id == ArsenalFeed.teamID }

        /// Light team colours (e.g. Leeds' white) need dark text on top of them.
        var isLight: Bool {
            guard let hex = colorHex, hex.count == 6, let v = UInt32(hex, radix: 16) else { return false }
            let r = Double((v >> 16) & 0xFF), g = Double((v >> 8) & 0xFF), b = Double(v & 0xFF)
            return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255 > 0.7
        }

        var color: Color {
            guard let hex = colorHex, let v = UInt32(hex, radix: 16), hex.count == 6,
                  hex.lowercased() != "000000" else { return isArsenal ? arsenalRed : .white }
            return Color(red: Double((v >> 16) & 0xFF) / 255,
                         green: Double((v >> 8) & 0xFF) / 255,
                         blue: Double(v & 0xFF) / 255)
        }
    }

    struct Goal: Equatable, Identifiable {
        let id: String
        let teamID: String
        let player: String        // full name, e.g. "Bukayo Saka"
        let minute: String        // e.g. "67'"
        let tag: String           // "", " (P)" or " (OG)"
        var text: String { "\(player.split(separator: " ").last.map(String.init) ?? player) \(minute)\(tag)" }
    }

    /// A goal just scored, shown as the drop-down celebration.
    struct GoalEvent: Equatable {
        let id = UUID()
        let goal: Goal?
        let team: Side
        let match: Match
    }

    struct Match: Equatable {
        var id: String
        var league: String        // ESPN slug, e.g. "eng.1"
        var leagueName: String
        var kickoff: Date
        var home: Side
        var away: Side
        var state: String         // "pre" | "in" | "post"
        var status: String        // "67'", "HT", "FT", ...
        var goals: [Goal]
        var clock = ""            // raw match clock, e.g. "67'"

        var isLive: Bool { state == "in" }
        var isOver: Bool { state == "post" }
        var isHalfTime: Bool {
            isLive && (status.uppercased().hasPrefix("HT") || status.lowercased().contains("half"))
        }
        var arsenal: Side { home.isArsenal ? home : away }
        var opponent: Side { home.isArsenal ? away : home }
    }

    static let teamID = "359"
    /// ESPN's public soccer API. `NOTCH_ESPN_BASE` points it at a stand-in server for live
    /// rehearsals (see tools/mock_espn.py).
    private static let base = ProcessInfo.processInfo.environment["NOTCH_ESPN_BASE"]
        ?? "https://site.api.espn.com/apis/site/v2/sports/soccer"
    static let ist = TimeZone(identifier: "Asia/Kolkata")!

    @Published private(set) var match: Match?

    /// Pins a match for `--render` previews (no network).
    func preview(_ m: Match) {
        demoActive = true
        match = m
    }
    /// Set for 15 seconds after any goal, to drive the drop-down celebration.
    @Published private(set) var goalEvent: GoalEvent?

    private var lastScheduleFetch = Date.distantPast
    private var finishedAt: Date?
    private var timer: Timer?
    private var demoTimer: Timer?
    private var demoActive = false

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        GoalSound.shared.prepare()
        refresh()
    }

    func refresh() {
        lastScheduleFetch = .distantPast
        tick()
    }

    /// Whether the collapsed notch should show this match: live, finished in the
    /// last 3 hours, or kicking off today (IST) / within 12 hours.
    var showsInStrip: Bool {
        guard let m = match else { return false }
        if m.isLive { return true }
        if m.isOver { return finishedAt.map { Date().timeIntervalSince($0) < 3 * 3600 } ?? false }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Self.ist
        return m.kickoff.timeIntervalSinceNow < 12 * 3600 || cal.isDate(m.kickoff, inSameDayAs: Date())
    }

    private func tick() {
        objectWillChange.send()   // time-based states (matchday, result hold) move on their own
        if demoActive { return }
        let now = Date()
        if let m = match, !m.isOver,
           now >= m.kickoff.addingTimeInterval(-10 * 60), now <= m.kickoff.addingTimeInterval(4 * 3600) {
            Self.loadLive(m) { [weak self] in self?.apply(live: $0) }
            return
        }
        if match?.isOver == true && showsInStrip { return }   // hold the result for a while
        if now.timeIntervalSince(lastScheduleFetch) > 30 * 60 || match?.isOver == true {
            lastScheduleFetch = now
            Self.loadNextFixture { [weak self] next in
                guard let self, let next, !self.demoActive else { return }   // don't cut a demo short
                if self.match?.id != next.id { self.finishedAt = nil }
                self.match = next
                // Launched mid-match: switch straight to live polling.
                if next.kickoff <= Date().addingTimeInterval(10 * 60) { self.tick() }
            }
        }
    }

    private func apply(live new: Match?) {
        guard var new else { return }
        if let old = match, old.id == new.id {
            if new.leagueName.isEmpty { new.leagueName = old.leagueName }
            // Only goals seen while tracking live count (not a score found on launch mid-match).
            // Only Arsenal goals are celebrated; an opposition goal just updates the score.
            if old.isLive && (new.arsenal.score ?? 0) > (old.arsenal.score ?? 0) {
                celebrate(new.arsenal, in: new)
            }
            whistleIfNeeded(old: old, new: new)
        }
        if new.isOver && finishedAt == nil { finishedAt = Date() }
        match = new
    }

    /// Referee's whistle on the four moments of a match: one blast at kickoff, two at
    /// half-time, one for the restart, three at full time. Each is judged from a change seen
    /// while tracking, so opening the app mid-match doesn't blow a late kickoff whistle.
    private func whistleIfNeeded(old: Match, new: Match) {
        if old.state == "pre" && new.isLive {
            let minute = Int(new.clock.prefix { $0.isNumber }) ?? 0
            if minute <= 3 { GoalSound.shared.playWhistle(blasts: [0.7]) }
        } else if old.isLive && !old.isHalfTime && new.isHalfTime {
            GoalSound.shared.playWhistle(blasts: [0.35, 0.9])
        } else if old.isHalfTime && new.isLive && !new.isHalfTime {
            GoalSound.shared.playWhistle(blasts: [0.7])
        } else if old.isLive && new.isOver {
            GoalSound.shared.playWhistle(blasts: [0.35, 0.35, 1.1])
        }
    }

    private func celebrate(_ side: Side, in match: Match) {
        let event = GoalEvent(goal: match.goals.last { $0.teamID == side.id }, team: side, match: match)
        goalEvent = event
        GoalSound.shared.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            if self?.goalEvent?.id == event.id { self?.goalEvent = nil }
        }
    }

    // MARK: Demo

    /// Real finished matches the demo can replay, as (menu title, league, ESPN event id, kickoff).
    static let demoMatches: [(title: String, league: String, id: String, kickoff: String)] = [
        ("Arsenal 3–0 Coventry (21 Aug)", "eng.1", "401879301", "2026-08-21T19:00:00Z"),
        ("Arsenal 2–1 Chelsea (6 Sep)", "eng.1", "401879292", "2026-09-06T15:30:00Z"),
    ]

    /// Loads a real finished match from ESPN and replays it at one match-minute per second
    /// through the same live path a real match uses: real teams, colours, scorers and minutes.
    func startDemo(_ index: Int = 0) {
        let d = Self.demoMatches[min(max(index, 0), Self.demoMatches.count - 1)]
        guard var stub = match ?? Self.placeholder() else { return }
        stub.league = d.league
        stub.id = d.id
        stub.kickoff = ISO8601DateFormatter().date(from: d.kickoff) ?? stub.kickoff
        demoTimer?.invalidate()
        demoActive = true
        Self.loadLive(stub) { [weak self] real in
            guard let self, let real else { self?.demoActive = false; return }
            self.replay(real)
        }
    }

    private static func placeholder() -> Match? {
        let side = Side(id: "", name: "", abbr: "", logo: nil, score: nil)
        return Match(id: "", league: "", leagueName: "", kickoff: Date(), home: side, away: side,
                     state: "pre", status: "", goals: [])
    }

    private func replay(_ real: Match) {
        finishedAt = nil
        goalEvent = nil
        let script = real.goals.map { goal -> (minute: Int, goal: Goal) in
            (Int(goal.minute.prefix { $0.isNumber }) ?? 0, goal)
        }
        var minute = max(0, (script.map(\.minute).min() ?? 10) - 5)
        var halftimeTicks = 0

        func frame(state: String, status: String) -> Match {
            let goals = script.filter { $0.minute <= minute }.map(\.goal)
            var m = real
            m.id = "demo"
            m.kickoff = Date().addingTimeInterval(-Double(minute) * 60)
            m.home.score = goals.filter { $0.teamID == real.home.id }.count
            m.away.score = goals.filter { $0.teamID == real.away.id }.count
            m.state = state
            m.status = status
            m.goals = goals
            m.clock = "\(minute)'"
            return m
        }

        match = frame(state: "in", status: "\(minute)'")
        GoalSound.shared.playWhistle(blasts: [0.7])   // the demo starts at "kickoff"
        demoTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            if self.goalEvent != nil { return }   // hold the clock so each celebration plays in full
            if minute == 45 && halftimeTicks < 5 {
                halftimeTicks += 1
                self.apply(live: frame(state: "in", status: "HT"))
                return
            }
            minute += 1
            if minute > 90 {
                t.invalidate()
                self.demoTimer = nil
                self.apply(live: frame(state: "post", status: "FT"))
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                    self.demoActive = false
                    self.match = nil
                    self.finishedAt = nil
                    self.refresh()
                }
                return
            }
            self.apply(live: frame(state: "in", status: "\(minute)'"))
        }
    }

    // MARK: Networking

    static func loadNextFixture(_ done: @escaping (Match?) -> Void) {
        get("\(base)/all/teams/\(teamID)/schedule?fixture=true") { json in
            let events = (json?["events"] as? [[String: Any]]) ?? []
            let matches = events.compactMap { parse(event: $0, league: nil) }
                .filter { !$0.isOver }
                .sorted { $0.kickoff < $1.kickoff }
            done(matches.first)
        }
    }

    static func loadLive(_ m: Match, _ done: @escaping (Match?) -> Void) {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "America/New_York")   // ESPN groups scoreboards by US date
        f.dateFormat = "yyyyMMdd"
        get("\(base)/\(m.league)/scoreboard?dates=\(f.string(from: m.kickoff))") { json in
            let events = (json?["events"] as? [[String: Any]]) ?? []
            let event = events.first { ($0["id"] as? String) == m.id }
            done(event.flatMap { parse(event: $0, league: m.league) })
        }
    }

    private static func get(_ url: String, _ done: @escaping ([String: Any]?) -> Void) {
        guard let u = URL(string: url) else { return done(nil) }
        var req = URLRequest(url: u)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async { done(json) }
        }.resume()
    }

    // MARK: Parsing

    private static let dateParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mmX"
        return f
    }()

    private static func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        return dateParser.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    private static func parse(event e: [String: Any], league: String?) -> Match? {
        guard let id = e["id"] as? String,
              let comp = (e["competitions"] as? [[String: Any]])?.first,
              let kickoff = parseDate(e["date"] as? String),
              let competitors = comp["competitors"] as? [[String: Any]] else { return nil }
        let leagueInfo = e["league"] as? [String: Any]
        guard let slug = league ?? leagueInfo?["slug"] as? String else { return nil }

        let sides = competitors.map { c -> (String, Side) in
            let team = c["team"] as? [String: Any] ?? [:]
            let logo = (team["logo"] as? String)
                ?? ((team["logos"] as? [[String: Any]])?.first?["href"] as? String)
            let side = Side(id: team["id"] as? String ?? "",
                            name: team["shortDisplayName"] as? String ?? team["displayName"] as? String ?? "",
                            abbr: team["abbreviation"] as? String ?? "",
                            logo: logo.flatMap(URL.init(string:)),
                            score: score(c["score"]),
                            colorHex: team["color"] as? String)
            return (c["homeAway"] as? String ?? "", side)
        }
        guard let home = sides.first(where: { $0.0 == "home" })?.1,
              let away = sides.first(where: { $0.0 == "away" })?.1 else { return nil }

        let status = comp["status"] as? [String: Any] ?? [:]
        let type = status["type"] as? [String: Any] ?? [:]
        let state = type["state"] as? String ?? "pre"
        let statusText = state == "in"
            ? (type["shortDetail"] as? String ?? status["displayClock"] as? String ?? "LIVE")
            : (type["shortDetail"] as? String ?? "")

        let goals = ((comp["details"] as? [[String: Any]]) ?? []).enumerated().compactMap { i, d -> Goal? in
            guard d["scoringPlay"] as? Bool == true else { return nil }
            let kind = (d["type"] as? [String: Any])?["text"] as? String ?? ""
            let player = (d["athletesInvolved"] as? [[String: Any]])?.first?["displayName"] as? String ?? "Goal"
            let minute = (d["clock"] as? [String: Any])?["displayValue"] as? String ?? ""
            let tag = kind.contains("Own Goal") ? " (OG)" : kind.contains("Penalty") ? " (P)" : ""
            return Goal(id: "\(i)", teamID: (d["team"] as? [String: Any])?["id"] as? String ?? "",
                        player: player, minute: minute, tag: tag)
        }

        return Match(id: id, league: slug,
                     leagueName: leagueInfo?["abbreviation"] as? String ?? leagueInfo?["name"] as? String ?? "",
                     kickoff: kickoff, home: home, away: away,
                     state: state, status: statusText, goals: goals,
                     clock: status["displayClock"] as? String ?? "")
    }

    /// ESPN sends scores as "2", 2, or {"displayValue": "2", ...} depending on the endpoint.
    private static func score(_ raw: Any?) -> Int? {
        if let s = raw as? String { return Int(s) }
        if let n = raw as? NSNumber { return n.intValue }
        if let d = raw as? [String: Any] {
            if let v = d["displayValue"] as? String { return Int(v) }
            if let v = d["value"] as? NSNumber { return v.intValue }
        }
        return nil
    }

    // MARK: IST formatting

    static func istString(_ date: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.timeZone = ist
        f.locale = Locale(identifier: "en_IN")
        f.dateFormat = format
        return f.string(from: date)
    }
}

/// Team crest with an in-memory cache, so crests don't flicker as the notch changes shape.
/// ESPN serves 500px PNGs; squeezing those straight down to ~20pt looks jagged, so they
/// are resampled once with ImageIO to a small Retina-sized bitmap and drawn with high interpolation.
struct Crest: View {
    fileprivate static func downsample(_ data: Data) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 192,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    fileprivate static let cache = NSCache<NSURL, NSImage>()
    let url: URL?
    let size: CGFloat
    @State private var image: NSImage?

    init(url: URL?, size: CGFloat) {
        self.url = url
        self.size = size
        _image = State(initialValue: url.flatMap { Self.cache.object(forKey: $0 as NSURL) })
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .scaledToFit()
            } else {
                Image(systemName: "shield.fill")
                    .resizable().scaledToFit()
                    .foregroundStyle(Theme.fill)
            }
        }
        .frame(width: size, height: size)
        .shadow(color: Theme.text.opacity(0.45), radius: 1.2)
        .task(id: url) {
            // Runs again whenever the URL changes, so a new opponent never keeps the old crest.
            guard let url else { image = nil; return }
            if let cached = Self.cache.object(forKey: url as NSURL) { image = cached; return }
            image = nil
            if let (data, _) = try? await URLSession.shared.data(from: url), let img = Self.downsample(data) {
                Self.cache.setObject(img, forKey: url as NSURL)
                image = img
            }
        }
    }
}

private let arsenalRed = Color(red: 0.94, green: 0.15, blue: 0.20)

// MARK: - Goal celebration

/// The 15-second drop-down after a goal, styled on the Premier League's 2026/27 scoreboard
/// goal graphic: a neon yellow→green sweep wipes across the bar, the scoring team's colour
/// wipes in behind it, the team code slides in from the left, a black lightning chevron
/// snaps in, the crest drops onto the bar, "GOAL" slides in letter by letter from the right,
/// and a purple tab with the scorer slides out underneath. A sheen keeps passing over the bar.
struct GoalCelebration: View {
    let event: ArsenalFeed.GoalEvent
    let notch: NotchMetrics
    /// Fixed time for rendering still frames (`--render`); nil = live animation.
    var frozenTime: Double? = nil

    @State private var start = Date()

    static let barHeight: CGFloat = 40
    static let plPurple = Color(red: 0.22, green: 0.0, blue: 0.24)
    private static let neon = [Color(red: 0.96, green: 1.0, blue: 0.24), Color(red: 0.55, green: 1.0, blue: 0.2),
                               Color(red: 0.0, green: 1.0, blue: 0.52), Color(red: 0.02, green: 0.94, blue: 1.0)]

    private var tint: Color { event.team.color }
    private var ink: Color { event.team.isLight ? Color(red: 0.08, green: 0.1, blue: 0.22) : .white }

    var body: some View {
        TimelineView(.animation(paused: frozenTime != nil)) { ctx in
            let t = frozenTime ?? ctx.date.timeIntervalSince(start)
            VStack(spacing: 0) {
                notchRow.frame(height: notch.height)
                goalBar(t)
                    .frame(height: Self.barHeight)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                scorerTab(t)
                Spacer(minLength: 0)
            }
        }
        .onAppear { start = Date() }
    }

    // MARK: Timing helpers

    /// 0→1 over `duration` starting at `from`, ease-out cubic.
    private func ease(_ t: Double, _ from: Double, _ duration: Double) -> Double {
        let x = min(max((t - from) / duration, 0), 1)
        return 1 - pow(1 - x, 3)
    }

    /// 0→1 with a springy overshoot, starting at `from`.
    private func spring(_ t: Double, _ from: Double) -> Double {
        let x = t - from
        return x <= 0 ? 0 : 1 - exp(-7 * x) * cos(11 * x)
    }

    // MARK: Pieces

    // Level with the notch: the new score either side of it.
    private var notchRow: some View {
        let m = event.match
        return HStack(spacing: 0) {
            HStack(spacing: 6) {
                Crest(url: m.home.logo, size: 18)
                Text("\(m.home.score ?? 0)")
            }
            .frame(width: 120)
            Spacer(minLength: notch.width)
            HStack(spacing: 6) {
                Text("\(m.away.score ?? 0)")
                Crest(url: m.away.logo, size: 18)
            }
            .frame(width: 120)
        }
        .font(.system(size: 14, weight: .bold, design: .monospaced))
        .foregroundStyle(Theme.text)
    }

    private func goalBar(_ t: Double) -> some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let neonIn = ease(t, 0.0, 0.25)          // neon bar wipes in
            let teamIn = ease(t, 0.22, 0.45)         // team colour wipes over it
            let crestX = w * 0.43
            ZStack(alignment: .leading) {
                // Neon layer, then the team colour revealed from the left with a neon leading edge.
                LinearGradient(colors: Self.neon, startPoint: .leading, endPoint: .trailing)
                    .frame(width: w * neonIn)
                tint.frame(width: w * teamIn)
                LinearGradient(colors: [Self.neon[0].opacity(0), Self.neon[1], Self.neon[2]],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 46)
                    .offset(x: w * teamIn - 40)
                    .opacity(teamIn < 1 ? 1 : 0)
                sheen(t, w)

                Text(event.team.abbr)
                    .font(.system(size: 24, weight: .black).width(.condensed))
                    .foregroundStyle(ink)
                    .offset(x: 14 - 50 * (1 - ease(t, 0.45, 0.35)))
                    .opacity(ease(t, 0.45, 0.15))

                LightningChevron()
                    .fill(LinearGradient(colors: [.black, .black.opacity(0.75)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: 34, height: h)
                    .scaleEffect(x: ease(t, 0.55, 0.25), anchor: .leading)
                    .offset(x: crestX - h / 2 - 40)

                HStack(spacing: 0) {
                    ForEach(Array("GOAL".enumerated()), id: \.offset) { i, ch in
                        let k = ease(t, 0.95 + Double(i) * 0.07, 0.3)
                        Text(String(ch))
                            .offset(x: 40 * (1 - k))
                            .opacity(k)
                    }
                }
                .font(.system(size: 26, weight: .black).width(.condensed))
                .italic()
                .foregroundStyle(ink)
                .frame(width: w - 14, alignment: .trailing)
            }
            .frame(width: w, height: h, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            // The crest sits on top of the bar, a little taller than it, and drops in with a bounce.
            .overlay(alignment: .topLeading) {
                let s = spring(t, 0.7)
                Crest(url: event.team.logo, size: h + 14)
                    .scaleEffect(0.5 + 0.5 * s)
                    .offset(x: crestX - (h + 14) / 2, y: -7 - 30 * (1 - min(s, 1)))
                    .opacity(min(1, s * 2))
            }
        }
    }

    // A white sheen that passes over the bar every 2.4s once it has settled.
    private func sheen(_ t: Double, _ w: CGFloat) -> some View {
        let cycle = (t - 1.6) / 2.4
        let p = cycle < 0 ? -1 : CGFloat(cycle - floor(cycle))
        return LinearGradient(colors: [.clear, .white.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
            .frame(width: 70)
            .rotationEffect(.degrees(20))
            .offset(x: p < 0 || p > 0.6 ? -200 : p / 0.6 * (w + 140) - 70)
    }

    // Purple tab under the bar with the scorer, sliding out from underneath it.
    private func scorerTab(_ t: Double) -> some View {
        let k = ease(t, 1.25, 0.35)
        return HStack(spacing: 6) {
            Image(systemName: "soccerball").font(.system(size: 11, weight: .bold))
            Text(event.goal?.player ?? event.team.name).font(.system(size: 13, weight: .bold))
            if let g = event.goal {
                Text(g.minute + g.tag).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
            }
        }
        .foregroundStyle(.white)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 26)
        .background(Self.plPurple)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6, style: .continuous))
        .offset(y: -26 * (1 - k))
        .frame(height: 26, alignment: .top)
        .clipped()
    }
}

/// The jagged black chevron between the team code and the crest on the PL goal bar.
struct LightningChevron: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, h = r.height
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + w * 0.45, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + w * 0.80, y: r.minY + h * 0.42))
        p.addLine(to: CGPoint(x: r.minX + w * 0.62, y: r.minY + h * 0.42))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + w * 0.55, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + w * 0.22, y: r.minY + h * 0.58))
        p.addLine(to: CGPoint(x: r.minX + w * 0.40, y: r.minY + h * 0.58))
        p.closeSubpath()
        return p
    }
}

/// Match sounds. An Arsenal goal plays the "Arsenal! Arsenal! Arsenal!" chant built by
/// `ChantBuilder` over a crowd roar, through a hall reverb for a stadium feel. A recording of
/// your own at ~/Library/Application Support/Arsenal Island/goal-chant.(m4a|mp3|wav|aiff|caf)
/// is played instead. Opposition goals are silent.
final class GoalSound {
    static let shared = GoalSound()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let reverb = AVAudioUnitReverb()
    // Stereo throughout: the reverb unit won't accept a mono connection.
    private let format = AVAudioFormat(standardFormatWithSampleRate: ChantBuilder.sampleRate, channels: 2)!
    private let builder = ChantBuilder()
    private var chant: AVAudioPCMBuffer?
    private lazy var roar = buffer(Self.crowd())
    private var customPlayer: AVAudioPlayer?

    private init() {
        reverb.loadFactoryPreset(.largeHall2)
        reverb.wetDryMix = 38
        engine.attach(player)
        engine.attach(reverb)
        engine.connect(player, to: reverb, format: format)
        engine.connect(reverb, to: engine.mainMixerNode, format: format)
    }

    /// Builds the chant up front (takes ~2s) so the first goal plays it straight away.
    func prepare() {
        guard chant == nil else { return }
        builder.build { [weak self] left, right in
            guard let self else { return }
            self.chant = self.buffer(left, right)
        }
    }

    /// A referee's pea whistle, synthesised: a ~3 kHz tone with the fast warble the pea makes,
    /// a little breath noise, and one blast per entry in `blasts` (durations in seconds).
    func playWhistle(blasts: [Double]) {
        let sr = ChantBuilder.sampleRate
        let gap = 0.16
        let total = blasts.reduce(0, +) + gap * Double(blasts.count - 1) + 0.4
        var out = [Float](repeating: 0, count: Int(sr * total))
        var start = 0.0
        var phase = 0.0
        var breath: Float = 0
        for length in blasts {
            let first = Int(start * sr), count = Int(length * sr)
            for i in 0..<count where first + i < out.count {
                let t = Double(i) / sr
                let warble = sin(2 * .pi * 46 * t)
                phase += 2 * .pi * (3050 + 230 * warble) / sr
                let envelope = min(1, t / 0.012, (length - t) / 0.04)
                breath += 0.5 * (Float.random(in: -1...1) - breath)
                let tone = sin(phase) + 0.22 * sin(2 * phase) + 0.08 * sin(3 * phase)
                out[first + i] = Float(tone * (0.78 + 0.22 * warble) * envelope * 0.3) + breath * Float(envelope) * 0.035
            }
            start += length + gap
        }
        if !engine.isRunning { try? engine.start() }
        player.stop()
        player.scheduleBuffer(buffer(out), at: nil)
        player.play()
    }

    func play() {
        if let url = Self.customChantURL, let p = try? AVAudioPlayer(contentsOf: url) {
            customPlayer?.stop()
            customPlayer = p
            p.play()
            // Cap the chant at 5 seconds, fading out over the last half second.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak p] in p?.setVolume(0, fadeDuration: 0.5) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak p] in p?.stop() }
            return
        }
        if !engine.isRunning { try? engine.start() }
        player.stop()
        player.scheduleBuffer(chant ?? roar, at: nil)
        player.play()
    }

    private static var customChantURL: URL? {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Arsenal Island")
        return ["m4a", "mp3", "wav", "aiff", "caf"]
            .map { dir.appendingPathComponent("goal-chant.\($0)") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func buffer(_ left: [Float], _ right: [Float]) -> AVAudioPCMBuffer {
        let n = min(left.count, right.count)
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
        b.frameLength = AVAudioFrameCount(n)
        left.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        right.withUnsafeBufferPointer { b.floatChannelData![1].update(from: $0.baseAddress!, count: n) }
        return b
    }

    private func buffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        b.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            for ch in 0..<Int(format.channelCount) {
                b.floatChannelData![ch].update(from: src.baseAddress!, count: samples.count)
            }
        }
        return b
    }

    /// Crowd noise: band-limited noise with a swelling envelope and slow surges.
    static func crowd() -> [Float] {
        let sr = ChantBuilder.sampleRate
        let duration = 4.6
        var out = [Float](repeating: 0, count: Int(sr * duration))
        var low1: Float = 0, low2: Float = 0, rumble: Float = 0
        let cutoff: Float = 0.12
        for i in out.indices {
            let t = Double(i) / sr
            low1 += cutoff * (Float.random(in: -1...1) - low1)
            low2 += cutoff * (low1 - low2)
            rumble += 0.004 * (low2 - rumble)
            let swell = (t < 0.35 ? t / 0.35 : t < 3.2 ? 1 : max(0, 1 - (t - 3.2) / 1.4)) * 0.6
            let surge = 1 + 0.18 * sin(2 * .pi * 0.9 * t) + 0.1 * sin(2 * .pi * 2.3 * t)
            out[i] = Float(tanh(Double((low2 - rumble) * 3.2) * swell * surge * 0.7))
        }
        return out
    }
}

/// Builds an "Arsenal! Arsenal! Arsenal!" terrace chant from the Mac's built-in voices.
/// Speech synthesis on its own sounds robotic, so each voice is recorded at several
/// pitches and speeds (~35 "singers"), then every take is muffled like sound carried across
/// a stadium, given a slow pitch wobble (a chorus delay) so no two voices stay in tune,
/// panned somewhere in the stand, and dropped onto each beat with loose, human timing.
/// Underneath sits a stereo crowd roar that swells on every "Arsenal!".
final class ChantBuilder {
    static let beats: [Double] = [0.35, 1.45, 2.55]
    static let sampleRate = 44_100.0
    static let length = 4.8

    private static let voiceIDs = [
        "com.apple.voice.super-compact.en-GB.Daniel",
        "com.apple.eloquence.en-GB.Reed",
        "com.apple.eloquence.en-GB.Rocko",
        "com.apple.eloquence.en-GB.Eddy",
        "com.apple.eloquence.en-GB.Grandpa",
        "com.apple.eloquence.en-GB.Sandy",
        "com.apple.eloquence.en-GB.Flo",
        "com.apple.speech.synthesis.voice.Fred",
        "com.apple.speech.synthesis.voice.Ralph",
        "com.apple.voice.super-compact.en-IN.Rishi",
        "com.apple.voice.super-compact.en-IE.Moira",
        "com.apple.voice.super-compact.en-AU.Karen",
    ]
    private static let pitches: [Float] = [0.8, 0.95, 1.12]

    private let synth = AVSpeechSynthesizer()
    private var takes: [[Float]] = []

    func build(_ done: @escaping (_ left: [Float], _ right: [Float]) -> Void) {
        var jobs: [(id: String, pitch: Float, rate: Float)] = []
        for (i, id) in Self.voiceIDs.enumerated() {
            for (j, p) in Self.pitches.enumerated() { jobs.append((id, p, (i + j) % 2 == 0 ? 0.46 : 0.53)) }
        }
        record(ArraySlice(jobs)) { [self] in
            let mixed = mix()
            done(mixed.0, mixed.1)
        }
    }

    private func record(_ queue: ArraySlice<(id: String, pitch: Float, rate: Float)>, _ done: @escaping () -> Void) {
        guard let job = queue.first else { return done() }
        let rest = queue.dropFirst()
        guard let voice = AVSpeechSynthesisVoice(identifier: job.id) else { return record(rest, done) }
        let u = AVSpeechUtterance(string: "Arsenal!")
        u.voice = voice
        u.pitchMultiplier = job.pitch
        u.rate = job.rate
        var samples: [Float] = []
        var sourceRate = Self.sampleRate
        var finished = false
        let finish = { [self] in
            guard !finished else { return }
            finished = true
            if let take = Self.prepare(samples, from: sourceRate) { takes.append(take) }
            self.record(rest, done)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: finish)   // a voice that never ends
        // The synthesizer may call back on its own thread; copy each chunk and hop to main,
        // where everything else touching `samples` runs.
        synth.write(u) { buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            if pcm.frameLength == 0 { return DispatchQueue.main.async(execute: finish) }
            let rate = pcm.format.sampleRate
            let n = Int(pcm.frameLength)
            var chunk: [Float] = []
            if let f = pcm.floatChannelData?[0] {
                chunk = Array(UnsafeBufferPointer(start: f, count: n))
            } else if let s = pcm.int16ChannelData?[0] {
                chunk = UnsafeBufferPointer(start: s, count: n).map { Float($0) / 32768 }
            }
            DispatchQueue.main.async {
                sourceRate = rate
                samples.append(contentsOf: chunk)
            }
        }
    }

    /// Resample to 44.1 kHz, cut the leading silence so beats line up, normalise.
    private static func prepare(_ raw: [Float], from rate: Double) -> [Float]? {
        guard raw.count > 100, let peak = raw.map(abs).max(), peak > 0.001 else { return nil }
        let ratio = rate / sampleRate
        let count = Int(Double(raw.count) / ratio)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let x = Double(i) * ratio
            let j = Int(x), frac = Float(x - Double(j))
            let a = raw[min(j, raw.count - 1)], b = raw[min(j + 1, raw.count - 1)]
            out[i] = (a + (b - a) * frac) / peak
        }
        guard let start = out.firstIndex(where: { abs($0) > 0.08 }) else { return nil }
        let trimmed = Array(out[max(0, start - 200)...])
        return Array(trimmed.prefix(Int(sampleRate * 1.05)))   // keep each word inside its beat
    }

    /// Small deterministic random source, so the chant is the same every time it's built.
    private struct Random {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func range(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }
    }

    /// Muffle (band-limit to roughly 150 Hz–2.6 kHz) and add a slow chorus wobble.
    private static func crowdify(_ x: [Float], _ rng: inout Random) -> [Float] {
        let sr = Float(sampleRate)
        let lowA = 1 - exp(-2 * Float.pi * 2600 / sr)
        let highA = 1 - exp(-2 * Float.pi * 150 / sr)
        var l1: Float = 0, l2: Float = 0, hp: Float = 0
        var filtered = [Float](repeating: 0, count: x.count)
        for i in x.indices {
            l1 += lowA * (x[i] - l1)
            l2 += lowA * (l1 - l2)
            hp += highA * (l2 - hp)
            filtered[i] = l2 - hp
        }
        let base = rng.range(0.006, 0.018) * sampleRate
        let depth = rng.range(0.0015, 0.004) * sampleRate
        let freq = rng.range(0.4, 1.6)
        let phase = rng.range(0, 2 * .pi)
        let pad = Int(base + depth) + 2
        var out = [Float](repeating: 0, count: x.count + pad)
        for i in out.indices {
            let d = base + depth * sin(2 * .pi * freq * Double(i) / sampleRate + phase)
            let pos = Double(i) - d
            guard pos >= 0 else { continue }
            let j = Int(pos), frac = Float(pos - Double(j))
            guard j + 1 < filtered.count else { continue }
            out[i] = filtered[j] + (filtered[j + 1] - filtered[j]) * frac
        }
        return out
    }

    private func mix() -> ([Float], [Float]) {
        let n = Int(Self.length * Self.sampleRate)
        var left = [Float](repeating: 0, count: n), right = [Float](repeating: 0, count: n)
        var rng = Random(state: 0xA7_5E_7A_1)

        // Crowd roar: independent noise per side, swelling with each "Arsenal!".
        var roarL = GoalSound.crowd(), roarR = GoalSound.crowd()
        for i in 0..<min(n, roarL.count, roarR.count) {
            let t = Double(i) / Self.sampleRate
            let lift = Self.beats.reduce(0.0) { acc, b in
                let d = t - b
                return acc + (d > -0.05 && d < 0.9 ? 0.45 * exp(-pow((d - 0.25) / 0.3, 2)) : 0)
            }
            roarL[i] *= Float(0.75 * (1 + lift)); roarR[i] *= Float(0.75 * (1 + lift))
            left[i] += roarL[i]; right[i] += roarR[i]
        }

        guard !takes.isEmpty else { return (left, right) }
        let voices = takes.map { Self.crowdify($0, &rng) }
        let gain = Float(2.1 / (Double(voices.count) * 0.85).squareRoot())
        for voice in voices {
            let pan = rng.range(-0.85, 0.85)
            let gl = Float(cos((pan + 1) * .pi / 4)), gr = Float(sin((pan + 1) * .pi / 4))
            let haas = Int(abs(pan) * 0.008 * Self.sampleRate)   // far side hears it a touch later
            for beat in Self.beats {
                guard rng.next() < 0.85 else { continue }        // not everyone sings every line
                let jitter = (rng.next() + rng.next() + rng.next() - 1.5) * 0.06
                let g = gain * Float(rng.range(0.55, 1.0))
                let start = Int((beat + jitter) * Self.sampleRate)
                let ls = start + (pan > 0 ? haas : 0), rs = start + (pan < 0 ? haas : 0)
                for (i, v) in voice.enumerated() {
                    if ls + i >= 0 && ls + i < n { left[ls + i] += v * g * gl }
                    if rs + i >= 0 && rs + i < n { right[rs + i] += v * g * gr }
                }
            }
        }
        let peak = max(left.map(abs).max() ?? 1, right.map(abs).max() ?? 1)
        let scale: Float = peak > 0 ? 0.9 / peak : 1
        return (left.map { tanh($0 * scale * 1.1) * 0.9 }, right.map { tanh($0 * scale * 1.1) * 0.9 })
    }
}

// MARK: - LED board

/// Text drawn like a football substitution board: glowing LED dots on a 5×7 grid, with the
/// unlit dots faintly visible. Knows the characters a match clock needs; anything else
/// falls back to ordinary text.
struct LEDText: View {
    let text: String
    let color: Color
    /// Distance between dot centres, in points. Height is 7 × pitch.
    let pitch: CGFloat

    private static let glyphs: [Character: [String]] = [
        "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
        "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
        "2": ["01110", "10001", "00001", "00010", "00100", "01000", "11111"],
        "3": ["11110", "00001", "00001", "01110", "00001", "00001", "11110"],
        "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
        "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
        "6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
        "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
        "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
        "9": ["01110", "10001", "10001", "01111", "00001", "00010", "01100"],
        "H": ["10001", "10001", "10001", "11111", "10001", "10001", "10001"],
        "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
        "F": ["11111", "10000", "10000", "11110", "10000", "10000", "10000"],
        ":": ["0", "0", "1", "0", "1", "0", "0"],
        "'": ["1", "1", "0", "0", "0", "0", "0"],
        "+": ["000", "000", "010", "111", "010", "000", "000"],
        " ": ["00", "00", "00", "00", "00", "00", "00"],
    ]

    private var rows: [[Bool]]? {
        var grid = [[Bool]](repeating: [], count: 7)
        for (i, ch) in text.enumerated() {
            guard let glyph = Self.glyphs[ch] else { return nil }
            for r in 0..<7 {
                if i > 0 { grid[r].append(false) }   // one blank column between characters
                grid[r] += glyph[r].map { $0 == "1" }
            }
        }
        return grid
    }

    var body: some View {
        if let rows, let columns = rows.first?.count {
            Canvas { context, _ in
                let dot = pitch * 0.78
                for (r, row) in rows.enumerated() {
                    for (c, lit) in row.enumerated() {
                        let rect = CGRect(x: CGFloat(c) * pitch + (pitch - dot) / 2,
                                          y: CGFloat(r) * pitch + (pitch - dot) / 2, width: dot, height: dot)
                        context.fill(Path(ellipseIn: rect), with: .color(lit ? color : color.opacity(0.08)))
                    }
                }
            }
            .frame(width: CGFloat(columns) * pitch, height: 7 * pitch)
            .shadow(color: color.opacity(0.6), radius: pitch * 0.6)
        } else {
            Text(text)
                .font(.system(size: pitch * 6, weight: .heavy).width(.condensed))
                .foregroundStyle(color)
                .fixedSize()
        }
    }
}

// MARK: - Island view

struct IslandView: View {
    @ObservedObject var arsenal: ArsenalFeed
    let notch: NotchMetrics
    /// Shows the hovered panel without a mouse, for `--render` previews.
    var forceExpanded = false
    @State private var hovering = false

    private enum Mode { case idle, match, goal, panel }

    // A goal takes over the collapsed notch; hovering always shows the panel.
    private var mode: Mode {
        if hovering || forceExpanded { return .panel }
        if arsenal.goalEvent != nil { return .goal }
        return arsenal.showsInStrip ? .match : .idle
    }

    private var dropsDown: Bool { mode == .panel || mode == .goal }
    private let matchSide: CGFloat = 58

    private var size: CGSize {
        switch mode {
        case .panel: return CGSize(width: max(notch.width + 230, 440),
                                   height: notch.height + (arsenal.showsInStrip ? 116 : 52))
        case .goal: return CGSize(width: max(notch.width + 270, 440), height: notch.height + 86)
        case .match: return CGSize(width: notch.width + 2 * matchSide, height: notch.height)
        case .idle: return CGSize(width: notch.width, height: notch.height)
        }
    }

    private var outline: UnevenRoundedRectangle {
        let r = dropsDown ? 28 : notch.height / 2.2
        return UnevenRoundedRectangle(bottomLeadingRadius: r, bottomTrailingRadius: r, style: .continuous)
    }

    var body: some View {
        VStack(spacing: 0) {
            island
                .frame(width: size.width, height: size.height)
                .background(Backdrop())
                .clipShape(outline)
                .overlay { if mode != .idle { outline.strokeBorder(Theme.outline, lineWidth: 1).allowsHitTesting(false) } }
                .compositingGroup()
                .shadow(color: .black.opacity(0.5), radius: 12, y: 5)
                .contentShape(Rectangle())
                .onHover { h in
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) { hovering = h }
                }
                .contextMenu {
                    Button("Refresh Scores") { arsenal.refresh() }
                    Menu("Demo Live Match") {
                        ForEach(Array(ArsenalFeed.demoMatches.enumerated()), id: \.offset) { i, d in
                            Button(d.title) { arsenal.startDemo(i) }
                        }
                    }
                    Divider()
                    Button("Quit Arsenal Island") { NSApp.terminate(nil) }
                }
                .animation(.spring(response: 0.38, dampingFraction: 0.78), value: mode)
                .animation(.spring(response: 0.45, dampingFraction: 0.7), value: arsenal.goalEvent?.id)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var island: some View {
        switch mode {
        case .panel:
            VStack(spacing: 0) {
                Color.clear.frame(height: notch.height)
                Group {
                    if let m = arsenal.match {
                        if arsenal.showsInStrip { matchCard(m) } else { nextFixture(m) }
                    } else {
                        Text("Looking for the next fixture…")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.secondary)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
        case .goal:
            if let event = arsenal.goalEvent {
                GoalCelebration(event: event, notch: notch).id(event.id).transition(.opacity)
            }
        case .match: compactMatch.transition(.opacity)
        case .idle: Color.clear
        }
    }

    // Collapsed scoreboard: home crest + score left of the notch, away score + crest right of
    // it (team codes before kickoff). The clock is on the LED board in the opened panel.
    @ViewBuilder private var compactMatch: some View {
        if let m = arsenal.match {
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    Crest(url: m.home.logo, size: 20)
                    compactScore(m, m.home)
                }
                .frame(width: matchSide)
                Spacer(minLength: notch.width)
                HStack(spacing: 6) {
                    compactScore(m, m.away)
                    Crest(url: m.away.logo, size: 20)
                }
                .frame(width: matchSide)
            }
        }
    }

    /// "HH:MM:SS" until kickoff (00:00:00 once it has passed and the feed hasn't gone live yet).
    private func countdown(to kickoff: Date, from now: Date) -> String {
        let s = max(0, Int(kickoff.timeIntervalSince(now).rounded(.up)))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    /// Substitution-board colours: green for the countdown and running clock, amber at
    /// half-time, red at full time.
    private func ledColor(_ m: ArsenalFeed.Match, _ status: String) -> Color {
        if status == "HT" { return Color(red: 1.0, green: 0.72, blue: 0.1) }
        if m.isOver { return Color(red: 1.0, green: 0.22, blue: 0.18) }
        return Color(red: 0.25, green: 1.0, blue: 0.35)
    }

    private func compactScore(_ m: ArsenalFeed.Match, _ side: ArsenalFeed.Side) -> some View {
        Text(m.state == "pre" ? side.abbr : "\(side.score ?? 0)")
            .font(.system(size: m.state == "pre" ? 11 : 14, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(side.isArsenal ? Theme.text : Theme.secondary)
            .contentTransition(.numericText())
    }

    private func shortStatus(_ m: ArsenalFeed.Match) -> String {
        switch m.state {
        case "pre": return ArsenalFeed.istString(m.kickoff, "h:mm a")
        case "post": return "FT"
        default:
            if m.status.uppercased().hasPrefix("HT") || m.status.lowercased().contains("half") { return "HT" }
            return m.status.count <= 6 ? m.status : m.clock
        }
    }

    // Live, today's or just-finished match: full scoreboard with goal scorers.
    private func matchCard(_ m: ArsenalFeed.Match) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                if m.isLive {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6)
                        .symbolEffect(.pulse, isActive: true)
                    Text("LIVE").foregroundStyle(Theme.accent)
                }
                Text(m.leagueName.uppercased()).foregroundStyle(Theme.tertiary)
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let status = m.state == "pre" ? countdown(to: m.kickoff, from: ctx.date) : shortStatus(m)
                    HStack(spacing: 6) {
                        if m.state == "pre" { Text("KICKOFF IN").foregroundStyle(Theme.tertiary).fixedSize() }
                        LEDText(text: status, color: ledColor(m, status), pitch: 2.9)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.black))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Theme.outline, lineWidth: 1))
                    }
                }
            }
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .tracking(0.4)

            HStack(spacing: 10) {
                Crest(url: m.home.logo, size: 32)
                Text(m.home.abbr).font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.text)
                Spacer()
                Text(m.state == "pre" ? "vs" : "\(m.home.score ?? 0) – \(m.away.score ?? 0)")
                    .font(.system(size: m.state == "pre" ? 18 : 30, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text)
                    .contentTransition(.numericText())
                Spacer()
                Text(m.away.abbr).font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.text)
                Crest(url: m.away.logo, size: 32)
            }

            HStack(alignment: .top) {
                scorers(m, m.home).frame(maxWidth: .infinity, alignment: .leading)
                scorers(m, m.away).multilineTextAlignment(.trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(Theme.secondary)
            .frame(height: 26, alignment: .top)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
    }

    private func scorers(_ m: ArsenalFeed.Match, _ side: ArsenalFeed.Side) -> some View {
        Text(m.goals.filter { $0.teamID == side.id }.map(\.text).joined(separator: ", "))
            .lineLimit(2)
    }

    // Not a matchday: one line with the next fixture in IST.
    private func nextFixture(_ m: ArsenalFeed.Match) -> some View {
        HStack(spacing: 8) {
            Text("NEXT")
                .font(.system(size: 10, weight: .bold, design: .monospaced)).tracking(0.8)
                .foregroundStyle(Theme.accent)
            Crest(url: m.opponent.logo, size: 20)
            Text("\(m.opponent.name) (\(m.home.isArsenal ? "H" : "A"))")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            Spacer()
            Text(ArsenalFeed.istString(m.kickoff, "EEE d MMM · h:mm a") + " IST")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.secondary)
        }
        .padding(.horizontal, 22)
    }
}

// MARK: - Window

/// Lets the first click work even though the panel never becomes key.
final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NSPanel!
    private let arsenal = ArsenalFeed()
    private let canvas = CGSize(width: 640, height: 240)

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar + 1          // above the menu bar, so it sits in the notch
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.acceptsMouseMovedEvents = true
        layout()
        panel.orderFrontRegardless()

        // `--demo` replays the first demo match; `--demo chelsea` picks one by name.
        if let i = CommandLine.arguments.firstIndex(of: "--demo") {
            let name = CommandLine.arguments.dropFirst(i + 1).first?.lowercased() ?? ""
            let pick = ArsenalFeed.demoMatches.firstIndex { !name.isEmpty && $0.title.lowercased().contains(name) } ?? 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.arsenal.startDemo(pick) }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(layout),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// Pin the panel to the top-centre of the built-in (notched) screen.
    @objc private func layout() {
        guard let screen = NSScreen.screens.first(where: { $0.auxiliaryTopLeftArea != nil })
                ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let f = screen.frame
        panel.setFrame(NSRect(x: f.midX - canvas.width / 2, y: f.maxY - canvas.height,
                              width: canvas.width, height: canvas.height), display: true)
        panel.contentView = ClickThroughHostingView(
            rootView: IslandView(arsenal: arsenal, notch: NotchMetrics.current(for: screen)))
    }
}

// MARK: - Previews

/// `ArsenalIsland --render <dir>` draws the main states to PNGs, with sample data.
@MainActor func renderPreviews(to dir: URL) {
    let logo = { (id: String) in URL(string: "https://a.espncdn.com/i/teamlogos/soccer/500/\(id).png")! }
    for id in ["359", "357"] {
        if let data = try? Data(contentsOf: logo(id)), let img = Crest.downsample(data) {
            Crest.cache.setObject(img, forKey: logo(id) as NSURL)
        }
    }
    let ars = ArsenalFeed.Side(id: "359", name: "Arsenal", abbr: "ARS", logo: logo("359"), score: 2, colorHex: "e20520")
    let lee = ArsenalFeed.Side(id: "357", name: "Leeds", abbr: "LEE", logo: logo("357"), score: 1, colorHex: "ffffff")
    let goals = [ArsenalFeed.Goal(id: "1", teamID: "357", player: "Joël Piroe", minute: "8'", tag: ""),
                 ArsenalFeed.Goal(id: "2", teamID: "359", player: "Viktor Gyökeres", minute: "38'", tag: " (P)"),
                 ArsenalFeed.Goal(id: "3", teamID: "359", player: "Bukayo Saka", minute: "67'", tag: "")]
    let live = ArsenalFeed.Match(id: "p", league: "eng.1", leagueName: "Premier League", kickoff: Date(),
                                 home: ars, away: lee, state: "in", status: "67'", goals: goals, clock: "67'")
    var soon = live
    soon.state = "pre"; soon.goals = []; soon.kickoff = Date().addingTimeInterval(3 * 3600 + 12 * 60 + 45)
    var later = soon
    later.kickoff = Date().addingTimeInterval(4 * 86400)
    let notch = NotchMetrics(width: 185, height: 32)

    func save(_ name: String, height: CGFloat, _ content: some View) {
        let view = ZStack(alignment: .top) {
            content
            UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10)
                .fill(Color.black).frame(width: notch.width, height: notch.height)
        }
        .frame(width: 520, height: height, alignment: .top)
        .background(LinearGradient(colors: [Color(red: 0.55, green: 0.65, blue: 0.8), Color(red: 0.8, green: 0.75, blue: 0.85)],
                                   startPoint: .top, endPoint: .bottom))
        // Drawn through a real off-screen window, so it matches what the app shows.
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 520, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name + ".png"))
    }
    func island(_ m: ArsenalFeed.Match, expanded: Bool) -> IslandView {
        let feed = ArsenalFeed()
        feed.preview(m)
        return IslandView(arsenal: feed, notch: notch, forceExpanded: expanded)
    }
    save("strip", height: 60, island(live, expanded: false))
    save("live", height: 170, island(live, expanded: true))
    save("countdown", height: 170, island(soon, expanded: true))
    save("next-fixture", height: 110, island(later, expanded: true))
    save("goal", height: 145, GoalCelebration(event: .init(goal: goals[2], team: ars, match: live), notch: notch, frozenTime: 2.2)
        .frame(width: 455, height: notch.height + 86)
        .background(Backdrop())
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 28, bottomTrailingRadius: 28, style: .continuous)))
}

if let i = CommandLine.arguments.firstIndex(of: "--render"), let path = CommandLine.arguments.dropFirst(i + 1).first {
    MainActor.assumeIsolated { renderPreviews(to: URL(fileURLWithPath: path)) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no Dock icon
app.run()
