import UIKit
import WebKit

/// Finds the app bundle for `MermaidRenderer.bundledFolder`, so the hosted tests and the device agree.
final class MermaidBundleAnchor {}

/// Diagrams, offline (flow 4). One offscreen `WKWebView` per render, released afterwards, and renders run one
/// at a time. The bundled `mermaid.min.js` (12.3.0) and `render.html` load with `loadFileURL`, read access
/// limited to the `mermaid` folder. The page's own Content-Security-Policy forbids every connection, a compiled
/// content rule list blocks every URL but `file:`, the data store is non-persistent, and the navigation
/// delegate refuses any navigation other than the page itself. The source text reaches the page only as an
/// argument of `callAsyncJavaScript`, never inside script text.
/// The failure of `MermaidRenderer.parse`: Mermaid's own message. (`Result` needs an `Error`, so a bare `String` cannot be its failure.)
struct MermaidParseFailure: Error, Equatable { let message: String }

@MainActor final class MermaidRenderer {
    nonisolated static var bundledFolder: URL {
        Bundle(for: MermaidBundleAnchor.self).bundleURL.appendingPathComponent("mermaid", isDirectory: true)
    }
    /// A PNG is asked for at 3 times the SVG's point size; the longer side is capped (decision 11).
    static let pngScale: CGFloat = 3
    static let pixelCap: CGFloat = 4096

    let folder: URL
    var loadTimeout: TimeInterval
    /// Keep WebKit's snapshot view in a window so screen updates can complete during preview rendering.
    let attachToWindow: Bool
    /// The last PNG build's pixel size and the scale it was asked for (for the report and the tests).
    private(set) var lastPNGPixels: CGSize = .zero
    private(set) var lastPNGScale: CGFloat = 0
    /// True when the snapshot did not come back at the pixel size asked for and was redrawn to it.
    private(set) var lastPNGRedrawn = false

    private var ruleList: WKContentRuleList?
    // All instances share one WebKit slot. Views and file generation construct separate renderers.
    private static var busy = false
    private static var waiters: [CheckedContinuation<Void, Never>] = []
    static let maximumSourceBytes = 64 * 1024
    static let maximumSourceLines = 1_000
    static let maximumDimension: Double = 8_192

    /// WebKit can take substantially longer than its usual few seconds to start or snapshot when the device is
    /// under load. Keep a finite deadline for a genuinely stuck content process, but do not turn a busy device
    /// into a failed diagram.
    nonisolated init(folder: URL = MermaidRenderer.bundledFolder, loadTimeout: TimeInterval = 60, attachToWindow: Bool = true) {
        self.folder = folder; self.loadTimeout = loadTimeout; self.attachToWindow = attachToWindow
    }

    // MARK: - API

    /// `mermaid.parse` in the page. F2's validator calls this before storing a diagram. A web view that cannot
    /// load gives a failure too, with a plain message.
    func parse(_ text: String) async -> Result<Void, MermaidParseFailure> {
        do {
            return try await perform { session in
                let answer = try await session.call("return await window.recapParse(text)", ["text": text]) as? [String: Any]
                if answer?["ok"] as? Bool == true { return .success(()) }
                return .failure(MermaidParseFailure(message: (answer?["message"] as? String) ?? "The diagram could not be parsed."))
            }
        } catch { return .failure(MermaidParseFailure(message: "The diagram check could not run.")) }
    }

