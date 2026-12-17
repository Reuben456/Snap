// Snap: Windows-style window snapping from the menu bar.
// ⌃⌥ + arrow keys snap the frontmost window; dragging a window to a screen edge snaps it too.
import AppKit
import Carbon
import ServiceManagement

// MARK: - Layouts

enum Layout: String, CaseIterable {
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeft, topRight, bottomLeft, bottomRight
    case leftThird, centerThird, rightThird, leftTwoThirds, rightTwoThirds
    case maximize, center

    var title: String {
        switch self {
        case .leftHalf: return "Left Half"
        case .rightHalf: return "Right Half"
        case .topHalf: return "Top Half"
        case .bottomHalf: return "Bottom Half"
        case .topLeft: return "Top Left Quarter"
        case .topRight: return "Top Right Quarter"
        case .bottomLeft: return "Bottom Left Quarter"
        case .bottomRight: return "Bottom Right Quarter"
        case .leftThird: return "Left Third"
        case .centerThird: return "Center Third"
        case .rightThird: return "Right Third"
        case .leftTwoThirds: return "Left Two Thirds"
        case .rightTwoThirds: return "Right Two Thirds"
        case .maximize: return "Maximize"
        case .center: return "Center"
        }
    }

    /// The frame for this layout inside `v` (a display's usable area, top-left origin like the
    /// Accessibility API). Edges are whole points and neighbouring layouts share them exactly.
    func frame(in v: CGRect, current: CGRect) -> CGRect {
        func xs(_ a: CGFloat, _ b: CGFloat) -> (CGFloat, CGFloat) {
            (v.minX + (v.width * a).rounded(), v.minX + (v.width * b).rounded())
        }
        func ys(_ a: CGFloat, _ b: CGFloat) -> (CGFloat, CGFloat) {
            (v.minY + (v.height * a).rounded(), v.minY + (v.height * b).rounded())
        }
        func box(_ x: (CGFloat, CGFloat), _ y: (CGFloat, CGFloat)) -> CGRect {
            CGRect(x: x.0, y: y.0, width: x.1 - x.0, height: y.1 - y.0)
        }
        let all: (CGFloat, CGFloat) = (0, 1)
        switch self {
        case .leftHalf: return box(xs(0, 0.5), ys(all.0, all.1))
        case .rightHalf: return box(xs(0.5, 1), ys(all.0, all.1))
        case .topHalf: return box(xs(all.0, all.1), ys(0, 0.5))
        case .bottomHalf: return box(xs(all.0, all.1), ys(0.5, 1))
        case .topLeft: return box(xs(0, 0.5), ys(0, 0.5))
        case .topRight: return box(xs(0.5, 1), ys(0, 0.5))
        case .bottomLeft: return box(xs(0, 0.5), ys(0.5, 1))
        case .bottomRight: return box(xs(0.5, 1), ys(0.5, 1))
        case .leftThird: return box(xs(0, 1.0 / 3), ys(all.0, all.1))
        case .centerThird: return box(xs(1.0 / 3, 2.0 / 3), ys(all.0, all.1))
        case .rightThird: return box(xs(2.0 / 3, 1), ys(all.0, all.1))
        case .leftTwoThirds: return box(xs(0, 2.0 / 3), ys(all.0, all.1))
        case .rightTwoThirds: return box(xs(1.0 / 3, 1), ys(all.0, all.1))
        case .maximize: return v
        case .center:
            let w = min(current.width, v.width), h = min(current.height, v.height)
            return CGRect(x: (v.midX - w / 2).rounded(), y: (v.midY - h / 2).rounded(), width: w, height: h)
        }
    }

    /// Layouts the arrow keys step through; matched against a window's frame to know where it is.
    static let snapped: [Layout] = [.leftHalf, .rightHalf, .topHalf, .bottomHalf, .topLeft, .topRight,
                                    .bottomLeft, .bottomRight, .leftThird, .centerThird, .rightThird,
                                    .leftTwoThirds, .rightTwoThirds, .maximize]
}

// MARK: - Displays (all rects in top-left-origin global coordinates, as the Accessibility API uses)

struct Display {
    let frame: CGRect     // whole screen
    let visible: CGRect   // minus menu bar and Dock

    static func all() -> [Display] {
        let screens = NSScreen.screens
        guard let primaryHeight = screens.first?.frame.height else { return [] }
        return screens.map {
            Display(frame: flip($0.frame, primaryHeight), visible: flip($0.visibleFrame, primaryHeight))
        }
    }

