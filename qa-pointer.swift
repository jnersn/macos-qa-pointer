// qa-pointer: a narrow, guarded mouse helper for macOS GUI QA (system SDK only, zero dependencies).
//
// It posts left-button clicks, double-clicks, Cmd/Shift-modifier clicks, bounded drags, bounded scrolls, one
// context-menu gesture (right-click or Control-click) and one left click inside a context menu that app currently shows
// to ONE explicitly identified window of a target app (--bundle-id, optionally restricted by QA_POINTER_ALLOWED_BUNDLE_IDS).
// It has no keyboard injection, no app activation, no shell execution, no screenshots, no accessibility-tree access,
// no permission prompts and no TCC changes. Modifiers are only flags on the mouse events; no key event is ever posted.
//
// Build: swiftc -O -swift-version 5 qa-pointer.swift -o qa-pointer
// Tests: compile with -D SELFTEST and run `qa-pointer selftest` (pure logic, fake events, no input).
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

let helperName = "qa-pointer"
let helperVersion = "1.1"

struct BundlePolicy {
    var defaultBundleID: String?
    var allowed: [String]  // empty means any valid bundle ID is permitted

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> BundlePolicy {
        let allowed = (env["QA_POINTER_ALLOWED_BUNDLE_IDS"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let explicitDefault = env["QA_POINTER_BUNDLE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultID = (explicitDefault?.isEmpty == false ? explicitDefault : nil) ?? (allowed.count == 1 ? allowed[0] : nil)
        return BundlePolicy(defaultBundleID: defaultID, allowed: allowed)
    }
}

// MARK: - Errors and exit codes

/// 2 = bad arguments or point outside the window, 3 = blocked (permission/target not ready), 4 = refused by a safety
/// guard (obscured, moved, overlay), 5 = failed while posting events (the mouse was released first).
struct PointerError: Error {
    let code: String
    let message: String
    let exit: Int32
    var details: [String: Any] = [:]  // read-only diagnostics, e.g. the window that caused a refusal
}

func usage(_ code: String, _ message: String) -> PointerError { PointerError(code: code, message: message, exit: 2) }
func blocked(_ code: String, _ message: String) -> PointerError { PointerError(code: code, message: message, exit: 3) }
func refused(_ code: String, _ message: String, _ details: [String: Any] = [:]) -> PointerError { PointerError(code: code, message: message, exit: 4, details: details) }

// MARK: - Model

struct AppInfo {
    var pid: Int32
    var bundleID: String
    var terminated: Bool
    var hidden: Bool
}

struct WinInfo {
    var id: UInt32
    var pid: Int32
    var owner: String
    var layer: Int
    var bounds: CGRect
    var alpha: Double
    var name: String?
}

struct Modifier: Equatable {
    var command = false
    var shift = false
    var label: String { command && shift ? "cmd+shift" : command ? "cmd" : shift ? "shift" : "none" }
    var flags: CGEventFlags {
        var f = CGEventFlags()
        if command { f.insert(.maskCommand) }
        if shift { f.insert(.maskShift) }
        return f
    }
}

enum PointerEvent: Equatable {
    case move(CGPoint)
    case down(CGPoint, clickState: Int, cmd: Bool, shift: Bool)
    case up(CGPoint, clickState: Int, cmd: Bool, shift: Bool)
    case drag(CGPoint, cmd: Bool, shift: Bool)
    case scroll(CGPoint, dx: Int, dy: Int)
    case rightDown(CGPoint)  // context-menu gesture, variant 1: the right mouse button
    case rightUp(CGPoint)
    case controlDown(CGPoint)  // variant 2: left button with the Control flag (a flag on the mouse event, never a key event)
    case controlUp(CGPoint)
}

protocol Environment {
    func apps(bundleID: String) -> [AppInfo]
    func frontmostPID() -> Int32?
    /// On-screen windows, front to back.
    func windows() -> [WinInfo]
    func accessibilityTrusted() -> Bool
    func postEventAccess() -> Bool
    func pause(_ seconds: Double)
}

protocol EventSink {
    func post(_ event: PointerEvent) throws
}

// MARK: - Limits

enum Limits {
    static let coordinateMagnitude = 100_000.0
    static let edgeInset = 1.0  // points a target must stay inside the window edge
    static let minWindowSide = 50.0
    static let maxLayer = 8  // normal, floating and modal-panel windows; menus, status items and overlays are never targets
    static let overlayLayer = 100
    /// kCGDraggingWindowLevel: the level AppKit gives the drag-image window of a drag session the target app itself started.
    static let dragPreviewLayer = 500
    static let dragPreviewMargin = 80.0  // the preview must be within this many points of the pointer (current or last posted position)
    static let dragPreviewMaxSize = CGSize(width: 900, height: 700)
    /// NSPopUpMenuWindowLevel: context menus. Provisional; `status` lists the target's transient windows so this can be confirmed live.
    static let menuLayers = 101...101
    static let menuMinSide = 20.0
    static let menuMaxSize = CGSize(width: 700, height: 1200)
    static let holdMsRange = 0...2000
    static let defaultHoldMs = 150
    static let holdChunk = 0.05
    static let dragSteps = 2...60
    static let defaultDragSteps = 12
    static let minDrag = 2.0
    static let scrollLines = 20
    static let stepPause = 0.015
    static let settlePause = 0.02
    static let windowMoveTolerance = 0.5
}

/// Apps whose windows must never be near an input: system permission/authorization prompts.
let promptOwners: Set<String> = ["UserNotificationCenter", "SecurityAgent", "universalAccessAuthWarn", "CoreServicesUIAgent", "System Settings", "tccd"]
let ignoredOverlayOwners: Set<String> = ["Window Server"]  // the cursor window and similar live at huge layers

// MARK: - Argument parsing

struct Options {
    var command = ""
    var bundleID = ""
    var window: UInt32?
    var x: Double?, y: Double?
    var fromX: Double?, fromY: Double?, toX: Double?, toY: Double?
    var dx: Int?, dy: Int?
    var steps = Limits.defaultDragSteps
    var modifier = Modifier()
    var double = false
    var dryRun = false
    var menuWindow: UInt32?
    var method = "right"
    var holdMs = Limits.defaultHoldMs
}

let valueFlags: [String: Set<String>] = [
    "status": ["--bundle-id"],
    "check": ["--bundle-id", "--window", "--x", "--y"],
    "click": ["--bundle-id", "--window", "--x", "--y", "--modifier"],
    "drag": ["--bundle-id", "--window", "--from-x", "--from-y", "--to-x", "--to-y", "--steps", "--modifier", "--hold-ms"],
    "context-click": ["--bundle-id", "--window", "--x", "--y", "--method"],
    "menu-click": ["--bundle-id", "--window", "--menu-window", "--x", "--y"],
    "scroll": ["--bundle-id", "--window", "--x", "--y", "--dx", "--dy"],
]
let boolFlags: [String: Set<String>] = [
    "status": [], "check": [], "click": ["--double", "--dry-run"], "drag": ["--dry-run"], "scroll": ["--dry-run"],
    "context-click": ["--dry-run"], "menu-click": ["--dry-run"],
]

func parseNumber(_ flag: String, _ text: String) throws -> Double {
    let digits = text.hasPrefix("-") ? String(text.dropFirst()) : text
    let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
    let ok = (parts.count == 1 || parts.count == 2) && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { "0123456789".contains($0) } } && digits.count <= 12
    guard ok, let value = Double(text), value.isFinite, abs(value) <= Limits.coordinateMagnitude else {
        throw usage("bad_number", "\(flag) must be a plain decimal number (finite, at most \(Int(Limits.coordinateMagnitude)) in magnitude), got '\(text.prefix(30))'.")
    }
    return value
}

func parseInteger(_ flag: String, _ text: String, _ range: ClosedRange<Int>) throws -> Int {
    let digits = text.hasPrefix("-") ? String(text.dropFirst()) : text
    guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy({ "0123456789".contains($0) }), let value = Int(text), range.contains(value) else {
        throw usage("bad_number", "\(flag) must be a whole number from \(range.lowerBound) to \(range.upperBound), got '\(text.prefix(30))'.")
    }
    return value
}

func parseOptions(_ args: [String], policy: BundlePolicy = .fromEnvironment()) throws -> Options {
    guard let command = args.first else { throw usage("usage", "No command. Use: status | check | click | drag | scroll | context-click | menu-click | version | help.") }
    var o = Options()
    o.command = command
    o.bundleID = policy.defaultBundleID ?? ""
    guard let values = valueFlags[command], let bools = boolFlags[command] else {
        throw usage("unknown_command", "Unknown command '\(command.prefix(30))'. Use: status | check | click | drag | scroll | context-click | menu-click | version | help.")
    }
    var seen = Set<String>()
    var index = 1
    while index < args.count {
        let flag = args[index]
        guard values.contains(flag) || bools.contains(flag) else { throw usage("unknown_flag", "'\(flag.prefix(40))' is not a flag of '\(command)'.") }
        guard seen.insert(flag).inserted else { throw usage("duplicate_flag", "\(flag) was given twice.") }
        index += 1
        if bools.contains(flag) {
            if flag == "--double" { o.double = true } else { o.dryRun = true }
            continue
        }
        guard index < args.count else { throw usage("missing_value", "\(flag) needs a value.") }
        let text = args[index]
        index += 1
        switch flag {
        case "--bundle-id": o.bundleID = text
        case "--window":
            guard let id = UInt32(text), id > 0, text.allSatisfy({ "0123456789".contains($0) }) else { throw usage("bad_window", "--window must be a window number from 'status'.") }
            o.window = id
        case "--menu-window":
            guard let id = UInt32(text), id > 0, text.allSatisfy({ "0123456789".contains($0) }) else { throw usage("bad_window", "--menu-window must be a window number from 'status' (transient_windows).") }
            o.menuWindow = id
        case "--method":
            guard ["right", "control"].contains(text) else { throw usage("bad_method", "--method must be right or control.") }
            o.method = text
        case "--hold-ms": o.holdMs = try parseInteger(flag, text, Limits.holdMsRange)
        case "--x": o.x = try parseNumber(flag, text)
        case "--y": o.y = try parseNumber(flag, text)
        case "--from-x": o.fromX = try parseNumber(flag, text)
        case "--from-y": o.fromY = try parseNumber(flag, text)
        case "--to-x": o.toX = try parseNumber(flag, text)
        case "--to-y": o.toY = try parseNumber(flag, text)
        case "--dx": o.dx = try parseInteger(flag, text, -Limits.scrollLines...Limits.scrollLines)
        case "--dy": o.dy = try parseInteger(flag, text, -Limits.scrollLines...Limits.scrollLines)
        case "--steps": o.steps = try parseInteger(flag, text, Limits.dragSteps)
        case "--modifier":
            switch text {
            case "none": o.modifier = Modifier()
            case "cmd": o.modifier = Modifier(command: true, shift: false)
            case "shift": o.modifier = Modifier(command: false, shift: true)
            case "cmd+shift": o.modifier = Modifier(command: true, shift: true)
            default: throw usage("bad_modifier", "--modifier must be none, cmd, shift or cmd+shift.")
            }
        default: break
        }
    }
    guard !o.bundleID.isEmpty else {
        throw usage("missing_value", "--bundle-id is required (or set QA_POINTER_BUNDLE_ID / single-entry QA_POINTER_ALLOWED_BUNDLE_IDS).")
    }
    let validBundleChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
    guard o.bundleID.count <= 128, o.bundleID.unicodeScalars.allSatisfy({ validBundleChars.contains($0) }) else {
        throw usage("bad_bundle_id", "--bundle-id must be a valid reverse-DNS identifier, got '\(o.bundleID.prefix(60))'.")
    }
    if !policy.allowed.isEmpty, !policy.allowed.contains(o.bundleID) {
        throw usage("target_not_allowed", "Only \(policy.allowed.joined(separator: ", ")) may be targeted, not '\(o.bundleID.prefix(60))'.")
    }
    return o
}

func need(_ value: Double?, _ flag: String) throws -> Double {
    guard let value = value else { throw usage("missing_value", "\(flag) is required.") }
    return value
}

// MARK: - Guards

func resolveTarget(_ env: Environment, _ bundleID: String, requireFrontmost: Bool) throws -> AppInfo {
    let running = env.apps(bundleID: bundleID).filter { !$0.terminated }
    guard let app = running.first else { throw blocked("target_not_running", "\(bundleID) is not running. Launch it yourself; this helper never starts or activates apps.") }
    guard running.count == 1 else { throw blocked("target_ambiguous", "\(running.count) instances of \(bundleID) are running; quit all but the one under test.") }
    guard !app.hidden else { throw blocked("target_hidden", "\(bundleID) is hidden.") }
    if requireFrontmost, env.frontmostPID() != app.pid {
        throw blocked("target_not_frontmost", "\(bundleID) is not the frontmost app. Bring it to the front yourself (the helper never activates anything), then run 'status' again.")
    }
    return app
}

func candidateWindows(_ windows: [WinInfo], app: AppInfo) -> [WinInfo] {
    windows.filter { $0.pid == app.pid && (0...Limits.maxLayer).contains($0.layer) && $0.alpha > 0.01 }
}

func targetWindow(_ env: Environment, _ app: AppInfo, id: UInt32) throws -> WinInfo {
    guard let win = env.windows().first(where: { $0.id == id }) else {
        throw refused("window_not_found", "Window \(id) is not on screen. Run 'status' for the current windows.")
    }
    guard win.pid == app.pid else { throw refused("window_not_target", "Window \(id) belongs to \(win.owner) (pid \(win.pid)), not to the target app.") }
    guard (0...Limits.maxLayer).contains(win.layer) else { throw refused("window_not_target", "Window \(id) is not a regular app window (layer \(win.layer)).") }
    guard win.alpha > 0.01 else { throw refused("window_not_target", "Window \(id) is transparent.") }
    guard win.bounds.width >= Limits.minWindowSide, win.bounds.height >= Limits.minWindowSide else {
        throw refused("window_not_target", "Window \(id) is too small to be a test window.")
    }
    return win
}

func globalPoint(_ win: WinInfo, relX: Double, relY: Double, what: String) throws -> CGPoint {
    let minX = Limits.edgeInset, minY = Limits.edgeInset
    let maxX = Double(win.bounds.width) - Limits.edgeInset, maxY = Double(win.bounds.height) - Limits.edgeInset
    guard relX >= minX, relX <= maxX, relY >= minY, relY <= maxY else {
        throw usage("out_of_bounds", "\(what) (\(relX), \(relY)) is outside window \(win.id), which is \(Int(win.bounds.width))x\(Int(win.bounds.height)) points. Coordinates are relative to its top-left corner.")
    }
    return CGPoint(x: win.bounds.origin.x + relX, y: win.bounds.origin.y + relY)
}

func describe(_ w: WinInfo, app: AppInfo) -> [String: Any] {
    var d = windowJSON(w)
    d["owner"] = w.owner
    d["pid"] = Int(w.pid)
    d["alpha"] = w.alpha
    d["same_process_as_target"] = w.pid == app.pid
    return d
}

/// State of the helper's own drag, owned by one `drag` invocation. A window is only ever treated as this drag's transient
/// preview while the button is down, and only if it did not exist when the button went down.
final class DragSession {
    var before = Set<UInt32>()  // every on-screen window id right before the button went down
    var active = false
    var pointer = CGPoint.zero  // last position the helper posted
    var accepted: UInt32?
    var acceptedInfo: [String: Any]?  // describe() of the exempted window, reported on success and on later refusals
}

/// The windows that qualify as the expected drag-preview of this helper's active drag: the target app's own, at exactly the
/// dragging-window level, new since the button went down, preview-sized and next to the pointer. Nothing else qualifies.
func dragPreviews(_ all: [WinInfo], app: AppInfo, point: CGPoint, session: DragSession) -> [WinInfo] {
    guard session.active else { return [] }
    let m = Limits.dragPreviewMargin
    return all.filter { w in
        w.pid == app.pid && w.layer == Limits.dragPreviewLayer && w.alpha > 0.01 && !session.before.contains(w.id)
            && w.bounds.width >= 2 && w.bounds.height >= 2
            && w.bounds.width <= Limits.dragPreviewMaxSize.width && w.bounds.height <= Limits.dragPreviewMaxSize.height
            && (w.bounds.insetBy(dx: -m, dy: -m).contains(point) || w.bounds.insetBy(dx: -m, dy: -m).contains(session.pointer))
    }
}

/// Foreign windows (other processes) over `rects`: prompts and overlays are refused no matter where the point is.
func rejectForeign(_ all: [WinInfo], app: AppInfo, over rects: [CGRect]) throws {
    for other in all where other.pid != app.pid && other.alpha > 0.01 && rects.contains(where: { $0.intersects(other.bounds) }) {
        if promptOwners.contains(other.owner) {
            throw refused("prompt_visible", "A system prompt window (\(other.owner)) is over the target window; handle it yourself first.", ["blocking_window": describe(other, app: app)])
        }
        if other.layer >= Limits.overlayLayer && !ignoredOverlayOwners.contains(other.owner) && other.bounds.width > 1 && other.bounds.height > 1 {
            throw refused("overlay_visible", "An overlay window of \(other.owner) (layer \(other.layer)) is over the target window.", ["blocking_window": describe(other, app: app)])
        }
    }
}

func requireSameGeometry(_ now: CGRect, _ reference: CGRect, _ id: UInt32) throws {
    let tol = Limits.windowMoveTolerance
    if abs(now.origin.x - reference.origin.x) > tol || abs(now.origin.y - reference.origin.y) > tol
        || abs(now.width - reference.width) > tol || abs(now.height - reference.height) > tol {
        throw refused("window_moved", "Window \(id) moved or resized after the coordinates were computed; take a fresh screenshot and recompute.")
    }
}

/// The frontmost layer-0 window in front-to-back order must be the target app's (second, live source for the foreground).
func requireFrontWindow(_ all: [WinInfo], app: AppInfo) throws {
    if let first = all.first(where: { $0.layer == 0 && $0.alpha > 0.01 && $0.bounds.width > 1 && $0.bounds.height > 1 }), first.pid != app.pid {
        throw refused("target_not_frontmost", "The frontmost window belongs to \(first.owner), not to the target app.")
    }
}

/// Everything that must hold right before an event is posted at `point`. Throws a refusal otherwise.
/// `drag` is passed only while the helper's own drag is in progress; it is the only way a same-process high-layer window is tolerated.
func guardPoint(_ env: Environment, _ app: AppInfo, _ win: WinInfo, point: CGPoint, baseline: CGRect?, drag: DragSession? = nil) throws {
    let live = try resolveTarget(env, app.bundleID, requireFrontmost: true)
    guard live.pid == app.pid else { throw refused("target_changed", "The target app restarted; start over.") }
    let all = env.windows()
    guard let now = all.first(where: { $0.id == win.id }), now.pid == app.pid else {
        throw refused("window_gone", "Window \(win.id) disappeared.")
    }
    try requireSameGeometry(now.bounds, baseline ?? win.bounds, win.id)
    try rejectForeign(all, app: app, over: [now.bounds])
    var previewIDs = Set<UInt32>()
    if let session = drag {
        let candidates = dragPreviews(all, app: app, point: point, session: session).filter { $0.bounds.contains(point) }
        if candidates.count > 1 || (candidates.first.map { $0.id != (session.accepted ?? $0.id) } ?? false) {
            throw refused("drag_preview_ambiguous", "More than one new drag-level window of the target app covers the pointer; refusing to guess which one is the drag preview.",
                          ["candidates": candidates.map { describe($0, app: app) },
                           "blocking_window": describe(candidates.first { $0.id != session.accepted } ?? candidates[0], app: app)])
        }
        if let c = candidates.first {
            if session.accepted == nil { session.acceptedInfo = describe(c, app: app) }
            session.accepted = c.id; previewIDs.insert(c.id)
        }
    }
    for w in all where w.alpha > 0.01 && w.layer >= 0 && w.bounds.contains(point) {
        // The pointer itself is a Window Server window at a huge layer and sits exactly on the point once it has been moved there.
        if ignoredOverlayOwners.contains(w.owner) && w.layer >= Limits.overlayLayer { continue }
        if previewIDs.contains(w.id) { continue }  // the expected transient preview of this helper's own drag
        if w.id == win.id {
            try requireFrontWindow(all, app: app)
            return
        }
        throw refused("point_obscured", "The point is covered by window \(w.id) of \(w.owner) (layer \(w.layer)), not by the target window.", ["blocking_window": describe(w, app: app)])
    }
    throw refused("point_not_in_window", "No on-screen window contains the point.")
}

/// A context menu of the target app: same process, a menu level, sensible size and touching the target window.
func menuWindow(_ env: Environment, _ app: AppInfo, target: WinInfo, id: UInt32) throws -> WinInfo {
    let all = env.windows()
    guard let m = all.first(where: { $0.id == id }) else { throw refused("menu_not_found", "Menu window \(id) is not on screen (menus close on their own; open it again and re-run 'status').") }
    let why: String?
    if m.pid != app.pid { why = "belongs to \(m.owner) (pid \(m.pid)), not to the target app" }
    else if !Limits.menuLayers.contains(m.layer) { why = "is at layer \(m.layer), not a menu level" }
    else if m.alpha <= 0.01 { why = "is transparent" }
    else if m.bounds.width < Limits.menuMinSide || m.bounds.height < Limits.menuMinSide
        || m.bounds.width > Limits.menuMaxSize.width || m.bounds.height > Limits.menuMaxSize.height { why = "does not have a menu's size" }
    else if !m.bounds.intersects(target.bounds) { why = "is not over the target window" }
    else { why = nil }
    if let why = why { throw refused("menu_not_target", "Window \(id) \(why).", ["blocking_window": describe(m, app: app)]) }
    return m
}

/// Like guardPoint, for a point inside a context menu: the menu must still be the target app's, unmoved and topmost at the point.
func guardMenuPoint(_ env: Environment, _ app: AppInfo, target: WinInfo, menu: WinInfo, point: CGPoint, targetBase: CGRect, menuBase: CGRect) throws {
    let live = try resolveTarget(env, app.bundleID, requireFrontmost: true)
    guard live.pid == app.pid else { throw refused("target_changed", "The target app restarted; start over.") }
    let all = env.windows()
    guard let nowTarget = all.first(where: { $0.id == target.id }), nowTarget.pid == app.pid else { throw refused("window_gone", "Window \(target.id) disappeared.") }
    try requireSameGeometry(nowTarget.bounds, targetBase, target.id)
    let nowMenu = try menuWindow(env, app, target: nowTarget, id: menu.id)
    try requireSameGeometry(nowMenu.bounds, menuBase, menu.id)
    try rejectForeign(all, app: app, over: [nowTarget.bounds, nowMenu.bounds])
    for w in all where w.alpha > 0.01 && w.layer >= 0 && w.bounds.contains(point) {
        if ignoredOverlayOwners.contains(w.owner) && w.layer >= Limits.overlayLayer { continue }
        if w.id == menu.id {
            try requireFrontWindow(all, app: app)
            return
        }
        throw refused("point_obscured", "The point is covered by window \(w.id) of \(w.owner) (layer \(w.layer)), not by the menu.", ["blocking_window": describe(w, app: app)])
    }
    throw refused("point_not_in_window", "No on-screen window contains the point.")
}

func requireInput(_ env: Environment) throws {
    var missing: [String] = []
    if !env.accessibilityTrusted() { missing.append("Accessibility") }
    if !env.postEventAccess() { missing.append("event posting (Accessibility / Input Monitoring)") }
    if !missing.isEmpty {
        throw blocked("input_blocked", "Cannot post input: \(missing.joined(separator: " and ")) is not granted to the app that runs this helper (your terminal). No prompt was triggered. Grant it yourself in System Settings > Privacy & Security, then retry; do not bypass it.")
    }
}

// MARK: - Actions

struct Planned {
    var steps: [[String: Any]] = []
    mutating func add(_ action: String, _ fields: [String: Any] = [:]) {
        var s = fields
        s["action"] = action
        steps.append(s)
    }
}

func pt(_ p: CGPoint) -> [String: Any] { ["x": round(Double(p.x) * 100) / 100, "y": round(Double(p.y) * 100) / 100] }

struct Context {
    let env: Environment
    let sink: EventSink
    let options: Options
}

func finish(_ ctx: Context, _ o: Options, _ app: AppInfo, _ win: WinInfo, planned: Planned, sent: Int, extra: [String: Any] = [:]) -> [String: Any] {
    var out: [String: Any] = [
        "ok": true, "command": o.command, "dry_run": o.dryRun, "events_sent": sent,
        "target": ["bundle_id": o.bundleID, "pid": Int(app.pid)],
        "window": ["id": Int(win.id), "x": Double(win.bounds.origin.x), "y": Double(win.bounds.origin.y), "width": Double(win.bounds.width), "height": Double(win.bounds.height)],
        "modifier": o.modifier.label,
        "actions": planned.steps,
        "note": o.dryRun ? "Dry run: validated only, no event was sent." : "Input was posted. That is not a test result: observe the app and verify the outcome.",
    ]
    for (k, v) in extra { out[k] = v }
    return out
}

func runClick(_ ctx: Context) throws -> [String: Any] {
    let o = ctx.options, env = ctx.env
    guard let id = o.window else { throw usage("missing_value", "--window is required.") }
    let rx = try need(o.x, "--x"), ry = try need(o.y, "--y")
    let app = try resolveTarget(env, o.bundleID, requireFrontmost: true)
    let win = try targetWindow(env, app, id: id)
    let p = try globalPoint(win, relX: rx, relY: ry, what: "Point")
    let base = win.bounds
    try guardPoint(env, app, win, point: p, baseline: base)
    var plan = Planned()
    let clicks = o.double ? 2 : 1
    plan.add("move", pt(p))
    for n in 1...clicks {
        plan.add("mouse_down", pt(p).merging(["click_count": n, "modifier": o.modifier.label]) { a, _ in a })
        plan.add("mouse_up", pt(p).merging(["click_count": n, "modifier": o.modifier.label]) { a, _ in a })
    }
    if o.dryRun { return finish(ctx, o, app, win, planned: plan, sent: 0) }
    try requireInput(env)
    var sent = 0
    let cmd = o.modifier.command, shift = o.modifier.shift
    try ctx.sink.post(.move(p)); sent += 1
    env.pause(Limits.settlePause)
    for n in 1...clicks {
        try guardPoint(env, app, win, point: p, baseline: base)
        try ctx.sink.post(.down(p, clickState: n, cmd: cmd, shift: shift)); sent += 1
        do {
            env.pause(Limits.stepPause)
            try guardPoint(env, app, win, point: p, baseline: base)
        } catch {
            try? ctx.sink.post(.up(p, clickState: n, cmd: cmd, shift: shift))  // never leave the button down
            throw error
        }
        try ctx.sink.post(.up(p, clickState: n, cmd: cmd, shift: shift)); sent += 1
        if n < clicks { env.pause(Limits.stepPause) }
    }
    return finish(ctx, o, app, win, planned: plan, sent: sent)
}

func runDrag(_ ctx: Context) throws -> [String: Any] {
    let o = ctx.options, env = ctx.env
    guard let id = o.window else { throw usage("missing_value", "--window is required.") }
    let fx = try need(o.fromX, "--from-x"), fy = try need(o.fromY, "--from-y"), tx = try need(o.toX, "--to-x"), ty = try need(o.toY, "--to-y")
    let app = try resolveTarget(env, o.bundleID, requireFrontmost: true)
    let win = try targetWindow(env, app, id: id)
    let from = try globalPoint(win, relX: fx, relY: fy, what: "Start point")
    let to = try globalPoint(win, relX: tx, relY: ty, what: "End point")
    guard hypot(Double(to.x - from.x), Double(to.y - from.y)) >= Limits.minDrag else { throw usage("drag_too_short", "The drag must cover at least \(Int(Limits.minDrag)) points.") }
    let base = win.bounds
    try guardPoint(env, app, win, point: from, baseline: base)
    try guardPoint(env, app, win, point: to, baseline: base)
    var plan = Planned()
    let m = o.modifier.label
    plan.add("move", pt(from))
    plan.add("mouse_down", pt(from).merging(["modifier": m]) { a, _ in a })
    plan.add("drag_to", pt(to).merging(["steps": o.steps, "modifier": m]) { a, _ in a })
    if o.holdMs > 0 { plan.add("hold", pt(to).merging(["ms": o.holdMs]) { a, _ in a }) }
    plan.add("mouse_up", pt(to).merging(["modifier": m]) { a, _ in a })
    if o.dryRun { return finish(ctx, o, app, win, planned: plan, sent: 0) }
    try requireInput(env)
    var sent = 0
    let cmd = o.modifier.command, shift = o.modifier.shift
    try ctx.sink.post(.move(from)); sent += 1
    env.pause(Limits.settlePause)
    try guardPoint(env, app, win, point: from, baseline: base)
    // From here on the helper's own drag may show a transient drag preview; only windows that appear after this snapshot can be it.
    let session = DragSession()
    session.before = Set(env.windows().map { $0.id })
    try ctx.sink.post(.down(from, clickState: 1, cmd: cmd, shift: shift)); sent += 1
    session.active = true
    session.pointer = from
    var last = from
    defer { session.active = false }
    do {
        for i in 1...o.steps {
            let t = Double(i) / Double(o.steps)
            let next = CGPoint(x: from.x + (to.x - from.x) * CGFloat(t), y: from.y + (to.y - from.y) * CGFloat(t))
            env.pause(Limits.stepPause)
            try guardPoint(env, app, win, point: next, baseline: base, drag: session)
            try ctx.sink.post(.drag(next, cmd: cmd, shift: shift)); sent += 1
            last = next
            session.pointer = next
        }
        try guardPoint(env, app, win, point: to, baseline: base, drag: session)
        // Hover over the destination so the app can highlight it and accept the drop; rechecked in short slices.
        var remaining = Double(o.holdMs) / 1000
        while remaining > 0.0005 {
            let slice = min(remaining, Limits.holdChunk)
            env.pause(slice)
            remaining -= slice
            try guardPoint(env, app, win, point: to, baseline: base, drag: session)
        }
    } catch {
        try? ctx.sink.post(.up(last, clickState: 1, cmd: cmd, shift: shift))  // release the button where the pointer is
        if var e = error as? PointerError, let info = session.acceptedInfo {
            e.details["accepted_preview"] = info
            throw e
        }
        throw error
    }
    try ctx.sink.post(.up(to, clickState: 1, cmd: cmd, shift: shift)); sent += 1
    return finish(ctx, o, app, win, planned: plan, sent: sent, extra: ["drag_preview": session.acceptedInfo ?? NSNull()])
}

func runContextClick(_ ctx: Context) throws -> [String: Any] {
    let o = ctx.options, env = ctx.env
    guard let id = o.window else { throw usage("missing_value", "--window is required.") }
    let rx = try need(o.x, "--x"), ry = try need(o.y, "--y")
    let app = try resolveTarget(env, o.bundleID, requireFrontmost: true)
    let win = try targetWindow(env, app, id: id)
    let p = try globalPoint(win, relX: rx, relY: ry, what: "Point")
    let base = win.bounds
    try guardPoint(env, app, win, point: p, baseline: base)
    var plan = Planned()
    let button = o.method == "control" ? "left+control" : "right"
    plan.add("move", pt(p))
    plan.add("mouse_down", pt(p).merging(["button": button]) { a, _ in a })
    plan.add("mouse_up", pt(p).merging(["button": button]) { a, _ in a })
    let extra: [String: Any] = ["method": o.method, "note_menu": "The menu opens on the press. Run 'status' and use transient_windows to find it, then menu-click."]
    if o.dryRun { return finish(ctx, o, app, win, planned: plan, sent: 0, extra: extra) }
    try requireInput(env)
    let control = o.method == "control"
    try ctx.sink.post(.move(p))
    env.pause(Limits.settlePause)
    try guardPoint(env, app, win, point: p, baseline: base)
    // The menu appears on the press and would (correctly) cover the point, so press and release go out back to back after one fresh guard.
    try ctx.sink.post(control ? .controlDown(p) : .rightDown(p))
    do { try ctx.sink.post(control ? .controlUp(p) : .rightUp(p)) } catch {
        try? ctx.sink.post(control ? .controlUp(p) : .rightUp(p))  // never leave the button down
        throw error
    }
    return finish(ctx, o, app, win, planned: plan, sent: 3, extra: extra)
}

func runMenuClick(_ ctx: Context) throws -> [String: Any] {
    let o = ctx.options, env = ctx.env
    guard let id = o.window else { throw usage("missing_value", "--window is required.") }
    guard let menuID = o.menuWindow else { throw usage("missing_value", "--menu-window is required (the menu's window number from 'status' transient_windows).") }
    let rx = try need(o.x, "--x"), ry = try need(o.y, "--y")
    let app = try resolveTarget(env, o.bundleID, requireFrontmost: true)
    let win = try targetWindow(env, app, id: id)
    let menu = try menuWindow(env, app, target: win, id: menuID)
    let p = try globalPoint(menu, relX: rx, relY: ry, what: "Menu point")
    let tb = win.bounds, mb = menu.bounds
    try guardMenuPoint(env, app, target: win, menu: menu, point: p, targetBase: tb, menuBase: mb)
    var plan = Planned()
    plan.add("move", pt(p))
    plan.add("mouse_down", pt(p).merging(["click_count": 1, "modifier": "none"]) { a, _ in a })
    plan.add("mouse_up", pt(p).merging(["click_count": 1, "modifier": "none"]) { a, _ in a })
    let extra: [String: Any] = ["menu_window": describe(menu, app: app)]
    if o.dryRun { return finish(ctx, o, app, win, planned: plan, sent: 0, extra: extra) }
    try requireInput(env)
    var sent = 0
    try ctx.sink.post(.move(p)); sent += 1
    env.pause(Limits.settlePause)  // let the menu highlight the item
    try guardMenuPoint(env, app, target: win, menu: menu, point: p, targetBase: tb, menuBase: mb)
    try ctx.sink.post(.down(p, clickState: 1, cmd: false, shift: false)); sent += 1
    do {
        env.pause(Limits.stepPause)
        try guardMenuPoint(env, app, target: win, menu: menu, point: p, targetBase: tb, menuBase: mb)
    } catch {
        try? ctx.sink.post(.up(p, clickState: 1, cmd: false, shift: false))
        throw error
    }
    try ctx.sink.post(.up(p, clickState: 1, cmd: false, shift: false)); sent += 1
    return finish(ctx, o, app, win, planned: plan, sent: sent, extra: extra)
}

func runScroll(_ ctx: Context) throws -> [String: Any] {
    let o = ctx.options, env = ctx.env
    guard let id = o.window else { throw usage("missing_value", "--window is required.") }
    let rx = try need(o.x, "--x"), ry = try need(o.y, "--y")
    let dx = o.dx ?? 0, dy = o.dy ?? 0
    guard dx != 0 || dy != 0 else { throw usage("missing_value", "Give --dy and/or --dx (whole lines, -\(Limits.scrollLines)...\(Limits.scrollLines); positive dy scrolls up).") }
    let app = try resolveTarget(env, o.bundleID, requireFrontmost: true)
    let win = try targetWindow(env, app, id: id)
    let p = try globalPoint(win, relX: rx, relY: ry, what: "Point")
    try guardPoint(env, app, win, point: p, baseline: win.bounds)
    var plan = Planned()
    plan.add("move", pt(p))
    plan.add("scroll", pt(p).merging(["dx": dx, "dy": dy, "unit": "lines"]) { a, _ in a })
    if o.dryRun { return finish(ctx, o, app, win, planned: plan, sent: 0) }
    try requireInput(env)
    try ctx.sink.post(.move(p))
    env.pause(Limits.settlePause)
    try guardPoint(env, app, win, point: p, baseline: win.bounds)
    try ctx.sink.post(.scroll(p, dx: dx, dy: dy))
    return finish(ctx, o, app, win, planned: plan, sent: 2)
}

// MARK: - status / check

func windowJSON(_ w: WinInfo) -> [String: Any] {
    var d: [String: Any] = ["id": Int(w.id), "x": Double(w.bounds.origin.x), "y": Double(w.bounds.origin.y), "width": Double(w.bounds.width), "height": Double(w.bounds.height), "layer": w.layer]
    if let n = w.name, !n.isEmpty { d["title"] = String(n.prefix(120)) }
    return d
}

func runStatus(_ ctx: Context, strict: Bool) throws -> [String: Any] {
    let o = ctx.options, env = ctx.env
    let ax = env.accessibilityTrusted(), post = env.postEventAccess()
    let running = env.apps(bundleID: o.bundleID).filter { !$0.terminated }
    let front = env.frontmostPID()
    var target: [String: Any] = ["bundle_id": o.bundleID, "running": !running.isEmpty, "instances": running.count]
    var windows: [WinInfo] = []
    if let app = running.first, running.count == 1 {
        target["pid"] = Int(app.pid)
        target["hidden"] = app.hidden
        target["frontmost"] = front == app.pid
        windows = candidateWindows(env.windows(), app: app)
    }
    var transient: [[String: Any]] = [], foreign: [[String: Any]] = []
    if let app = running.first, running.count == 1 {
        // Read-only diagnostics: the target's own windows above the regular levels (menus, drag previews, ...) and other
        // processes' windows over the target's windows. Use these to identify what a refusal refers to.
        let all = env.windows()
        transient = Array(all.filter { $0.pid == app.pid && $0.layer > Limits.maxLayer }.prefix(20).map { describe($0, app: app) })
        foreign = Array(all.filter { w in w.pid != app.pid && w.alpha > 0.01 && windows.contains { $0.bounds.intersects(w.bounds) } }.prefix(20).map { describe($0, app: app) })
    }
    var out: [String: Any] = [
        "ok": true, "command": o.command, "helper": helperName, "version": helperVersion,
        "transient_windows": transient, "foreign_windows_over_target": foreign,
        "accessibility_trusted": ax, "post_event_access": post, "input_ready": ax && post,
        "target": target, "windows": windows.map(windowJSON),
        "note": "Read-only: no prompt was triggered and no event was sent. Window numbers are for --window; coordinates are points relative to that window's top-left corner.",
    ]
    if !strict { return out }
    // check: the target must be usable for input right now (a dry run needs no input permission, a real action does)
    let app = try resolveTarget(env, o.bundleID, requireFrontmost: true)
    out["checked"] = ["target_running": true, "target_frontmost": true]
    if let id = o.window {
        let win = try targetWindow(env, app, id: id)
        out["window"] = windowJSON(win)
        if o.x != nil || o.y != nil {
            let p = try globalPoint(win, relX: try need(o.x, "--x"), relY: try need(o.y, "--y"), what: "Point")
            try guardPoint(env, app, win, point: p, baseline: win.bounds)
            out["point"] = ["relative_ok": true, "unobscured": true]
        }
    } else if o.x != nil || o.y != nil {
        throw usage("missing_value", "--window is required with --x/--y.")
    }
    if !(ax && post) { throw blocked("input_blocked", "The target is ready, but input cannot be posted: Accessibility / event posting is not granted to the app that runs this helper. Dry runs still work. No prompt was triggered.") }
    return out
}

// MARK: - Driver

func jsonText(_ object: [String: Any]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    return String(decoding: data, as: UTF8.self)
}

let helpText = """
\(helperName) \(helperVersion): guarded mouse input for macOS GUI QA
  status --bundle-id ID                    read-only report: permissions, target, windows (never prompts)
  check  --bundle-id ID [--window N [--x X --y Y]]
                                           like status, but fails unless the target is frontmost and input is possible
  click  --bundle-id ID --window N --x X --y Y [--double] [--modifier none|cmd|shift|cmd+shift] [--dry-run]
  drag   --bundle-id ID --window N --from-x X --from-y Y --to-x X --to-y Y [--steps 2..60] [--hold-ms 0..2000] [--modifier ...] [--dry-run]
         (hovers --hold-ms, default \(Limits.defaultHoldMs), over the destination before releasing; the app's own drag preview, a
         new layer-\(Limits.dragPreviewLayer) window of the target next to the pointer, is tolerated only during this drag)
  context-click --bundle-id ID --window N --x X --y Y [--method right|control] [--dry-run]
         open a context menu (right-click or Control-click)
  menu-click --bundle-id ID --window N --menu-window M --x X --y Y [--dry-run]
         left-click inside the target's open context menu M; x/y are relative to the menu's top-left; M is from 'status' transient_windows
  scroll --bundle-id ID --window N --x X --y Y [--dy -20..20] [--dx -20..20] [--dry-run]     (positive dy scrolls up)
Set QA_POINTER_BUNDLE_ID for a default target and QA_POINTER_ALLOWED_BUNDLE_IDS (comma-separated) to restrict allowed targets.
Coordinates are points relative to the top-left corner of window N (from 'status'). --dry-run validates and prints the
intended actions, sends nothing and needs no input permission. Exit codes: 0 ok, 2 bad arguments, 3 blocked, 4 refused, 5 failed.
"""

func run(_ args: [String], env: Environment, sink: EventSink, policy: BundlePolicy = .fromEnvironment(), out: (String) -> Void) -> Int32 {
    do {
        if let first = args.first, ["help", "--help", "-h"].contains(first) { out(helpText); return 0 }
        if args.first == "version" || args.first == "--version" { out(jsonText(["ok": true, "helper": helperName, "version": helperVersion])); return 0 }
        let options = try parseOptions(args, policy: policy)
        let ctx = Context(env: env, sink: sink, options: options)
        let result: [String: Any]
        switch options.command {
        case "status": result = try runStatus(ctx, strict: false)
        case "check": result = try runStatus(ctx, strict: true)
        case "click":
            if options.window == nil { throw usage("missing_value", "--window is required.") }
            result = try runClick(ctx)
        case "drag": result = try runDrag(ctx)
        case "context-click": result = try runContextClick(ctx)
        case "menu-click": result = try runMenuClick(ctx)
        default: result = try runScroll(ctx)
        }
        out(jsonText(result))
        return 0
    } catch let e as PointerError {
        var err: [String: Any] = ["code": e.code, "message": e.message]
        if !e.details.isEmpty { err["details"] = e.details }
        out(jsonText(["ok": false, "error": err]))
        return e.exit
    } catch {
        out(jsonText(["ok": false, "error": ["code": "failed", "message": "\(error)"]]))
        return 5
    }
}

// MARK: - Real environment and event sink

struct SystemEnvironment: Environment {
    /// AppKit refreshes workspace state only while a run loop turns; this CLI never runs one, so give it a turn before each read.
    private func refresh() { _ = RunLoop.current.run(mode: .default, before: Date()) }

    func apps(bundleID: String) -> [AppInfo] {
        refresh()
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map {
            AppInfo(pid: $0.processIdentifier, bundleID: bundleID, terminated: $0.isTerminated, hidden: $0.isHidden)
        }
    }

    func frontmostPID() -> Int32? {
        refresh()
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    func windows() -> [WinInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard let id = d[kCGWindowNumber as String] as? UInt32 ?? (d[kCGWindowNumber as String] as? Int).map(UInt32.init),
                  let pid = d[kCGWindowOwnerPID as String] as? Int32 ?? (d[kCGWindowOwnerPID as String] as? Int).map(Int32.init),
                  let bdict = d[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: bdict) else { return nil }
            return WinInfo(
                id: id, pid: pid, owner: d[kCGWindowOwnerName as String] as? String ?? "?", layer: d[kCGWindowLayer as String] as? Int ?? 0,
                bounds: bounds, alpha: d[kCGWindowAlpha as String] as? Double ?? 1, name: d[kCGWindowName as String] as? String
            )
        }
    }

    func accessibilityTrusted() -> Bool { AXIsProcessTrusted() }  // never AXIsProcessTrustedWithOptions(prompt): no automatic TCC prompt
    func postEventAccess() -> Bool { CGPreflightPostEventAccess() }  // never CGRequestPostEventAccess
    func pause(_ seconds: Double) { usleep(UInt32(seconds * 1_000_000)) }
}

struct SystemSink: EventSink {
    let source = CGEventSource(stateID: .hidSystemState)

    func post(_ event: PointerEvent) throws {
        let made: CGEvent?
        switch event {
        case let .move(p):
            made = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        case let .down(p, state, cmd, shift):
            made = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
            made?.setIntegerValueField(.mouseEventClickState, value: Int64(state))
            made?.flags = flags(cmd, shift)
        case let .up(p, state, cmd, shift):
            made = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
            made?.setIntegerValueField(.mouseEventClickState, value: Int64(state))
            made?.flags = flags(cmd, shift)
        case let .drag(p, cmd, shift):
            made = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)
            made?.flags = flags(cmd, shift)
        case let .rightDown(p):
            made = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right)
            made?.setIntegerValueField(.mouseEventClickState, value: 1)
        case let .rightUp(p):
            made = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right)
            made?.setIntegerValueField(.mouseEventClickState, value: 1)
        case let .controlDown(p):
            made = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
            made?.setIntegerValueField(.mouseEventClickState, value: 1)
            made?.flags = .maskControl
        case let .controlUp(p):
            made = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
            made?.setIntegerValueField(.mouseEventClickState, value: 1)
            made?.flags = .maskControl
        case let .scroll(p, dx, dy):
            made = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
            made?.location = p
        }
        guard let ev = made else { throw PointerError(code: "event_failed", message: "The system refused to create the event.", exit: 5) }
        ev.post(tap: .cghidEventTap)
    }

    private func flags(_ cmd: Bool, _ shift: Bool) -> CGEventFlags {
        var f = CGEventFlags()
        if cmd { f.insert(.maskCommand) }
        if shift { f.insert(.maskShift) }
        return f
    }
}

