import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

@main
struct MeshPeekApp: App {
    var body: some Scene {
        WindowGroup(id: "viewer") {
            ViewerScreen().preferredColorScheme(.dark)
        }
    }
}

// The content surface spans the window. Keep system margins as metadata for
// interactive controls, in the same physical coordinate system as the fold.
private struct ViewerLayout: Equatable {
    let size: CGSize
    var safe: UIEdgeInsets = .zero
    var status: CGRect = .null
    let divisions: [CGRect]
    let occlusions: [CGRect]
    let regular: Bool
    let reduceMotion: Bool
    let largeText: Bool
    let multipleWindows: Bool
    let active: Bool

    init(_ proxy: GeometryProxy, regular: Bool, reduceMotion: Bool, largeText: Bool,
         multipleWindows: Bool, active: Bool) {
        size = proxy.size
        self.regular = regular
        self.reduceMotion = reduceMotion
        self.largeText = largeText
        self.multipleWindows = multipleWindows
        self.active = active
        if #available(iOS 27.1, *) {
            divisions = proxy.reservedRegions(kind: .division, layoutDirectionBehavior: .fixed).map(\.frame)
            occlusions = proxy.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed).map(\.frame)
            return
        }
        divisions = []
        occlusions = []
    }

    @MainActor
    func measured(in view: WKWebView) -> ViewerLayout {
        var result = self
        guard let window = view.window else { return result }
        // SwiftUI can zero a child view's own insets when the container
        // ignores the safe area. Intersect the actual window safe frame
        // with the view instead, including windows in Split View.
        let frame = view.convert(window.bounds.inset(by: window.safeAreaInsets), from: window)
        let bounds = view.bounds
        let clipped = frame.intersection(bounds)
        if !clipped.isEmpty {
            result.safe = UIEdgeInsets(top: max(0, clipped.minY - bounds.minY),
                left: max(0, clipped.minX - bounds.minX),
                bottom: max(0, bounds.maxY - clipped.maxY),
                right: max(0, bounds.maxX - clipped.maxX))
        } else {
            result.safe = view.safeAreaInsets
        }
        if let scene = window.windowScene, let manager = scene.statusBarManager,
           !manager.isStatusBarHidden, !manager.statusBarFrame.isEmpty {
            let rect = view.convert(manager.statusBarFrame, from: scene.screen.coordinateSpace)
            result.status = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        }
        return result
    }

    var dictionary: [String: Any] {
        let bounds = CGRect(origin: .zero, size: size)
        func frames(_ regions: [CGRect]) -> [[CGFloat]] {
            regions.compactMap { rect in
                let box = bounds.intersection(rect)
                guard !box.isEmpty else { return nil }
                return [box.minX, box.minY, box.width, box.height]
            }
        }
        return ["width": size.width, "height": size.height,
                "safe": [safe.top, safe.right, safe.bottom, safe.left],
                "status": frames([status]), "edgeToEdge": true, "batchPicker": true,
                "divisions": frames(divisions), "occlusions": frames(occlusions),
                "regular": regular, "reduceMotion": reduceMotion, "largeText": largeText,
                "multipleWindows": multipleWindows, "active": active]
    }
}