    /// Converts between AppKit's bottom-left origin and the top-left origin (it is its own inverse).
    static func flip(_ r: CGRect, _ primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// The display showing most of `r`.
    static func containing(_ r: CGRect, in displays: [Display]) -> Display? {
        let best = displays.max { area($0.frame.intersection(r)) < area($1.frame.intersection(r)) }
        if let b = best, area(b.frame.intersection(r)) > 0 { return b }
        return displays.first { $0.frame.contains(CGPoint(x: r.midX, y: r.midY)) } ?? displays.first
    }

    private static func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }

    enum Direction { case left, right }

    /// The nearest display to the left or right of `from`, or nil when there is none.
    static func neighbour(of from: Display, _ dir: Direction, in displays: [Display]) -> Display? {
        displays.filter {
            dir == .left ? $0.frame.midX < from.frame.midX - 1 : $0.frame.midX > from.frame.midX + 1
        }.min {
            hypot($0.frame.midX - from.frame.midX, $0.frame.midY - from.frame.midY)
                < hypot($1.frame.midX - from.frame.midX, $1.frame.midY - from.frame.midY)
        }
    }

    /// The next display in left-to-right order, wrapping around.
    static func cycle(from: Display, _ dir: Direction, in displays: [Display]) -> Display? {
        guard displays.count > 1 else { return nil }
        let sorted = displays.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
        guard let i = sorted.firstIndex(where: { $0.frame == from.frame }) else { return nil }
        return sorted[(i + (dir == .right ? 1 : sorted.count - 1)) % sorted.count]
    }
}

// MARK: - Windows via the Accessibility API

struct Window {
    let element: AXUIElement

