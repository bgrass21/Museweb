import Foundation
import SwiftUI
import UIKit
import WebKit

let kHomeURL = "https://muse.ai/"
let kTargetUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"

/// 发给主页面 WebView 的命令。带目标账号的只由该账号实例执行，
/// 无目标的只由当前账号实例执行（保活隔离，防串号）。
enum AppCommand: Equatable {
    case refresh
    case retry
    case loadURL(String, UUID?)
    case exportCookies(UUID)
    case importCookies(String, UUID)
    case restorePopup(UUID)
    case closePopup(UUID)
    case clearCache
    case copyDiagnostics

    /// 日志专用描述：绝不含 payload 内容（importCookies 只记条数/长度）。
    var logDescription: String {
        switch self {
        case .importCookies(let json, let id):
            var count = -1
            if let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let arr = obj["cookies"] as? [Any] {
                count = arr.count
            }
            return "importCookies(count=\(count) len=\(json.count) target=\(id.uuidString.prefix(8)))"
        case .loadURL(let text, let target):
            return "loadURL(\(DiagLog.redacted(URL(string: text))) target=\(target?.uuidString.prefix(8) ?? "current"))"
        default:
            return "\(self)"
        }
    }
}

/// 多弹窗：每个弹窗独立条目（id/host/title/phase），缩小条纵向堆叠显示。
/// 同时只能一个 presented，其余 minimized 或 edgeHidden（贴边只露小标签）。
struct PopupItem: Identifiable, Equatable {
    enum Phase: Equatable { case presented, minimized, edgeHidden }
    let id: UUID
    let accountID: UUID
    var host: String
    var title: String
    var phase: Phase
}

/// 单一状态机：弹窗 / 键盘 / 底栏 / 面板 / 浏览器 / 账号 / DPI 全部在这里，
/// 各视图只读状态、发事件，不再各管各的互相牵连。
final class AppState: ObservableObject {
    static let shared = AppState()

    // 账号
    @Published var accounts: [Account] = []
    @Published var currentID: UUID = UUID()
    @Published var visitedIDs: Set<UUID> = []
    /// 实例世代：主账号切换后递增，强制重建全部 WebView 实例匹配新槽位 store。
    @Published var instanceEpoch: Int = 0

    // DPI（80–100 无极）
    @Published var dpiPercent: Double = 100 {
        didSet { UserDefaults.standard.set(dpiPercent, forKey: "museweb2.dpi") }
    }

    // 覆盖层
    @Published var panelPresented = false
    @Published var browser: BrowserSession? = nil
    @Published var popups: [PopupItem] = []

    // 键盘（单一来源：首次 offset 避让读这里；缩小底栏水平居中只上下拖，键盘不强制移它）
    @Published var keyboardHeight: CGFloat = 0
    @Published var firstKeyboardOffset: CGFloat = 0
    private var firstKeyboardHandled = false
    private var firstKeyboardSessionActive = false

    // 页面状态
    @Published var progress: Double = 0
    /// 主页面首次加载完成（冷启动闪屏淡出信号，只置 true 不回退，
    /// 切账号/保活不重播闪屏）。
    @Published var mainLoaded = false
    @Published var errorText: String? = nil
    @Published var toast: String? = nil
    @Published var exportPayload: ExportPayload? = nil

    // 悬浮入口位置（相对偏移，持久化）
    @Published var entryOffset: CGSize = .zero
    // 弹窗缩小底栏纵向位置（相对默认底部位置的 Y 偏移，持久化；
    // 水平固定居中，只允许上下拖动）
    @Published var miniBarOffsetY: CGFloat = 0

    // 命令总线
    @Published private(set) var command: AppCommand? = nil
    @Published private(set) var commandSeq: Int = 0

    struct Bookmark: Identifiable, Codable, Equatable {
        var id = UUID()
        var name: String
        var url: String
    }
    struct RecentSite: Identifiable, Codable, Equatable {
        var id = UUID()
        var title: String
        var url: String
        var host: String
    }

    @Published var bookmarks: [Bookmark] = []
    @Published var recents: [RecentSite] = []

    struct BrowserSession: Identifiable, Equatable {
        let id = UUID()
        let url: URL
    }

