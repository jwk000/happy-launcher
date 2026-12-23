import WebKit

/// One offscreen renderer per Markdown preview. Only static snapshots reach the note UI.
@MainActor
final class MermaidRenderer: NSObject, WKNavigationDelegate {
    private static let layoutSize = CGSize(width: 1200, height: 800)
    private let webView: WKWebView
    private let world = WKContentWorld.defaultClient
    private var loaded = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = WKWebView(frame: CGRect(origin: .zero, size: Self.layoutSize), configuration: config)
        super.init()
        webView.navigationDelegate = self
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        .cancel
    }

    private static func libraryURL() -> URL? {
        var bundle = Bundle.main
        #if SWIFT_PACKAGE
        if bundle.bundleURL.pathExtension != "app" { bundle = .module }
        #endif
        return bundle.url(forResource: "mermaid.min", withExtension: "js", subdirectory: "Mermaid")
    }

    private func prepare() async throws {
        guard !loaded else { return }
        guard let url = Self.libraryURL() else { throw WorkspaceError.message("缺少本地 Mermaid 组件") }
        let library = try await Task.detached { try String(contentsOf: url, encoding: .utf8) }.value
        try Task.checkCancellation()
        // The initial blank document never navigates. Only our isolated world runs scripts.
        _ = try await webView.evaluateJavaScript("""
            const policy = document.createElement('meta');
            policy.httpEquiv = 'Content-Security-Policy';
            policy.content = "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'";
            document.head.appendChild(policy);
            document.body.style.cssText = 'margin:0;background:white;overflow:hidden';
            """, contentWorld: world)
        _ = try await webView.evaluateJavaScript(library + "\n;void 0", contentWorld: world)
        loaded = true
    }

    func render(_ source: String) async throws -> NSImage {
        guard source.utf16.count <= 50_000 else { throw WorkspaceError.message("图表超过 50,000 字符") }
        try await prepare()
        try Task.checkCancellation()
        // Responsive diagrams such as Gantt must not inherit the last snapshot’s width.
        webView.setFrameSize(Self.layoutSize)
        // Pass the note as an argument, never as JavaScript or HTML. Do not bind diagram actions.
        let result = try await webView.callAsyncJavaScript("""
            document.body.replaceChildren();
            mermaid.initialize({startOnLoad: false, securityLevel: 'strict', theme: 'default',
                suppressErrorRendering: true, maxTextSize: 50000, maxEdges: 500,
                secure: ['securityLevel', 'startOnLoad', 'maxTextSize', 'maxEdges', 'suppressErrorRendering']});
            try {
                const {svg} = await mermaid.render('noteDiagram', source);
                document.body.innerHTML = svg;
                const diagram = document.querySelector('svg');
                const box = diagram.viewBox.baseVal;
                if (!(box.width > 0 && box.height > 0)) throw Error('无法确定图表尺寸');
                const scale = Math.min(1, 1440 / box.width, 1600 / box.height);
                const width = Math.ceil(box.width * scale), height = Math.ceil(box.height * scale);
                diagram.style.cssText = 'display:block;max-width:none;width:' + width + 'px;height:' + height + 'px';
                return {width, height};
            } catch (error) {
                return {error: String(error.message || error).slice(0, 350)};
            }
            """, arguments: ["source": source], contentWorld: world)
        guard let info = result as? [String: Any] else { throw WorkspaceError.message("未生成图表") }
        if let error = info["error"] as? String { throw WorkspaceError.message(error) }
        guard let width = info["width"] as? Int, let height = info["height"] as? Int,
              (1...1440).contains(width), (1...1600).contains(height) else {
            throw WorkspaceError.message("图表尺寸无效")
        }
        try Task.checkCancellation()
        webView.setFrameSize(NSSize(width: width, height: height))
        return try await webView.takeSnapshot(configuration: nil)
    }
}
