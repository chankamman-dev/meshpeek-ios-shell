import SwiftUI
import WebKit

@main
struct MeshPeekApp: App {
    var body: some Scene {
        WindowGroup {
            ViewerScreen()
                .preferredColorScheme(.dark)
        }
    }
}

private struct ViewerScreen: View {
    @State private var failed = false
    private let entry = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web")

    var body: some View {
        ZStack {
            // Only the background extends beyond the changing safe area on iPhone Duo.
            Color("Workbench").ignoresSafeArea()
            if let entry {
                if failed {
                    ContentUnavailableView {
                        Label("检视器已停止运行", systemImage: "cube")
                    } description: {
                        Text("重新打开后，请再次导入模型。若问题持续，请试用面数较少的文件。")
                    } actions: {
                        Button("重新打开") { failed = false }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    OfflineViewer(entry: entry) { failed = true }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView(
                    "缺少检视器文件",
                    systemImage: "folder.badge.questionmark",
                    description: Text("请检查安装包是否包含 Web/index.html。")
                )
            }
        }
    }
}

private struct OfflineViewer: UIViewRepresentable {
    let entry: URL
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(entry: entry, onFailure: onFailure)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        // iOS supplies the native Files picker for the page's HTML file input.
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.allowsLinkPreview = false
        context.coordinator.loadViewer(in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Preserve the same WebGL context, models and camera while folding or rotating.
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let entry: URL
        private let onFailure: () -> Void
        private var lastRecovery: Date?

        init(entry: URL, onFailure: @escaping () -> Void) {
            self.entry = entry
            self.onFailure = onFailure
        }

        func loadViewer(in webView: WKWebView) {
            webView.loadFileURL(entry, allowingReadAccessTo: entry.deletingLastPathComponent())
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor action: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard action.targetFrame?.isMainFrame == true,
                  let url = action.request.url, url.isFileURL,
                  url.standardizedFileURL.path == entry.standardizedFileURL.path
            else { return .cancel }
            return .allow
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // A large mesh can exhaust the content process's memory. Avoid a reload loop.
            if let lastRecovery, Date().timeIntervalSince(lastRecovery) < 15 {
                onFailure()
                return
            }
            lastRecovery = Date()
            loadViewer(in: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { onFailure() }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { onFailure() }
        }
    }
}