    private init() {
        accounts = AccountStore.load()
        let saved = AccountStore.loadCurrentID()
        currentID = accounts.first(where: { $0.id == saved })?.id ?? accounts[0].id
        visitedIDs = [currentID]
        let dpi = UserDefaults.standard.double(forKey: "museweb2.dpi")
        dpiPercent = dpi >= 80 && dpi <= 100 ? dpi : 100
        if let arr = UserDefaults.standard.array(forKey: "museweb2.entryOffset") as? [Double],
           arr.count == 2 {
            entryOffset = CGSize(width: arr[0], height: arr[1])
        }
        if UserDefaults.standard.object(forKey: "museweb2.miniBarOffsetY") != nil {
            miniBarOffsetY = CGFloat(UserDefaults.standard.double(forKey: "museweb2.miniBarOffsetY"))
        } else if let arr = UserDefaults.standard.array(forKey: "museweb2.miniBarOffset") as? [Double],
                  arr.count == 2 {
            // 旧版自由拖动迁移：只保留纵向偏移，横向归零居中
            miniBarOffsetY = CGFloat(arr[1])
        }
        if let data = UserDefaults.standard.data(forKey: "museweb2.bookmarks"),
           let saved = try? JSONDecoder().decode([Bookmark].self, from: data) {
            bookmarks = saved
        } else {
            bookmarks = [Bookmark(name: "Muse", url: "https://muse.ai/"),
                         Bookmark(name: "Meta 账户", url: "https://accountscenter.meta.com/"),
                         Bookmark(name: "Cloudflare", url: "https://dash.cloudflare.com/")]
        }
        if let data = UserDefaults.standard.data(forKey: "museweb2.recents"),
           let saved = try? JSONDecoder().decode([RecentSite].self, from: data) {
            recents = saved
        }
        AccountStore.save(accounts)
    }

    var currentAccount: Account {
        accounts.first(where: { $0.id == currentID }) ?? accounts[0]
    }
    var mainAccount: Account {
        accounts.first(where: { $0.isMain }) ?? accounts[0]
    }
    /// 当前账号的弹窗（缩小条只显示当前账号的，旧→新顺序）
    var currentPopups: [PopupItem] { popups.filter { $0.accountID == currentID } }
    var anyPopupPresented: Bool { currentPopups.contains { $0.phase == .presented } }

    // 弹窗直达回调（绕过命令总线，点按必达）：按弹窗 id 注册
    var popupRestoreHandlers: [UUID: () -> Void] = [:]
    var popupCloseHandlers: [UUID: () -> Void] = [:]
    /// 弹窗浏览器直达回调：普通外链/手动打开路由到当前账号 Coordinator
    var popupOpenHandlers: [UUID: (URL) -> Void] = [:]

    func restorePopupDirect(_ popupID: UUID) {
        DiagLog.shared.log("多弹窗", "restore直达 id=\(popupID.uuidString.prefix(8)) handler=\(popupRestoreHandlers[popupID] != nil) 共\(currentPopups.count)个")
        if let handler = popupRestoreHandlers[popupID] { handler() }
        else { DiagLog.shared.log("多弹窗", "restore无handler id=\(popupID.uuidString.prefix(8))") }
    }

    func closePopupDirect(_ popupID: UUID) {
        DiagLog.shared.log("多弹窗", "close直达 id=\(popupID.uuidString.prefix(8)) handler=\(popupCloseHandlers[popupID] != nil)")
        if let handler = popupCloseHandlers[popupID] { handler() }
    }