#if SELFTEST
// MARK: - Self test (compiled only with -D SELFTEST; pure logic against fake windows and a recording sink)

final class FakeEnv: Environment {
    var appList = [AppInfo(pid: 100, bundleID: "com.example.app", terminated: false, hidden: false)]
    var front: Int32? = 100
    var list: [WinInfo] = []
    var ax = true
    var post = true
    var onPause: ((FakeEnv) -> Void)?
    func apps(bundleID: String) -> [AppInfo] { appList.filter { $0.bundleID == bundleID } }
    func frontmostPID() -> Int32? { front }
    func windows() -> [WinInfo] { list }
    func accessibilityTrusted() -> Bool { ax }
    func postEventAccess() -> Bool { post }
    func pause(_ seconds: Double) { onPause?(self) }
}

final class RecordingSink: EventSink {
    var events: [PointerEvent] = []
    var failAfter: Int?
    func post(_ event: PointerEvent) throws {
        if let n = failAfter, events.count >= n { throw PointerError(code: "event_failed", message: "boom", exit: 5) }
        events.append(event)
    }
}

var failures = 0
var checks = 0
func expect(_ cond: Bool, _ what: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL line \(line): \(what)") }
}

func win(_ id: UInt32, pid: Int32 = 100, owner: String = "Example", layer: Int = 0, _ x: Double = 100, _ y: Double = 100, _ w: Double = 800, _ h: Double = 600, alpha: Double = 1) -> WinInfo {
    WinInfo(id: id, pid: pid, owner: owner, layer: layer, bounds: CGRect(x: x, y: y, width: w, height: h), alpha: alpha, name: nil)
}