    /// PNG or PDF of the diagram. `diagramInvalid` when Mermaid's parser refuses the text, `couldNotMake` for
    /// anything else that goes wrong (a page that never loads included).
    func render(_ text: String, format: MadeFormat, dark: Bool = false) async throws -> Data {
        guard format == .png || format == .pdf else { throw MadeFileError.formatNotOffered }
        guard text.utf8.count <= Self.maximumSourceBytes,
              text.split(whereSeparator: \.isNewline).count <= Self.maximumSourceLines else { throw MadeFileError.couldNotMake }
        return try await perform { session in
            let parsed = try await session.call("return await window.recapParse(text)", ["text": text]) as? [String: Any]
            guard parsed?["ok"] as? Bool == true else {
                throw MadeFileError.diagramInvalid((parsed?["message"] as? String) ?? "The diagram could not be parsed.")
            }
            guard let box = try await session.call("return await window.recapRender(text, dark)", ["text": text, "dark": dark]) as? [String: Any],
                  let x = (box["x"] as? NSNumber)?.doubleValue, let y = (box["y"] as? NSNumber)?.doubleValue,
                  let width = (box["width"] as? NSNumber)?.doubleValue, let height = (box["height"] as? NSNumber)?.doubleValue,
                  width > 0, height > 0, width <= Self.maximumDimension, height <= Self.maximumDimension,
                  width * height <= Self.maximumDimension * Self.maximumDimension else { throw MadeFileError.couldNotMake }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            // Decision 11: the web view's frame must cover the SVG before the capture, or the snapshot can come back blank.
            session.resize(toCover: rect)
            _ = try await session.call("await new Promise(r => setTimeout(r, 120))", [:])
            switch format {
            case .png: return try await self.snapshot(session, rect: rect, dark: dark)
            default:
                let configuration = WKPDFConfiguration()
                configuration.rect = rect
                let data = try await session.pdf(configuration: configuration)
                guard !data.isEmpty else { throw MadeFileError.couldNotMake }
                return data
            }
        }
    }

    /// Test-only: loads the page, optionally renders `text` first, then runs `script` in the page world.
    func evaluateForTest(_ script: String, arguments: [String: Any] = [:], renderFirst text: String? = nil) async throws -> Any? {
        try await perform { session in
            if let text { _ = try await session.call("return await window.recapRender(text)", ["text": text]) }
            return try await session.call(script, arguments)
        }
    }

    // MARK: - Capture