    /// 贴边隐藏/滑回：纯状态切换，不动 WebView 实例。
    func setPopupEdgeHidden(_ popupID: UUID, hidden: Bool) {
        guard let i = popups.firstIndex(where: { $0.id == popupID }) else { return }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.65)) {
            popups[i].phase = hidden ? .edgeHidden : .minimized
        }
        DiagLog.shared.log("多弹窗", "\(hidden ? "贴边隐藏" : "滑回缩小条") id=\(popupID.uuidString.prefix(8)) host=\(popups[i].host) phase=\(popups[i].phase)")
    }

    func send(_ cmd: AppCommand) {
        DiagLog.shared.log("命令", "send \(cmd.logDescription) seq=\(commandSeq + 1)")
        command = cmd
        commandSeq += 1
    }

    func showToast(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.toast == text { self?.toast = nil }
        }
    }

    func saveEntryOffset() {
        UserDefaults.standard.set([Double(entryOffset.width), Double(entryOffset.height)],
                                  forKey: "museweb2.entryOffset")
    }

    func saveMiniBarOffset() {
        UserDefaults.standard.set(Double(miniBarOffsetY), forKey: "museweb2.miniBarOffsetY")
        DiagLog.shared.log("弹窗", "缩小底栏位置 offsetY=\(Int(miniBarOffsetY))（水平居中）")
    }

    // MARK: - 账号操作

    func switchAccount(to id: UUID) {
        guard id != currentID, accounts.contains(where: { $0.id == id }) else { return }
        let first = !visitedIDs.contains(id)
        currentID = id
        visitedIDs.insert(id)
        errorText = nil
        AccountStore.saveCurrentID(id)
        DiagLog.shared.log("账号", "切换到「\(currentAccount.name)」firstVisit=\(first)")
    }

    @discardableResult
    func addAccount(name: String) -> Account {
        let account = Account(id: UUID(), name: name, isMain: false, storeID: UUID())
        accounts.append(account)
        AccountStore.save(accounts)
        DiagLog.shared.log("账号", "新增账号「\(name)」")
        return account
    }

    /// 确保账号实例已创建（导出未访问账号前调用，不切换当前账号）。
    func markVisited(_ id: UUID) { visitedIDs.insert(id) }

    func renameAccount(_ id: UUID, to name: String) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[i].name = name
        if let data = UserDefaults.standard.data(forKey: "museweb2.bookmarks"),
           let saved = try? JSONDecoder().decode([Bookmark].self, from: data) {
            bookmarks = saved
        } else {
            bookmarks = [Bookmark(name: "Muse", url: "https://muse.ai/"),
                         Bookmark(name: "Meta 账户", url: "https://accountscenter.meta.com/"),
                         Bookmark(name: "Cloudflare", url: "https://dash.cloudflare.com/")]
        }
        if let data = UserDefaults.standard.data(forKey: "museweb2.recents"),
           let saved = try? JSONDecoder().decode([RecentSite].self, from: data) {
            recents = saved
        }
        AccountStore.save(accounts)
    }

    func deleteAccount(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }), !account.isMain else { return }
        if currentID == id { switchAccount(to: mainAccount.id) }
        accounts.removeAll { $0.id == id }
        visitedIDs.remove(id)
        popups.removeAll { $0.accountID == id }
        AccountStore.save(accounts)
        AccountStore.destroyStore(for: account)
        DiagLog.shared.log("账号", "删除账号「\(account.name)」")
    }

    /// 主账号切换：当前账号与主账号互换槽位（名字跟随会话）。
    /// 两边全部 Cookie 备份 → 清空 → 交叉写入 → 校验，失败自动回滚；
    /// localStorage 经注册表迁移。完成后两边页面刷新。
    func swapWithMain(completion: @escaping (Bool, String) -> Void) {
        let current = currentAccount
        let main = mainAccount
        guard current.id != main.id else { completion(false, "当前已是主账号"); return }
        let mainStore = AccountStore.dataStore(for: main)
        let curStore = AccountStore.dataStore(for: current)
        DiagLog.shared.log("账号", "主账号切换开始 current=「\(current.name)」main=「\(main.name)」")

        CookieService.captureCookies(mainStore) { mainCookies in
            CookieService.captureCookies(curStore) { curCookies in
                let rollback: (String) -> Void = { reason in
                    CookieService.clearCookies(mainStore, curCookies) {
                        CookieService.clearCookies(curStore, mainCookies) {
                            CookieService.writeCookies(mainStore, mainCookies) {
                                CookieService.writeCookies(curStore, curCookies) {
                                    DiagLog.shared.log("账号", "主账号切换失败已回滚: \(reason)")
                                    completion(false, "切换失败，已回滚：\(reason)")
                                }
                            }
                        }
                    }
                }
                CookieService.clearCookies(mainStore, mainCookies) {
                    CookieService.clearCookies(curStore, curCookies) {
                        CookieService.writeCookies(mainStore, curCookies) {
                            CookieService.writeCookies(curStore, mainCookies) {
                                CookieService.verifyCookies(mainStore, expected: curCookies) { okMain in
                                    CookieService.verifyCookies(curStore, expected: mainCookies) { okCur in
                                        guard okMain && okCur else {
                                            rollback("Cookie 校验未通过")
                                            return
                                        }
                                        self.migrateLocalStorage(from: current, to: main)
                                        self.migrateLocalStorage(from: main, to: current)
                                        // 槽位互换：isMain 标记对调，名字跟随会话（账号记录不动）
                                        if let mi = self.accounts.firstIndex(where: { $0.id == main.id }),
                                           let ci = self.accounts.firstIndex(where: { $0.id == current.id }) {
                                            self.accounts[mi].isMain = false
                                            self.accounts[mi].storeID = current.storeID
                                            self.accounts[ci].isMain = true
                                            self.accounts[ci].storeID = nil
                                            AccountStore.save(self.accounts)
                                        }
                                        self.instanceEpoch += 1
                                        DiagLog.shared.log("账号", "主账号切换完成")
                                        self.send(.refresh)
                                        completion(true, "已切换为「\(current.name)」为主账号")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func migrateLocalStorage(from: Account, to: Account) {
        guard let src = WebViewRegistry.shared.webView(for: from.id),
              let dst = WebViewRegistry.shared.webView(for: to.id) else { return }
        src.evaluateJavaScript("JSON.stringify(Object.fromEntries(Object.entries(localStorage)))") { result, _ in
            guard let s = result as? String, let data = s.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            var lines: [String] = []
            for (key, value) in obj {
                let text = (value as? String) ?? "\(value)"
                lines.append("try{localStorage.setItem(\(CookieService.jsStringLiteral(key)),\(CookieService.jsStringLiteral(text)))}catch(e){}")
            }
            if !lines.isEmpty {
                dst.evaluateJavaScript(lines.joined(separator: ";"), completionHandler: nil)
            }
        }
    }

    // MARK: - 弹窗 / 浏览器

    /// Coordinator 同步弹窗条目（新建/导航更新 host/title/phase 变化都走这里）。
    func upsertPopup(_ item: PopupItem) {
        if let i = popups.firstIndex(where: { $0.id == item.id }) {
            var merged = item
            // 贴边隐藏只由用户手势解除，导航同步不得把它冲回 minimized
            if popups[i].phase == .edgeHidden && merged.phase == .minimized {
                merged.phase = .edgeHidden
            }
            if popups[i] != merged {
                let oldPhase = popups[i].phase
                if oldPhase != merged.phase {
                    // phase 变化必须带动画发布，否则缩小条插入 transition 不触发
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.65)) {
                        popups[i] = merged
                    }
                    DiagLog.shared.log("多弹窗", "phase发布 \(oldPhase)->\(merged.phase) id=\(item.id.uuidString.prefix(8)) host=\(merged.host)")
                } else {
                    popups[i] = merged
                }
            }
        } else {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.65)) {
                popups.append(item)
            }
            DiagLog.shared.log("多弹窗", "新建 id=\(item.id.uuidString.prefix(8)) host=\(item.host) phase=\(item.phase) 共\(popups.filter { $0.accountID == item.accountID }.count)个")
        }
    }
    func removePopupItem(_ popupID: UUID) {
        popups.removeAll { $0.id == popupID }
        popupRestoreHandlers[popupID] = nil
        popupCloseHandlers[popupID] = nil
        DiagLog.shared.log("多弹窗", "移除 id=\(popupID.uuidString.prefix(8)) 剩\(popups.count)个")
    }

    /// 弹窗浏览器：不再进纯净 BrowserView，路由到当前账号弹窗
    ///（同账号 store、JS/Cookie 可用、关闭/缩小/刷新/复制链接）。
    func openBrowser(_ url: URL) {
        DiagLog.shared.log("浏览器", "弹窗浏览器打开 \(DiagLog.redacted(url)) handler=\(popupOpenHandlers[currentID] != nil)")
        if let handler = popupOpenHandlers[currentID] {
            handler(url)
        } else {
            showToast("弹窗未就绪，请稍后再试")
        }
    }

    func closeBrowser() { browser = nil }

    // MARK: - 书签 / 最近打开

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: "museweb2.bookmarks")
        }
    }
    func upsertBookmark(_ bookmark: Bookmark) {
        var b = bookmark
        if !b.url.contains("://") { b.url = "https://" + b.url }
        if b.name.trimmingCharacters(in: .whitespaces).isEmpty {
            b.name = URL(string: b.url)?.host ?? b.url
        }
        if let i = bookmarks.firstIndex(where: { $0.id == b.id }) { bookmarks[i] = b }
        else { bookmarks.append(b) }
        saveBookmarks()
    }
    func deleteBookmark(_ id: UUID) {
        bookmarks.removeAll { $0.id == id }
        saveBookmarks()
    }
    func recordRecent(url: URL, title: String?) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host else { return }
        let cleanTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        recents.removeAll { $0.url == url.absoluteString }
        recents.insert(RecentSite(title: cleanTitle.isEmpty ? host : cleanTitle,
                                  url: url.absoluteString, host: host), at: 0)
        recents = Array(recents.prefix(5))
        if let data = try? JSONEncoder().encode(recents) {
            UserDefaults.standard.set(data, forKey: "museweb2.recents")
        }
    }
    func clearRecents() {
        recents = []
        UserDefaults.standard.removeObject(forKey: "museweb2.recents")
    }

    // MARK: - 手动登录

    /// 打开登录页手动登录：新账号+切换+关面板，延迟到面板关闭后
    /// 定向发 loadURL（无目标命令会被旧实例竞态消费/新实例未建而丢失）。
    func startManualLogin() {
        let account = addAccount(name: "账号\(accounts.count + 1)")
        DiagLog.shared.log("登录", "手动登录开始 新账号=「\(account.name)」id=\(account.id.uuidString.prefix(8))")
        switchAccount(to: account.id)
        panelPresented = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self = self else { return }
            DiagLog.shared.log("登录", "延迟定向 loadURL target=\(account.id.uuidString.prefix(8)) current=\(self.currentID.uuidString.prefix(8))")
            self.send(.loadURL(kHomeURL, account.id))
        }
    }

    // MARK: - 键盘（状态机统一处理，无 refocus 干预）

    func keyboardWillShow(frame: CGRect, duration: Double, curve: UInt) {
        let screenH = UIScreen.main.bounds.height
        let overlap = max(0, screenH - frame.minY)
        animateKeyboard(duration: duration, curve: curve) {
            self.keyboardHeight = overlap
        }
        let blocked = panelPresented || browser != nil || anyPopupPresented
        DiagLog.shared.log("键盘", "willShow overlap=\(Int(overlap)) blocked=\(blocked) firstHandled=\(firstKeyboardHandled)")
        // 首次主页面键盘：整页 offset 上移避让，只干预这一次会话。
        // 不 resize、不 focus、不改选区（光标教训）。
        guard !blocked, !firstKeyboardHandled else { return }
        firstKeyboardHandled = true
        firstKeyboardSessionActive = true
        animateKeyboard(duration: duration, curve: curve) {
            self.firstKeyboardOffset = overlap
        }
        DiagLog.shared.log("键盘", "首次会话 offset 上移=\(Int(overlap))")
    }

    func keyboardWillChangeFrame(frame: CGRect, duration: Double, curve: UInt) {
        let screenH = UIScreen.main.bounds.height
        let overlap = max(0, screenH - frame.minY)
        animateKeyboard(duration: duration, curve: curve) {
            self.keyboardHeight = overlap
            if self.firstKeyboardSessionActive { self.firstKeyboardOffset = overlap }
        }
    }

    func keyboardWillHide(duration: Double, curve: UInt) {
        animateKeyboard(duration: duration, curve: curve) {
            self.keyboardHeight = 0
            self.firstKeyboardOffset = 0
        }
        firstKeyboardSessionActive = false
        DiagLog.shared.log("键盘", "willHide")
    }

    private func animateKeyboard(duration: Double, curve: UInt, _ changes: @escaping () -> Void) {
        let options = UIView.AnimationOptions(rawValue: curve << 16)
        UIView.animate(withDuration: max(duration, 0.01), delay: 0, options: options,
                       animations: changes, completion: nil)
    }
}