    static func focused() -> Window? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        return focused(pid: app.processIdentifier)
    }

    static func focused(pid: pid_t) -> Window? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var value: CFTypeRef?
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if AXUIElementCopyAttributeValue(app, attr as CFString, &value) == .success, let v = value {
                return Window(element: v as! AXUIElement)
            }
        }
        return nil
    }

    /// The window under a point (top-left coordinates), if any.
    static func at(_ p: CGPoint) -> Window? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &hit) == .success,
              let el = hit else { return nil }
        if attribute(el, kAXRoleAttribute) as? String == kAXWindowRole { return Window(element: el) }
        if let w = attribute(el, kAXWindowAttribute) { return Window(element: w as! AXUIElement) }
        return nil
    }

    private static func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    var pid: pid_t { var p: pid_t = 0; AXUIElementGetPid(element, &p); return p }

    var isStandard: Bool {
        Window.attribute(element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
    }
    var isFullScreen: Bool { Window.attribute(element, "AXFullScreen") as? Bool ?? false }

    var frame: CGRect? {
        guard let p = Window.attribute(element, kAXPositionAttribute),
              let s = Window.attribute(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    func setPosition(_ p: CGPoint) {
        var p = p
        AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
    }
    func setSize(_ s: CGSize) {
        var s = s
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
    }

    /// Moves and resizes the window, keeping it inside `bounds` if the app refuses the size.
    /// Returns the frame the window actually ended up with.
    @discardableResult
    func setFrame(_ r: CGRect, within bounds: CGRect) -> CGRect {
        // Apps with "enhanced user interface" on (set by VoiceOver and some tools) animate every
        // change and fight back, so switch it off while moving.
        let app = AXUIElementCreateApplication(pid)
        let enhanced = Window.attribute(app, "AXEnhancedUserInterface") as? Bool ?? false
        if enhanced { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        defer { if enhanced { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) } }

        // Size first so a big window fits where it is going, move, then size again in case the
        // first resize was clipped by the old display.
        setSize(r.size)
        setPosition(r.origin)
        setSize(r.size)
        guard var actual = frame else { return r }
        // Windows with a minimum size or size steps (Terminal) end up bigger or smaller than asked:
        // keep them on screen and against the edge they were meant to touch.
        var x = actual.minX, y = actual.minY
        if actual.maxX > bounds.maxX { x = max(bounds.minX, bounds.maxX - actual.width) }
        if actual.maxY > bounds.maxY { y = max(bounds.minY, bounds.maxY - actual.height) }
        if abs(r.maxX - bounds.maxX) < 2 && r.minX > bounds.minX + 2 { x = max(bounds.minX, bounds.maxX - actual.width) }
        if abs(r.maxY - bounds.maxY) < 2 && r.minY > bounds.minY + 2 { y = max(bounds.minY, bounds.maxY - actual.height) }
        if x != actual.minX || y != actual.minY {
            setPosition(CGPoint(x: x, y: y))
            actual = frame ?? actual
        }
        return actual
    }

    func minimize() {
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    }
}

// MARK: - Snapping

enum Action: Equatable {
    case arrowLeft, arrowRight, arrowUp, arrowDown
    case layout(Layout)
    case restore, maximizeToggle, nextDisplay, previousDisplay
}

/// What Snap remembers about a window it has placed.
struct Placement {
    let element: AXUIElement
    var restore: CGRect     // where the window was before Snap first moved it
    var layout: Layout?
    var applied: CGRect     // the frame it ended up with
}

func near(_ a: CGRect, _ b: CGRect, _ tolerance: CGFloat) -> Bool {
    abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
        && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
}

final class Snapper {
    static let shared = Snapper()
    private var placements: [Placement] = []

    func placement(of w: Window) -> Placement? {
        placements.first { CFEqual($0.element, w.element) }
    }
    func forget(_ w: Window) { placements.removeAll { CFEqual($0.element, w.element) } }

    /// The layout a window is in now: the one Snap put it in if it hasn't moved since, else any
    /// layout its frame matches closely.
    func currentLayout(of frame: CGRect, on d: Display, placement: Placement?) -> Layout? {
        if let p = placement, near(p.applied, frame, 2), let l = p.layout { return l }
        return Layout.snapped.first { near($0.frame(in: d.visible, current: frame), frame, 12) }
    }

    func perform(_ action: Action, on w: Window? = Window.focused()) {
        guard let w, let frame = w.frame, !w.isFullScreen else { NSSound.beep(); return }
        let displays = Display.all()
        guard let d = Display.containing(frame, in: displays) else { return }
        let p = placement(of: w)
        let current = currentLayout(of: frame, on: d, placement: p)

        // Windows-style arrow grammar: each press moves one step from where the window is now.
        switch action {
        case .arrowLeft, .arrowRight:
            let left = action == .arrowLeft
            switch (current, left) {
            case (.rightHalf, true), (.leftHalf, false):
                restore(w, frame: frame, on: d, placement: p)
            case (.topRight, true): place(w, .topLeft, on: d, from: frame)
            case (.bottomRight, true): place(w, .bottomLeft, on: d, from: frame)
            case (.topLeft, false): place(w, .topRight, on: d, from: frame)
            case (.bottomLeft, false): place(w, .bottomRight, on: d, from: frame)
            case (.leftHalf, true), (.topLeft, true), (.bottomLeft, true),
                 (.rightHalf, false), (.topRight, false), (.bottomRight, false):
                // Already against this edge: carry on to the next display, landing on its far side.
                guard let next = Display.neighbour(of: d, left ? .left : .right, in: displays) else { return }
                let mirrored: [Layout: Layout] = [.leftHalf: .rightHalf, .rightHalf: .leftHalf,
                                                  .topLeft: .topRight, .topRight: .topLeft,
                                                  .bottomLeft: .bottomRight, .bottomRight: .bottomLeft]
                place(w, mirrored[current!]!, on: next, from: frame)
            default:
                place(w, left ? .leftHalf : .rightHalf, on: d, from: frame)
            }
        case .arrowUp:
            switch current {
            case .leftHalf?: place(w, .topLeft, on: d, from: frame)
            case .rightHalf?: place(w, .topRight, on: d, from: frame)
            case .bottomLeft?: place(w, .leftHalf, on: d, from: frame)
            case .bottomRight?: place(w, .rightHalf, on: d, from: frame)
            case .topLeft?, .topRight?, .maximize?: return
            default: place(w, .maximize, on: d, from: frame)
            }
        case .arrowDown:
            switch current {
            case .leftHalf?: place(w, .bottomLeft, on: d, from: frame)
            case .rightHalf?: place(w, .bottomRight, on: d, from: frame)
            case .topLeft?: place(w, .leftHalf, on: d, from: frame)
            case .topRight?: place(w, .rightHalf, on: d, from: frame)
            case .bottomLeft?, .bottomRight?: return
            case nil: w.minimize()   // a free-floating window gets minimized, as on Windows
            default: restore(w, frame: frame, on: d, placement: p)
            }
        case .layout(let l):
            place(w, l, on: d, from: frame)
        case .maximizeToggle:
            if current == .maximize { restore(w, frame: frame, on: d, placement: p) }
            else { place(w, .maximize, on: d, from: frame) }
        case .restore:
            restore(w, frame: frame, on: d, placement: p)
        case .nextDisplay, .previousDisplay:
            guard let next = Display.cycle(from: d, action == .nextDisplay ? .right : .left, in: displays) else {
                NSSound.beep(); return
            }
            if let l = current {
                place(w, l, on: next, from: frame)
            } else {
                // Keep the window's relative position and size on the new display.
                let v = d.visible, n = next.visible
                let sx = n.width / v.width, sy = n.height / v.height
                let r = CGRect(x: n.minX + (frame.minX - v.minX) * sx, y: n.minY + (frame.minY - v.minY) * sy,
                               width: min(frame.width, n.width), height: min(frame.height, n.height))
                let applied = w.setFrame(r.integral, within: n)
                remember(w, restore: frame, layout: nil, applied: applied, keepRestore: false)
            }
        }
    }

    /// Puts `w` into layout `l` on display `d`, remembering where it came from.
    func place(_ w: Window, _ l: Layout, on d: Display, from frame: CGRect, restoreFrame: CGRect? = nil) {
        let target = l.frame(in: d.visible, current: frame)
        let applied = w.setFrame(target, within: d.visible)
        remember(w, restore: restoreFrame ?? frame, layout: l == .center ? nil : l, applied: applied, keepRestore: true)
    }

    private func remember(_ w: Window, restore: CGRect, layout: Layout?, applied: CGRect, keepRestore: Bool) {
        if let i = placements.firstIndex(where: { CFEqual($0.element, w.element) }) {
            // Keep the original "restore" frame while the window stays where Snap put it; if the
            // user moved it by hand since, where they left it is the new frame to return to.
            let untouched = near(placements[i].applied, restore, 2)
            if !(keepRestore && untouched) { placements[i].restore = restore }
            placements[i].layout = layout
            placements[i].applied = applied
        } else {
            placements.append(Placement(element: w.element, restore: restore, layout: layout, applied: applied))
            if placements.count > 200 { placements.removeFirst(placements.count - 200) }
        }
    }

    /// Returns a snapped window to its size from before it was snapped, centred where it is now;
    /// a window Snap never moved gets a comfortable centred size instead.
    private func restore(_ w: Window, frame: CGRect, on d: Display, placement p: Placement?) {
        let v = d.visible
        var size: CGSize
        if let saved = p?.restore, !Layout.snapped.contains(where: { near($0.frame(in: v, current: saved), saved, 12) }) {
            // On the display it came from it goes back exactly; elsewhere it keeps its size, centred.
            if v.contains(saved) {
                w.setFrame(saved, within: v)
                forget(w)
                return
            }
            size = saved.size
        } else {
            size = CGSize(width: (v.width * 0.6).rounded(), height: (v.height * 0.7).rounded())
        }
        size = CGSize(width: min(size.width, v.width), height: min(size.height, v.height))
        let r = CGRect(x: (v.midX - size.width / 2).rounded(), y: (v.midY - size.height / 2).rounded(),
                       width: size.width, height: size.height)
        w.setFrame(r, within: v)
        forget(w)
    }
}

// MARK: - Drag to a screen edge

final class Overlay {
    private let window: NSWindow
    private(set) var shown: CGRect?

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 12
        box.layer?.borderWidth = 2
        window.contentView = box
    }

    /// Shows the preview over `r` (top-left coordinates).
    func show(_ r: CGRect) {
        guard r != shown, let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        let ns = Display.flip(r, primaryHeight).insetBy(dx: 6, dy: 6)
        let accent = NSColor.controlAccentColor
        window.contentView?.layer?.backgroundColor = accent.withAlphaComponent(0.22).cgColor
        window.contentView?.layer?.borderColor = accent.withAlphaComponent(0.75).cgColor
        if shown == nil {
            // Grow out of the cursor so the preview's appearance reads as "this is where it goes".
            let m = NSEvent.mouseLocation
            window.setFrame(NSRect(x: m.x - 20, y: m.y - 20, width: 40, height: 40), display: false)
            window.alphaValue = 0
            window.orderFrontRegardless()
        }
        shown = r
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            window.animator().setFrame(ns, display: true)
            window.animator().alphaValue = 1
        }
    }

    func hide() {
        guard shown != nil else { return }
        shown = nil
        window.orderOut(nil)
    }
}

