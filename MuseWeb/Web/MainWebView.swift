import SwiftUI
import WebKit
import UIKit

/// 主页面 WebView（每账号一个实例，保活叠放）。
/// 导航分流铁律：
/// - auth 类主页面导航一律放行（不拦截、不断 OAuth 回调）；
/// - 只有个人中心（Accounts Center）→ 弹窗；
/// - 授权类 window.open → 真弹窗保 opener、原样加载；
/// - 普通外链 → 弹窗浏览器；
/// - 非 http scheme → 系统打开。
struct MainWebView: UIViewRepresentable {
    let account: Account
    let isActive: Bool
    @ObservedObject var state: AppState

    func makeCoordinator() -> Coordinator { Coordinator(account: account, state: state) }

    func makeUIView(context: Context) -> ScaledContainerView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = AccountStore.dataStore(for: account)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let ucc = config.userContentController
        ucc.addUserScript(WKUserScript(source: Scripts.uaOverride,
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false))
        ucc.addUserScript(WKUserScript(source: Scripts.mainFix,
                                       injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        ucc.addUserScript(WKUserScript(source: Scripts.dpi(scale: state.dpiPercent / 100),
                                       injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        ucc.add(WeakScriptMessageHandler(context.coordinator), name: "museDiag")

        let webView = WKWebView(frame: UIScreen.main.bounds, configuration: config)
        webView.customUserAgent = kTargetUA
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsLinkPreview = false
        context.coordinator.attach(webView)
        WebViewRegistry.shared.register(webView, accountID: account.id)

        let container = ScaledContainerView(webView: webView)
        container.scale = CGFloat(state.dpiPercent / 100)
        context.coordinator.installDrawerGestures(on: container)

        // 冷启动缓存优先秒开；手动刷新/重试/导入后走默认策略
        if let url = URL(string: kHomeURL) {
            webView.load(URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad,
                                    timeoutInterval: 30))
        }
        DiagLog.shared.log("页面", "创建账号实例「\(account.name)」active=\(isActive)")
        return container
    }

    func updateUIView(_ container: ScaledContainerView, context: Context) {
        context.coordinator.isActive = isActive
        let scale = CGFloat(state.dpiPercent / 100)
        if abs(container.scale - scale) > 0.0001 {
            container.scale = scale
            context.coordinator.applyDPI(scale: Double(scale))
        }
        context.coordinator.consumeCommand(seq: state.commandSeq, command: state.command)
    }

    static func dismantleUIView(_ container: ScaledContainerView, coordinator: Coordinator) {
        coordinator.teardown()
        WebViewRegistry.shared.unregister(accountID: coordinator.account.id)
        DiagLog.shared.log("页面", "拆除账号实例「\(coordinator.account.name)」")
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
                             WKScriptMessageHandler, WKDownloadDelegate, UITextFieldDelegate,
                             UIAdaptivePresentationControllerDelegate {
        let account: Account
        let state: AppState
        var isActive: Bool
        private weak var webView: WKWebView?
        private var progressObs: NSKeyValueObservation?
        private var lastCommandSeq = 0
        private var provisionalRetries = 0

        // 多弹窗：每弹窗独立实例（webview/nav/工具栏/auth标记），上限5个。
        // 同时只能一个 presented，其余缩小堆叠或贴边隐藏。
        final class PopupInstance {
            let id = UUID()
            let webView: WKWebView
            let nav: UINavigationController
            var urlField: UITextField?
            var refreshButton: UIButton?
            var spinner: UIActivityIndicatorView?
            var progressObs: NSKeyValueObservation?
            var authFlow: Bool
            var phase: PopupItem.Phase = .presented // 新建即视为将present，避免缩底条闪现；失败路径改minimized
            init(webView: WKWebView, nav: UINavigationController, authFlow: Bool) {
                self.webView = webView; self.nav = nav; self.authFlow = authFlow
            }
            var host: String { webView.url?.host ?? "弹窗" }
        }
        private var popups: [PopupInstance] = []
        private var metaInterceptCount = 0
        private var lastMetaTarget = ""
        private var lastMetaInterceptAt = Date.distantPast
        private func instance(for webView: WKWebView) -> PopupInstance? {
            popups.first { $0.webView == webView }
        }
        private func sync(_ inst: PopupInstance) {
            state.upsertPopup(PopupItem(id: inst.id, accountID: account.id,
                                        host: inst.host, title: inst.webView.title ?? "",
                                        phase: inst.phase))
        }
        private func setPhase(_ inst: PopupInstance, _ phase: PopupItem.Phase) {
            inst.phase = phase
            sync(inst)
            DiagLog.shared.log("多弹窗", "phase=\(phase) id=\(inst.id.uuidString.prefix(8)) host=\(inst.host) 共\(popups.count)个")
        }

        init(account: Account, state: AppState) {
            self.account = account
            self.state = state
            self.isActive = state.currentID == account.id
            super.init()
        }

        func attach(_ webView: WKWebView) {
            self.webView = webView
            state.popupOpenHandlers[account.id] = { [weak self] url in
                self?.openPopupBrowser(url)
            }
            progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                guard let self = self, self.isActive else { return }
                DispatchQueue.main.async { self.state.progress = wv.estimatedProgress }
            }
        }

        func teardown() {
            state.popupOpenHandlers[account.id] = nil
            progressObs?.invalidate()
            for inst in Array(popups) { cleanupPopup(inst, refreshMain: false) }
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: "museDiag")
        }

        func applyDPI(scale: Double) {
            webView?.evaluateJavaScript(Scripts.dpi(scale: scale), completionHandler: nil)
        }

        // MARK: 命令总线

        func consumeCommand(seq: Int, command: AppCommand?) {
            guard seq != lastCommandSeq, let command = command else { return }
            // 目标判定：带账号的只认目标，无目标的只认当前实例
            let mine: Bool
            switch command {
            case .exportCookies(let id), .restorePopup(let id), .closePopup(let id):
                mine = id == account.id
            case .importCookies(_, let id):
                mine = id == account.id
            case .loadURL(_, let target):
                mine = target == nil ? isActive : target == account.id
            default:
                mine = isActive
            }
            guard mine else {
                if case .restorePopup = command {
                    DiagLog.shared.log("命令", "restore被忽略 非目标账号 seq=\(seq) last=\(lastCommandSeq)")
                }
                return
            }
            DiagLog.shared.log("命令", "执行 \(command.logDescription) seq=\(seq)")
            lastCommandSeq = seq
            execute(command)
        }

        private func execute(_ command: AppCommand) {
            guard let webView = webView else { return }
            switch command {
            case .refresh:
                webView.reload()
            case .retry:
                state.errorText = nil
                provisionalRetries = 0
                if webView.url == nil, let url = URL(string: kHomeURL) {
                    webView.load(URLRequest(url: url))
                } else { webView.reload() }
            case .loadURL(let text, _):
                if let url = URL(string: text) { webView.load(URLRequest(url: url)) }
            case .exportCookies:
                CookieService.exportLoginState(webView: webView, accountName: account.name) { [weak self] payload in
                    self?.state.exportPayload = payload
                }
            case .importCookies(let json, _):
                CookieService.importLoginState(json: json, webView: webView) { [weak self] restored in
                    guard let self = self else { return }
                    if let restored = restored {
                        self.state.showToast("已恢复 \(restored) 条 Cookie，正在刷新")
                        if let url = URL(string: kHomeURL) {
                            self.webView?.load(URLRequest(url: url))
                        }
                    } else {
                        self.state.showToast("剪贴板里不是有效的登录备份")
                    }
                }
            case .restorePopup:
                if let inst = popups.last(where: { $0.phase != .presented }) {
                    presentPopup(inst)
                }
            case .closePopup:
                if let inst = popups.first(where: { $0.phase == .presented }) ?? popups.last {
                    cleanupPopup(inst, refreshMain: false)
                }
            case .clearCache:
                let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
                webView.configuration.websiteDataStore.removeData(
                    ofTypes: types, modifiedSince: .distantPast) { [weak self] in
                    self?.state.showToast("缓存已清理")
                    self?.webView?.reload()
                }
            case .copyDiagnostics:
                UIPasteboard.general.string = DiagLog.shared.allText
                state.showToast("诊断日志已复制")
            }
        }

        // MARK: JS 桥（诊断）

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "museDiag",
                  let body = message.body as? [String: Any] else { return }
            DiagLog.shared.log("JS", "\(body["kind"] ?? "error"): \(body["message"] ?? "") "
                               + "@\(body["source"] ?? ""):\(body["line"] ?? 0)")
        }

        // MARK: 导航分流

        /// 个人中心才进弹窗：Accounts Center 与 www.meta.com/accounts。
        /// 其余 meta.com 导航（含 auth）一律不拦截。
        private func isPersonalCenterURL(_ url: URL) -> Bool {
            guard let host = url.host?.lowercased() else { return false }
            if host == "accountscenter.meta.com" { return true }
            if (host == "www.meta.com" || host == "meta.com")
                && url.path.lowercased().hasPrefix("/accounts") { return true }
            return false
        }

        /// auth 类：auth.meta.com，或 path 含 OAuth/登录/回调关键字。
        /// 这类导航带 OAuth 参数与回调，绝不能归一化或改道。
        private func isAuthLike(_ url: URL) -> Bool {
            guard let host = url.host?.lowercased() else { return false }
            if host == "auth.meta.com" { return true }
            let path = url.path.lowercased()
            return ["/oauth", "/authorize", "/login", "/auth",
                    "/sso", "/callback", "/connect"].contains { path.contains($0) }
        }

        /// 登录分流日志：只记 host+path，不记 query（防 OAuth code 入日志）。
        private func loginLog(_ url: URL, _ decision: String) {
            DiagLog.shared.log("登录", "\(decision) host=\(url.host ?? "?") path=\(url.path)")
        }

        private func isInternal(_ url: URL) -> Bool {
            guard let host = url.host?.lowercased() else { return false }
            return host == "muse.ai" || host.hasSuffix(".muse.ai")
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme != "http" && scheme != "https" && scheme != "about" && scheme != "blob" {
                DiagLog.shared.log("导航", "非 http 交系统 \(scheme)")
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            // 弹窗内部导航一律放行（含 meta.com）：同一 delegate 若在此拦截
            // 会新建弹窗→再拦截→无限弹窗（Meta 账户入口循环根因）
            if let inst = instance(for: webView) {
                // 弹窗内导航一律放行原样加载；进入 auth/个人中心标记登录流程，
                // 之后跳回 muse.ai（回调完成）在 didFinish 自动关该弹窗刷新主页。
                if isMainFrame {
                    if isAuthLike(url) || isPersonalCenterURL(url) { inst.authFlow = true }
                    loginLog(url, "弹窗内放行 authFlow=\(inst.authFlow) id=\(inst.id.uuidString.prefix(8))")
                }
                decisionHandler(.allow)
                return
            }
            // auth 类主页面导航一律放行：拦截/归一化会丢 OAuth 参数、断回调，
            // 这是主账号也登不上的根因。优先级高于个人中心拦截。
            if isMainFrame && isAuthLike(url) {
                loginLog(url, "主页面auth放行")
                decisionHandler(.allow)
                return
            }
            // 只有个人中心进弹窗（点按/JS/重定向都算，前进后退放行），
            // 主页面不被带走；原样加载，不归一化。
            if isMainFrame && isPersonalCenterURL(url)
                && navigationAction.navigationType != .backForward {
                loginLog(url, "个人中心进弹窗")
                decisionHandler(.cancel)
                presentMetaPopup(original: url)
                return
            }
            // 点按普通外链 → 弹窗浏览器；授权类放行（window.open 走弹窗）
            if isMainFrame && navigationAction.navigationType == .linkActivated
                && !isInternal(url) && !isAuthLike(url) {
                loginLog(url, "外链进弹窗浏览器")
                decisionHandler(.cancel)
                state.openBrowser(url)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.download)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            provisionalRetries = 0
            if let inst = instance(for: webView) {
                webView.evaluateJavaScript(Scripts.popupMetrics) { result, _ in
                    DiagLog.shared.log("弹窗", "尺寸 host=\(webView.url?.host ?? "?") \(result ?? "")")
                }
                updatePopupTitle(inst)
                updatePopupRefreshState(inst, progress: 1, loading: false)
                sync(inst)
                if let url = webView.url { state.recordRecent(url: url, title: webView.title) }
                // 登录回调完成：该弹窗跳回 muse.ai 后自动关它并刷新主页面。
                // 延后 1.2 秒让回调页先完成可能的客户端换票/写 Cookie。
                if inst.authFlow, let url = webView.url, isInternal(url) {
                    loginLog(url, "弹窗回调回muse.ai，稍后关弹窗刷新主页 id=\(inst.id.uuidString.prefix(8))")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak inst] in
                        guard let self, let inst, self.popups.contains(where: { $0.id == inst.id }),
                              inst.authFlow,
                              let current = inst.webView.url, self.isInternal(current) else { return }
                        self.loginLog(current, "关弹窗刷新主页")
                        self.cleanupPopup(inst, refreshMain: false)
                        if let home = URL(string: kHomeURL) {
                            self.webView?.load(URLRequest(url: home))
                        }
                    }
                }
            } else {
                // 主页面（非弹窗）加载完成：通知冷启动闪屏可淡出
                state.mainLoaded = true
                if isActive {
                    state.errorText = nil
                }
            }
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled { return }
            DiagLog.shared.log("导航", "provisional 失败 code=\(ns.code) popup=\(instance(for: webView) != nil)")
            // SSL/超时/断连自动重试两次
            let retryable = [NSURLErrorSecureConnectionFailed, NSURLErrorTimedOut,
                             NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost]
            if retryable.contains(ns.code) && provisionalRetries < 2 {
                provisionalRetries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { webView.reload() }
                return
            }
            if instance(for: webView) == nil && isActive {
                state.errorText = "加载失败（\(ns.code)），点重试"
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DiagLog.shared.log("页面", "WebContent 进程终止，reload")
            webView.reload()
        }

        // MARK: window.open 弹窗（多弹窗：新建独立实例，不清理旧的）

        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            let url = navigationAction.request.url
            if let inst = instance(for: webView) {
                // 弹窗内 window.open：就在该弹窗内原样加载，不新建（防无限弹窗）
                if let url = url, url.absoluteString != "about:blank" {
                    if isAuthLike(url) || isPersonalCenterURL(url) { inst.authFlow = true }
                    loginLog(url, "弹窗内window.open放行 id=\(inst.id.uuidString.prefix(8))")
                    inst.webView.load(URLRequest(url: url))
                }
                return nil
            }
            // auth 类 window.open：真弹窗保 opener、原样加载（不归一化、不改道）。
            if let url = url, isAuthLike(url) {
                loginLog(url, "window.open auth真弹窗")
                let inst = makePopupWebView(configuration: configuration, authFlow: true)
                presentPopup(inst)
                if url.absoluteString != "about:blank" {
                    inst.webView.load(URLRequest(url: url))
                }
                return inst.webView
            }
            if let url = url, isPersonalCenterURL(url) {
                loginLog(url, "window.open个人中心进弹窗")
                presentMetaPopup(original: url)
                return nil
            }
            if let url = url, !isInternal(url),
               url.scheme == "http" || url.scheme == "https" {
                loginLog(url, "window.open外链进弹窗浏览器")
                state.openBrowser(url)
                return nil
            }
            // 其余（muse.ai 内部/about:blank）：真弹窗保 opener
            let inst = makePopupWebView(configuration: configuration, authFlow: false)
            presentPopup(inst)
            if let url = url, url.absoluteString != "about:blank" {
                loginLog(url, "window.open内部真弹窗")
                inst.webView.load(URLRequest(url: url))
            }
            return inst.webView
        }

