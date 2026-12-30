import XCTest
import Network
import PDFKit
import QuickLook
import MachO
import WebKit
@testable import Recap

/// A loopback listener that counts every connection it accepts.
final class LoopbackListener {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "f3.loopback")
    private let lock = NSLock()
    private var accepted = 0
    private var requests: [String] = []
    private(set) var port: UInt16 = 0

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { [weak self] connection in
            self?.lock.lock(); self?.accepted += 1; self?.lock.unlock()
            connection.start(queue: self?.queue ?? .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let line = data.flatMap { String(data: $0, encoding: .utf8) }?.components(separatedBy: "\r\n").first ?? "?"
                self?.lock.lock(); self?.requests.append(line); self?.lock.unlock()
                let body = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                connection.send(content: Data(body.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.stateUpdateHandler = { state in if case .ready = state { ready.signal() } }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        self.port = port
    }
    var url: String { "http://127.0.0.1:\(port)/probe" }
    var count: Int { lock.lock(); defer { lock.unlock() }; return accepted }
    /// The first line of each request received ("GET /probe?font HTTP/1.1"), for failure messages.
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return requests }
    func reset() { lock.lock(); accepted = 0; requests = []; lock.unlock() }
    deinit { listener.cancel() }
}

func physFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

@MainActor final class DiagramRenderTests: XCTestCase {
    private static let parallelGate = AsyncTestGate()

    override func setUp() async throws {
        await Self.parallelGate.enter()
    }

    override func tearDown() async throws {
        await Self.parallelGate.leave()
    }

    private func flowchart(nodes: Int) -> String {
        (["flowchart TD"] + (0..<nodes).map { "  N\($0)[Node \($0)] --> N\($0 + 1)[Node \($0 + 1)]" }).joined(separator: "\n")
    }
    private func lines(_ text: String) -> [String] { text.components(separatedBy: "\n") }

    func testBundleHoldsMermaidPageAndLicense() throws {
        let folder = MermaidRenderer.bundledFolder
        let script = try Data(contentsOf: folder.appendingPathComponent("mermaid.min.js"))
        XCTAssertEqual(script.count, 5_537_838)
        XCTAssertEqual(sha256(script), "336df803d87a38b70a01e736e666c8f7601d2ce42f5e47c8fafe5d721074b9a3")
        let page = try String(contentsOf: folder.appendingPathComponent("render.html"), encoding: .utf8)
        XCTAssertTrue(page.contains("connect-src 'none'"))
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("LICENSE"), encoding: .utf8).contains("MIT License"))
    }

    /// The CSP names a hash of the inline script; editing the script without updating the hash would stop the page.
    func testPageCSPHashMatchesItsInlineScript() throws {
        let page = try String(contentsOf: MermaidRenderer.bundledFolder.appendingPathComponent("render.html"), encoding: .utf8)
        let scripts = page.components(separatedBy: "<script>").dropFirst().compactMap { $0.components(separatedBy: "</script>").first }
        XCTAssertEqual(scripts.count, 1)
        let expected = "'sha256-" + Data(SHA256Digest(Data(scripts[0].utf8))).base64EncodedString() + "'"
        XCTAssertTrue(page.contains(expected), "the CSP must carry \(expected)")
        XCTAssertFalse(page.contains("unsafe-eval")); XCTAssertFalse(page.contains("http://")); XCTAssertFalse(page.contains("https://"))
    }

    func testParse() async throws {
        let renderer = MermaidRenderer()
        if case .failure(let failure) = await renderer.parse("flowchart LR\n  A[Deck] --> B[Footings]") { XCTFail("valid diagram refused: \(failure.message)") }
        let invalid = await renderer.parse("flowchart LR\n  A[bad -->")
        guard case .failure(let failure) = invalid else { return XCTFail("an invalid diagram must fail") }
        XCTAssertFalse(failure.message.isEmpty)
        XCTAssertTrue(failure.message.contains("Parse error"), failure.message)
    }

    /// 30 nodes to PNG and PDF with the production configuration; the listener must stay silent.
    func testThirtyNodeFlowchartRendersWithNetworkingBlocked() async throws {
        let listener = try LoopbackListener()
        // The control: a plain request from the test is accepted, so "no connection" below is not vacuous.
        let (_, response) = try await URLSession(configuration: .ephemeral).data(from: URL(string: listener.url)!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(listener.count, 1, "the control request must reach the listener")
        listener.reset()

        let renderer = MermaidRenderer()
        let text = flowchart(nodes: 30)
        let before = physFootprintMB()
        let started = Date()
        let png = try await renderer.render(text, format: .png)
        let pngSeconds = Date().timeIntervalSince(started)
        let pdfStarted = Date()
        let pdf = try await renderer.render(text, format: .pdf)
        let pdfSeconds = Date().timeIntervalSince(pdfStarted)
        let peak = physFootprintMB()
        print("F3 diagram 30 nodes: PNG \(String(format: "%.2f", pngSeconds)) s (\(png.count) bytes, \(Int(renderer.lastPNGPixels.width))x\(Int(renderer.lastPNGPixels.height)) px at scale \(String(format: "%.3f", renderer.lastPNGScale)), snapshot needed redraw: \(renderer.lastPNGRedrawn)), PDF \(String(format: "%.2f", pdfSeconds)) s (\(pdf.count) bytes); phys_footprint \(String(format: "%.0f", before)) -> \(String(format: "%.0f", peak)) MB")

        XCTAssertGreaterThan(png.count, 1_000); XCTAssertGreaterThan(pdf.count, 1_000)
        let pixels = try XCTUnwrap(Pixels(png: png))
        XCTAssertGreaterThan(pixels.inkShare(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)), 0.01, "the PNG is not blank")
        XCTAssertLessThanOrEqual(max(pixels.width, pixels.height), 4096)
        let document = try XCTUnwrap(PDFDocument(data: pdf))
        let extracted = document.string ?? ""
        for label in ["Node 0", "Node 7", "Node 30"] { XCTAssertTrue(extracted.contains(label), "the PDF holds text: \(label)") }

        // Through the web view: fetch, an <img> load, and a diagram whose labels and click lines name the listener.
        let probe = """
            try { await fetch(url, {mode: 'no-cors'}); } catch (e) {}
            await new Promise(resolve => { const img = new Image(); img.onload = resolve; img.onerror = resolve; img.src = url + '?img'; setTimeout(resolve, 500); });
            try { const request = new XMLHttpRequest(); request.open('GET', url + '?xhr'); request.send(); } catch (e) {}
            return 'done';
            """
        let answer = try await renderer.evaluateForTest(probe, arguments: ["url": listener.url], renderFirst: "flowchart LR\n  A[Deck] --> B[Footings]")
        XCTAssertEqual(answer as? String, "done")
        let hostile = """
            flowchart LR
              A["see \(listener.url)"] --> B["<img src='\(listener.url)?label'>"]
              click A "\(listener.url)?click" "tip"
              click B href "\(listener.url)?href" _blank
            """
        let drawn = try await renderer.render(hostile, format: .png)
        XCTAssertGreaterThan(drawn.count, 500)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(listener.count, 0, "the web view must not reach the listener")
    }

    /// A negative control for the test above: an ordinary, unprotected web view in this same process does reach
    /// the listener, so the production configuration's silence is the configuration's doing, not the host's
    /// (ATS, the simulator or the sandbox).
    func testUnprotectedWebViewDoesReachTheListener() async throws {
        let listener = try LoopbackListener()
        let loader = LoadWaiter()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        web.navigationDelegate = loader
        await loader.load(web, html: "<html><body>control</body></html>")
        let script = "try { await fetch(url, {mode: 'no-cors'}) } catch (e) {} ; const i = new Image(); i.src = url + '?img'; return 1"
        _ = try await web.callAsyncJavaScript(script, arguments: ["url": listener.url], in: nil, contentWorld: .page)
        // Poll, rather than sleep a fixed time: the Mac can be busy.
        for _ in 0..<50 where listener.count == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertGreaterThan(listener.count, 0, "the control web view must be able to reach the listener")
    }

    /// The probe for the offline tests below: CSS images, `@import`, fonts, ordinary and `_blank` link clicks,
    /// clicks on the diagram's own links and nodes, and an image from an outside folder by `file:`. Returns JSON
    /// with the outside image's outcome and the page's address after everything ran.
    static let offlineProbe = """
        const results = {};
        const div = document.createElement('div');
        div.setAttribute('style', 'width:20px;height:20px;background-image:url(' + url + '?cssimg)');
        document.body.appendChild(div);
        const importing = document.createElement('style'); importing.textContent = '@import url(' + url + '?import);';
        document.head.appendChild(importing);
        const styled = document.createElement('style');
        styled.textContent = 'body{background:url(' + url + '?bg)} @font-face{font-family:RecapProbe;src:url(' + url + '?font)} .recap-probe{font-family:RecapProbe}';
        document.head.appendChild(styled);
        const span = document.createElement('span'); span.className = 'recap-probe'; span.textContent = 'probe'; document.body.appendChild(span);
        try { await document.fonts.load('16px RecapProbe'); } catch (e) {}
        try { await new FontFace('RecapProbeTwo', 'url(' + url + '?fontface)').load(); } catch (e) {}
        const plain = document.createElement('a'); plain.href = url + '?link'; plain.textContent = 'link'; document.body.appendChild(plain);
        plain.click();
        const blank = document.createElement('a'); blank.href = url + '?blank'; blank.target = '_blank'; blank.textContent = 'blank';
        document.body.appendChild(blank); blank.click();
        for (const element of document.querySelectorAll('#host a, #host .node')) {
            element.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
        }
        results.file = await new Promise(resolve => {
            const image = new Image(); image.onload = () => resolve('loaded'); image.onerror = () => resolve('error');
            image.src = marker; setTimeout(() => resolve('timeout'), 1000);
        });
        await new Promise(resolve => setTimeout(resolve, 1500));
        results.href = location.href;
        return JSON.stringify(results);
        """

    /// Fix 3: the production page stays offline for CSS `url()` images, `@import`, fonts, link clicks (ordinary
    /// and `_blank`, and the diagram's own `click` lines), and cannot read an outside folder by `file:`. The
    /// listener stays silent and the page never navigates. Each mechanism has an unprotected control below.
    func testProtectedPageStaysOfflineForCSSFontsLinksAndOutsideFiles() async throws {
        let listener = try LoopbackListener()
        let (_, response) = try await URLSession(configuration: .ephemeral).data(from: URL(string: listener.url)!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(listener.count, 1, "the control request must reach the listener")
        listener.reset()
        let outside = try Self.outsideFolderWithMarker()
        defer { try? FileManager.default.removeItem(at: outside) }

        let diagram = """
            flowchart LR
              A[Deck] --> B[Footings]
              click A "\(listener.url)?click" "tip"
              click B href "\(listener.url)?href" _blank
            """
        let answer = try await MermaidRenderer().evaluateForTest(Self.offlineProbe, arguments: [
            "url": listener.url, "marker": outside.appendingPathComponent("marker.png").absoluteString,
        ], renderFirst: diagram)
        let json = try XCTUnwrap((answer as? String)?.data(using: .utf8))
        let results = try XCTUnwrap(try JSONSerialization.jsonObject(with: json) as? [String: String])
        print("F3 offline probe: \(results)")
        XCTAssertNotEqual(results["file"], "loaded", "an outside folder's file must not load")
        XCTAssertTrue(results["href"]?.hasSuffix("/mermaid/render.html") == true, "the page must not navigate: \(results["href"] ?? "nil")")
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(listener.count, 0, "the web view must not reach the listener: \(listener.lines)")
    }

    /// The unprotected controls for the probe above, one listener each: an ordinary web view does reach the
    /// listener by each mechanism, and does load the outside marker when granted the folder. So silence above is
    /// the configuration's doing.
    func testUnprotectedControlsReachTheListenerForEachProbe() async throws {
        let mechanisms: [(String, String)] = [
            ("cssimg", "const d = document.createElement('div'); d.setAttribute('style', 'width:20px;height:20px;background-image:url(' + url + '?cssimg)'); document.body.appendChild(d);"),
            ("bg", "const s = document.createElement('style'); s.textContent = 'body{background:url(' + url + '?bg)}'; document.head.appendChild(s);"),
            ("import", "const s = document.createElement('style'); s.textContent = '@import url(' + url + '?import);'; document.head.appendChild(s);"),
            ("font", "const s = document.createElement('style'); s.textContent = '@font-face{font-family:RecapProbe;src:url(' + url + '?font)} .p{font-family:RecapProbe}'; document.head.appendChild(s); const p = document.createElement('span'); p.className = 'p'; p.textContent = 'x'; document.body.appendChild(p); try { await document.fonts.load('16px RecapProbe'); } catch (e) {}"),
            ("link", "const a = document.createElement('a'); a.href = url + '?link'; a.textContent = 'l'; document.body.appendChild(a); a.click();"),
            ("blank", "const a = document.createElement('a'); a.href = url + '?blank'; a.target = '_blank'; a.textContent = 'b'; document.body.appendChild(a); a.click();"),
        ]
        var reached: [String: Int] = [:]
        for (name, script) in mechanisms {
            let listener = try LoopbackListener()
            let loader = LoadWaiter(), opener = BlankOpener()
            let configuration = WKWebViewConfiguration()
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 200, height: 200), configuration: configuration)
            web.navigationDelegate = loader; web.uiDelegate = opener
            await loader.load(web, html: "<html><body>control</body></html>")
            _ = try? await web.callAsyncJavaScript(script + " return 1;", arguments: ["url": listener.url], in: nil, contentWorld: .page)
            for _ in 0..<50 where listener.count == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
            reached[name] = listener.count
            withExtendedLifetime((web, loader, opener)) {}
        }
        // The outside marker loads when a page is granted its folder.
        let outside = try Self.outsideFolderWithMarker()
        defer { try? FileManager.default.removeItem(at: outside) }
        let page = outside.appendingPathComponent("control.html")
        try Data("<html><body>control</body></html>".utf8).write(to: page)
        let loader = LoadWaiter()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        web.navigationDelegate = loader
        await loader.load(web, file: page, access: outside)
        let file = try await web.callAsyncJavaScript("""
            return await new Promise(resolve => { const i = new Image(); i.onload = () => resolve('loaded'); i.onerror = () => resolve('error'); i.src = marker; setTimeout(() => resolve('timeout'), 3000); });
            """, arguments: ["marker": outside.appendingPathComponent("marker.png").absoluteString], in: nil, contentWorld: .page) as? String
        print("F3 unprotected controls: \(reached.sorted { $0.key < $1.key }), file marker \(file ?? "nil")")
        for (name, _) in mechanisms { XCTAssertGreaterThan(reached[name] ?? 0, 0, "control \(name) must reach the listener") }
        XCTAssertEqual(file, "loaded", "the control must load the outside marker")
    }

    /// An outside folder (not the `mermaid` folder) holding a small PNG marker.
    static func outsideFolderWithMarker() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("f3-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: format).pngData { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        try png.write(to: folder.appendingPathComponent("marker.png"))
        return folder
    }

    /// Script injection through the text: it renders as text, and `window.x` stays undefined.
    func testHostileTextIsNeverScript() async throws {
        let renderer = MermaidRenderer()
        let label = "#quot;); window.x=1; (#quot; `ticks` </script><script>window.x=2</script> ${window.x=3} \\\\"
        let diagram = "flowchart LR\n  A[\"\(label)\"] --> B[ok]"
        let outcome = try await renderer.evaluateForTest("return String(typeof window.x)", renderFirst: diagram)
        XCTAssertEqual(outcome as? String, "undefined")
        let png = try await renderer.render(diagram, format: .png)
        XCTAssertGreaterThan(png.count, 500)
        // The raw text, quotes and all, is not a diagram; it is refused, never run.
        let raw = "\"); window.x=1; (\""
        let verdict = try await renderer.evaluateForTest("const r = await window.recapParse(text); return [r.ok, typeof window.x].join(',')", arguments: ["text": raw])
        XCTAssertEqual(verdict as? String, "false,undefined")
        do { _ = try await renderer.render(raw, format: .png); XCTFail("expected diagramInvalid") }
        catch { guard case .diagramInvalid = error as? MadeFileError else { return XCTFail("\(error)") } }
    }

    func testInvalidDiagramThrowsDiagramInvalidLeavesNoFileAndMmdStillBuilds() async throws {
        let fixture = try MadeFixture()
        let spec = #"{"lines":["flowchart LR","  A[bad -->"],"sources":["a1"]}"#
        let uid = try fixture.add(.diagram, spec: spec)
        let files = fixture.files(renderers: .live(mermaid: MermaidRenderer()))
        for format in [MadeFormat.png, .pdf] {
            do { _ = try await files.file(uid: uid, format: format); XCTFail("expected diagramInvalid") }
            catch {
                guard case .diagramInvalid(let message) = error as? MadeFileError else { return XCTFail("\(error)") }
                XCTAssertTrue(message.contains("Parse error"), message)
            }
        }
        XCTAssertEqual(fixture.names(uid), [], "no file after a refused diagram")
        let mmd = try await files.file(uid: uid, format: .mmd)
        XCTAssertEqual(try String(contentsOf: mmd, encoding: .utf8), "flowchart LR\n  A[bad -->")
        XCTAssertEqual(fixture.names(uid), [mmd.lastPathComponent])
    }

    func testValidDiagramThroughMadeFilesAndQuickLook() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.diagram, spec: MadeFixture.simpleDiagram)
        let files = fixture.files(renderers: .live(mermaid: MermaidRenderer()))
        let png = try await files.file(uid: uid, format: .png), pdf = try await files.file(uid: uid, format: .pdf)
        XCTAssertEqual(Array(try Data(contentsOf: png).prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertEqual(Array(try Data(contentsOf: pdf).prefix(4)), Array("%PDF".utf8))
        XCTAssertTrue(QLPreviewController.canPreview(png as NSURL)); XCTAssertTrue(QLPreviewController.canPreview(pdf as NSURL))
    }

    /// A page that never loads fails with `couldNotMake` after the (injected) timeout, and the renderer still works after.
    func testPageThatNeverLoadsTimesOut() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("no-mermaid-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let broken = MermaidRenderer(folder: empty, loadTimeout: 1.5)
        do { _ = try await broken.render("flowchart LR\n A-->B", format: .png); XCTFail("expected couldNotMake") }
        catch { XCTAssertEqual(error as? MadeFileError, .couldNotMake) }
        // A page that loads but has no Mermaid: the call fails inside the page.
        try "<!DOCTYPE html><html><body>no mermaid</body></html>".write(to: empty.appendingPathComponent("render.html"), atomically: true, encoding: .utf8)
        do { _ = try await broken.render("flowchart LR\n A-->B", format: .png); XCTFail("expected couldNotMake") }
        catch { XCTAssertEqual(error as? MadeFileError, .couldNotMake) }
    }

    func testCancellingRenderAfterLoadStartsThrowsPromptly() async throws {
        let renderer = MermaidRenderer(loadTimeout: 60)
        let render = Task {
            try await renderer.render(flowchart(nodes: 80), format: .png)
        }
        // Let render enter its first WebKit operation before cancelling it.
        try await Task.sleep(nanoseconds: 100_000_000)

        let cancelledAt = ContinuousClock.now
        render.cancel()
        do {
            _ = try await render.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertLessThan(cancelledAt.duration(to: .now), .seconds(1))
        }
    }

    /// The fallback for a web view that snapshots blank unattached: a hidden, off-screen window. Not needed in the
    /// simulator, but it must work if the device needs it.
    func testAttachedToAnOffscreenWindowAlsoRenders() async throws {
        guard UIApplication.shared.connectedScenes.contains(where: { $0 is UIWindowScene }) else { throw XCTSkip("no window scene in this test host") }
        let renderer = MermaidRenderer(attachToWindow: true)
        let png = try await renderer.render(flowchart(nodes: 4), format: .png)
        let pixels = try XCTUnwrap(Pixels(png: png))
        XCTAssertGreaterThan(pixels.inkShare(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)), 0.01)
        let pdf = try await renderer.render(flowchart(nodes: 4), format: .pdf)
        XCTAssertTrue((PDFDocument(data: pdf)?.string ?? "").contains("Node 2"))
    }

    func testTearDownWaitsForTheActualWebKitCompletion() async throws {
        let session = MermaidRenderer.Session(folder: MermaidRenderer.bundledFolder,
            configuration: WKWebViewConfiguration(), timeout: 20, attachToWindow: false)
        let started = expectation(description: "WebKit operation started")
        var complete: (@MainActor (Result<Int, Error>) -> Void)?
        let work = Task {
            try await session.awaitCallback { callback in
                complete = callback
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 10)
        // A timeout cancels the awaiting task, but WebKit still owns an outstanding callback.
        work.cancel()
        session.tearDown()
        XCTAssertTrue(session.web.navigationDelegate === session)
        let callback = try XCTUnwrap(complete)
        callback(.success(7))
        let value = try await work.value
        XCTAssertEqual(value, 7)
        XCTAssertNil(session.web.navigationDelegate)
    }

    func testSnapshotRetriesOnceThenReturnsTheSecondResult() async throws {
        let session = MermaidRenderer.Session(folder: MermaidRenderer.bundledFolder,
            configuration: WKWebViewConfiguration(), timeout: 1, attachToWindow: false)
        defer { session.tearDown() }
        let expected = UIGraphicsImageRenderer(size: CGSize(width: 3, height: 2)).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 3, height: 2))
        }
        var attempts = 0
        session.takeSnapshotForTest = { _, completion in
            attempts += 1
            if attempts == 1 { completion(nil, URLError(.cannotLoadFromNetwork)) }
            else { completion(expected, nil) }
        }

        let image = try await session.snapshot(configuration: WKSnapshotConfiguration())

        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(image.pngData(), expected.pngData())
    }

    func testSnapshotStopsAfterOneRetry() async throws {
        let session = MermaidRenderer.Session(folder: MermaidRenderer.bundledFolder,
            configuration: WKWebViewConfiguration(), timeout: 1, attachToWindow: false)
        defer { session.tearDown() }
        var attempts = 0
        session.takeSnapshotForTest = { _, completion in
            attempts += 1
            completion(nil, URLError(.cannotDecodeContentData))
        }

        do {
            _ = try await session.snapshot(configuration: WKSnapshotConfiguration())
            XCTFail("expected the second snapshot failure")
        } catch {
            XCTAssertEqual(error as? URLError, URLError(.cannotDecodeContentData))
        }
        XCTAssertEqual(attempts, 2)
    }

    func testPDFWhoseCallbackNeverComesTimesOutAndFreesTheRenderSlot() async throws {
        let session = MermaidRenderer.Session(folder: MermaidRenderer.bundledFolder,
            configuration: WKWebViewConfiguration(), timeout: 0.5, attachToWindow: false)
        var held: (@MainActor (Result<Data, Error>) -> Void)?
        session.createPDFForTest = { _, completion in held = completion }

        do {
            _ = try await session.pdf(configuration: WKPDFConfiguration())
            XCTFail("a PDF callback that never arrives must time out")
        } catch {
            XCTAssertEqual(error as? MadeFileError, MadeFileError.couldNotMake)
        }
        XCTAssertNotNil(held, "the PDF request was started")
        held?(.failure(URLError(.cancelled)))
        session.tearDown()

        // The slot is free: a later render still finishes.
        let png = try await MermaidRenderer().render(flowchart(nodes: 3), format: .png)
        XCTAssertGreaterThan(png.count, 500)
    }

    func testRendersAreSerialisedAndRepeatable() async throws {
        let renderer = MermaidRenderer()
        async let a = renderer.render(flowchart(nodes: 3), format: .png)
        async let b = renderer.render(flowchart(nodes: 4), format: .pdf)
        let (png, pdf) = try await (a, b)
        XCTAssertGreaterThan(png.count, 500); XCTAssertGreaterThan(pdf.count, 500)
    }

    private func sha256(_ data: Data) -> String { SHA256Digest(data).map { String(format: "%02x", $0) }.joined() }
}

import CryptoKit
func SHA256Digest(_ data: Data) -> [UInt8] { Array(SHA256.hash(data: data)) }

/// Waits for a web view's first load to finish.
@MainActor final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    func load(_ web: WKWebView, html: String) async {
        await withCheckedContinuation { continuation = $0; web.loadHTMLString(html, baseURL: nil) }
    }
    func load(_ web: WKWebView, file: URL, access: URL) async {
        await withCheckedContinuation { continuation = $0; web.loadFileURL(file, allowingReadAccessTo: access) }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { continuation?.resume(); continuation = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { continuation?.resume(); continuation = nil }
}

/// Opens a `_blank` link in the same web view, so the control's `_blank` click reaches the network.
@MainActor final class BlankOpener: NSObject, WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(navigationAction.request)
        return nil
    }
}