final class DragSnapper {
    private enum State {
        case idle
        case pressed(at: CGPoint)
        case watching(Window, start: CGRect, at: CGPoint, checks: Int)
        case moving(Window, start: CGRect, target: (Layout, Display)?)
        case ignoring
    }
    private var state = State.idle
    private var monitors: [Any] = []
    private let overlay = Overlay()

    var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            monitors.forEach(NSEvent.removeMonitor)
            monitors = []
            state = .idle
            overlay.hide()
            guard enabled else { return }
            monitors = [
                NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in self?.down() },
                NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in self?.dragged() },
                NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in self?.up() },
            ].compactMap { $0 }
        }
    }

    private func mouse() -> CGPoint {
        let m = NSEvent.mouseLocation
        return CGPoint(x: m.x, y: (NSScreen.screens.first?.frame.height ?? 0) - m.y)
    }

    private func down() { state = .pressed(at: mouse()) }

    private func dragged() {
        let m = mouse()
        switch state {
        case .pressed(let at):
            guard hypot(m.x - at.x, m.y - at.y) > 3 else { return }
            guard let w = Window.at(at), w.isStandard, let f = w.frame, !w.isFullScreen,
                  f.contains(at) else { state = .ignoring; return }
            state = .watching(w, start: f, at: at, checks: 0)
        case .watching(let w, let start, let at, let checks):
            // It's a window drag once the window moves without changing size.
            guard let f = w.frame else { state = .ignoring; return }
            if f.size != start.size { state = .ignoring; return }
            if f.origin == start.origin {
                state = checks > 30 ? .ignoring : .watching(w, start: start, at: at, checks: checks + 1)
                return
            }
            state = .moving(w, start: unsnap(w, start: start, grabbedAt: at, now: f), target: nil)
            update(m)
        case .moving:
            update(m)
        case .idle, .ignoring:
            return
        }
    }

    /// Dragging a snapped window away returns it to its earlier size under the cursor, as on Windows.
    /// Returns the frame to treat as the window's own from here on.
    private func unsnap(_ w: Window, start: CGRect, grabbedAt at: CGPoint, now: CGRect) -> CGRect {
        guard let p = Snapper.shared.placement(of: w), p.layout != nil, near(p.applied, start, 2),
              p.restore.size != start.size else { return start }
        let size = p.restore.size
        let fraction = (at.x - start.minX) / max(start.width, 1)
        let m = mouse()
        let x = (m.x - size.width * fraction).rounded()
        let y = now.minY
        w.setSize(size)
        w.setPosition(CGPoint(x: x, y: y))
        Snapper.shared.forget(w)
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func update(_ m: CGPoint) {
        guard case .moving(let w, let start, _) = state else { return }
        let target = zone(at: m)
        state = .moving(w, start: start, target: target)
        if let (l, d) = target {
            overlay.show(l.frame(in: d.visible, current: start))
        } else {
            overlay.hide()
        }
    }

    /// The layout for a cursor at a screen edge: sides snap halves, the top maximizes, corners quarters.
    private func zone(at m: CGPoint) -> (Layout, Display)? {
        guard let d = Display.all().first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(m) }) else { return nil }
        let f = d.frame, corner: CGFloat = 80
        let atLeft = m.x <= f.minX + 2, atRight = m.x >= f.maxX - 3
        let atTop = m.y <= f.minY + 2
        let nearTop = m.y < f.minY + corner, nearBottom = m.y > f.maxY - corner
        if atLeft { return (nearTop ? .topLeft : nearBottom ? .bottomLeft : .leftHalf, d) }
        if atRight { return (nearTop ? .topRight : nearBottom ? .bottomRight : .rightHalf, d) }
        if atTop {
            if m.x < f.minX + corner { return (.topLeft, d) }
            if m.x > f.maxX - corner { return (.topRight, d) }
            return (.maximize, d)
        }
        return nil
    }

    private func up() {
        defer { state = .idle; overlay.hide() }
        guard case .moving(let w, let start, let target?) = state, let frame = w.frame else { return }
        // Let the window server finish the drag before resizing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            Snapper.shared.place(w, target.0, on: target.1, from: frame, restoreFrame: CGRect(origin: frame.origin, size: start.size))
        }
    }
}

