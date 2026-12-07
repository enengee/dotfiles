// aerospace-state: remembers which workspace each window is on, and puts the
// windows back after AeroSpace, an app, or the Mac restarts.
//
//   aerospace-state save               record the current assignments
//   aerospace-state restore            move windows back (alt-shift-u)
//   aerospace-state restore --dry-run  print what restore would do, change nothing
//
// README.md in this directory explains the matching rules and why they exist.

import AppKit
import Foundation

// MARK: - Settings

/// Closed windows stay in the state this long, so a relaunched app can still be matched.
let keepClosedFor = 24 * 3600
/// A window first seen within this many seconds of an older window of the same app
/// closing counts as that app relaunching, not as a window you opened yourself.
let relaunchWindow = -300...3600
/// Titles remembered per window, newest first.
let maxTitles = 10
/// Words a similar-title match must share, weighted by how rare they are among the
/// app's saved windows: ln(N / df) per word. ln 2 is one word found in at most half
/// of them, so a word every window has ("Google", "Chrome") never counts.
let minSimilarScore = log(2.0) - 1e-9
/// Seconds before a hung `aerospace` call is killed.
let commandTimeout = 5.0

// MARK: - Files

let fileManager = FileManager.default
let stateDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AEROSPACE_STATE_DIR"]
    ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/aerospace").path)
let stateURL = stateDir.appendingPathComponent("state.json")
let lockURL = stateDir.appendingPathComponent("state.lock")
let stampURL = stateDir.appendingPathComponent("snapshot.stamp")
let logURL = stateDir.appendingPathComponent("restore.log")

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func prepareStateDir() throws {
    // 0700: the state holds window titles (mail subjects, page names).
    try fileManager.createDirectory(at: stateDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
}

/// Serializes saves and restores. The lock is held until the process exits.
func lockState() throws {
    let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0, flock(fd, LOCK_EX) == 0 else { throw Failure("cannot lock \(lockURL.path)") }
}

/// When the last save started reading AeroSpace. A save whose event came before
/// that has nothing new to record. Focus events arrive in bursts, so this turns a
/// queue of identical saves into one.
func readStamp() -> Double? {
    (try? String(contentsOf: stampURL, encoding: .utf8))
        .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

func writeStamp(_ time: Double) {
    try? String(time).write(to: stampURL, atomically: false, encoding: .utf8)
}

func appendLog(_ lines: [String]) {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let time = formatter.string(from: Date())
    let text = lines.map { "\(time) \($0)\n" }.joined()
    if let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    } else {
        try? text.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

// MARK: - Saved state

struct State: Codable, Equatable {
    /// 2: `boot` is the boot session UUID. Version 1 used kern.boottime, which shifts
    /// by a second when the clock is corrected and made every window look new.
    static let currentVersion = 2
    var version = State.currentVersion
    /// The AeroSpace process that wrote this, as "pid@launch-time". When it differs
    /// from the running one, AeroSpace has restarted since and saving pauses.
    var server: String
    var focusedWorkspace: String?
    var workspaces: [SavedWorkspace]
    var windows: [SavedWindow]
}

struct SavedWorkspace: Codable, Equatable {
    var name: String
    var monitorId: Int
    var monitorName: String
    var visible: Bool
}

struct SavedWindow: Codable, Equatable {
    /// Window ids and pids are only unique within one boot.
    var boot: String
    var pid: Int
    var id: Int
    var app: String
    var appName: String
    var workspace: String
    /// Newest first.
    var titles: [String]
    var firstSeen: Int
    /// True once the window changed workspace or a restore matched it, so its
    /// workspace is one you chose. Until then it may be a relaunched app's window
    /// sitting wherever it opened, and a matching older window decides instead.
    var confirmed: Bool
    var closedAt: Int?

    var key: Key { Key(boot: boot, pid: pid, id: id) }

    mutating func remember(_ title: String) {
        guard !title.isEmpty, titles.first != title else { return }
        titles.removeAll { $0 == title }
        titles.insert(title, at: 0)
        if titles.count > maxTitles { titles.removeLast(titles.count - maxTitles) }
    }
}

struct Key: Hashable {
    let boot: String
    let pid: Int
    let id: Int
}

func loadState() -> State? {
    guard let data = try? Data(contentsOf: stateURL) else { return nil }
    if let state = try? JSONDecoder().decode(State.self, from: data), state.version == State.currentVersion {
        return state
    }
    // Move it aside: keeping it would pause saving forever, deleting it loses it silently.
    let bad = stateDir.appendingPathComponent("state.json.bad")
    try? fileManager.removeItem(at: bad)
    try? fileManager.moveItem(at: stateURL, to: bad)
    appendLog(["state.json was unreadable or from an older version; moved it to state.json.bad"])
    return nil
}

func writeState(_ state: State) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(state).write(to: stateURL, options: .atomic)
    try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
}

func stateAge() -> Int? {
    guard let modified = (try? fileManager.attributesOfItem(atPath: stateURL.path))?[.modificationDate] as? Date
    else { return nil }
    return Int(Date().timeIntervalSince(modified))
}

// MARK: - AeroSpace

let aerospacePath: String? = {
    // AeroSpace runs callbacks with a minimal PATH.
    let dirs = ["/opt/homebrew/bin", "/usr/local/bin"]
        + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    return dirs.map { "\($0)/aerospace" }.first { fileManager.isExecutableFile(atPath: $0) }
}()

@discardableResult
func run(_ path: String, _ arguments: [String]) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    // Not waitUntilExit(): it polls the run loop and adds ~80ms to every call,
    // which a save makes on every focus change.
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + commandTimeout, execute: killer)
    let output = out.fileHandleForReading.readDataToEndOfFile()
    let errors = err.fileHandleForReading.readDataToEndOfFile()
    exited.wait()
    killer.cancel()
    guard process.terminationStatus == 0 else {
        let message = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = URL(fileURLWithPath: path).lastPathComponent
        throw Failure("\(name) \(arguments.joined(separator: " ")): "
            + (message.isEmpty ? "exit \(process.terminationStatus)" : message))
    }
    return output
}