private struct SharedImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct ShareSheet: UIViewControllerRepresentable {
    let item: SharedImage
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [item.image], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ViewerScreen: View {
    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.verticalSizeClass) private var vertical
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.supportsMultipleWindows) private var multipleWindows
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var phase
    @State private var failed = false
    @State private var focused = false
    @State private var incoming: [IncomingDocument] = []
    @State private var picking = false
    @State private var pickerFailed = false
    @State private var share: SharedImage?
    private let entry = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web")

    var body: some View {
        GeometryReader { proxy in
            if let entry, !failed {
                OfflineViewer(entry: entry, layout: ViewerLayout(proxy,
                    regular: horizontal == .regular && vertical == .regular,
                    reduceMotion: reduceMotion, largeText: textSize >= .xxLarge,
                    multipleWindows: multipleWindows, active: phase == .active),
                    incoming: incoming, onFailure: { focused = false; failed = true },
                    onFocus: { focused = $0 },
                    onChooseFiles: { picking = true },
                    onOpenWindow: { if multipleWindows { openWindow(id: "viewer") } },
                    onShare: { share = SharedImage(image: $0) },
                    onFinished: { id in incoming.removeAll { $0.id == id } })
                    .frame(width: proxy.size.width, height: proxy.size.height)
            } else {
                ContentUnavailableView {
                    Label("检视器暂时无法显示", systemImage: "cube")
                } description: {
                    Text("请重新打开后再导入。较大的模型可以先减面或分件。")
                } actions: {
                    Button("重新打开") { failed = false }.buttonStyle(.borderedProminent)
                }
            }
        }
        .ignoresSafeArea(.container, edges: failed ? [] : .all)
        .background(Color("Workbench").ignoresSafeArea())
        .statusBarHidden(focused)
        .persistentSystemOverlays(focused ? .hidden : .automatic)
        .sheet(item: $share) { ShareSheet(item: $0) }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                incoming.append(contentsOf: urls.filter(\.isFileURL).map(IncomingDocument.init))
            case .failure:
                pickerFailed = true
            }
        }
        .alert("无法打开文件选择器", isPresented: $pickerFailed) {
            Button("好", role: .cancel) {}
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            incoming.append(IncomingDocument(url))
            failed = false
        }
    }
}

// Only an explicit document-open event grants access. JavaScript cannot supply
// a filesystem path. Chunks are pulled on demand instead of bridging a whole STL.
private final class IncomingDocument: Sendable {
    let id = UUID().uuidString
    let url: URL
    private let reader = Reader()

    init(_ url: URL) { self.url = url }

    // Only the item currently being read needs a security scope and handle.
    // A cancelled pending item never opens its file.
    private actor Reader {
        var handle: FileHandle?
        var scopedURL: URL?
        var length: Int = 0

        deinit {
            try? handle?.close()
            scopedURL?.stopAccessingSecurityScopedResource()
        }

        func open(_ url: URL) throws -> Int {
            if handle != nil { return length }
            if scopedURL == nil, url.startAccessingSecurityScopedResource() { scopedURL = url }
            let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard properties.isRegularFile == true, let size = properties.fileSize,
                  size > 0 && size <= 220 * 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
            handle = try FileHandle(forReadingFrom: url)
            length = size
            return size
        }

        func chunk(offset: Int, count: Int) throws -> String {
            guard let handle, offset >= 0, count > 0, count <= 2 * 1_048_576,
                  offset <= length - count else { throw CocoaError(.fileReadCorruptFile) }
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: count)
            guard let data, data.count == count else { throw CocoaError(.fileReadCorruptFile) }
            return data.base64EncodedString()
        }
    }

    func open() async throws -> Int { try await reader.open(url) }
    func chunk(offset: Int, count: Int) async throws -> String {
        try await reader.chunk(offset: offset, count: count)
    }
}

private final class EdgeWebView: WKWebView {
    var geometryChanged: (() -> Void)?

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        geometryChanged?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        geometryChanged?()
    }
}

