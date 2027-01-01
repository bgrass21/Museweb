import SwiftUI
import WebKit
import UIKit

/// 纯净内置浏览器：nonPersistent store、不共用 Cookie、零 JS 注入。
/// 定位只是接住直达链接/普通外链；授权类链接走弹窗，
/// 跳回 agent.meta.ai/connect 时关浏览器交主页面接续。
struct BrowserView: View {
    @ObservedObject var state: AppState
    let session: AppState.BrowserSession
    @StateObject private var model = BrowserModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { state.closeBrowser() } label: {
                    Image(systemName: "xmark").frame(width: 36, height: 36)
                }
                TextField("输入网址", text: $model.addressText, onCommit: { model.go() })
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                Button { model.reload() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 36, height: 36)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if model.progress > 0 && model.progress < 1 {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                    .frame(height: 3)
            }

            BrowserWebView(model: model, initialURL: session.url, state: state)
                .ignoresSafeArea(edges: .bottom)

            HStack(spacing: 28) {
                Button { model.goBack() } label: {
                    Image(systemName: "chevron.left").frame(width: 44, height: 40)
                }
                .disabled(!model.canGoBack)
                Button { model.goForward() } label: {
                    Image(systemName: "chevron.right").frame(width: 44, height: 40)
                }
                .disabled(!model.canGoForward)
                Spacer()
                Button {
                    if let url = model.currentURL {
                        UIPasteboard.general.string = url.absoluteString
                        state.showToast("链接已复制")
                    }
                } label: {
                    Image(systemName: "doc.on.doc").frame(width: 44, height: 40)
                }
            }
            .padding(.horizontal, 12)
        }
        .background(Color(.systemBackground))
    }
}

final class BrowserModel: ObservableObject {
    @Published var addressText = ""
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    var currentURL: URL?
    weak var webView: WKWebView?

    func go() {
        var text = addressText.trimmingCharacters(in: .whitespaces)
        if !text.contains("://") { text = "https://" + text }
        if let url = URL(string: text) { webView?.load(URLRequest(url: url)) }
    }
    func reload() { webView?.reload() }
    func goBack() { if webView?.canGoBack == true { webView?.goBack() } }
    func goForward() { if webView?.canGoForward == true { webView?.goForward() } }
}

struct BrowserWebView: UIViewRepresentable {
    let model: BrowserModel
    let initialURL: URL
    let state: AppState

    func makeCoordinator() -> Coordinator { Coordinator(model: model, state: state) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()   // 纯净：不共用 Cookie
        config.allowsInlineMediaPlayback = true
        // 零 JS 注入（无 user scripts、无 message handler）
        let webView = WKWebView(frame: UIScreen.main.bounds, configuration: config)
        webView.customUserAgent = kTargetUA
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        model.webView = webView
        model.addressText = initialURL.absoluteString
        context.coordinator.attach(webView)
        webView.load(URLRequest(url: initialURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let model: BrowserModel
        let state: AppState
        private var progressObs: NSKeyValueObservation?
        private var popupNav: UINavigationController?

        init(model: BrowserModel, state: AppState) {
            self.model = model
            self.state = state
            super.init()
        }

        func attach(_ webView: WKWebView) {
            progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                DispatchQueue.main.async { self?.model.progress = wv.estimatedProgress }
            }
        }

        func teardown() { progressObs?.invalidate() }

        private func sync(_ webView: WKWebView) {
            DispatchQueue.main.async {
                self.model.canGoBack = webView.canGoBack
                self.model.canGoForward = webView.canGoForward
                if let url = webView.url {
                    self.model.currentURL = url
                    self.model.addressText = url.absoluteString
                }
            }
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme != "http" && scheme != "https" && scheme != "about" && scheme != "blob" {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }
            // 授权完成回调：仅 agent.meta.ai/connect，关浏览器交主页面
            if url.host?.lowercased() == "agent.meta.ai" && url.path.hasPrefix("/connect") {
                DiagLog.shared.log("浏览器", "授权回调交主页面 \(DiagLog.redacted(url))")
                decisionHandler(.cancel)
                state.closeBrowser()
                state.send(.loadURL(url.absoluteString, nil))
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { sync(webView) }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { sync(webView) }

        /// 浏览器内授权类 window.open 开真弹窗（保 opener）。
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            let popup = WKWebView(frame: UIScreen.main.bounds, configuration: configuration)
            popup.customUserAgent = kTargetUA
            popup.navigationDelegate = self
            popup.uiDelegate = self
            let vc = UIViewController()
            vc.view.backgroundColor = .systemBackground
            popup.translatesAutoresizingMaskIntoConstraints = false
            vc.view.addSubview(popup)
            NSLayoutConstraint.activate([
                popup.leadingAnchor.constraint(equalTo: vc.view.leadingAnchor),
                popup.trailingAnchor.constraint(equalTo: vc.view.trailingAnchor),
                popup.topAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.topAnchor),
                popup.bottomAnchor.constraint(equalTo: vc.view.bottomAnchor)
            ])
            vc.navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: "关闭", style: .plain, target: self, action: #selector(closePopup))
            let nav = UINavigationController(rootViewController: vc)
            nav.modalPresentationStyle = .pageSheet
            popupNav = nav
            UIViewController.topMost()?.present(nav, animated: true)
            if let url = navigationAction.request.url, url.absoluteString != "about:blank" {
                popup.load(URLRequest(url: url))
            }
            return popup
        }

        func webViewDidClose(_ webView: WKWebView) { closePopup() }

        @objc private func closePopup() {
            popupNav?.dismiss(animated: true)
            popupNav = nil
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction,
                     didBecome download: WKDownload) { download.delegate = self }
        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse,
                     didBecome download: WKDownload) { download.delegate = self }

        func download(_ download: WKDownload,
                      decideDestinationUsing response: URLResponse,
                      suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            completionHandler(docs.appendingPathComponent(suggestedFilename))
        }

        func downloadDidFinish(_ download: WKDownload) {
            state.showToast("下载完成，文件在 App 文档目录")
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            state.showToast("下载失败")
        }
    }
}
