import XCTest
import SwiftUI
import UIKit

/// The live UIKit accessibility tree of a hosted SwiftUI view, read in the unit-test host: what VoiceOver would
/// walk, in its order. SwiftUI builds its accessibility nodes only once an assistive client asks, so `enable()`
/// turns on the same automation switch XCUITest uses (test code only; the app never calls it).
@MainActor
enum LiveAccessibility {
    /// Render the requested fixture even if an interrupted test left a DEBUG launch request in defaults.
    /// Restore the caller's values after the render rather than leaking another fixture's destination.
    static func suspendSampleLaunchRequests() -> () -> Void {
        let defaults = UserDefaults.standard
        let keys = ["RecapSampleOpen", "RecapSampleOpenDay", "RecapSampleSearch", "RecapSampleSearchOpen"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        for key in keys { defaults.removeObject(forKey: key) }
        return {
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
    }

    /// Shows the split views' sidebar for the render, as on a fresh install. The sidebar's shown/hidden choice is one
    /// device preference (`ToggleOnlySplitView`), so a test that hid it and failed before showing it again would
    /// otherwise leave every later unfolded render with only the detail column and a Show Sidebar button.
    /// Returns a closure that puts the caller's value back.
    static func showSidebar() -> () -> Void {
        let defaults = UserDefaults.standard
        let key = "recaps.sidebarShown"
        let saved = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        return {
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }

    /// Render-test geometry for `JSONSerialization` uses null for non-finite numbers. On iOS 27.3 some elements return
    /// `CGRect.null` (infinite origin) as their accessibility frame. Non-finite numbers trigger an Objective-C exception
    /// that Swift `try` cannot catch. Assertions still read the real frames.
    nonisolated static func jsonSafe(_ value: Any) -> Any {
        switch value {
        case let number as CGFloat: return number.isFinite ? number as Any : NSNull() as Any
        case let number as Double: return number.isFinite ? number as Any : NSNull() as Any
        case let number as Float: return number.isFinite ? number as Any : NSNull() as Any
        case let dictionary as [String: Any]: return dictionary.mapValues { jsonSafe($0) }
        case let array as [Any]: return array.map { jsonSafe($0) }
        case let number as NSNumber: return number.doubleValue.isFinite ? number as Any : NSNull() as Any
        default: return value
        }
    }

    /// For failure messages about a presentation or push that did not show: the app and scene state, every window of
    /// the scene (class, level, hidden, key) and each root's presented-controller chain. Information only.
    static func sceneDiagnostics(_ view: UIView) -> String {
        func states(_ state: UIScene.ActivationState) -> String {
            switch state {
            case .foregroundActive: return "foregroundActive"
            case .foregroundInactive: return "foregroundInactive"
            case .background: return "background"
            case .unattached: return "unattached"
            @unknown default: return "unknown(\(state.rawValue))"
            }
        }
        let app: String
        switch UIApplication.shared.applicationState {
        case .active: app = "active"
        case .inactive: app = "inactive"
        case .background: app = "background"
        @unknown default: app = "unknown"
        }
        var lines = ["app=\(app) scenes=\(UIApplication.shared.connectedScenes.count)"]
        for scene in UIApplication.shared.connectedScenes {
            let mine = scene === view.window?.windowScene ? " (host's)" : ""
            lines.append("scene \(type(of: scene))\(mine) activation=\(states(scene.activationState))")
            for window in (scene as? UIWindowScene)?.windows ?? [] {
                var chain: [String] = []
                var next = window.rootViewController?.presentedViewController
                while let controller = next { chain.append("\(type(of: controller))"); next = controller.presentedViewController }
                let host = window === view.window ? " host" : ""
                lines.append("  window \(type(of: window))\(host) level=\(window.windowLevel.rawValue) hidden=\(window.isHidden) key=\(window.isKeyWindow) root=\(window.rootViewController.map { "\(type(of: $0))" } ?? "nil") presented=[\(chain.joined(separator: " > "))]")
            }
        }
        return lines.joined(separator: " | ")
    }

    struct Node: CustomStringConvertible {
        let label: String
        let traits: UIAccessibilityTraits
        let object: NSObject
        /// NSObject has no accessibilityIdentifier; UIKit elements and SwiftUI nodes expose it through this protocol.
        var identifier: String? { (object as? UIAccessibilityIdentification)?.accessibilityIdentifier }
        var isHeader: Bool { traits.contains(.header) }
        var isButton: Bool { traits.contains(.button) }
        var isSelected: Bool { traits.contains(.selected) }
        var description: String { "\(label)\(isHeader ? " [header]" : "")\(isButton ? " [button]" : "")\(isSelected ? " [selected]" : "")" }
    }

    private static var enabled = false
    static func enable() {
        guard !enabled else { return }
        enabled = true
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) else { return }
        typealias Setter = @convention(c) (Int32) -> Void
        for name in ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
            if let symbol = dlsym(handle, name) { unsafeBitCast(symbol, to: Setter.self)(1) }
        }
    }

    /// Activates `node` as VoiceOver's double tap does. A system bar button (a toolbar item SwiftUI hands to UIKit,
    /// such as folded Home's header icons or the detail column's Show Sidebar) answers `accessibilityActivate()` with
    /// false, and VoiceOver then taps its activation point; in the test host that tap is the control's own action.
    @discardableResult
    static func activate(_ node: Node) -> Bool {
        if node.object.accessibilityActivate() { return true }
        var view = node.object as? UIView
        while let current = view, !(current is UIControl) { view = current.superview }
        guard let control = view as? UIControl, control.isEnabled else { return false }
        let events = control.allControlEvents
        control.sendActions(for: events.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside)
        return true
    }

    /// Every accessibility element under `root`, depth first in the order UIKit reports them.
    static func elements(in root: NSObject) -> [Node] {
        var result: [Node] = []
        visit(root, into: &result, depth: 0)
        return result
    }
    private static func visit(_ object: NSObject, into result: inout [Node], depth: Int) {
        guard depth < 64 else { return }
        if let view = object as? UIView, view.isHidden || view.accessibilityElementsHidden { return }
        if object.accessibilityElementsHidden { return }
        if object.isAccessibilityElement {
            result.append(Node(label: object.accessibilityLabel ?? "", traits: object.accessibilityTraits, object: object))
            return
        }
        var children: [NSObject] = []
        if let list = object.accessibilityElements as? [NSObject], !list.isEmpty {
            children = list
        } else {
            let count = object.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                children = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
            } else if let view = object as? UIView {
                children = view.subviews
            }
        }
        for child in children { visit(child, into: &result, depth: depth + 1) }
    }