private struct OfflineViewer: UIViewRepresentable {
    let entry: URL
    let layout: ViewerLayout
    let incoming: [IncomingDocument]
    let onFailure: () -> Void
    let onFocus: (Bool) -> Void
    let onChooseFiles: () -> Void
    let onOpenWindow: () -> Void
    let onShare: (UIImage) -> Void
    let onFinished: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.addScriptMessageHandler(context.coordinator,
            contentWorld: .page, name: "meshPeek")
        let view = EdgeWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.bounces = false
        view.scrollView.isScrollEnabled = false
        view.scrollView.minimumZoomScale = 1
        view.scrollView.maximumZoomScale = 1
        view.allowsLinkPreview = false
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        (view as? EdgeWebView)?.geometryChanged = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "meshPeek", contentWorld: .page)
        view.navigationDelegate = nil
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
        private var host: OfflineViewer
        private weak var webView: WKWebView?
        private var loaded = false
        private var queued = false
        private var sentLayout: ViewerLayout?
        private var sentFiles = Set<String>()
        private var lastRecovery: Date?

        init(_ host: OfflineViewer) {
            self.host = host
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(memoryPressure),
                name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        }

        func attach(_ view: WKWebView) {
            webView = view
            (view as? EdgeWebView)?.geometryChanged = { [weak self] in self?.scheduleUpdate() }
            loaded = false
            sentLayout = nil
            sentFiles.removeAll()
            view.loadFileURL(host.entry, allowingReadAccessTo: host.entry.deletingLastPathComponent())
        }

        func update(_ value: OfflineViewer) {
            host = value
            scheduleUpdate()
        }

        // A fold can deliver multiple changes in one run loop. Publish the latest
        // geometry only, leaving the WebGL context and gesture state intact.
        private func scheduleUpdate() {
            guard loaded, !queued else { return }
            queued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.queued = false
                guard self.loaded, let view = self.webView else { return }
                let layout = self.host.layout.measured(in: view)
                if layout != self.sentLayout, layout.size.width > 0, layout.size.height > 0 {
                    self.sentLayout = layout
                    self.notify("layout", layout.dictionary)
                }
                let pending = self.host.incoming
                self.sentFiles.formIntersection(pending.map(\.id))
                let added = pending.filter { !self.sentFiles.contains($0.id) }
                if !added.isEmpty {
                    self.sentFiles.formUnion(added.map(\.id))
                    let files = added.map { ["id": $0.id, "name": $0.url.lastPathComponent] }
                    self.notify("documents", ["files": files])
                }
            }
        }

        private func notify(_ type: String, _ value: [String: Any]) {
            webView?.callAsyncJavaScript("window.meshPeekHost?.(type, value)",
                arguments: ["type": type, "value": value], in: nil, in: .page,
                completionHandler: nil)
        }

        @objc private func memoryPressure() {
            notify("pressure", [:])
        }

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.standardizedFileURL.path == host.entry.standardizedFileURL.path,
                  let command = message.body as? [String: Any],
                  let action = command["action"] as? String else {
                replyHandler(nil,"无效请求")
                return
            }
            switch action {
            case "focus":
                guard let enabled = command["enabled"] as? Bool else {
                    replyHandler(nil, "无效的显示设置")
                    return
                }
                host.onFocus(enabled)
            case "chooseFiles":
                host.onChooseFiles()
            case "newWindow":
                guard host.layout.multipleWindows else { replyHandler(nil, "当前无法打开新窗口"); return }
                host.onOpenWindow()
            case "haptic":
                UISelectionFeedbackGenerator().selectionChanged()
            case "share":
                guard let source = command["png"] as? String, source.utf8.count < 18_000_000,
                      let data = Data(base64Encoded: source), let image = UIImage(data: data) else {
                    replyHandler(nil, "无法生成分享图片")
                    return
                }
                host.onShare(image)
            case "size", "read", "finish":
                guard let id = command["id"] as? String,
                      let file = host.incoming.first(where: { $0.id == id }) else {
                    replyHandler(nil, "文件已切换")
                    return
                }
                if action == "finish" {
                    host.onFinished(file.id)
                } else {
                    Task {
                        do {
                            if action == "size" {
                                let size = try await file.open()
                                replyHandler(size, nil)
                            } else if let offset = command["offset"] as? Int, let count = command["count"] as? Int {
                                let data = try await file.chunk(offset: offset, count: count)
                                replyHandler(data,nil)
                            } else {
                                replyHandler(nil,"无效的读取范围")
                            }
                        } catch {
                            replyHandler(nil,"请确认文件已下载、可读取且未超过容量限制")
                        }
                    }
                    return
                }
            default:
                replyHandler(nil,"不支持的操作")
                return
            }
            replyHandler(true,nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            scheduleUpdate()
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.targetFrame?.isMainFrame == true,
                  let url = action.request.url, url.isFileURL,
                  url.standardizedFileURL.path == host.entry.standardizedFileURL.path
            else { return .cancel }
            return .allow
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            host.onFocus(false)
            if let lastRecovery, Date().timeIntervalSince(lastRecovery) < 15 {
                host.onFailure()
                return
            }
            lastRecovery = Date()
            attach(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { host.onFailure() }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { host.onFailure() }
        }
    }
}