@discardableResult
func aerospace(_ arguments: [String]) throws -> Data {
    guard let path = aerospacePath else { throw Failure("aerospace CLI not found") }
    return try run(path, arguments)
}

struct LiveWindow: Decodable {
    let id: Int
    let bundleId: String?
    let appName: String
    let pid: Int
    let workspace: String
    let rawTitle: String?

    var app: String { bundleId.flatMap { $0.isEmpty ? nil : $0 } ?? appName }
    var title: String { normalize(rawTitle ?? "") }

    enum CodingKeys: String, CodingKey {
        case id = "window-id", bundleId = "app-bundle-id", appName = "app-name", pid = "app-pid"
        case workspace, rawTitle = "window-title"
    }
}

struct LiveWorkspace: Decodable {
    let name: String
    let monitorId: Int
    let monitorName: String
    let visible: Bool
    let focused: Bool

    enum CodingKeys: String, CodingKey {
        case name = "workspace", monitorId = "monitor-id", monitorName = "monitor-name"
        case visible = "workspace-is-visible", focused = "workspace-is-focused"
    }
}

struct LiveMonitor: Decodable {
    let id: Int
    let name: String

    enum CodingKeys: String, CodingKey { case id = "monitor-id", name = "monitor-name" }
}

func listWindows() throws -> [LiveWindow] {
    let data = try aerospace(["list-windows", "--all", "--json", "--format",
                              "%{window-id}%{app-bundle-id}%{app-name}%{app-pid}%{workspace}%{window-title}"])
    return try JSONDecoder().decode([LiveWindow].self, from: data).filter { !$0.workspace.isEmpty }
}