        func webViewDidClose(_ webView: WKWebView) {
            if let inst = instance(for: webView) { cleanupPopup(inst, refreshMain: true) }
        }

        /// 弹窗浏览器：普通外链/书签/手动打开新建独立弹窗（同账号 store），
        /// 旧弹窗保留缩小堆叠。延后一拍 present 避开面板 sheet dismiss。
        private func openPopupBrowser(_ url: URL) {
            loginLog(url, "openPopupBrowser 新建弹窗 现有\(popups.count)个")
            let config = WKWebViewConfiguration()
            config.websiteDataStore = AccountStore.dataStore(for: account)
            let inst = makePopupWebView(configuration: config,
                                        authFlow: isAuthLike(url) || isPersonalCenterURL(url))
            inst.webView.load(URLRequest(url: url))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak inst] in
                guard let self, let inst else { return }
                self.presentPopup(inst)
            }
        }

        private func presentMetaPopup(original: URL) {
            // 原样加载，绝不归一化（归一化丢 OAuth 参数，登录全坏）。
            let target = original
            metaInterceptCount += 1
            loginLog(original, "个人中心弹窗第\(metaInterceptCount)次原样加载")
            // 防循环守卫：已有个人中心/auth 弹窗则在其中加载并还原，不新建
            if let existing = popups.first(where: {
                $0.authFlow && ($0.host.contains("meta.com") || $0.host.contains("meta.ai"))
            }) {
                DiagLog.shared.log("多弹窗", "已有Meta弹窗 id=\(existing.id.uuidString.prefix(8))，其中加载不新建")
                existing.webView.load(URLRequest(url: target))
                DispatchQueue.main.async { [weak self] in self?.presentPopup(existing) }
                return
            }
            // 同一目标 3 秒内重复拦截只开一次
            let key = target.absoluteString
            if key == lastMetaTarget,
               Date().timeIntervalSince(lastMetaInterceptAt) < 3,
               let last = popups.last {
                DiagLog.shared.log("多弹窗", "3秒内重复拦截，忽略，只还原现有弹窗")
                presentPopup(last)
                return
            }
            lastMetaTarget = key
            lastMetaInterceptAt = Date()
            let config = WKWebViewConfiguration()
            config.websiteDataStore = AccountStore.dataStore(for: account)
            let inst = makePopupWebView(configuration: config, authFlow: true)
            inst.webView.load(URLRequest(url: target))
            DiagLog.shared.log("多弹窗", "新建Meta弹窗准备 present active=\(isActive)")
            DispatchQueue.main.async { [weak self] in self?.presentPopup(inst) }
        }

        private func makePopupWebView(configuration: WKWebViewConfiguration,
                                      authFlow: Bool) -> PopupInstance {
            // B窄列基 = 极简弹窗 + 窄列塌陷修复。缩放不折腾：
            // ignoresViewportScaleLimits 覆盖页面 meta 缩放限制，.mobile 移动版排版。
            configuration.ignoresViewportScaleLimits = true
            configuration.defaultWebpagePreferences.preferredContentMode = .mobile
            configuration.userContentController.removeScriptMessageHandler(forName: "museDiag")
            configuration.userContentController.add(WeakScriptMessageHandler(self), name: "museDiag")
            configuration.userContentController.addUserScript(
                WKUserScript(source: Scripts.popupNarrowFix,
                             injectionTime: .atDocumentEnd,
                             forMainFrameOnly: true))
            let popup = WKWebView(frame: .zero, configuration: configuration)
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
            let nav = UINavigationController(rootViewController: vc)
            nav.modalPresentationStyle = .pageSheet
            let inst = PopupInstance(webView: popup, nav: nav, authFlow: authFlow)
            // 工具栏网址输入（每弹窗独立，回车加载，编辑中不覆盖）
            let urlField = UITextField()
            urlField.font = .systemFont(ofSize: 14)
            urlField.placeholder = "输入网址或搜索"
            urlField.backgroundColor = .secondarySystemFill
            urlField.layer.cornerRadius = 8
            urlField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 1))
            urlField.leftViewMode = .always
            urlField.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 1))
            urlField.rightViewMode = .always
            urlField.keyboardType = .URL
            urlField.returnKeyType = .go
            urlField.autocapitalizationType = .none
            urlField.autocorrectionType = .no
            urlField.clearButtonMode = .whileEditing
            urlField.delegate = self
            urlField.frame = CGRect(x: 0, y: 0, width: 180, height: 32)
            inst.urlField = urlField
            vc.navigationItem.titleView = urlField
            let popupID = inst.id
            vc.navigationItem.leftBarButtonItems = [
                UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in
                    if let inst = self?.popups.first(where: { $0.id == popupID }) {
                        self?.cleanupPopup(inst, refreshMain: false)
                    }
                }),
                UIBarButtonItem(image: UIImage(systemName: "chevron.down"),
                                primaryAction: UIAction { [weak self] _ in
                    if let inst = self?.popups.first(where: { $0.id == popupID }) {
                        self?.minimizePopup(inst)
                    }
                })
            ]
            // 刷新按钮：加载中菊花+箭头随进度旋转
            let refreshBtn = UIButton(type: .system)
            refreshBtn.setImage(UIImage(systemName: "arrow.clockwise"), for: .normal)
            refreshBtn.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
            refreshBtn.addAction(UIAction { [weak self] _ in
                self?.popups.first(where: { $0.id == popupID })?.webView.reload()
            }, for: .touchUpInside)
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.hidesWhenStopped = true
            spinner.frame = refreshBtn.bounds
            spinner.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            spinner.isUserInteractionEnabled = false
            refreshBtn.addSubview(spinner)
            inst.refreshButton = refreshBtn
            inst.spinner = spinner
            inst.progressObs = popup.observe(\.estimatedProgress, options: [.new]) { [weak self, weak inst] wv, _ in
                DispatchQueue.main.async {
                    guard let self, let inst else { return }
                    self.updatePopupRefreshState(inst, progress: wv.estimatedProgress, loading: wv.isLoading)
                }
            }
            vc.navigationItem.rightBarButtonItems = [
                UIBarButtonItem(customView: refreshBtn),
                UIBarButtonItem(title: "复制链接", primaryAction: UIAction { [weak self] _ in
                    guard let self,
                          let inst = self.popups.first(where: { $0.id == popupID }),
                          let url = inst.webView.url else { return }
                    UIPasteboard.general.string = url.absoluteString
                    self.state.showToast("链接已复制")
                })
            ]
            popups.append(inst)
            // 上限 5 个：超限关最旧的缩小/贴边弹窗（不动 presented）
            while popups.count > 5 {
                guard let victim = popups.first(where: { $0.phase != .presented && $0.id != inst.id })
                        ?? popups.first(where: { $0.id != inst.id }) else { break }
                DiagLog.shared.log("多弹窗", "超上限5关最旧 id=\(victim.id.uuidString.prefix(8)) host=\(victim.host)")
                cleanupPopup(victim, refreshMain: false)
            }
            // 直达回调按弹窗 id 注册（缩底条点按必达）
            state.popupRestoreHandlers[inst.id] = { [weak self, weak inst] in
                guard let self, let inst else { return }
                DiagLog.shared.log("多弹窗", "restore handler id=\(inst.id.uuidString.prefix(8)) presenting=\(inst.nav.presentingViewController != nil)")
                self.presentPopup(inst)
            }
            state.popupCloseHandlers[inst.id] = { [weak self, weak inst] in
                guard let self, let inst else { return }
                self.cleanupPopup(inst, refreshMain: false)
            }
            sync(inst)
            DiagLog.shared.log("多弹窗", "创建 id=\(inst.id.uuidString.prefix(8)) authFlow=\(authFlow) 共\(popups.count)个")
            return inst
        }

        private func updatePopupRefreshState(_ inst: PopupInstance, progress: Double, loading: Bool) {
            guard let btn = inst.refreshButton, let spinner = inst.spinner else { return }
            if loading && progress < 1 {
                if !spinner.isAnimating { spinner.startAnimating() }
                btn.imageView?.alpha = 0.25
                btn.imageView?.transform = CGAffineTransform(rotationAngle: CGFloat(progress) * .pi * 4)
            } else {
                spinner.stopAnimating()
                btn.imageView?.alpha = 1
                btn.imageView?.transform = .identity
            }
        }

        private func updatePopupTitle(_ inst: PopupInstance) {
            guard let field = inst.urlField, !field.isFirstResponder else { return }
            field.text = inst.webView.url?.absoluteString ?? ""
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            let raw = (textField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            textField.resignFirstResponder()
            guard !raw.isEmpty,
                  let inst = popups.first(where: { $0.urlField === textField }) else { return true }
            let target: URL?
            if raw.contains("://") {
                target = URL(string: raw)
            } else if raw.contains(".") && !raw.contains(" ") {
                target = URL(string: "https://" + raw)
            } else {
                let q = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
                target = URL(string: "https://www.google.com/search?q=" + q)
            }
            if let target {
                DiagLog.shared.log("弹窗", "网址输入加载 \(DiagLog.redacted(target))")
                inst.webView.load(URLRequest(url: target))
            }
            return true
        }

        /// present 指定弹窗：同时只能一个 presented，其余先自动缩小。
        private func presentPopup(_ inst: PopupInstance, attempt: Int = 0) {
            guard popups.contains(where: { $0.id == inst.id }) else {
                DiagLog.shared.log("多弹窗", "present跳过 已清理 id=\(inst.id.uuidString.prefix(8))")
                return
            }
            if inst.nav.presentingViewController != nil {
                setPhase(inst, .presented)
                return
            }
            // 其它 presented 弹窗先缩小（无动画 dismiss，避免与 present 打架）
            if let other = popups.first(where: { $0.id != inst.id && $0.phase == .presented }) {
                DiagLog.shared.log("多弹窗", "切换弹窗 旧id=\(other.id.uuidString.prefix(8)) 自动缩小")
                other.nav.dismiss(animated: false)
                setPhase(other, .minimized)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak inst] in
                    guard let self, let inst else { return }
                    self.presentPopup(inst, attempt: attempt)
                }
                return
            }
            inst.nav.presentationController?.delegate = self
            guard let top = UIViewController.topMost() else {
                DiagLog.shared.log("多弹窗", "present失败 无topVC attempt=\(attempt)")
                if attempt < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak inst] in
                        guard let self, let inst else { return }
                        self.presentPopup(inst, attempt: attempt + 1)
                    }
                }
                return
            }
            if top.presentedViewController != nil {
                DiagLog.shared.log("多弹窗", "present延后 top仍有presented attempt=\(attempt)")
                if attempt < 12 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak inst] in
                        guard let self, let inst else { return }
                        self.presentPopup(inst, attempt: attempt + 1)
                    }
                } else {
                    setPhase(inst, .minimized)
                }
                return
            }
            DiagLog.shared.log("多弹窗", "present开始 id=\(inst.id.uuidString.prefix(8)) top=\(type(of: top)) attempt=\(attempt)")
            top.present(inst.nav, animated: true) { [weak self, weak inst] in
                guard let self, let inst else { return }
                inst.nav.presentationController?.delegate = self
                let onScreen = inst.nav.presentingViewController != nil
                DiagLog.shared.log("多弹窗", "present完成 id=\(inst.id.uuidString.prefix(8)) host=\(inst.host) 在屏=\(onScreen)")
                if onScreen {
                    self.setPhase(inst, .presented)
                    // 回弹丝滑化：幅度减到0.995、延迟一帧避开sheet落定、
                    // damping0.85少过冲、beginFromCurrentState防跳变
                    DispatchQueue.main.async { [weak inst] in
                        guard let inst, inst.nav.presentingViewController != nil else { return }
                        inst.nav.view.transform = CGAffineTransform(scaleX: 0.995, y: 0.995)
                        UIView.animate(withDuration: 0.35, delay: 0,
                                       usingSpringWithDamping: 0.85, initialSpringVelocity: 0.3,
                                       options: [.allowUserInteraction, .beginFromCurrentState]) {
                            inst.nav.view.transform = .identity
                        }
                    }
                } else if attempt < 8 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak inst] in
                        guard let self, let inst else { return }
                        self.presentPopup(inst, attempt: attempt + 1)
                    }
                } else {
                    self.setPhase(inst, .minimized)
                    DiagLog.shared.log("多弹窗", "present重试耗尽，恢复缩底条 id=\(inst.id.uuidString.prefix(8))")
                }
            }
        }

        private func minimizePopup(_ inst: PopupInstance) {
            inst.nav.dismiss(animated: true)
            setPhase(inst, .minimized)
            DiagLog.shared.log("多弹窗", "缩小 id=\(inst.id.uuidString.prefix(8)) host=\(inst.host)")
        }

        private func cleanupPopup(_ inst: PopupInstance, refreshMain: Bool) {
            DiagLog.shared.log("多弹窗", "cleanup id=\(inst.id.uuidString.prefix(8)) host=\(inst.host) refreshMain=\(refreshMain)")
            inst.nav.dismiss(animated: true)
            inst.webView.stopLoading()
            inst.progressObs?.invalidate()
            inst.progressObs = nil
            popups.removeAll { $0.id == inst.id }
            state.removePopupItem(inst.id)
            if refreshMain { webView?.reload() }
        }

        /// 主动下拉 = 该弹窗缩回堆叠条，不退出。
        /// 根因修复：dismiss 后 nav.presentationController 已不是原来那个对象
        /// （系统回收/新建），身份匹配必然失败、phase 停在 presented、
        /// 缩小条不出现，直到开第二个弹窗时被自动缩小逻辑顺带改掉。
        /// 改按 presentedViewController 匹配，并在 willDismiss 就发布
        /// minimized（带动画，缩小条随 sheet 下滑同步弹入）；
        /// 手势取消则经 transitionCoordinator 回滚 presented。
        private func instance(for presentationController: UIPresentationController) -> PopupInstance? {
            popups.first { $0.nav === presentationController.presentedViewController }
                ?? popups.first { $0.nav.presentationController === presentationController }
        }

        func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
            guard let inst = instance(for: presentationController) else {
                DiagLog.shared.log("多弹窗", "willDismiss未匹配到弹窗 presented=\(type(of: presentationController.presentedViewController))")
                return
            }
            guard inst.phase == .presented else { return }
            setPhase(inst, .minimized)
            DiagLog.shared.log("多弹窗", "下拉willDismiss转缩回 id=\(inst.id.uuidString.prefix(8)) host=\(inst.host)")
            presentationController.presentedViewController.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self, weak inst] context in
                guard let self, let inst, context.isCancelled else { return }
                // 下拉取消：弹窗还在屏，phase 回滚
                if inst.nav.presentingViewController != nil {
                    self.setPhase(inst, .presented)
                    DiagLog.shared.log("多弹窗", "下拉取消回滚presented id=\(inst.id.uuidString.prefix(8))")
                }
            }
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard let inst = instance(for: presentationController) else {
                DiagLog.shared.log("多弹窗", "didDismiss未匹配到弹窗")
                return
            }
            // 程序化切换/关闭时 phase 已先改，不覆盖；willDismiss 已转缩小的也不重复
            if inst.phase == .presented {
                setPhase(inst, .minimized)
                DiagLog.shared.log("多弹窗", "下拉didDismiss兜底转缩回 id=\(inst.id.uuidString.prefix(8)) host=\(inst.host)")
            }
        }

        // MARK: 下载

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction,
                     didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse,
                     didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(_ download: WKDownload,
                      decideDestinationUsing response: URLResponse,
                      suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            var dest = docs.appendingPathComponent(suggestedFilename)
            var n = 1
            while FileManager.default.fileExists(atPath: dest.path) {
                let ext = dest.pathExtension
                let base = dest.deletingPathExtension().lastPathComponent
                dest = docs.appendingPathComponent(ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)")
                n += 1
            }
            DiagLog.shared.log("下载", "开始 \(suggestedFilename)")
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            DiagLog.shared.log("下载", "完成")
            state.showToast("下载完成，文件在 App 文档目录")
        }

        func download(_ download: WKDownload, didFailWithError error: Error,
                      resumeData: Data?) {
            DiagLog.shared.log("下载", "失败 \(error.localizedDescription)")
            state.showToast("下载失败")
        }

        // MARK: 抽屉边缘手势（挂不缩放容器，dx 换算布局 px）

        private var drawerOpenIntent = true
        private var drawerInteractive = false

        func installDrawerGestures(on container: ScaledContainerView) {
            let left = UIScreenEdgePanGestureRecognizer(target: self,
                                                        action: #selector(handleEdgePan(_:)))
            left.edges = .left
            left.cancelsTouchesInView = false
            left.delaysTouchesBegan = false
            container.addGestureRecognizer(left)
            let right = UIScreenEdgePanGestureRecognizer(target: self,
                                                         action: #selector(handleEdgePan(_:)))
            right.edges = .right
            right.cancelsTouchesInView = false
            right.delaysTouchesBegan = false
            container.addGestureRecognizer(right)
        }

        @objc private func handleEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard isActive, let webView = webView else { return }
            let scale = max(state.dpiPercent / 100, 0.5)
            let dxPt = gesture.translation(in: gesture.view).x
            let dxLayout = dxPt / scale
            let vel = gesture.velocity(in: gesture.view).x
            switch gesture.state {
            case .began:
                drawerOpenIntent = gesture.edges == .left
                drawerInteractive = false
                DiagLog.shared.log("抽屉", "\(drawerOpenIntent ? "左边缘开" : "右边缘关")手势开始")
                webView.evaluateJavaScript(
                    Scripts.drawerCall("begin(\(drawerOpenIntent))")) { [weak self] result, _ in
                    let text = "\(result ?? "")"
                    self?.drawerInteractive = text.hasPrefix("ok")
                    DiagLog.shared.log("抽屉", "begin 结果 \(text)")
                }
            case .changed:
                guard drawerInteractive else { return }
                webView.evaluateJavaScript(
                    Scripts.drawerCall("move(\(dxLayout))"), completionHandler: nil)
            case .ended, .cancelled:
                let shouldOpen: Bool
                if drawerOpenIntent {
                    shouldOpen = dxPt > 60 || vel > 500
                } else {
                    shouldOpen = !(dxPt < -60 || vel < -500)
                }
                DiagLog.shared.log("抽屉", "手势结束 open=\(shouldOpen) dx=\(Int(dxPt)) vel=\(Int(vel)) interactive=\(drawerInteractive)")
                webView.evaluateJavaScript(
                    Scripts.drawerCall("end(\(shouldOpen))")) { result, _ in
                    DiagLog.shared.log("抽屉", "end 结果 \(result ?? "")")
                }
                drawerInteractive = false
            default:
                break
            }
        }
    }
}