// MARK: - Hotkeys and menu

struct Shortcut {
    let action: Action
    let title: String
    let keyCode: Int
    let shift: Bool
    let menuKey: String   // key equivalent shown in the menu

    static func arrow(_ c: Int) -> String { String(Character(UnicodeScalar(c)!)) }

    static let main: [Shortcut] = [
        Shortcut(action: .arrowLeft, title: "Snap Left", keyCode: kVK_LeftArrow, shift: false, menuKey: arrow(NSLeftArrowFunctionKey)),
        Shortcut(action: .arrowRight, title: "Snap Right", keyCode: kVK_RightArrow, shift: false, menuKey: arrow(NSRightArrowFunctionKey)),
        Shortcut(action: .arrowUp, title: "Maximize", keyCode: kVK_UpArrow, shift: false, menuKey: arrow(NSUpArrowFunctionKey)),
        Shortcut(action: .arrowDown, title: "Restore / Minimize", keyCode: kVK_DownArrow, shift: false, menuKey: arrow(NSDownArrowFunctionKey)),
        Shortcut(action: .layout(.center), title: "Center", keyCode: kVK_ANSI_C, shift: false, menuKey: "c"),
    ]
    static let more: [Shortcut] = [
        Shortcut(action: .layout(.topHalf), title: "Top Half", keyCode: kVK_UpArrow, shift: true, menuKey: arrow(NSUpArrowFunctionKey)),
        Shortcut(action: .layout(.bottomHalf), title: "Bottom Half", keyCode: kVK_DownArrow, shift: true, menuKey: arrow(NSDownArrowFunctionKey)),
        Shortcut(action: .layout(.leftThird), title: "Left Third", keyCode: kVK_ANSI_1, shift: false, menuKey: "1"),
        Shortcut(action: .layout(.centerThird), title: "Center Third", keyCode: kVK_ANSI_2, shift: false, menuKey: "2"),
        Shortcut(action: .layout(.rightThird), title: "Right Third", keyCode: kVK_ANSI_3, shift: false, menuKey: "3"),
        Shortcut(action: .layout(.leftTwoThirds), title: "Left Two Thirds", keyCode: kVK_ANSI_4, shift: false, menuKey: "4"),
        Shortcut(action: .layout(.rightTwoThirds), title: "Right Two Thirds", keyCode: kVK_ANSI_5, shift: false, menuKey: "5"),
        Shortcut(action: .maximizeToggle, title: "Maximize / Restore", keyCode: kVK_Return, shift: false, menuKey: "\r"),
        Shortcut(action: .previousDisplay, title: "Move to Previous Display", keyCode: kVK_LeftArrow, shift: true, menuKey: arrow(NSLeftArrowFunctionKey)),
        Shortcut(action: .nextDisplay, title: "Move to Next Display", keyCode: kVK_RightArrow, shift: true, menuKey: arrow(NSRightArrowFunctionKey)),
    ]
    static let all = main + more
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static var shared: AppDelegate!
    private var statusItem: NSStatusItem!
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var failedShortcuts: [String] = []
    private let drag = DragSnapper()
    private var warnedAboutAccess = false