func listWorkspaces() throws -> [LiveWorkspace] {
    let data = try aerospace(["list-workspaces", "--all", "--json", "--format",
                              "%{workspace}%{monitor-id}%{monitor-name}%{workspace-is-visible}%{workspace-is-focused}"])
    return try JSONDecoder().decode([LiveWorkspace].self, from: data)
}

func listMonitors() throws -> [LiveMonitor] {
    try JSONDecoder().decode([LiveMonitor].self,
                             from: aerospace(["list-monitors", "--json", "--format", "%{monitor-id}%{monitor-name}"]))
}

/// "pid@launch-time" of the running AeroSpace, or nil when it is not running.
func serverIdentity() -> String? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "bobko.aerospace")
        .first(where: { !$0.isTerminated }) else { return nil }
    let launched = app.launchDate.map { String(Int($0.timeIntervalSince1970)) } ?? bootSession
    return "\(app.processIdentifier)@\(launched)"
}

/// A UUID macOS generates at each boot. Not kern.boottime: that is derived from
/// the clock and moves when the clock is corrected.
let bootSession: String = {
    var size = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "unknown" }
    return String(cString: buffer)
}()

// MARK: - Titles

/// Unread counts and unsaved/active markers come and go, so they are not part of a title.
let titleMarkers = try! NSRegularExpression(pattern: #"^(?:[●•*]\s*|\(\d+\+?\)\s*|\[\d+\]\s*)+"#)

func normalize(_ title: String) -> String {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return titleMarkers.stringByReplacingMatches(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed),
                                                 withTemplate: "")
}

/// Numbers ("Thread 3", "Page 66") and filler words link unrelated windows, so
/// only the remaining words are compared.
let fillerWords: Set<String> = ["a", "an", "and", "at", "by", "for", "from", "in", "is", "of", "on", "or",
                                "the", "to", "with"]

func words(_ title: String) -> Set<String> {
    Set(title.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { word in
        word.count > 1 && !fillerWords.contains(word) && !word.allSatisfy(\.isNumber)
    })
}

// MARK: - Save

func merged(_ state: State?, with windows: [LiveWindow], _ workspaces: [LiveWorkspace],
            server: String, now: Int) -> State {
    var saved = state?.windows ?? []
    var index = Dictionary(saved.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { first, _ in first })
    var seen = Set<Int>()
    for window in windows {
        let key = Key(boot: bootSession, pid: window.pid, id: window.id)
        if let i = index[key] {
            if saved[i].workspace != window.workspace {
                saved[i].workspace = window.workspace
                saved[i].confirmed = true
            }
            saved[i].closedAt = nil
            saved[i].appName = window.appName
            saved[i].remember(window.title)
            seen.insert(i)
        } else {
            var entry = SavedWindow(boot: bootSession, pid: window.pid, id: window.id, app: window.app,
                                    appName: window.appName, workspace: window.workspace, titles: [],
                                    firstSeen: now, confirmed: false, closedAt: nil)
            entry.remember(window.title)
            saved.append(entry)
            index[key] = saved.count - 1
            seen.insert(saved.count - 1)
        }
    }
    for i in saved.indices where !seen.contains(i) && saved[i].closedAt == nil {
        saved[i].closedAt = now
    }
    saved.removeAll { ($0.closedAt ?? now) < now - keepClosedFor }
    // Empty workspaces are not saved. AeroSpace keeps one alive only while a monitor
    // shows it, so restoring it would just bring back a placeholder such as "2".
    let occupied = Set(windows.map(\.workspace))
    return State(server: server,
                 focusedWorkspace: workspaces.first(where: \.focused).map(\.name).flatMap {
                     occupied.contains($0) ? $0 : nil
                 },
                 workspaces: workspaces.filter { occupied.contains($0.name) }.map {
                     SavedWorkspace(name: $0.name, monitorId: $0.monitorId, monitorName: $0.monitorName,
                                    visible: $0.visible)
                 },
                 windows: saved)
}

