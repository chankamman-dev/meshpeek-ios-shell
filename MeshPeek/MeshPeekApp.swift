import SwiftUI
import UIKit
import WebKit

@main
struct MeshPeekApp: App {
    var body: some Scene {
        WindowGroup(id: "viewer") {
            ViewerScreen().preferredColorScheme(.dark)
        }
    }
}

// Regions must be in the coordinate space occupied by the web view. SwiftUI
// already applies the asymmetric safe areas. Only the background is full-bleed.
private struct ViewerLayout: Equatable {
    let size: CGSize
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

    var dictionary: [String: Any] {
        let bounds = CGRect(origin: .zero, size: size)
        func frames(_ regions: [CGRect]) -> [[CGFloat]] {
            regions.compactMap { rect in
                let box = bounds.intersection(rect)
                guard !box.isNull, box.width > 0 || box.height > 0 else { return nil }
                return [box.minX, box.minY, max(1, box.width), max(1, box.height)]
            }
        }
        return ["width": size.width, "height": size.height,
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
    @State private var incoming: IncomingDocument?
    @State private var share: SharedImage?
    private let entry = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web")

    var body: some View {
        GeometryReader { proxy in
            if let entry, !failed {
                OfflineViewer(entry: entry, layout: ViewerLayout(proxy,
                    regular: horizontal == .regular && vertical == .regular,
                    reduceMotion: reduceMotion, largeText: textSize >= .xxLarge,
                    multipleWindows: multipleWindows, active: phase == .active),
                    incoming: incoming, onFailure: { failed = true },
                    onOpenWindow: { if multipleWindows { openWindow(id: "viewer") } },
                    onShare: { share = SharedImage(image: $0) },
                    onFinished: { if incoming?.id == $0 { incoming = nil } })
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
        .background(Color("Workbench").ignoresSafeArea())
        .sheet(item: $share) { ShareSheet(item: $0) }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            incoming = IncomingDocument(url)
            failed = false
        }
    }
}

// Only an explicit document-open event grants access. JavaScript cannot supply
// a filesystem path. Chunks are pulled on demand instead of bridging a whole STL.
private final class IncomingDocument: Sendable {
    let id = UUID().uuidString
    let url: URL
    private let scoped: Bool
    private let reader = Reader()

    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }
    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    private actor Reader {
        var handle: FileHandle?
        var length: Int = 0

        func open(_ url: URL) throws -> Int {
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

private struct OfflineViewer: UIViewRepresentable {
    let entry: URL
    let layout: ViewerLayout
    let incoming: IncomingDocument?
    let onFailure: () -> Void
    let onOpenWindow: () -> Void
    let onShare: (UIImage) -> Void
    let onFinished: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.addScriptMessageHandler(context.coordinator,
            contentWorld: .page, name: "meshPeek")
        let view = WKWebView(frame: .zero, configuration: config)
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
        private var sentFile: String?
        private var lastRecovery: Date?

        init(_ host: OfflineViewer) {
            self.host = host
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(memoryPressure),
                name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        }

        func attach(_ view: WKWebView) {
            webView = view
            loaded = false
            sentLayout = nil
            sentFile = nil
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
                guard self.loaded else { return }
                let layout = self.host.layout
                if layout != self.sentLayout, layout.size.width > 0, layout.size.height > 0 {
                    self.sentLayout = layout
                    self.notify("layout", layout.dictionary)
                }
                if let file = self.host.incoming, self.sentFile != file.id {
                    self.sentFile = file.id
                    self.notify("document", ["id": file.id, "name": file.url.lastPathComponent])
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
                guard let file = host.incoming, command["id"] as? String == file.id else {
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