    private func snapshot(_ session: Session, rect: CGRect, dark: Bool) async throws -> Data {
        let longer = max(rect.width, rect.height) * Self.pngScale
        let scale = longer > Self.pixelCap ? Self.pixelCap / max(rect.width, rect.height) : Self.pngScale
        let target = CGSize(width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
        let configuration = WKSnapshotConfiguration()
        configuration.rect = rect
        configuration.afterScreenUpdates = true
        // The snapshot's width is in points; the image's own scale turns them into pixels.
        let display = max(session.web.traitCollection.displayScale, 1)
        configuration.snapshotWidth = NSNumber(value: Double(target.width / display))
        let image = try await session.snapshot(configuration: configuration)
        guard let cg = image.cgImage else { throw MadeFileError.couldNotMake }
        lastPNGScale = scale
        if abs(CGFloat(cg.width) - target.width) <= 1, abs(CGFloat(cg.height) - target.height) <= 1,
           CGFloat(max(cg.width, cg.height)) <= Self.pixelCap {
            lastPNGPixels = target; lastPNGRedrawn = false
            guard let data = image.pngData() else { throw MadeFileError.couldNotMake }
            return data
        }
        lastPNGRedrawn = true
        // Normalise to the exact pixel size asked for.
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let redrawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            (dark ? UIColor(red: 0.08, green: 0.10, blue: 0.13, alpha: 1) : .white).setFill(); UIRectFill(CGRect(origin: .zero, size: target))
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        lastPNGPixels = target
        guard let data = redrawn.pngData() else { throw MadeFileError.couldNotMake }
        return data
    }

    // MARK: - Serial sessions

    private func perform<T>(_ body: (Session) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        do { try await prepare() } catch { throw MadeFileError.couldNotMake }
        let session = try makeSession()
        defer { session.tearDown() }
        try await session.load()
        return try await body(session)
    }

    private func acquire() async {
        if Self.busy { await withCheckedContinuation { Self.waiters.append($0) } } else { Self.busy = true }
    }
    private func release() {
        if Self.waiters.isEmpty { Self.busy = false } else { Self.waiters.removeFirst().resume() }
    }

    private func makeSession() throws -> Session {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let ruleList { configuration.userContentController.add(ruleList) }
        configuration.userContentController.addUserScript(Self.linkGuard)
        return Session(folder: folder, configuration: configuration, timeout: loadTimeout, attachToWindow: attachToWindow)
    }

    /// Cancels every link activation (ordinary, `_blank`, middle click, a form's submit) before WebKit starts a
    /// navigation. The navigation delegate refuses such a navigation, but WebKit preconnects to its host while
    /// that decision is pending, so a click alone opened a TCP connection (F3 fix 1, finding 3). Injected at
    /// document start in the page world, so it is registered before any page script and needs no CSP hash.
    static let linkGuard = WKUserScript(source: """
        (function () {
          function stop(event) { event.preventDefault(); }
          ['click', 'auxclick', 'submit'].forEach(function (type) { window.addEventListener(type, stop, true); });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)

    /// Compiles the block-everything-but-`file:` list once. Called by `MermaidRenderer.prepare()` and lazily.
    func prepare() async throws {
        if ruleList != nil { return }
        let rules = """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}}]
        """
        ruleList = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "recap-mermaid-offline", encodedContentRuleList: rules)
    }

    // MARK: - One web view

    @MainActor final class Session: NSObject, WKNavigationDelegate {
        let web: WKWebView
        private let folder: URL
        private let pageURL: URL
        private let timeout: TimeInterval
        private var window: UIWindow?
        private var loading: CheckedContinuation<Void, Error>?
        private var pendingCallbacks = 0
        private var teardownRequested = false
        /// Injection point used to prove the retry without making a real WebKit process fail on demand.
        var takeSnapshotForTest: ((WKSnapshotConfiguration, @escaping (UIImage?, Error?) -> Void) -> Void)?
        var createPDFForTest: ((WKPDFConfiguration, @escaping @MainActor (Result<Data, Error>) -> Void) -> Void)?

        init(folder: URL, configuration: WKWebViewConfiguration, timeout: TimeInterval, attachToWindow: Bool) {
            self.folder = folder
            self.pageURL = folder.appendingPathComponent("render.html")
            self.timeout = timeout
            web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            super.init()
            web.navigationDelegate = self
            web.isOpaque = true
            web.backgroundColor = .white
            web.scrollView.backgroundColor = .white
            // Snapshot coordinates are CSS page coordinates, without the window's status-bar inset.
            web.scrollView.contentInsetAdjustmentBehavior = .never
            if attachToWindow, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                let offscreen = UIWindow(windowScene: scene)
                offscreen.frame = CGRect(x: -20_000, y: 0, width: 800, height: 600)
                offscreen.addSubview(web)
                offscreen.isHidden = false
                window = offscreen
            }
        }

        func load() async throws {
            try await withTimeout { [self] in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    loading = continuation
                    web.loadFileURL(pageURL, allowingReadAccessTo: folder)
                }
            } onTimeout: { [self] in finishLoading(.failure(MadeFileError.couldNotMake)) }
        }

        func call(_ script: String, _ arguments: [String: Any]) async throws -> Any? {
            do {
                return try await withTimeout {
                    let value: Any = try await self.awaitCallback { completion in
                        self.web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
                            completion(result)
                        }
                    }
                    return value
                } onTimeout: {}
            } catch is CancellationError { throw CancellationError() }
            catch let error as MadeFileError { throw error }
            catch { throw MadeFileError.couldNotMake }
        }

        func snapshot(configuration: WKSnapshotConfiguration) async throws -> UIImage {
            var lastError: Error = MadeFileError.couldNotMake
            for attempt in 0..<2 {
                do {
                    return try await withTimeout {
                        try await self.awaitCallback { completion in
                            let finished: (UIImage?, Error?) -> Void = { image, error in
                                if let error { completion(.failure(error)) }
                                else if let image { completion(.success(image)) }
                                else { completion(.failure(MadeFileError.couldNotMake)) }
                            }
                            if let handler = self.takeSnapshotForTest { handler(configuration, finished) }
                            else { self.web.takeSnapshot(with: configuration, completionHandler: finished) }
                        }
                    } onTimeout: {}
                } catch {
                    lastError = error
                    if attempt == 0 {
                        try Task.checkCancellation()
                        // Give WebKit one display turn to settle before asking for the same pixels again.
                        try await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
            }
            throw lastError
        }

        /// Bounded like every other WebKit wait: a callback that never comes must not hold the
        /// process-wide render slot, or every later diagram waits forever.
        func pdf(configuration: WKPDFConfiguration) async throws -> Data {
            try await withTimeout {
                try await self.awaitCallback { completion in
                    if let handler = self.createPDFForTest { handler(configuration, completion) }
                    else { self.web.createPDF(configuration: configuration, completionHandler: completion) }
                }
            } onTimeout: {}
        }

        /// WebKit operations do not stop when their awaiting Task is cancelled. Keep the session
        /// and its web view intact until the actual completion, including after our timeout wins.
        func awaitCallback<T>(_ start: (@escaping @MainActor (Result<T, Error>) -> Void) -> Void) async throws -> T {
            pendingCallbacks += 1
            return try await withCheckedThrowingContinuation { continuation in
                start { [self] result in
                    pendingCallbacks -= 1
                    continuation.resume(with: result)
                    if teardownRequested { tearDown() }
                }
            }
        }

        func resize(toCover rect: CGRect) {
            let frame = CGRect(x: 0, y: 0, width: ceil(rect.maxX), height: ceil(rect.maxY))
            web.frame = frame
            window?.frame = CGRect(x: -20_000, y: 0, width: frame.width, height: frame.height)
            web.setNeedsLayout(); web.layoutIfNeeded()
        }

        func tearDown() {
            teardownRequested = true
            guard pendingCallbacks == 0 else { return }
            finishLoading(.failure(MadeFileError.couldNotMake))
            web.navigationDelegate = nil
            web.stopLoading()
            web.removeFromSuperview()
            window?.isHidden = true
            window = nil
        }

        private func finishLoading(_ result: Result<Void, Error>) {
            guard let loading else { return }
            self.loading = nil
            loading.resume(with: result)
        }

        // Only the page's own file URL may be navigated to.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            let same = url?.isFileURL == true && url?.resolvingSymlinksInPath().path == pageURL.resolvingSymlinksInPath().path
            decisionHandler(same ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishLoading(.success(())) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishLoading(.failure(MadeFileError.couldNotMake)) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finishLoading(.failure(MadeFileError.couldNotMake))
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finishLoading(.failure(MadeFileError.couldNotMake)) }

        /// Runs `operation` against the load timeout; whichever finishes first decides.
        private func withTimeout<T>(_ operation: @escaping @MainActor () async throws -> T, onTimeout: @escaping @MainActor () -> Void) async throws -> T {
            let seconds = timeout
            var done = false
            var work: Task<Void, Never>?
            var timer: Task<Void, Never>?
            var pending: CheckedContinuation<T, Error>?
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                    pending = continuation
                    work = Task { @MainActor in
                        do {
                            let value = try await operation()
                            if !done { done = true; timer?.cancel(); continuation.resume(returning: value) }
                        } catch {
                            if !done { done = true; timer?.cancel(); continuation.resume(throwing: error) }
                        }
                    }
                    timer = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                        if !done && !Task.isCancelled {
                            done = true; work?.cancel(); onTimeout()
                            continuation.resume(throwing: MadeFileError.couldNotMake)
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    guard !done else { return }
                    done = true; work?.cancel(); timer?.cancel(); onTimeout()
                    pending?.resume(throwing: CancellationError())
                }
            }
        }
    }
}
