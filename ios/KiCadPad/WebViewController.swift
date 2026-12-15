import UIKit
import WebKit

/// Holds the web app full screen and connects it to iPad features the browser cannot reach:
/// Apple Pencil double tap / squeeze, saving to Files through the share sheet, files opened with the app.
final class WebViewController: UIViewController, UIScrollViewDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIPencilInteractionDelegate {
    private var webView: WKWebView!
    private var ready = false
    private var pendingOpen: [URL] = []
    private let selfTest = ProcessInfo.processInfo.arguments.contains("-selftest")
    private var savedInTest: [String] = []
    private let penTest = ProcessInfo.processInfo.arguments.contains("-pentest")
    private static let paper = UIColor(red: 0xF7 / 255, green: 0xF7 / 255, blue: 0xF5 / 255, alpha: 1)

    // the drawing takes the whole screen: no clock / battery bar, no home-indicator margin left empty
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { [.bottom] }

    override func loadView() {
        let cfg = WKWebViewConfiguration()
        let webRoot = Bundle.main.resourceURL!.appendingPathComponent("Web")
        cfg.setURLSchemeHandler(SchemeHandler(root: webRoot), forURLScheme: SchemeHandler.scheme)
        cfg.userContentController.add(WeakHandler(self), name: "kvNative")
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsLinkPreview = false
        wv.allowsBackForwardNavigationGestures = false
        wv.scrollView.bounces = false
        // the pinch belongs to the drawing (handled in the page), never to the whole page
        wv.scrollView.minimumZoomScale = 1
        wv.scrollView.maximumZoomScale = 1
        wv.scrollView.bouncesZoom = false
        wv.scrollView.pinchGestureRecognizer?.isEnabled = false
        wv.scrollView.delegate = self
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.isOpaque = false
        wv.backgroundColor = Self.paper
        if #available(iOS 16.4, *) { wv.isInspectable = true }
        webView = wv

        let root = UIView()
        root.backgroundColor = Self.paper
        root.addSubview(wv)
        wv.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            wv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            wv.topAnchor.constraint(equalTo: root.topAnchor),
            wv.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        let pencil = UIPencilInteraction()
        pencil.delegate = self
        root.addInteraction(pencil)
        let roll = PencilRollWatcher(target: nil, action: nil)
        roll.owner = self
        roll.cancelsTouchesInView = false
        roll.delaysTouchesBegan = false
        roll.delaysTouchesEnded = false
        roll.delegate = roll
        wv.addGestureRecognizer(roll)
        if #available(iOS 17.5, *) {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHover(_:)))
            hover.cancelsTouchesInView = false
            hover.delegate = roll
            wv.addGestureRecognizer(hover)
        }
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if penTest {
            // CI: the pen input test page (synthetic Pencil strokes on a small made-up board), result -> Documents/pentest.json
            webView.load(URLRequest(url: URL(string: "\(SchemeHandler.scheme)://app/pentest.html#auto,demo")!))
            pollPenTest(left: 120)
            return
        }
        webView.load(URLRequest(url: URL(string: "\(SchemeHandler.scheme)://app/index.html")!))
        if selfTest { DispatchQueue.main.asyncAfter(deadline: .now() + 70) { [weak self] in self?.runSelfTest(reason: "timeout") } }
    }


    // MARK: Apple Pencil

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        // iOS 16 – 17.4 (on 17.5+ the newer method below is called instead)
        if UIPencilInteraction.preferredTapAction == .ignore { return }
        pencil("tap")
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        if UIPencilInteraction.preferredTapAction == .ignore { return }
        pencil("tap", at: tap.hoverPose.map { webPoint($0.location, from: interaction.view) })
    }

    /// Pencil Pro squeeze: a tool palette where the Pencil hovers (Apple's guidance for squeeze), unless the user turned squeeze off
    /// or gave it to a system shortcut in Settings.
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended else { return }
        switch UIPencilInteraction.preferredSqueezeAction {
        case .ignore, .runSystemShortcut: return
        default: break
        }
        pencil("squeeze", at: squeeze.hoverPose.map { webPoint($0.location, from: interaction.view) } ?? lastPencilPoint)
    }

    private func webPoint(_ p: CGPoint, from v: UIView?) -> CGPoint { v.map { $0.convert(p, to: webView) } ?? p }

    private func pencil(_ kind: String, at p: CGPoint? = nil, done: ((String) -> Void)? = nil) {
        let xy = p.map { ", \(Int($0.x)), \(Int($0.y))" } ?? ""
        webView.evaluateJavaScript("window.KV_pencil ? window.KV_pencil('\(kind)'\(xy)) : 'not-ready'") { r, _ in done?((r as? String) ?? "error") }
    }

    // MARK: Pencil Pro barrel roll and hover (read alongside the page's own touch handling, never instead of it)

    var lastPencilPoint: CGPoint?
    private var lastRoll: CGFloat?
    private var rollSent: CGFloat = 0

    func pencilRoll(_ angle: CGFloat, at p: CGPoint, begin: Bool) {
        lastPencilPoint = p
        if begin { lastRoll = angle; rollSent = 0; webView.evaluateJavaScript("window.KV_pencilRoll && window.KV_pencilRoll(0, true)", completionHandler: nil); return }
        guard let prev = lastRoll else { lastRoll = angle; return }
        var d = angle - prev
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        lastRoll = angle
        rollSent += d
        if abs(rollSent) >= 0.035 {  // about 2 degrees
            let deg = Double(rollSent) * 180 / .pi
            rollSent = 0
            webView.evaluateJavaScript("window.KV_pencilRoll && window.KV_pencilRoll(\(String(format: "%.2f", deg)), false)", completionHandler: nil)
        }
    }

    // MARK: haptics on the Pencil Pro (snaps, corners, a finished track)

    private var feedback: AnyObject?
    private func haptic(_ kind: String, x: Double, y: Double) {
        guard #available(iOS 17.5, *) else { return }
        let g: UICanvasFeedbackGenerator
        if let f = feedback as? UICanvasFeedbackGenerator { g = f } else { g = UICanvasFeedbackGenerator(view: webView); feedback = g }
        let p = CGPoint(x: x, y: y)
        if kind == "complete" { g.pathCompleted(at: p) } else { g.alignmentOccurred(at: p) }
    }

    // MARK: files opened with the app

    func open(urls: [URL]) {
        if !ready { pendingOpen += urls; return }
        var list: [[String: String]] = []
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            if let d = try? Data(contentsOf: u) { list.append(["name": u.lastPathComponent, "data": d.base64EncodedString()]) }
        }
        guard !list.isEmpty, let json = try? JSONSerialization.data(withJSONObject: list), let s = String(data: json, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.KV_openNative && window.KV_openNative(\(s))", completionHandler: nil)
    }

    // MARK: messages from the page

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            let p = pendingOpen; pendingOpen = []
            if !p.isEmpty { open(urls: p) }
            if selfTest { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.runSelfTest(reason: "ready") } }
        case "haptic":
            let fallback = lastPencilPoint ?? CGPoint(x: webView.bounds.midX, y: webView.bounds.midY)
            haptic(body["kind"] as? String ?? "align", x: (body["x"] as? NSNumber)?.doubleValue ?? Double(fallback.x), y: (body["y"] as? NSNumber)?.doubleValue ?? Double(fallback.y))
        case "save":
            save(files: body["files"] as? [[String: Any]] ?? [])
        case "store":
            store(project: body["project"] as? String ?? "project", files: body["files"] as? [[String: String]] ?? [])
        default: break
        }
    }

    // the app's own folder: Documents/<project>/ (shown in the Files app under 「나의 iPad › KiCadPad」)
    private func store(project: String, files: [[String: String]]) {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        var safeP = project.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        if safeP.isEmpty { safeP = "project" }
        let dir = docs.appendingPathComponent(safeP, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var n = 0
        for f in files {
            guard let name = f["name"], let text = f["text"] else { continue }
            let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
            if safe.isEmpty { continue }
            if (try? text.write(to: dir.appendingPathComponent(safe), atomically: true, encoding: .utf8)) != nil { n += 1 }
        }
        webView.evaluateJavaScript("window.KV_stored && window.KV_stored(\(n))", completionHandler: nil)
    }

    private func save(files: [[String: Any]]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("save-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for f in files {
            guard let name = f["name"] as? String, let b = f["data"] as? String, let d = Data(base64Encoded: b) else { continue }
            let safe = name.replacingOccurrences(of: "/", with: "_")
            let u = dir.appendingPathComponent(safe.isEmpty ? "file" : safe)
            if (try? d.write(to: u)) != nil { urls.append(u) }
        }
        guard !urls.isEmpty else { return }
        if selfTest { savedInTest += urls.map { $0.lastPathComponent }; return }
        let share = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let pop = share.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.maxY - 60, width: 1, height: 1)
            pop.permittedArrowDirections = [.down]
        }
        present(share, animated: true)
    }

    // MARK: JavaScript dialogs (the editor asks before discarding unsaved work)

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "확인", style: .default) { _ in completionHandler() })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "취소", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "확인", style: .default) { _ in completionHandler(true) })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "취소", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "확인", style: .default) { _ in completionHandler(a.textFields?.first?.text) })
        present(a, animated: true)
    }

    // links that leave the app (library sources, help pages) open in Safari
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = action.request.url, action.targetFrame?.isMainFrame != false, let s = u.scheme, s == "http" || s == "https", action.navigationType == .linkActivated {
            UIApplication.shared.open(u); decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = action.request.url, u.scheme == "http" || u.scheme == "https" { UIApplication.shared.open(u) }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    // MARK: self test (CI: simulator run with -selftest writes Documents/selftest.json)

    private var testRan = false
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { nil }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { if scrollView.zoomScale != 1 { scrollView.setZoomScale(1, animated: false) } }
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { scrollView.pinchGestureRecognizer?.isEnabled = false }

    private func runSelfTest(reason: String) {
        if testRan { return }
        testRan = true
        let js = """
        for (let i = 0; i < 600 && !(window.KiCadViewer && window.KV_pencil); i++) await new Promise(r => setTimeout(r, 100));
        const out = { reason: '\(reason)', waited: performance.now() | 0, build: window.KV_BUILD || '', href: location.href, ua: navigator.userAgent };
        const V = window.KiCadViewer, KV = V && V.KV;
        out.app = !!KV; out.native = !!(KV && KV.native);
        out.idb = await new Promise(r => { try { const q = indexedDB.open('kv-selftest', 1); q.onsuccess = () => { q.result.close(); r(true); }; q.onerror = () => r(String(q.error)); } catch (e) { r(String(e)); } });
        out.libindex = await fetch('libindex.json').then(x => x.ok ? x.text().then(t => t.length) : 'status ' + x.status).catch(e => String(e));
        const pcb = '(kicad_pcb (version 20240108) (generator "selftest") (general (thickness 1.6)) (layers (0 "F.Cu" signal) (31 "B.Cu" signal) (44 "Edge.Cuts" user)) (net 0 "") (net 1 "N1") (gr_rect (start 0 0) (end 20 20) (stroke (width 0.1) (type default)) (fill none) (layer "Edge.Cuts")) (footprint "t:R" (layer "F.Cu") (at 10 10) (pad "1" smd rect (at -1 0) (size 1 1) (layers "F.Cu") (net 0 "")) (pad "2" smd rect (at 1 0) (size 1 1) (layers "F.Cu") (net 0 ""))))';
        out.opened = window.KV_openNative ? window.KV_openNative([{ name: 'selftest.kicad_pcb', data: btoa(pcb) }]) : 'no hook';
        for (let i = 0; i < 50 && !(KV && KV.UI.S.cur); i++) await new Promise(r => setTimeout(r, 100));
        out.doc = KV && KV.UI.S.cur ? (KV.UI.S.cur.type || 'open') : null;
        if (KV && KV.EDIT) { KV.EDIT.setTool('route'); KV.EDIT.setTool('select'); }
        out.toolBefore = KV && KV.EDIT ? KV.EDIT.state.tool : null;
        out.shared = !navigator.share ? 'no share' : await navigator.share({ files: [new File(['(kicad_pcb)'], 'saved.kicad_pcb')] }).then(() => 'ok', e => String(e));
        out.palette = window.KV_pencil ? window.KV_pencil('squeeze', 300, 300) : null;
        out.paletteShown = !!document.getElementById('pencil-pal');
        if (out.paletteShown) window.KV_pencil('squeeze');
        if (KV && KV.EDIT && KV.UI.S.cur && KV.UI.S.cur.items.fps && KV.UI.S.cur.items.fps[0]) {
          KV.EDIT.setTool('select'); KV.EDIT.setSel([KV.UI.S.cur.items.fps[0].node]);
          window.KV_pencilRoll(0, true); out.roll = window.KV_pencilRoll(95, false); KV.EDIT.undo(); KV.EDIT.setSel([]);
        }
        if (KV && KV.EDIT) { KV.EDIT.setTool('route'); KV.EDIT.setTool('select'); }
        out.viewport = (document.querySelector('meta[name=viewport]') || {}).content || ''; out.slim = document.body.classList.contains('focus'); out.errors = (window.KV_errors || []).length; out.errList = (window.KV_errors || []).slice(0, 5).map(String);
        return JSON.stringify(out);
        """
        webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self = self else { return }
            var report: [String: Any] = [:]
            switch result {
            case .success(let v): if let s = v as? String, let d = s.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { report = o }
            case .failure(let e): report["jsError"] = String(describing: e)
            }
            // WebKit may raise maximumZoomScale again when it reads the viewport; what matters is that
            // the page cannot zoom: pinch off, zoom stays at 1 (scrollViewDidZoom snaps it back)
            let sv = self.webView.scrollView
            report["pageZoomMax"] = Double(sv.maximumZoomScale)
            report["pageZoom"] = Double(sv.zoomScale)
            report["pinchOff"] = !(sv.pinchGestureRecognizer?.isEnabled ?? false)
            // the native Pencil path: the same call a double tap makes
            // the native Pencil path: a double tap switches the eraser on, a second one off; the side quick menu (four finger tap)
            self.pencil("tap") { tapResult in
                report["pencilTap"] = tapResult
                self.pencil("tap") { t2 in
                    report["pencilTap2"] = t2
                    self.pencil("menu", at: CGPoint(x: 500, y: 400)) { m in
                        report["menu"] = m
                        // pick 앞↔뒤 층 in the menu, then open it again so the screenshot shows it
                        self.webView.evaluateJavaScript("window.KV_pencilChoose ? window.KV_pencilChoose('flip') : ''") { v, _ in
                            report["chooseFlip"] = (v as? String) ?? ""
                            self.pencil("menu", at: CGPoint(x: 500, y: 400)) { _ in }
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    report["saved"] = self.savedInTest
                    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    if let d = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                        try? d.write(to: docs.appendingPathComponent("selftest.json"))
                    }
                    NSLog("KVSELFTEST %@", String(data: (try? JSONSerialization.data(withJSONObject: report)) ?? Data(), encoding: .utf8) ?? "")
                }
            }
        }
    }
}