func invoke(_ args: [String], _ env: FakeEnv, _ sink: RecordingSink = RecordingSink(),
            policy: BundlePolicy = BundlePolicy(defaultBundleID: "com.example.app", allowed: ["com.example.app"])) -> (code: Int32, json: [String: Any], sink: RecordingSink) {
    var text = ""
    let code = run(args, env: env, sink: sink, policy: policy) { text += $0 }
    let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    return (code, obj, sink)
}

func errorCode(_ r: (code: Int32, json: [String: Any], sink: RecordingSink)) -> String {
    ((r.json["error"] as? [String: Any])?["code"] as? String) ?? ""
}

func selfTest() -> Int32 {
    func base() -> FakeEnv { let e = FakeEnv(); e.list = [win(7)]; return e }

    // parser
    for bad in [[], ["bogus"], ["click", "--window", "7", "--x", "nan", "--y", "5"], ["click", "--window", "7", "--x", "inf", "--y", "5"],
                ["click", "--window", "7", "--x", "1e3", "--y", "5"], ["click", "--window", "7", "--x", "0x10", "--y", "5"],
                ["click", "--window", "7", "--x", "5", "--x", "6", "--y", "5"], ["click", "--window", "7", "--x", "5"],
                ["click", "--window", "0", "--x", "5", "--y", "5"], ["click", "--window", "-3", "--x", "5", "--y", "5"],
                ["click", "--window", "7", "--x", "5", "--y", "5", "--key", "a"], ["click", "--window", "7", "--x", "5", "--y", "5", "--modifier", "ctrl"],
                ["click", "--window", "7", "--x", "5", "--y", "5", "--bundle-id", "com.apple.finder"],
                ["click", "--window", "7", "--x", "500000", "--y", "5"], ["click", "--window", "7", "--x"],
                ["drag", "--window", "7", "--from-x", "5", "--from-y", "5", "--to-x", "50", "--to-y", "50", "--steps", "1"],
                ["drag", "--window", "7", "--from-x", "5", "--from-y", "5", "--to-x", "50", "--to-y", "50", "--steps", "61"],
                ["scroll", "--window", "7", "--x", "5", "--y", "5", "--dy", "21"], ["scroll", "--window", "7", "--x", "5", "--y", "5"],
                ["scroll", "--window", "7", "--x", "5", "--y", "5", "--dy", "1.5"], ["status", "--window", "7"]] {
        let r = invoke(bad, base())
        expect(r.code == 2 && r.sink.events.isEmpty, "bad args \(bad) -> exit \(r.code)")
    }
    expect(invoke(["help"], base()).code == 0, "help")

    // geometry: relative -> global, bounds and edges
    let e1 = base()
    var r = invoke(["click", "--window", "7", "--x", "10", "--y", "20", "--dry-run"], e1)
    expect(r.code == 0 && r.sink.events.isEmpty && (r.json["events_sent"] as? Int) == 0, "dry run sends nothing")
    let actions = r.json["actions"] as? [[String: Any]] ?? []
    expect((actions.first?["x"] as? Double) == 110 && (actions.first?["y"] as? Double) == 120, "global point = origin + relative")
    expect(actions.map { $0["action"] as? String ?? "" } == ["move", "mouse_down", "mouse_up"], "click plan")
    for (x, y) in [("-1", "5"), ("5", "-1"), ("0", "5"), ("800", "5"), ("5", "600"), ("799.5", "5"), ("5", "599.5"), ("900", "900")] {
        r = invoke(["click", "--window", "7", "--x", x, "--y", y], base())
        expect(r.code == 2 && errorCode(r) == "out_of_bounds" && r.sink.events.isEmpty, "out of bounds \(x),\(y)")
    }
    expect(invoke(["click", "--window", "7", "--x", "799", "--y", "599", "--dry-run"], base()).code == 0, "inside edge ok")

    // permission: dry run without input access works, a real action is blocked before any event
    let e2 = base(); e2.ax = false; e2.post = false
    r = invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e2)
    expect(r.code == 0 && r.sink.events.isEmpty, "dry run without permission")
    r = invoke(["click", "--window", "7", "--x", "10", "--y", "10"], e2)
    expect(r.code == 3 && errorCode(r) == "input_blocked" && r.sink.events.isEmpty, "blocked without permission")
    let e2b = base(); e2b.post = false
    expect(invoke(["click", "--window", "7", "--x", "10", "--y", "10"], e2b).code == 3, "blocked without post access")
    r = invoke(["status"], e2)
    expect(r.code == 0 && (r.json["input_ready"] as? Bool) == false, "status reports, exit 0")
    expect(invoke(["check", "--window", "7"], e2).code == 3, "check fails closed without permission")
    expect(invoke(["check", "--window", "7", "--x", "10", "--y", "10"], base()).code == 0, "check ok")

    // target guards
    let e3 = base(); e3.appList = []
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e3)) == "target_not_running", "not running")
    expect(invoke(["status"], e3).code == 0, "status works when not running")
    let e4 = base(); e4.front = 999
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e4)) == "target_not_frontmost", "not frontmost")
    let e5 = base(); e5.appList.append(AppInfo(pid: 101, bundleID: "com.example.app", terminated: false, hidden: false))
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e5)) == "target_ambiguous", "ambiguous")
    let e5b = base(); e5b.appList[0].hidden = true
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e5b)) == "target_hidden", "hidden")
    let e6 = base(); e6.list = [win(7, pid: 555, owner: "Finder")]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e6)) == "window_not_target", "other app window")
    expect(errorCode(invoke(["click", "--window", "8", "--x", "10", "--y", "10", "--dry-run"], base())) == "window_not_found", "unknown window")
    let e6b = base(); e6b.list = [win(7, layer: 25)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e6b)) == "window_not_target", "menu layer window")
    let e6c = base(); e6c.list = [win(7, 100, 100, 20, 20)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "5", "--y", "5", "--dry-run"], e6c)) == "window_not_target", "tiny window")

    // obscuring: other app on top, same app other window on top, permission prompt, overlay, window order
    let e7 = base(); e7.list = [win(50, pid: 300, owner: "Safari", 150, 150, 300, 300), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "100", "--y", "100", "--dry-run"], e7)) == "point_obscured", "covered by other app")
    expect(errorCode(invoke(["click", "--window", "7", "--x", "700", "--y", "500", "--dry-run"], e7)) == "target_not_frontmost", "another app's window in front means the target is not frontmost, even at an uncovered point")
    let e8 = base(); e8.list = [win(51, owner: "Example", 120, 120, 200, 200), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "50", "--y", "50", "--dry-run"], e8)) == "point_obscured", "covered by own other window")
    expect(invoke(["click", "--window", "51", "--x", "50", "--y", "50", "--dry-run"], e8).code == 0, "the dialog itself can be targeted by its id")
    let e9 = base(); e9.list = [win(60, pid: 400, owner: "UserNotificationCenter", layer: 8, 900, 900, 300, 200), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e9)) == "", "prompt window that does not touch the target is ignored")
    let e9b = base(); e9b.list = [win(60, pid: 400, owner: "UserNotificationCenter", layer: 8, 300, 300, 300, 200), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e9b)) == "prompt_visible", "prompt over the window refuses even far from the point")
    let e10 = base(); e10.list = [win(61, pid: 401, owner: "Overlay", layer: 1000, 500, 500, 100, 100), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e10)) == "overlay_visible", "overlay window")
    let e10b = base(); e10b.list = [win(62, pid: 1, owner: "Window Server", layer: 2147483630, 150, 150, 32, 32), win(7)]
    expect(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e10b).code == 0, "the cursor window is not an overlay")
    let e11 = base(); e11.list = [win(63, pid: 402, owner: "Ghost", layer: 0, 100, 100, 800, 600, alpha: 0), win(7)]
    expect(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], e11).code == 0, "transparent windows do not obscure")

    // the pointer's own Window Server window sits exactly on the target point and must not count as a cover
    var sink = RecordingSink()
    let eCur = base(); eCur.list = [win(62, pid: 1, owner: "Window Server", layer: 2147483630, 142, 142, 32, 32), win(7)]
    sink = RecordingSink()
    r = invoke(["click", "--window", "7", "--x", "50", "--y", "50"], eCur, sink)
    expect(r.code == 0 && sink.events.count == 3, "cursor window at the point does not block a click (exit \(r.code))")
    sink = RecordingSink()
    r = invoke(["drag", "--window", "7", "--from-x", "50", "--from-y", "50", "--to-x", "150", "--to-y", "50", "--steps", "4"], eCur, sink)
    expect(r.code == 0 && sink.events.count == 7, "cursor window does not block a drag")
    expect(invoke(["scroll", "--window", "7", "--x", "50", "--y", "50", "--dy", "2"], eCur).code == 0, "cursor window does not block a scroll")
    let eCover = base(); eCover.list = [win(62, pid: 1, owner: "Window Server", layer: 2147483630, 142, 142, 32, 32), win(80, pid: 9, owner: "Notes", layer: 0, 120, 120, 100, 100), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "50", "--y", "50", "--dry-run"], eCover)) == "point_obscured", "a real covering window still blocks beside the cursor")
    // live foreground source: another app's layer-0 window in front means the target is not frontmost, even if AppKit still says it is
    let eFront = base(); eFront.list = [win(90, pid: 9, owner: "Notes", layer: 0, 1300, 900, 200, 200), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "50", "--y", "50", "--dry-run"], eFront)) == "target_not_frontmost", "foreground per window order")
    let eSwitch = base()
    var switchCalls = 0
    eSwitch.onPause = { env in switchCalls += 1; if switchCalls == 4 { env.list = [win(90, pid: 9, owner: "Notes", layer: 0, 1300, 900, 200, 200), win(7)] } }
    sink = RecordingSink()
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--steps", "10"], eSwitch, sink)
    expect(r.code == 4, "drag stops when the live window order shows another app in front (exit \(r.code))")
    if case .up = sink.events.last! { expect(true, "released") } else { expect(false, "must release after a foreground switch") }

    // click event sequences
    sink = RecordingSink()
    r = invoke(["click", "--window", "7", "--x", "10", "--y", "20"], base(), sink)
    expect(r.code == 0 && (r.json["events_sent"] as? Int) == 3, "click sends move, down, up")
    expect(sink.events == [.move(CGPoint(x: 110, y: 120)), .down(CGPoint(x: 110, y: 120), clickState: 1, cmd: false, shift: false), .up(CGPoint(x: 110, y: 120), clickState: 1, cmd: false, shift: false)], "click events")
    sink = RecordingSink()
    _ = invoke(["click", "--window", "7", "--x", "10", "--y", "20", "--double", "--modifier", "cmd+shift"], base(), sink)
    expect(sink.events.count == 5, "double click event count")
    expect(sink.events.contains(.down(CGPoint(x: 110, y: 120), clickState: 2, cmd: true, shift: true)), "double click second press has state 2 and modifiers")
    sink = RecordingSink()
    _ = invoke(["click", "--window", "7", "--x", "10", "--y", "20", "--modifier", "cmd"], base(), sink)
    expect(sink.events.contains(.down(CGPoint(x: 110, y: 120), clickState: 1, cmd: true, shift: false)), "cmd click")

    // foreground lost between down and up: the button is still released
    let e12 = base()
    var pauses = 0
    e12.onPause = { env in pauses += 1; if pauses == 2 { env.front = 999 } }
    sink = RecordingSink()
    r = invoke(["click", "--window", "7", "--x", "10", "--y", "20"], e12, sink)
    expect(r.code == 3, "click aborted when foreground lost (exit \(r.code))")
    expect(sink.events.last == .up(CGPoint(x: 110, y: 120), clickState: 1, cmd: false, shift: false), "mouse released on the error path")
    expect(sink.events.filter { if case .down = $0 { return true } else { return false } }.count == sink.events.filter { if case .up = $0 { return true } else { return false } }.count, "down/up balanced")

    // drag
    sink = RecordingSink()
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--steps", "4", "--modifier", "shift"], base(), sink)
    expect(r.code == 0, "drag ok")
    expect(sink.events.count == 1 + 1 + 4 + 1, "drag events: move, down, 4 drags, up (got \(sink.events.count))")
    expect(sink.events[2] == .drag(CGPoint(x: 135, y: 110), cmd: false, shift: true), "first drag step interpolated")
    expect(sink.events.last == .up(CGPoint(x: 210, y: 110), clickState: 1, cmd: false, shift: true), "drag ends at the end point")
    sink = RecordingSink()
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--dry-run"], base(), sink)
    expect(r.code == 0 && sink.events.isEmpty, "drag dry run sends nothing")
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "900", "--to-y", "10"], base(), sink)
    expect(r.code == 2 && errorCode(r) == "out_of_bounds" && sink.events.isEmpty, "drag end outside window")
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "10", "--to-y", "10"], base(), sink)
    expect(errorCode(r) == "drag_too_short", "zero length drag")
    let e13 = base()
    var steps = 0
    e13.onPause = { env in steps += 1; if steps == 4 { env.front = 999 } }
    sink = RecordingSink()
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--steps", "10"], e13, sink)
    expect(r.code == 3, "drag aborted when foreground lost")
    if case .up = sink.events.last! { expect(true, "released") } else { expect(false, "drag must end with a mouse up") }
    expect(sink.events.count < 14, "drag stopped early")
    let e14 = base()
    steps = 0
    e14.onPause = { env in steps += 1; if steps == 5 { env.list = [win(7, 130, 100)] } }
    sink = RecordingSink()
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--steps", "10"], e14, sink)
    expect(errorCode(r) == "window_moved", "window moved during a drag")
    if case .up = sink.events.last! { expect(true, "released after move") } else { expect(false, "must release after move") }
    let e15 = base()
    steps = 0
    e15.onPause = { env in steps += 1; if steps == 5 { env.list = [win(70, pid: 300, owner: "Safari", 100, 100, 800, 600), win(7)] } }
    sink = RecordingSink()
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--steps", "10"], e15, sink)
    expect(errorCode(r) == "point_obscured", "window covered during a drag")
    if case .up = sink.events.last! { expect(true, "released after cover") } else { expect(false, "must release after cover") }
    sink = RecordingSink(); sink.failAfter = 3
    r = invoke(["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--steps", "10"], base(), sink)
    expect(r.code == 5, "event failure exits 5")


    // drag preview: only the helper's own, new, drag-level, same-process window next to the pointer during its active drag
    let dragArgs = ["drag", "--window", "7", "--from-x", "10", "--from-y", "10", "--to-x", "110", "--to-y", "10", "--steps", "10"]
    func isUp(_ e: PointerEvent) -> Bool { if case .up = e { return true } else { return false } }
    func previewEnv(_ preview: @escaping (Int) -> WinInfo?, at pauseNo: Int = 3) -> FakeEnv {
        let e = base()
        var n = 0
        e.onPause = { env in n += 1; if n >= pauseNo, let p = preview(n) { env.list = [p, win(7)] } }
        return e
    }
    func pv(_ id: UInt32 = 200, pid: Int32 = 100, layer: Int = 500, owner: String = "Example", alpha: Double = 1, at: Double = 110, size: Double = 120) -> WinInfo {
        win(id, pid: pid, owner: owner, layer: layer, at - 10, 90, size, 40, alpha: alpha)
    }
    // valid preview appearing after the button went down (here covering the pointer all the way, including the destination)
    sink = RecordingSink()
    r = invoke(dragArgs, previewEnv { n in pv(at: Double(100 + n * 8)) }, sink)
    expect(r.code == 0 && sink.events.last == .up(CGPoint(x: 210, y: 110), clickState: 1, cmd: false, shift: false), "valid drag preview during the own drag is tolerated (exit \(r.code) \(errorCode(r)))")
    let okInfo = r.json["drag_preview"] as? [String: Any]
    expect((okInfo?["id"] as? Int) != nil && (okInfo?["layer"] as? Int) == 500 && (okInfo?["same_process_as_target"] as? Bool) == true, "successful drag reports the exempted window")
    r = invoke(dragArgs, base())
    expect(r.code == 0 && r.json["drag_preview"] is NSNull, "a drag without a preview reports none")
    // the same window already on screen before the drag is not the preview
    let ePre = base(); ePre.list = [pv(at: 90), win(7)]
    r = invoke(dragArgs + ["--dry-run"], ePre)
    expect(errorCode(r) == "point_obscured" && r.sink.events.isEmpty, "pre-existing drag-level window refuses")
    let ePre2 = base(); ePre2.list = [pv(at: 90), win(7)]
    sink = RecordingSink()
    r = invoke(dragArgs, ePre2, sink)
    expect(errorCode(r) == "point_obscured" && sink.events.isEmpty, "pre-existing drag-level window refuses before any input")
    let diag = ((r.json["error"] as? [String: Any])?["details"] as? [String: Any])?["blocking_window"] as? [String: Any]
    expect((diag?["layer"] as? Int) == 500 && (diag?["same_process_as_target"] as? Bool) == true && (diag?["id"] as? Int) == 200, "refusal names the blocking window")
    // lookalikes during the drag: other layer, other process, too big, transparent, far from the pointer, second window
    for (name, w) in [("wrong layer", pv(layer: 501)), ("layer 100", pv(layer: 100)), ("foreign pid", pv(pid: 300, owner: "Notes")),
                      ("foreign overlay owner", pv(pid: 301, owner: "Example Helper")), ("oversized", win(200, layer: 500, 100, 100, 950, 600)),
                      ("transparent-but-visible check", pv(alpha: 0.5))] {
        sink = RecordingSink()
        r = invoke(dragArgs, previewEnv { _ in w }, sink)
        let expectOK = name == "transparent-but-visible check"
        expect(expectOK ? r.code == 0 : (r.code == 4 && (errorCode(r) == "point_obscured" || errorCode(r) == "overlay_visible")), "preview lookalike \(name) -> \(r.code) \(errorCode(r))")
        if !expectOK, case .down = sink.events.last ?? .move(.zero) { expect(false, "must release after \(name)") }
        if !expectOK { expect(sink.events.contains(where: isUp), "released after \(name)") }
    }
    let ePrompt = previewEnv { _ in win(210, pid: 400, owner: "UserNotificationCenter", layer: 500, 300, 100, 200, 100) }
    sink = RecordingSink()
    r = invoke(dragArgs, ePrompt, sink)
    expect(errorCode(r) == "prompt_visible" && sink.events.contains(where: isUp), "prompt appearing during the drag refuses and releases")
    let eTwo = previewEnv { n in nil }
    var twoN = 0
    eTwo.onPause = { env in twoN += 1; if twoN == 3 { env.list = [pv(200, at: 100), win(7)] }; if twoN == 5 { env.list = [pv(201, at: 120), pv(200, at: 100), win(7)] } }
    sink = RecordingSink()
    r = invoke(dragArgs, eTwo, sink)
    expect(errorCode(r) == "drag_preview_ambiguous" && sink.events.contains(where: isUp), "two new drag-level windows refuse as ambiguous")
    let eSwap = base()
    var swapN = 0
    eSwap.onPause = { env in swapN += 1; if swapN == 3 { env.list = [pv(200, at: 100), win(7)] }; if swapN == 5 { env.list = [pv(201, at: 120), win(7)] } }
    sink = RecordingSink()
    r = invoke(dragArgs, eSwap, sink)
    expect(errorCode(r) == "drag_preview_ambiguous", "a different window replacing the accepted preview refuses")
    let swapDetails = (r.json["error"] as? [String: Any])?["details"] as? [String: Any]
    expect(((swapDetails?["accepted_preview"] as? [String: Any])?["id"] as? Int) == 200 && ((swapDetails?["blocking_window"] as? [String: Any])?["id"] as? Int) == 201, "replacement refusal names both windows")
    // preview far from the pointer and covering the target point is not the preview
    let eFar = previewEnv { _ in win(220, layer: 500, 400, 400, 100, 100) }
    expect(invoke(dragArgs, eFar).code == 0, "a drag-level window far from the pointer and not over it does not matter")
    // the exemption never outlives the drag: a click after it is refused again, foreign windows still refuse during it
    let eAfter = base(); eAfter.list = [pv(at: 110), win(7)]
    expect(errorCode(invoke(["click", "--window", "7", "--x", "10", "--y", "10", "--dry-run"], eAfter)) == "point_obscured", "no preview exemption outside a drag")
    let eForeign = previewEnv { _ in win(230, pid: 300, owner: "Safari", layer: 0, 150, 90, 120, 40) }
    r = invoke(dragArgs, eForeign, sink)
    expect(r.code == 4, "foreign window during the drag refuses")
    // dry run sends nothing; hold and interruption during the hold
    r = invoke(dragArgs + ["--dry-run"], base())
    expect(r.code == 0 && (r.json["events_sent"] as? Int) == 0, "drag dry run unchanged")
    let eHold = base()
    var holdN = 0
    eHold.onPause = { env in holdN += 1; if holdN == 13 { env.front = 999 } }  // inside the hover phase (10 steps + settle + hold slices)
    sink = RecordingSink()
    r = invoke(dragArgs + ["--hold-ms", "200"], eHold, sink)
    expect(r.code == 3 && sink.events.last.map(isUp) == true, "interruption during the hover releases the button (exit \(r.code))")
    expect(sink.events.filter { if case .down = $0 { return true } else { return false } }.count == 1, "one press")
    for bad in [["--hold-ms", "2001"], ["--hold-ms", "-1"], ["--hold-ms", "1.5"], ["--hold-ms", "100", "--hold-ms", "5"]] {
        expect(invoke(dragArgs + bad, base()).code == 2, "bad hold \(bad)")
    }

    // context-click: right button or Control-click, one fresh guard, press+release back to back
    sink = RecordingSink()
    r = invoke(["context-click", "--window", "7", "--x", "10", "--y", "20"], base(), sink)
    expect(r.code == 0 && sink.events == [.move(CGPoint(x: 110, y: 120)), .rightDown(CGPoint(x: 110, y: 120)), .rightUp(CGPoint(x: 110, y: 120))], "right-click events")
    sink = RecordingSink()
    r = invoke(["context-click", "--window", "7", "--x", "10", "--y", "20", "--method", "control"], base(), sink)
    expect(r.code == 0 && sink.events == [.move(CGPoint(x: 110, y: 120)), .controlDown(CGPoint(x: 110, y: 120)), .controlUp(CGPoint(x: 110, y: 120))], "control-click events")
    sink = RecordingSink()
    r = invoke(["context-click", "--window", "7", "--x", "10", "--y", "20", "--dry-run"], base(), sink)
    expect(r.code == 0 && sink.events.isEmpty && (r.json["events_sent"] as? Int) == 0, "context-click dry run sends nothing")
    r = invoke(["context-click", "--window", "7", "--x", "10", "--y", "20", "--dry-run"], e2)
    expect(r.code == 0, "context-click dry run needs no permission")
    sink = RecordingSink()
    r = invoke(["context-click", "--window", "7", "--x", "10", "--y", "20"], e2, sink)
    expect(r.code == 3 && sink.events.isEmpty, "context-click blocked without permission")
    for (name, e) in [("not frontmost", e4), ("obscured", e7), ("prompt", e9b), ("overlay", e10), ("pre-existing menu", { let m = base(); m.list = [win(300, layer: 101, 100, 100, 200, 200), win(7)]; return m }())] {
        sink = RecordingSink()
        r = invoke(["context-click", "--window", "7", "--x", "50", "--y", "50"], e, sink)
        expect(r.code >= 3 && sink.events.isEmpty, "context-click \(name) refuses with no events (exit \(r.code))")
    }
    for bad in [["--method", "middle"], ["--method", "right", "--method", "control"], ["--modifier", "cmd"], ["--double"], ["--steps", "5"]] {
        expect(invoke(["context-click", "--window", "7", "--x", "10", "--y", "20"] + bad, base()).code == 2, "context-click bad args \(bad)")
    }
    expect(invoke(["context-click", "--window", "7", "--x", "900", "--y", "20"], base()).code == 2, "context-click out of bounds")
    let eCtxFail = base(); let ctxSink = RecordingSink(); ctxSink.failAfter = 2
    r = invoke(["context-click", "--window", "7", "--x", "10", "--y", "20"], eCtxFail, ctxSink)
    expect(r.code == 5, "context-click event failure exits 5")

    // menu-click: only the target's own menu-level window that is open now, topmost, unmoved
    func menuEnv(_ m: WinInfo? = nil) -> FakeEnv { let e = base(); e.list = [m ?? win(300, layer: 101, 150, 150, 200, 160), win(7)]; return e }
    let menuArgs = ["menu-click", "--window", "7", "--menu-window", "300", "--x", "20", "--y", "30"]
    sink = RecordingSink()
    r = invoke(menuArgs, menuEnv(), sink)
    expect(r.code == 0 && sink.events == [.move(CGPoint(x: 170, y: 180)), .down(CGPoint(x: 170, y: 180), clickState: 1, cmd: false, shift: false), .up(CGPoint(x: 170, y: 180), clickState: 1, cmd: false, shift: false)], "menu click events (exit \(r.code) \(errorCode(r)))")
    sink = RecordingSink()
    r = invoke(menuArgs + ["--dry-run"], menuEnv(), sink)
    expect(r.code == 0 && sink.events.isEmpty && (r.json["events_sent"] as? Int) == 0, "menu-click dry run sends nothing")
    expect(invoke(Array(menuArgs.prefix(5)) + ["--x", "20"], menuEnv()).code == 2, "menu-click needs y")
    expect(invoke(["menu-click", "--window", "7", "--x", "20", "--y", "30"], menuEnv()).code == 2, "menu-click needs --menu-window")
    expect(invoke(["click", "--window", "7", "--menu-window", "300", "--x", "20", "--y", "30"], menuEnv()).code == 2, "--menu-window is menu-click only")
    for (name, m, code) in [("foreign process", win(300, pid: 300, owner: "Safari", layer: 101, 150, 150, 200, 160), "menu_not_target"),
                            ("wrong layer", win(300, layer: 500, 150, 150, 200, 160), "menu_not_target"),
                            ("regular layer", win(300, layer: 0, 150, 150, 200, 160), "menu_not_target"),
                            ("huge", win(300, layer: 101, 150, 150, 800, 1300), "menu_not_target"),
                            ("tiny", win(300, layer: 101, 150, 150, 10, 10), "menu_not_target"),
                            ("away from the target", win(300, layer: 101, 1500, 1500, 200, 160), "menu_not_target"),
                            ("transparent", win(300, layer: 101, 150, 150, 200, 160, alpha: 0), "menu_not_target")] as [(String, WinInfo, String)] {
        sink = RecordingSink()
        r = invoke(menuArgs, menuEnv(m), sink)
        expect(errorCode(r) == code && sink.events.isEmpty, "menu-click \(name) refuses (\(errorCode(r)))")
    }
    sink = RecordingSink()
    r = invoke(["menu-click", "--window", "7", "--menu-window", "301", "--x", "20", "--y", "30"], menuEnv(), sink)
    expect(errorCode(r) == "menu_not_found" && sink.events.isEmpty, "closed menu refuses")
    expect(invoke(["menu-click", "--window", "7", "--menu-window", "300", "--x", "250", "--y", "30"], menuEnv()).code == 2, "menu point outside the menu")
    let eMenuCover = menuEnv(); eMenuCover.list.insert(win(310, pid: 300, owner: "Safari", layer: 0, 160, 160, 100, 100), at: 0)
    sink = RecordingSink()
    r = invoke(menuArgs, eMenuCover, sink)
    expect(r.code == 4 && sink.events.isEmpty, "foreign window over the menu refuses (\(errorCode(r)))")
    let eMenuPrompt = menuEnv(); eMenuPrompt.list.insert(win(311, pid: 400, owner: "SecurityAgent", layer: 200, 150, 150, 100, 100), at: 0)
    expect(errorCode(invoke(menuArgs, eMenuPrompt)) == "prompt_visible", "prompt over the menu refuses")
    let eMenuOwn = menuEnv(); eMenuOwn.list.insert(win(312, layer: 101, 160, 160, 100, 100), at: 0)
    expect(errorCode(invoke(menuArgs, eMenuOwn)) == "point_obscured", "another own window over the menu point refuses")
    let eMenuFront = menuEnv(); eMenuFront.list.insert(win(313, pid: 9, owner: "Notes", layer: 0, 1300, 900, 100, 100), at: 0)
    expect(errorCode(invoke(menuArgs, eMenuFront)) == "target_not_frontmost", "menu click needs the target frontmost per window order")
    let eMenuBg = menuEnv(); eMenuBg.front = 999
    expect(errorCode(invoke(menuArgs, eMenuBg)) == "target_not_frontmost", "menu click needs the target frontmost")
    // menu closes or moves between press and release: released, error
    for (name, change, code) in [("closes", { (env: FakeEnv) in env.list = [win(7)] }, "menu_not_found"),
                                 ("moves", { (env: FakeEnv) in env.list = [win(300, layer: 101, 170, 150, 200, 160), win(7)] }, "window_moved"),
                                 ("target moves", { (env: FakeEnv) in env.list = [win(300, layer: 101, 150, 150, 200, 160), win(7, 130, 100)] }, "window_moved")] as [(String, (FakeEnv) -> Void, String)] {
        let e = menuEnv()
        var np = 0
        e.onPause = { env in np += 1; if np == 2 { change(env) } }
        sink = RecordingSink()
        r = invoke(menuArgs, e, sink)
        expect(errorCode(r) == code && sink.events.last.map(isUp) == true, "menu \(name) during the press releases (\(errorCode(r)))")
    }
    let eMenuNoPerm = menuEnv(); eMenuNoPerm.ax = false
    sink = RecordingSink()
    r = invoke(menuArgs, eMenuNoPerm, sink)
    expect(r.code == 3 && sink.events.isEmpty, "menu-click blocked without permission")
    r = invoke(menuArgs + ["--dry-run"], eMenuNoPerm)
    expect(r.code == 0, "menu-click dry run needs no permission")

    // diagnostics: status lists the target's transient windows and foreign windows over it
    let eDiag = base(); eDiag.list = [pv(200), win(300, layer: 101, 150, 150, 200, 160), win(311, pid: 300, owner: "Safari", layer: 0, 150, 150, 100, 100), win(7)]
    r = invoke(["status"], eDiag)
    let trans = r.json["transient_windows"] as? [[String: Any]] ?? []
    expect(r.code == 0 && trans.count == 2 && trans.contains { ($0["layer"] as? Int) == 500 && ($0["owner"] as? String) == "Example" }, "status lists transient windows with owner and layer")
    expect(((r.json["foreign_windows_over_target"] as? [[String: Any]]) ?? []).count == 1, "status lists foreign windows over the target")
    expect(r.sink.events.isEmpty, "status sends nothing")

    // scroll
    sink = RecordingSink()
    r = invoke(["scroll", "--window", "7", "--x", "50", "--y", "50", "--dy", "-3"], base(), sink)
    expect(r.code == 0 && sink.events == [.move(CGPoint(x: 150, y: 150)), .scroll(CGPoint(x: 150, y: 150), dx: 0, dy: -3)], "scroll events")
    sink = RecordingSink()
    r = invoke(["scroll", "--window", "7", "--x", "50", "--y", "50", "--dy", "3", "--dry-run"], base(), sink)
    expect(r.code == 0 && sink.events.isEmpty, "scroll dry run")

    // status never needs the target
    r = invoke(["status"], base())
    expect(r.code == 0 && ((r.json["windows"] as? [[String: Any]])?.count ?? 0) == 1, "status lists the target windows")

    print("selftest: \(checks - failures)/\(checks) checks passed")
    return failures == 0 ? 0 : 1
}

if CommandLine.arguments.dropFirst().first == "selftest" { exit(selfTest()) }
#endif

let exitCode = run(Array(CommandLine.arguments.dropFirst()), env: SystemEnvironment(), sink: SystemSink()) { print($0) }
exit(exitCode)
