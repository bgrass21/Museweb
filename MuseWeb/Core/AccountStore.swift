import Foundation
import WebKit

/// 账号模型：槽位固定，名字跟随会话。
/// 主账号（isMain）用默认 WKWebsiteDataStore（保留原登录），
/// 其余账号各用独立 store（iOS 17+，低版本回退默认 store 并在 UI 提示）。
struct Account: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var isMain: Bool
    /// 独立 store 的 identifier（主账号为 nil）。
    var storeID: UUID?
}

enum AccountStore {
    private static let key = "museweb2.accounts.v1"
    private static let currentKey = "museweb2.currentAccountID"

    static func load() -> [Account] {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([Account].self, from: data),
           !list.isEmpty {
            return normalized(list)
        }
        // 首次：只有一个主账号槽位（默认 store，原登录状态直接沿用）。
        return [Account(id: UUID(), name: "主账号", isMain: true, storeID: nil)]
    }

    static func save(_ accounts: [Account]) {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func loadCurrentID() -> UUID? {
        UserDefaults.standard.string(forKey: currentKey).flatMap(UUID.init(uuidString:))
    }

    static func saveCurrentID(_ id: UUID) {
        UserDefaults.standard.set(id.uuidString, forKey: currentKey)
    }

    /// 保证恰好一个主账号、id 不重复。
    static func normalized(_ input: [Account]) -> [Account] {
        var seen = Set<UUID>()
        var list = input.filter { seen.insert($0.id).inserted }
        if list.isEmpty {
            list = [Account(id: UUID(), name: "主账号", isMain: true, storeID: nil)]
        }
        if !list.contains(where: { $0.isMain }) { list[0].isMain = true }
        var mainSeen = false
        for i in list.indices where list[i].isMain {
            if mainSeen { list[i].isMain = false } else { mainSeen = true }
        }
        return list
    }

    static func dataStore(for account: Account) -> WKWebsiteDataStore {
        if account.isMain { return .default() }
        if #available(iOS 17.0, *), let sid = account.storeID {
            return WKWebsiteDataStore(forIdentifier: sid)
        }
        return .default()
    }

    static var supportsIsolation: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    /// 删除账号时清理其独立 store 数据（iOS 17+）。
    static func destroyStore(for account: Account) {
        guard !account.isMain, #available(iOS 17.0, *), let sid = account.storeID else { return }
        WKWebsiteDataStore.remove(forIdentifier: sid) { _ in }
    }
}

/// 已创建 WebView 的弱引用注册表（主账号切换迁移 localStorage 用）。
final class WebViewRegistry {
    static let shared = WebViewRegistry()
    private var map: [UUID: WeakBox] = [:]
    private final class WeakBox { weak var webView: WKWebView?; init(_ w: WKWebView) { webView = w } }

    func register(_ webView: WKWebView, accountID: UUID) { map[accountID] = WeakBox(webView) }
    func webView(for accountID: UUID) -> WKWebView? { map[accountID]?.webView }
    func unregister(accountID: UUID) { map[accountID] = nil }
}