    /// macOS 15+ has its own edge-drag tiling; two previews at once would be confusing, so Snap's
    /// is off by default while the system one is on.
    private var systemEdgeTiling: Bool {
        UserDefaults(suiteName: "com.apple.WindowManager")?.object(forKey: "EnableTilingByEdgeDrag") as? Bool ?? false
    }
    private var dragEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "dragToEdges") as? Bool ?? !systemEdgeTiling }
        set { UserDefaults.standard.set(newValue, forKey: "dragToEdges"); drag.enabled = newValue }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        AppDelegate.shared = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: "Snap")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        registerHotKeys()
        drag.enabled = dragEnabled
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
    }

    // Rebuilt each time it opens so toggles and the permission line stay current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !AXIsProcessTrusted() {
            menu.addItem(NSMenuItem(title: "⚠︎ Grant Accessibility Access…", action: #selector(openAccessibility), keyEquivalent: ""))
            menu.addItem(.separator())
        }
        Shortcut.main.forEach { menu.addItem(item(for: $0)) }

        let more = NSMenu()
        Shortcut.more.forEach { more.addItem(item(for: $0)) }
        more.addItem(.separator())
        for (l, keys) in [(Layout.topLeft, "← then ↑"), (.topRight, "→ then ↑"),
                          (.bottomLeft, "← then ↓"), (.bottomRight, "→ then ↓")] {
            let i = NSMenuItem(title: "\(l.title)    ⌃⌥\(keys)", action: #selector(runLayout(_:)), keyEquivalent: "")
            i.representedObject = l.rawValue
            more.addItem(i)
        }
        more.items.forEach { $0.target = self }
        let moreItem = NSMenuItem(title: "More Layouts", action: nil, keyEquivalent: "")
        moreItem.submenu = more
        menu.addItem(moreItem)

        menu.addItem(.separator())
        let tip = NSMenuItem(title: "Press an arrow again to keep going, like on Windows", action: nil, keyEquivalent: "")
        tip.isEnabled = false
        menu.addItem(tip)
        if !failedShortcuts.isEmpty {
            let taken = NSMenuItem(title: "In use by another app: \(failedShortcuts.joined(separator: ", "))", action: nil, keyEquivalent: "")
            taken.isEnabled = false
            menu.addItem(taken)
        }
        menu.addItem(.separator())

        let dragItem = NSMenuItem(title: "Snap by Dragging to Screen Edges", action: #selector(toggleDrag), keyEquivalent: "")
        dragItem.state = dragEnabled ? .on : .off
        menu.addItem(dragItem)
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Snap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.items.forEach { if $0.action != #selector(NSApplication.terminate(_:)) && $0.action != nil { $0.target = self } }
    }

    private func item(for s: Shortcut) -> NSMenuItem {
        let i = NSMenuItem(title: s.title, action: #selector(runShortcut(_:)), keyEquivalent: s.menuKey)
        i.keyEquivalentModifierMask = s.shift ? [.control, .option, .shift] : [.control, .option]
        i.representedObject = Shortcut.all.firstIndex { $0.title == s.title }
        i.target = self
        return i
    }

    @objc private func runShortcut(_ sender: NSMenuItem) {
        guard let i = sender.representedObject as? Int else { return }
        run(Shortcut.all[i].action)
    }
    @objc private func runLayout(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let l = Layout(rawValue: raw) else { return }
        run(.layout(l))
    }
    private func run(_ action: Action) {
        // Let the menu close first; the other app stays frontmost throughout.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.hotKey(action) }
    }

    @objc private func toggleDrag() {
        dragEnabled.toggle()
        if dragEnabled && systemEdgeTiling {
            let alert = NSAlert()
            alert.messageText = "Turn off macOS’s own edge tiling?"
            alert.informativeText = "macOS also tiles windows dragged to screen edges, so both previews would appear. Turn off “Drag windows to screen edges to tile” in Desktop & Dock settings to use Snap’s instead."
            alert.addButton(withTitle: "Open Desktop & Dock")
            alert.addButton(withTitle: "Not Now")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension")!)
            }
        }
    }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let i = Int(id.id)
            if i < Shortcut.all.count {
                DispatchQueue.main.async { AppDelegate.shared.hotKey(Shortcut.all[i].action) }
            }
            return noErr
        }, 1, &spec, nil, nil)
        for (i, s) in Shortcut.all.enumerated() {
            var ref: EventHotKeyRef?
            let mods = UInt32(controlKey | optionKey | (s.shift ? shiftKey : 0))
            let id = EventHotKeyID(signature: OSType(0x534E_4150), id: UInt32(i))   // 'SNAP'
            if RegisterEventHotKey(UInt32(s.keyCode), mods, id, GetApplicationEventTarget(), 0, &ref) == noErr {
                hotKeyRefs.append(ref)
            } else {
                failedShortcuts.append(s.title)
                NSLog("Snap: shortcut %@ is taken", s.title)
            }
        }
    }

    func hotKey(_ action: Action) {
        guard AXIsProcessTrusted() else {
            NSSound.beep()
            if !warnedAboutAccess {
                warnedAboutAccess = true
                let alert = NSAlert()
                alert.messageText = "Snap needs Accessibility access"
                alert.informativeText = "Turn on Snap in System Settings › Privacy & Security › Accessibility, then try again."
                alert.addButton(withTitle: "Open Settings")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn { openAccessibility() }
            }
            return
        }
        Snapper.shared.perform(action)
    }
}

