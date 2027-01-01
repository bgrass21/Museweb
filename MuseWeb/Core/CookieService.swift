import Foundation
import WebKit

struct ExportPayload: Identifiable {
    let id = UUID()
    let json: String
    let cookieCount: Int
    let accountName: String
}

/// Cookie 导出 / 导入。
/// ⚠️ 核心逻辑原样保留自旧版（明刘真机验证过导出是好的），不要改动：
/// 导出 = muse.ai + cloudflare 域全部 Cookie（含 httpOnly 标记）+ localStorage；
/// 导入 = 逐条 setCookie（httpOnly 无法回写）+ localStorage 逐键 JSON 转义写入。
enum CookieService {

    static func exportLoginState(webView: WKWebView, accountName: String,
                                 completion: @escaping (ExportPayload) -> Void) {
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let filtered = cookies.filter {
                $0.domain.lowercased().contains("muse.ai") || $0.domain.lowercased().contains("cloudflare")
            }
            let cookieItems: [[String: Any]] = filtered.map { c in
                var d: [String: Any] = [
                    "name": c.name,
                    "value": c.value,
                    "domain": c.domain,
                    "path": c.path,
                    "secure": c.isSecure,
                    "httpOnly": c.isHTTPOnly
                ]
                if let exp = c.expiresDate { d["expires"] = Int(exp.timeIntervalSince1970) }
                return d
            }
            webView.evaluateJavaScript("JSON.stringify(Object.fromEntries(Object.entries(localStorage)))") { result, _ in
                var localStorage: Any = [:]
                if let s = result as? String, let data = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    localStorage = obj
                }
                let payload: [String: Any] = [
                    "exportedAt": ISO8601DateFormatter().string(from: Date()),
                    "source": "muse.ai",
                    "cookies": cookieItems,
                    "localStorage": localStorage
                ]
                let json: String
                if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                          options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) { json = str } else { json = "{}" }
                DispatchQueue.main.async {
                    completion(ExportPayload(json: json, cookieCount: cookieItems.count,
                                             accountName: accountName))
                }
            }
        }
    }

    /// 返回恢复的 Cookie 条数；json 无效返回 nil。
    static func importLoginState(json: String, webView: WKWebView,
                                 completion: @escaping (Int?) -> Void) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let payload = obj as? [String: Any],
              let cookieItems = payload["cookies"] as? [[String: Any]] else {
            completion(nil)
            return
        }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        var restored = 0
        let group = DispatchGroup()
        for item in cookieItems {
            guard let name = item["name"] as? String,
                  let value = item["value"] as? String,
                  let domain = item["domain"] as? String else { continue }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: (item["path"] as? String) ?? "/"
            ]
            if (item["secure"] as? Bool) == true { props[.secure] = "TRUE" }
            if let expires = item["expires"] as? Double {
                props[.expires] = Date(timeIntervalSince1970: expires)
            }
            // 注意：httpOnly 无法通过 HTTPCookie 属性回写，恢复的 Cookie 会少这一标记，
            // 多数会话校验只看 name/value，一般不影响；若恢复后仍被踢，重新登录一次即可。
            guard let cookie = HTTPCookie(properties: props) else { continue }
            group.enter()
            store.setCookie(cookie) {
                restored += 1
                group.leave()
            }
        }
        group.notify(queue: .main) {
            // 恢复 localStorage（逐键写入，键和值都经 JSON 编码转义，避免注入问题）
            if let ls = payload["localStorage"] as? [String: Any], !ls.isEmpty {
                var lines: [String] = []
                for (key, value) in ls {
                    let valueText: String
                    if let s = value as? String {
                        valueText = s
                    } else if let d = try? JSONSerialization.data(withJSONObject: value),
                              let s = String(data: d, encoding: .utf8) {
                        valueText = s
                    } else {
                        continue
                    }
                    lines.append("try{localStorage.setItem(\(jsStringLiteral(key)),\(jsStringLiteral(valueText)))}catch(e){}")
                }
                if !lines.isEmpty {
                    webView.evaluateJavaScript(lines.joined(separator: ";"), completionHandler: nil)
                }
            }
            completion(restored)
        }
    }

    /// 把任意字符串编码成安全的 JS 字符串字面量（借 JSON 编码的转义规则）。
    static func jsStringLiteral(_ s: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [s]),
           let text = String(data: data, encoding: .utf8),
           text.count >= 2 {
            return String(text.dropFirst().dropLast())
        }
        return "\"\""
    }

    // MARK: - 主账号切换（互换槽位）用的 Cookie 搬运

    static func captureCookies(_ store: WKWebsiteDataStore,
                               completion: @escaping ([HTTPCookie]) -> Void) {
        store.httpCookieStore.getAllCookies { completion($0) }
    }

    static func clearCookies(_ store: WKWebsiteDataStore, _ cookies: [HTTPCookie],
                             completion: @escaping () -> Void) {
        let group = DispatchGroup()
        for c in cookies {
            group.enter()
            store.httpCookieStore.delete(c) { group.leave() }
        }
        group.notify(queue: .main) { completion() }
    }

    static func writeCookies(_ store: WKWebsiteDataStore, _ cookies: [HTTPCookie],
                             completion: @escaping () -> Void) {
        // 直接写回原 HTTPCookie 对象，属性（含 httpOnly）尽量原样保留。
        let group = DispatchGroup()
        for c in cookies {
            group.enter()
            store.httpCookieStore.setCookie(c) { group.leave() }
        }
        group.notify(queue: .main) { completion() }
    }

    static func verifyCookies(_ store: WKWebsiteDataStore, expected: [HTTPCookie],
                              completion: @escaping (Bool) -> Void) {
        store.httpCookieStore.getAllCookies { actual in
            let actualKeys = Set(actual.map { "\($0.domain)|\($0.path)|\($0.name)" })
            let ok = expected.allSatisfy { actualKeys.contains("\($0.domain)|\($0.path)|\($0.name)") }
            completion(ok)
        }
    }
}
