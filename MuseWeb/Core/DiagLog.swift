import Foundation
import UIKit

/// 诊断日志：环形 100 条，内存 + Documents 文件持久化，写入前统一脱敏。
/// 绝不记录 Cookie / token / 完整 query。
final class DiagLog: ObservableObject {
    static let shared = DiagLog()
    private let maxEntries = 100
    private let lock = NSLock()
    @Published private(set) var entries: [String] = []
    private var stored: [String] = []
    private var launched = false

    private var fileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("museweb-diag.log")
    }

    private init() {
        if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            // 旧日志文件可能已含泄漏内容，载入时一律再脱敏一遍
            stored = Array(text.split(separator: "\n", omittingEmptySubsequences: true)
                .suffix(maxEntries).map { Self.sanitize(String($0)) })
            entries = stored
        }
    }

    func logLaunchOnce() {
        lock.lock(); let first = !launched; launched = true; lock.unlock()
        if first { log("启动", "App 启动 iOS \(UIDevice.current.systemVersion) (museweb2)") }
    }

    func log(_ category: String, _ message: String) {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss.SSS"
        let line = "[\(df.string(from: Date()))] [\(category)] \(Self.sanitize(message))"
        lock.lock()
        stored.append(line)
        if stored.count > maxEntries { stored = Array(stored.suffix(maxEntries)) }
        let next = stored
        lock.unlock()
        DispatchQueue.main.async { self.entries = next }
        persist(next)
    }

    func clear() {
        lock.lock(); stored = []; lock.unlock()
        DispatchQueue.main.async { self.entries = [] }
        try? FileManager.default.removeItem(at: fileURL)
        log("诊断", "日志已清除")
    }

    var allText: String {
        lock.lock(); defer { lock.unlock() }
        return stored.joined(separator: "\n")
    }

    private func persist(_ lines: [String]) {
        let text = lines.joined(separator: "\n")
        DispatchQueue.global(qos: .utility).async { [fileURL] in
            try? text.write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    static func sanitize(_ raw: String) -> String {
        var s = raw
        // 含 cookies/value/token 等敏感键的长 JSON：整段截断，只留长度
        let lower = s.lowercased()
        if s.count > 120,
           lower.contains("cookies") || lower.contains("\"value\"")
            || lower.contains("token") || lower.contains("importcookies") {
            if let brace = s.firstIndex(of: "{") {
                s = String(s[..<brace]) + "…(已截断 len=\(raw.count))"
            } else {
                s = String(s.prefix(80)) + "…(已截断 len=\(raw.count))"
            }
        }
        // JSON 敏感键值对："value": "xxx" → "value": "…"
        s = s.replacingOccurrences(
            of: #"(?i)("(?:value|token|cookie|password|secret|authorization|api[_-]?key)"\s*:\s*")[^"]*""#,
            with: "$1…\"", options: .regularExpression)
        // 超长引号字符串（疑似凭证）一律抹掉
        s = s.replacingOccurrences(of: #""[^"]{40,}""#,
                                   with: "\"…\"", options: .regularExpression)
        s = String(s.prefix(300))
        s = s.replacingOccurrences(of: #"([?&][^=&#\s]+)=[^&#\s]*"#,
                                   with: "$1=…", options: .regularExpression)
        s = s.replacingOccurrences(
            of: #"(?i)(token|cookie|password|passwd|secret|authorization|api[_-]?key)(\s*[:=]\s*)\S+"#,
            with: "$1$2…", options: .regularExpression)
        return s.replacingOccurrences(of: "\n", with: " ")
    }

    /// URL 脱敏：只留 scheme/host/path，query 只留键名。
    static func redacted(_ url: URL?) -> String {
        guard let url = url else { return "?" }
        var s = "\(url.scheme ?? "")://\(url.host ?? "")\(url.path)"
        if let q = url.query, !q.isEmpty {
            let keys = q.split(separator: "&").map { String($0.split(separator: "=").first ?? "") }
            s += "?" + keys.map { "\($0)=…" }.joined(separator: "&")
        }
        return s
    }
}