func save() throws {
    let started = Date().timeIntervalSince1970
    try prepareStateDir()
    try lockState()
    if let last = readStamp(), last >= started { return }
    guard let server = serverIdentity() else { return }
    var state = loadState()
    if let old = state, old.server != server {
        // AeroSpace restarted and has put every window on one workspace. Saving that
        // would overwrite what alt-shift-u needs, so wait for a restore. Closed windows
        // are only kept for a day anyway, so after that start over.
        guard let age = stateAge(), age > keepClosedFor else { return }
        state = nil
    }
    let snapshotAt = Date().timeIntervalSince1970
    let next = merged(state, with: try listWindows(), try listWorkspaces(), server: server,
                      now: Int(snapshotAt))
    if next != state { try writeState(next) }
    writeStamp(snapshotAt)
}

// MARK: - Restore

struct Placement {
    let window: LiveWindow
    let workspace: String
    let reason: String
    /// Matched to a saved window, rather than kept where its own entry says.
    let matched: Bool
}

struct Pair {
    let window: LiveWindow
    let entry: Int
    let tier: Int
    let score: Double
}

let tierReasons = [3: "same title", 2: "earlier title", 1: "similar title"]

/// Decides a workspace for each live window. Returns the saved entries the matches
/// used up, so a second restore cannot hand them to another window.
func plan(_ state: State, _ live: [LiveWindow]) -> (placements: [Int: Placement], consumed: Set<Int>) {
    let saved = state.windows
    let index = Dictionary(saved.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { first, _ in first })
    var ownEntry = [Int: Int]()
    for window in live {
        if let i = index[Key(boot: bootSession, pid: window.pid, id: window.id)] { ownEntry[window.id] = i }
    }
    let owned = Set(ownEntry.values)
    var placements = [Int: Placement]()
    var consumed = Set<Int>()

    for (app, windows) in Dictionary(grouping: live, by: \.app) {
        // The app's saved windows that no live window owns: its earlier lives.
        let pool = saved.indices.filter { saved[$0].app == app && !owned.contains($0) }
        let poolWords = Dictionary(uniqueKeysWithValues: pool.map { i in
            (i, saved[i].titles.reduce(into: Set<String>()) { $0.formUnion(words($1)) })
        })
        var documentFrequency = [String: Int]()
        for set in poolWords.values { for word in set { documentFrequency[word, default: 0] += 1 } }
        let poolSize = Double(pool.count)

        var candidates = [Int: [Int]]()
        var pairs = [Pair]()
        for window in windows {
            let own = ownEntry[window.id].map { saved[$0] }
            if let own, own.confirmed { continue }
            let mine = pool.filter { i in
                let entry = saved[i]
                // Same process: a window you closed, not an earlier life of this one.
                if entry.boot == bootSession && entry.pid == window.pid { return false }
                guard let own, let closed = entry.closedAt else { return true }
                return relaunchWindow.contains(own.firstSeen - closed)
            }
            candidates[window.id] = mine
            let title = window.title
            guard !title.isEmpty else { continue }
            let titleWords = words(title)
            var similar = [Pair]()
            for i in mine {
                if saved[i].titles.first == title {
                    pairs.append(Pair(window: window, entry: i, tier: 3, score: 0))
                } else if saved[i].titles.contains(title) {
                    pairs.append(Pair(window: window, entry: i, tier: 2, score: 0))
                } else {
                    let score = titleWords.intersection(poolWords[i] ?? []).reduce(0.0) { sum, word in
                        let frequency = Double(documentFrequency[word] ?? 0)
                        return frequency > 0 && frequency < poolSize ? sum + log(poolSize / frequency) : sum
                    }
                    if score >= minSimilarScore {
                        similar.append(Pair(window: window, entry: i, tier: 1, score: score))
                    }
                }
            }
            // A best score shared by windows on different workspaces says nothing.
            if let best = similar.map(\.score).max(),
               Set(similar.filter { abs($0.score - best) < 1e-9 }.map { saved[$0.entry].workspace }).count == 1 {
                pairs += similar
            }
        }

        // Strongest evidence first; among equals, the most recently open saved window.
        pairs.sort { a, b in
            (a.tier, a.score, saved[a.entry].closedAt ?? .max) > (b.tier, b.score, saved[b.entry].closedAt ?? .max)
        }
        var matched = Set<Int>()
        for pair in pairs where !matched.contains(pair.window.id) && !consumed.contains(pair.entry) {
            matched.insert(pair.window.id)
            consumed.insert(pair.entry)
            placements[pair.window.id] = Placement(window: pair.window, workspace: saved[pair.entry].workspace,
                                                   reason: tierReasons[pair.tier]!, matched: true)
        }

        for window in windows where placements[window.id] == nil {
            let spaces = Set((candidates[window.id] ?? []).map { saved[$0].workspace })
            if spaces.count == 1, let only = spaces.first {
                placements[window.id] = Placement(window: window, workspace: only, reason: "app's only workspace",
                                                  matched: true)
            } else if let i = ownEntry[window.id] {
                placements[window.id] = Placement(window: window, workspace: saved[i].workspace,
                                                  reason: "same window", matched: false)
            }
        }
    }
    return (placements, consumed)
}