extension WebViewController {
    fileprivate func pollPenTest(left: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self else { return }
            self.webView.evaluateJavaScript("window.KV_pentestDone ? JSON.stringify(window.KV_pentestDone) : ''") { v, _ in
                let s = (v as? String) ?? ""
                if s.isEmpty && left > 0 { self.pollPenTest(left: left - 1); return }
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let out = s.isEmpty ? "{\"fails\":1,\"passes\":0,\"text\":\"timeout\"}" : s
                try? out.data(using: .utf8)?.write(to: docs.appendingPathComponent("pentest.json"))
                NSLog("KVPENTEST %@", out)
            }
        }
    }
}

extension WebViewController {
    @available(iOS 17.5, *)
    @objc fileprivate func pencilHover(_ g: UIHoverGestureRecognizer) {
        guard let wv = g.view else { return }
        let p = g.location(in: wv)
        switch g.state {
        case .began: pencilRoll(g.rollAngle, at: p, begin: true)
        case .changed: pencilRoll(g.rollAngle, at: p, begin: false)
        default: break
        }
    }
}

/// Watches Pencil touches for the barrel roll angle (Pencil Pro, iOS 17.5+). It never recognizes, so the page gets every touch as before.
private final class PencilRollWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    weak var owner: WebViewController?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { feed(touches, begin: true) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { feed(touches, begin: false) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    private func feed(_ touches: Set<UITouch>, begin: Bool) {
        guard let t = touches.first(where: { $0.type == .pencil }), let v = view else { return }
        if #available(iOS 17.5, *) { owner?.pencilRoll(t.rollAngle, at: t.location(in: v), begin: begin) }
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// WKUserContentController keeps its handlers alive; this breaks the cycle with the view controller.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}