// MARK: - Self-test

/// `Snap --selftest` checks the layout maths on made-up display arrangements;
/// `Snap --selftest <bundle id>` also snaps that app's front window through every layout and
/// arrow sequence on the real screens, then puts it back.
func selfTest(liveBundle: String?) -> Int32 {
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        print(ok ? "  ok   \(what)" : "  FAIL \(what)")
        if !ok { failures += 1 }
    }

    print("layout maths")
    let v = CGRect(x: 0, y: 25, width: 1511, height: 875)   // odd width, menu bar at top
    for l in Layout.snapped { check(v.contains(l.frame(in: v, current: .zero)), "\(l) inside visible area") }
    let l = Layout.leftHalf.frame(in: v, current: .zero), r = Layout.rightHalf.frame(in: v, current: .zero)
    check(l.maxX == r.minX && l.width + r.width == v.width, "halves share an edge and fill the width")
    let t = Layout.leftThird.frame(in: v, current: .zero), c = Layout.centerThird.frame(in: v, current: .zero),
        rt = Layout.rightThird.frame(in: v, current: .zero)
    check(t.maxX == c.minX && c.maxX == rt.minX && rt.maxX == v.maxX, "thirds tile exactly")
    check(Layout.bottomRight.frame(in: v, current: .zero).maxY == v.maxY, "bottom quarter reaches the Dock")

    print("display arrangements")
    // Main 1512x982 (menu bar 33, Dock 70 at bottom); external 2560x1440 to the left, raised by 200.
    let primaryHeight: CGFloat = 982
    let mainNS = CGRect(x: 0, y: 0, width: 1512, height: 982), mainVisNS = CGRect(x: 0, y: 70, width: 1512, height: 879)
    let extNS = CGRect(x: -2560, y: -258, width: 2560, height: 1440), extVisNS = CGRect(x: -2560, y: -258, width: 2560, height: 1415)
    let main = Display(frame: Display.flip(mainNS, primaryHeight), visible: Display.flip(mainVisNS, primaryHeight))
    let ext = Display(frame: Display.flip(extNS, primaryHeight), visible: Display.flip(extVisNS, primaryHeight))
    check(main.visible.minY == 33 && main.visible.maxY == 912, "main visible area is below the menu bar and above the Dock")
    check(ext.frame.minY == -200 && ext.frame.maxY == 1240, "external display flipped to top-left coordinates")
    let displays = [main, ext]
    let onExt = CGRect(x: -2000, y: 100, width: 800, height: 600)
    check(Display.containing(onExt, in: displays)?.frame == ext.frame, "window on external is found there")
    let straddling = CGRect(x: -300, y: 100, width: 800, height: 600)
    check(Display.containing(straddling, in: displays)?.frame == main.frame, "straddling window belongs to the display with more of it")
    check(Display.neighbour(of: main, .left, in: displays)?.frame == ext.frame, "display left of main is the external")
    check(Display.neighbour(of: main, .right, in: displays) == nil, "nothing right of main")
    check(Display.cycle(from: ext, .right, in: displays)?.frame == main.frame, "next display wraps around")
    let extRight = Layout.rightHalf.frame(in: ext.visible, current: .zero)
    check(extRight.maxX == 0 && extRight.minY == ext.visible.minY, "right half of external ends at main's left edge")

    guard let bundle = liveBundle else { return failures == 0 ? 0 : 1 }
    guard AXIsProcessTrusted() else { print("not trusted for Accessibility"); return 1 }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first,
          let w = Window.focused(pid: app.processIdentifier), let original = w.frame else {
        print("no window for \(bundle)"); return 1
    }
    let all = Display.all()
    guard let d = Display.containing(original, in: all) else { return 1 }
    print("live: \(bundle) on display \(d.frame), visible \(d.visible)")
    let s = Snapper.shared
    func expect(_ l: Layout, _ what: String, on disp: Display? = nil) {
        let target = l.frame(in: (disp ?? d).visible, current: original)
        let got = w.frame ?? .zero
        // Apps with size steps (Terminal's character grid) land slightly short of the target,
        // but must stay inside it, touching the edges it touches.
        let inside = target.insetBy(dx: -1, dy: -1).contains(got)
        let edges = (abs(got.minX - target.minX) <= 1 || abs(got.maxX - target.maxX) <= 1)
            && (abs(got.minY - target.minY) <= 1 || abs(got.maxY - target.maxY) <= 1)
        let ok = near(got, target, 2) || (inside && edges && target.width - got.width < 20 && target.height - got.height < 20)
        check(ok, "\(what) → \(l) \(ok ? "" : "wanted \(target) got \(got)")")
    }
    for l in Layout.snapped {
        s.perform(.layout(l), on: w)
        expect(l, "layout")
    }
    s.perform(.restore, on: w)
    check(near(w.frame ?? .zero, original, 2), "restore returns to the original frame \(w.frame ?? .zero)")

    s.perform(.arrowLeft, on: w); expect(.leftHalf, "←")
    s.perform(.arrowUp, on: w); expect(.topLeft, "← ↑")
    s.perform(.arrowDown, on: w); expect(.leftHalf, "← ↑ ↓")
    s.perform(.arrowDown, on: w); expect(.bottomLeft, "← ↑ ↓ ↓")
    s.perform(.arrowRight, on: w); expect(.bottomRight, "… →")
    s.perform(.arrowUp, on: w); expect(.rightHalf, "… → ↑")
    s.perform(.arrowLeft, on: w)
    check(near(w.frame ?? .zero, original, 2), "right half then ← restores the original frame")
    s.perform(.arrowUp, on: w); expect(.maximize, "↑")
    s.perform(.arrowDown, on: w)
    check(near(w.frame ?? .zero, original, 2), "maximized then ↓ restores")
    s.perform(.maximizeToggle, on: w); expect(.maximize, "↩")
    s.perform(.maximizeToggle, on: w)
    check(near(w.frame ?? .zero, original, 2), "↩ twice restores")
    s.perform(.layout(.center), on: w)
    let cf = w.frame ?? .zero
    check(abs(cf.midX - d.visible.midX) <= 1 && abs(cf.midY - d.visible.midY) <= 1 && cf.size == original.size, "center keeps size \(cf)")
    if all.count > 1 {
        s.perform(.layout(.leftHalf), on: w)
        s.perform(.nextDisplay, on: w)
        let nd = Display.containing(w.frame ?? .zero, in: all)!
        check(nd.frame != d.frame, "moved to another display")
        expect(.leftHalf, "next display keeps layout", on: nd)
        s.perform(.previousDisplay, on: w)
        expect(.leftHalf, "and back")
    } else {
        print("  (one display connected: skipping live multi-display moves)")
    }
    w.setFrame(original, within: d.visible)
    print(failures == 0 ? "all passed" : "\(failures) failed")
    return failures == 0 ? 0 : 1
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--selftest") {
    _ = NSApplication.shared
    exit(selfTest(liveBundle: i + 1 < args.count ? args[i + 1] : nil))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