func describe(_ window: LiveWindow) -> String {
    let title = window.title
    let short = title.count > 60 ? String(title.prefix(59)) + "…" : title
    return "\(window.appName) \(window.id) \"\(short)\""
}

/// Picks the monitor a saved workspace was on: by name, and by position among
/// monitors that share a name.
func resolveMonitor(_ saved: SavedWorkspace, in monitors: [LiveMonitor]) -> Int? {
    let named = monitors.filter { $0.name == saved.monitorName }
    if named.count > 1, let same = named.first(where: { $0.id == saved.monitorId }) { return same.id }
    return named.first?.id
}

/// Puts workspaces back on their monitors, shows the saved workspace on each
/// monitor, and focuses the saved focused one. Steps that are already true are
/// skipped, because each focus-monitor also moves the mouse. A workspace that no
/// longer exists is skipped too, so a restore never creates an empty one.
func restoreMonitors(_ state: State, dryRun: Bool, report: inout [String]) throws {
    let monitors = try listMonitors()
    func current() throws -> [String: LiveWorkspace] {
        Dictionary(try listWorkspaces().map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }
    var live = try current()
    func show(_ name: String, on monitor: Int, _ message: String) throws {
        report.append(dryRun ? "would \(message)" : message)
        if dryRun { return }
        do {
            try aerospace(["focus-monitor", String(monitor)])
            try aerospace(["summon-workspace", "--", name])
        } catch {
            report.append("  failed: \(error)")
        }
        live = try current()
    }

    // Hidden workspaces first: summoning one shows it, and the visible pass then
    // hides it again on the right monitor.
    var shown = Set<Int>()
    for saved in state.workspaces.filter({ !$0.visible }) + state.workspaces.filter(\.visible) {
        guard let monitor = resolveMonitor(saved, in: monitors), let now = live[saved.name] else { continue }
        if saved.visible {
            shown.insert(monitor)
            if now.visible && now.monitorId == monitor { continue }
        } else if now.monitorId == monitor {
            continue
        }
        try show(saved.name, on: monitor,
                 "\(saved.visible ? "show" : "put") workspace \(saved.name) on \(saved.monitorName)")
    }

    // A monitor that showed an empty workspace has nothing saved to show, so it may
    // be left showing a workspace that belongs hidden. Give it an empty one, named
    // the way AeroSpace names its own: the lowest number not in use.
    let savedNames = Set(state.workspaces.map(\.name))
    for monitor in monitors where !shown.contains(monitor.id) {
        guard let visible = live.values.first(where: { $0.visible && $0.monitorId == monitor.id }),
              savedNames.contains(visible.name),
              let empty = (1...).lazy.map({ String($0) }).first(where: { live[$0] == nil }) else { continue }
        try show(empty, on: monitor.id, "show empty workspace \(empty) on \(monitor.name)")
    }

    if let focused = state.focusedWorkspace, let now = live[focused], !now.focused {
        report.append("\(dryRun ? "would focus" : "focus") workspace \(focused)")
        if !dryRun {
            do { try aerospace(["workspace", "--", focused]) } catch { report.append("  failed: \(error)") }
        }
    }
}

func repaintBar() {
    // Moving a window that is not focused fires no AeroSpace callback.
    let path = ["/opt/homebrew/bin/sketchybar", "/usr/local/bin/sketchybar"]
        .first { fileManager.isExecutableFile(atPath: $0) }
    if let path { _ = try? run(path, ["--trigger", "aerospace_workspace_change"]) }
}

func restore(dryRun: Bool) throws {
    try prepareStateDir()
    try lockState()
    guard let server = serverIdentity() else { throw Failure("AeroSpace is not running") }
    guard let state = loadState() else {
        print("Nothing saved yet.")
        return
    }
    let windows = try listWindows()
    let (placements, consumed) = plan(state, windows)
    let moves = placements.values.filter { $0.workspace != $0.window.workspace }
        .sorted { ($0.window.appName, $0.window.id) < ($1.window.appName, $1.window.id) }
    let unmatched = windows.filter { placements[$0.id] == nil }

    var report = [String]()
    for move in moves {
        report.append("\(dryRun ? "would move" : "move") \(describe(move.window)) "
            + "\(move.window.workspace) -> \(move.workspace) (\(move.reason))")
        if dryRun { continue }
        do {
            try aerospace(["move-node-to-workspace", "--window-id", String(move.window.id), "--", move.workspace])
        } catch {
            report.append("  failed: \(error)")
        }
    }
    for window in unmatched { report.append("no saved match for \(describe(window)) on \(window.workspace)") }
    try restoreMonitors(state, dryRun: dryRun, report: &report)
    report.append("\(dryRun ? "would move" : "moved") \(moves.count) of \(windows.count) windows, "
        + "\(unmatched.count) with no saved match")
    if dryRun {
        print(report.joined(separator: "\n"))
        return
    }

    // Record the result and resume saving. Matches used up are dropped; saved windows
    // nothing matched yet stay a day for apps that open later.
    var kept = state
    kept.windows = state.windows.enumerated().filter { !consumed.contains($0.offset) }.map(\.element)
    let snapshotAt = Date().timeIntervalSince1970
    var next = merged(kept, with: try listWindows(), try listWorkspaces(), server: server, now: Int(snapshotAt))
    let matchedKeys = Set(placements.values.filter(\.matched).map {
        Key(boot: bootSession, pid: $0.window.pid, id: $0.window.id)
    })
    for i in next.windows.indices where matchedKeys.contains(next.windows[i].key) {
        next.windows[i].confirmed = true
    }
    try writeState(next)
    writeStamp(snapshotAt)
    repaintBar()
    appendLog(report)
    print(report.joined(separator: "\n"))
}

// MARK: - Main

let usage = """
usage: aerospace-state save
       aerospace-state restore [--dry-run]

"""

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch arguments.first {
    case "save":
        try save()
    case "restore":
        try restore(dryRun: arguments.contains("--dry-run"))
    default:
        FileHandle.standardError.write(Data(usage.utf8))
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("aerospace-state: \(error)\n".utf8))
    if arguments.first == "restore" && !arguments.contains("--dry-run") {
        appendLog(["restore failed: \(error)"])
    }
    exit(1)
}