    /// Scrolls every scroll view under `root` toward its end, a step at a time, until an element with
    /// `label` exists. A List only builds the rows on screen, so a row below a medium-detent sheet's fold
    /// has no accessibility node until it is scrolled into view. Returns the node, or nil.
    @discardableResult
    static func reveal(_ label: String, in root: UIView, attempts: Int = 12) async throws -> Node? {
        func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
        for _ in 0..<attempts {
            if let node = elements(in: root).first(where: { $0.label == label }) { return node }
            for scroll in scrolls(root) {
                let bottom = max(-scroll.adjustedContentInset.top,
                                 scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                let next = min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.6)
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: next), animated: false)
            }
            try await Task.sleep(nanoseconds: 150_000_000)
            root.layoutIfNeeded()
        }
        return elements(in: root).first { $0.label == label }
    }

    /// The first element matching `match`, scrolling the page when it is not built yet. SEP1 made the transcript a
    /// lazy stack, so a line below the screen has no accessibility node until it is scrolled into view (as a List's
    /// rows never did). It steps the page's own scroll view, the rightmost one that scrolls, from the top to the end,
    /// letting the run loop build rows after each step, and returns nil when the whole page has none. Not async, so
    /// it can sit in the helpers the render tests already call from inside `XCTAssert` expressions.
    static func revealed(in view: UIView, where match: (Node) -> Bool) -> Node? {
        if let found = elements(in: view).first(where: match) { return found }
        func scrolls(_ root: UIView) -> [UIScrollView] { ((root as? UIScrollView).map { [$0] } ?? []) + root.subviews.flatMap(scrolls) }
        let scrollable = scrolls(view).filter { $0.contentSize.height > $0.bounds.height + 20 }
        guard let page = scrollable.max(by: { $0.convert($0.bounds, to: view).minX < $1.convert($1.bounds, to: view).minX }) else { return nil }
        let top = -page.adjustedContentInset.top
        var offset = top
        while true {
            let bottom = max(top, page.contentSize.height - page.bounds.height + page.adjustedContentInset.bottom)
            offset = min(bottom, offset)
            page.setContentOffset(CGPoint(x: page.contentOffset.x, y: offset), animated: false)
            view.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            if let found = elements(in: view).first(where: match) { return found }
            if offset >= bottom { return nil }
            offset += page.bounds.height * 0.6
        }
    }

    /// Hosts `view` in a key window of the test host's scene, waits for SwiftUI to lay it out and publish its
    /// accessibility, runs `body` with the hosting view, then tears the window down.
    static func host<V: View, R>(_ view: V, size: CGSize, sizeClass: UIUserInterfaceSizeClass = .compact,
                                 body: (UIView) async throws -> R) async throws -> R {
        enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        // SwiftUI publishes its accessibility nodes after a render pass; poll until they settle.
        var last = -1
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 50_000_000)
            let count = elements(in: host.view).count
            if count > 0 && count == last { break }
            last = count
        }
        return try await body(host.view)
    }
}
