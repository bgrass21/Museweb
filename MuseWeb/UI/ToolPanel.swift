import SwiftUI
import UIKit

/// 工具面板：深紫卡片版（账号 / DPI / 快捷站点 / 下载 / 诊断）。
/// 功能与旧 List 版一致：点账号行=自由切换保活秒切；主账号切换=互换槽位；
/// 重命名/分账号导出/导入/删除在账号行右侧 … 菜单与长按菜单里。
struct ToolPanel: View {
    @ObservedObject var state: AppState
    @State private var renameTarget: Account? = nil
    @State private var renameText = ""
    @State private var importTarget: Account? = nil
    @State private var showDiag = false
    @State private var confirmSwap = false
    @State private var deleteTarget: Account? = nil
    @State private var editingBookmark: AppState.Bookmark? = nil
    @State private var downloads: [DownloadFile] = []
    @State private var sharePayload: SharePayload? = nil
    /// 日间/夜间主题（默认夜间深紫），持久化。
    @AppStorage("museweb2.panelLightTheme") private var lightTheme = false

    // 主题配色：夜间深紫（现状）/ 日间浅色
    private let purple = Color(red: 0.55, green: 0.42, blue: 1.0)
    private var mainText: Color { lightTheme ? Color(red: 0.12, green: 0.10, blue: 0.22) : .white }
    private var cardBG: Color { lightTheme ? Color.white.opacity(0.75) : Color.white.opacity(0.06) }
    private var cardStroke: Color { lightTheme ? Color.black.opacity(0.08) : chipBG }
    private var subText: Color { lightTheme ? Color.black.opacity(0.5) : Color.white.opacity(0.55) }
    private var chipBG: Color { lightTheme ? Color.black.opacity(0.06) : Color.white.opacity(0.08) }
    private var dividerColor: Color { lightTheme ? Color.black.opacity(0.08) : Color.white.opacity(0.12) }
    private var gradientColors: [Color] {
        lightTheme
            ? [Color(red: 0.94, green: 0.92, blue: 1.0), Color(red: 0.98, green: 0.97, blue: 1.0)]
            : [Color(red: 0.11, green: 0.07, blue: 0.22), Color(red: 0.05, green: 0.04, blue: 0.12)]
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: gradientColors,
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    accountSection
                    dpiSection
                    siteSection
                    downloadSection
                    diagSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 36)
            }
        }
        .preferredColorScheme(lightTheme ? .light : .dark)
        .onAppear { scanDownloads() }
        .alert("重命名账号", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })) {
            TextField("名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("保存") {
                if let target = renameTarget, !renameText.isEmpty {
                    state.renameAccount(target.id, to: renameText)
                }
                renameTarget = nil
            }
        }
        .sheet(item: $importTarget) { target in
            ImportSheet(state: state, target: target)
        }
        .sheet(isPresented: $showDiag) {
            DiagLogView()
        }
        .sheet(item: $editingBookmark) { bookmark in
            BookmarkEditSheet(bookmark: bookmark) { saved in
                state.upsertBookmark(saved)
            }
        }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: payload.urls)
        }
        .confirmationDialog("主账号切换", isPresented: $confirmSwap, titleVisibility: .visible) {
            Button("互换槽位", role: .destructive) {
                state.swapWithMain { ok, message in
                    state.showToast(message)
                    if ok { state.panelPresented = false }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前账号「\(state.currentAccount.name)」将与主账号「\(state.mainAccount.name)」互换全部 Cookie 与 localStorage。建议先各导出一份备份。")
        }
        .confirmationDialog("删除账号", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }), titleVisibility: .visible) {
            Button("删除「\(deleteTarget?.name ?? "")」", role: .destructive) {
                if let target = deleteTarget { state.deleteAccount(target.id) }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("该账号的独立登录状态将被清除。")
        }
    }

    // MARK: 通用样式

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(subText)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardBG)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(cardStroke, lineWidth: 1))
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("工具面板")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(mainText)
                Text("MuseWeb · 账号 / 显示 / 浏览器 / 下载")
                    .font(.system(size: 11))
                    .foregroundColor(subText)
            }
            Spacer()
            Button { lightTheme.toggle() } label: {
                Image(systemName: lightTheme ? "moon.fill" : "sun.max.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(mainText)
                    .frame(width: 38, height: 38)
                    .background(chipBG)
                    .clipShape(Circle())
            }
            Button { state.send(.refresh) } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(mainText)
                    .frame(width: 38, height: 38)
                    .background(chipBG)
                    .clipShape(Circle())
            }
            Button("完成") { state.panelPresented = false }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(mainText)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(chipBG)
                .clipShape(Capsule())
        }
    }

    // MARK: 账号（点行=自由切换保活秒切；按钮=主账号切换互换槽位）

    private let avatarColors: [Color] = [
        Color(red: 0.55, green: 0.42, blue: 1.0),
        Color(red: 1.0, green: 0.58, blue: 0.32),
        Color(red: 0.25, green: 0.72, blue: 0.95),
        Color(red: 0.35, green: 0.85, blue: 0.55),
        Color(red: 0.95, green: 0.45, blue: 0.65),
    ]

    private func exportAccount(_ account: Account) {
        state.markVisited(account.id)
        state.panelPresented = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            state.send(.exportCookies(account.id))
        }
    }

    @ViewBuilder
    private func accountActions(_ account: Account) -> some View {
        Button {
            renameText = account.name
            renameTarget = account
        } label: { Label("重命名", systemImage: "square.and.pencil") }
        Button {
            exportAccount(account)
        } label: { Label("导出登录状态", systemImage: "square.and.arrow.up") }
        Button {
            importTarget = account
        } label: { Label("导入登录状态", systemImage: "square.and.arrow.down") }
        if !account.isMain {
            Button(role: .destructive) {
                deleteTarget = account
            } label: { Label("删除账号", systemImage: "trash") }
        }
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("账号")
            card {
                VStack(spacing: 0) {
                    ForEach(Array(state.accounts.enumerated()), id: \.element.id) { index, account in
                        let isCurrent = account.id == state.currentID
                        HStack(spacing: 14) {
                            ZStack {
                                Circle()
                                    .fill(avatarColors[index % avatarColors.count])
                                    .frame(width: 48, height: 48)
                                Text(String(account.name.prefix(1)))
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(mainText)
                                Text(isCurrent ? "当前使用"
                                     : (account.isMain ? "主账号 · 点按切换" : "点按切换"))
                                    .font(.system(size: 11))
                                    .foregroundColor(subText)
                            }
                            Spacer()
                            if isCurrent {
                                Text("使用中")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(Color(red: 0.45, green: 0.95, blue: 0.7))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color.green.opacity(0.22))
                                    .clipShape(Capsule())
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(subText)
                            }
                            Menu {
                                accountActions(account)
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.system(size: 18))
                                    .foregroundColor(subText)
                                    .frame(width: 40, height: 44)
                            }
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            state.switchAccount(to: account.id)
                            state.panelPresented = false
                        }
                        .contextMenu { accountActions(account) }
                        if index < state.accounts.count - 1 {
                            Divider().background(dividerColor)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            confirmSwap = true
                        } label: {
                            Text("主账号切换")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(state.currentID == state.mainAccount.id
                                                 ? subText : mainText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(chipBG)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .disabled(state.currentID == state.mainAccount.id)

                        Menu {
                            Button {
                                state.startManualLogin()
                            } label: { Label("打开登录页手动登录", systemImage: "person.badge.plus") }
                            Button {
                                let account = state.addAccount(name: "账号\(state.accounts.count + 1)")
                                state.switchAccount(to: account.id)
                                importTarget = account
                            } label: { Label("从剪贴板导入 Cookie", systemImage: "doc.on.clipboard") }
                        } label: {
                            Text("添加账号")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(mainText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(chipBG)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }

                        Menu {
                            Button {
                                exportAccount(state.currentAccount)
                            } label: { Label("导出「\(state.currentAccount.name)」", systemImage: "square.and.arrow.up") }
                            Button {
                                importTarget = state.currentAccount
                            } label: { Label("导入到「\(state.currentAccount.name)」", systemImage: "square.and.arrow.down") }
                        } label: {
                            Text("导出 / 导入")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(mainText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(chipBG)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                    }
                    .padding(.top, 12)

                    if !AccountStore.supportsIsolation {
                        Text("当前系统低于 iOS 17，多账号隔离不可用（共用登录状态）。")
                            .font(.system(size: 11))
                            .foregroundColor(.orange)
                            .padding(.top, 10)
                    }
                }
            }
        }
    }

    // MARK: DPI 80–100 无极

    private var dpiSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("显示缩放 DPI")
            card {
                VStack(spacing: 12) {
                    HStack {
                        Text("页面缩放")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(mainText)
                        Spacer()
                        Text("\(Int(state.dpiPercent.rounded()))%")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(purple)
                    }
                    HStack(spacing: 12) {
                        Text("80%").font(.system(size: 11)).foregroundColor(subText)
                        Slider(value: $state.dpiPercent, in: 80...100)
                            .tint(purple)
                        Text("100%").font(.system(size: 11)).foregroundColor(subText)
                    }
                    HStack(spacing: 8) {
                        ForEach([80.0, 85.0, 90.0, 95.0, 100.0], id: \.self) { preset in
                            Button("\(Int(preset))%") { state.dpiPercent = preset }
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(Int(state.dpiPercent.rounded()) == Int(preset)
                                                 ? .white : subText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(Int(state.dpiPercent.rounded()) == Int(preset)
                                            ? purple.opacity(0.55) : dividerColor)
                                .clipShape(Capsule())
                        }
                    }
                }
            }
        }
    }

    // MARK: 快捷站点（书签胶囊可编辑 + 最近打开，弹窗浏览器打开）

    private let dotColors: [Color] = [
        Color(red: 0.55, green: 0.42, blue: 1.0),
        Color(red: 0.3, green: 0.62, blue: 1.0),
        Color(red: 1.0, green: 0.58, blue: 0.32),
        Color(red: 0.35, green: 0.85, blue: 0.55),
        Color(red: 0.95, green: 0.45, blue: 0.65),
    ]

    private var siteSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("弹窗浏览器 · 快捷站点")
            card {
                VStack(alignment: .leading, spacing: 14) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 10)],
                              alignment: .leading, spacing: 10) {
                        ForEach(Array(state.bookmarks.enumerated()), id: \.element.id) { index, bookmark in
                            Button {
                                state.panelPresented = false
                                if let url = URL(string: bookmark.url) { state.openBrowser(url) }
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(dotColors[index % dotColors.count])
                                        .frame(width: 11, height: 11)
                                    Text(bookmark.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundColor(mainText)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(chipBG)
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(cardStroke, lineWidth: 1))
                            }
                            .contextMenu {
                                Button { editingBookmark = bookmark } label: {
                                    Label("编辑", systemImage: "square.and.pencil")
                                }
                                Button(role: .destructive) { state.deleteBookmark(bookmark.id) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                        Button {
                            editingBookmark = AppState.Bookmark(name: "", url: "")
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("添加")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .foregroundColor(mainText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(chipBG)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(cardStroke, lineWidth: 1))
                        }
                        Button {
                            state.panelPresented = false
                            if let url = URL(string: "https://example.com/") { state.openBrowser(url) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "safari")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("弹窗浏览器")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .foregroundColor(mainText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(chipBG)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(cardStroke, lineWidth: 1))
                        }
                    }

                    if !state.recents.isEmpty {
                        Divider().background(dividerColor)
                        HStack {
                            Text("最近打开")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(subText)
                            Spacer()
                            Button("清空") { state.clearRecents() }
                                .font(.system(size: 11))
                                .foregroundColor(purple)
                        }
                        ForEach(state.recents) { recent in
                            Button {
                                state.panelPresented = false
                                if let url = URL(string: recent.url) { state.openBrowser(url) }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.system(size: 12))
                                        .foregroundColor(subText)
                                    Text(recent.title)
                                        .font(.system(size: 12))
                                        .foregroundColor(mainText)
                                        .lineLimit(1)
                                    Text(recent.host)
                                        .font(.system(size: 11))
                                        .foregroundColor(subText)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: 下载（扫 Documents，排除诊断日志）

    struct DownloadFile: Identifiable {
        let url: URL
        let size: Int64
        let date: Date
        var id: String { url.path }
        var name: String { url.lastPathComponent }
    }

    struct SharePayload: Identifiable {
        let urls: [URL]
        var id: String { urls.map(\.path).joined(separator: "|") }
    }

    private func scanDownloads() {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
              let items = try? fm.contentsOfDirectory(
                at: docs,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]) else {
            downloads = []
            return
        }
        downloads = items.compactMap { url -> DownloadFile? in
            guard url.lastPathComponent != "museweb-diag.log",
                  let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return nil }
            return DownloadFile(url: url,
                                size: Int64(values.fileSize ?? 0),
                                date: values.contentModificationDate ?? .distantPast)
        }
        .sorted { $0.date > $1.date }
    }

    private func deleteDownload(_ file: DownloadFile) {
        try? FileManager.default.removeItem(at: file.url)
        DiagLog.shared.log("下载", "删除 \(file.name)")
        scanDownloads()
    }

    private var downloadSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("下载")
                Spacer()
                if !downloads.isEmpty {
                    Button("全部打开 ›") {
                        sharePayload = SharePayload(urls: downloads.map(\.url))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(purple)
                }
                Button { scanDownloads() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(subText)
                }
            }
            card {
                VStack(alignment: .leading, spacing: 10) {
                    if downloads.isEmpty {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 22))
                                .foregroundColor(subText)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("暂无下载文件")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(mainText)
                                Text("网页里下载的文件会显示在这里")
                                    .font(.system(size: 11))
                                    .foregroundColor(subText)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(downloads) { file in
                            DownloadRow(file: file, lightTheme: lightTheme,
                                        onOpen: { sharePayload = SharePayload(urls: [file.url]) },
                                        onDelete: { deleteDownload(file) })
                        }
                        Text("左滑删除 · 点按分享 / 存到文件")
                            .font(.system(size: 11))
                            .foregroundColor(subText)
                            .padding(.top, 2)
                    }
                }
            }
        }
    }

    // MARK: 诊断 / 清理缓存

    private var diagSection: some View {
        card {
            VStack(spacing: 0) {
                Button {
                    showDiag = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("诊断日志")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(mainText)
                            Text("最近 \(DiagLog.shared.entries.count) 条 · 可复制发送")
                                .font(.system(size: 11))
                                .foregroundColor(subText)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(subText)
                    }
                    .contentShape(Rectangle())
                }
                Divider().background(dividerColor)
                    .padding(.vertical, 12)
                Button(role: .destructive) {
                    state.send(.clearCache)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "trash")
                        Text("清理缓存")
                        Spacer()
                    }
                    .font(.system(size: 13))
                    .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.45))
                    .contentShape(Rectangle())
                }
            }
        }
    }
}

/// 下载行：类型标 + 文件名/大小/时间 + 打开胶囊；左滑删除。
private struct DownloadRow: View {
    let file: ToolPanel.DownloadFile
    var lightTheme: Bool = false
    let onOpen: () -> Void
    let onDelete: () -> Void
    @State private var dragX: CGFloat = 0
    private var mainText: Color { lightTheme ? Color(red: 0.12, green: 0.10, blue: 0.22) : .white }
    private var subText: Color { lightTheme ? Color.black.opacity(0.5) : Color.white.opacity(0.55) }
    private var rowBG: Color { lightTheme ? Color.white.opacity(0.9) : Color(red: 0.13, green: 0.10, blue: 0.24) }

    private var ext: String {
        let e = file.url.pathExtension.uppercased()
        return e.isEmpty ? "文件" : String(e.prefix(4))
    }

    private var badgeColor: Color {
        switch file.url.pathExtension.lowercased() {
        case "ipa": return Color(red: 0.62, green: 0.5, blue: 1.0)
        case "pdf": return Color(red: 1.0, green: 0.45, blue: 0.45)
        case "apk": return Color(red: 0.4, green: 0.9, blue: 0.6)
        case "zip", "rar", "7z": return Color(red: 1.0, green: 0.7, blue: 0.35)
        case "png", "jpg", "jpeg", "gif", "webp": return Color(red: 0.4, green: 0.7, blue: 1.0)
        case "mp4", "mov": return Color(red: 0.95, green: 0.5, blue: 0.8)
        default: return lightTheme ? Color.black.opacity(0.45) : Color.white.opacity(0.65)
        }
    }

    private var sizeText: String {
        ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
    }

    private var dateText: String {
        let cal = Calendar.current
        let fmt = DateFormatter()
        if cal.isDateInToday(file.date) {
            fmt.dateFormat = "今天 HH:mm"
        } else if cal.isDateInYesterday(file.date) {
            fmt.dateFormat = "昨天 HH:mm"
        } else {
            fmt.dateFormat = "M月d日"
        }
        return fmt.string(from: file.date)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.red.opacity(0.85))
            HStack(spacing: 4) {
                Image(systemName: "trash")
                Text("删除")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(.white)
            .padding(.trailing, 16)

            HStack(spacing: 14) {
                Text(ext)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(badgeColor)
                    .frame(width: 48, height: 48)
                    .background(badgeColor.opacity(0.22))
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(mainText)
                        .lineLimit(1)
                    Text("\(sizeText) · \(dateText)")
                        .font(.system(size: 11))
                        .foregroundColor(subText)
                }
                Spacer()
                Button("打开", action: onOpen)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.55, green: 0.42, blue: 1.0))
                    .clipShape(Capsule())
            }
            .padding(10)
            .background(rowBG)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .offset(x: dragX)
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }
            .simultaneousGesture(
                DragGesture(minimumDistance: 15)
                    .onChanged { value in
                        if abs(value.translation.width) > abs(value.translation.height) {
                            dragX = min(0, value.translation.width)
                        }
                    }
                    .onEnded { _ in
                        if dragX < -80 {
                            withAnimation(.easeOut(duration: 0.2)) { dragX = -400 }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onDelete() }
                        } else {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { dragX = 0 }
                        }
                    }
            )
        }
    }
}

/// 系统分享面板（打开/存到文件）。
private struct ShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 书签编辑表单：名称 + 网址。
struct BookmarkEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var url: String
    private let bookmarkID: UUID
    let onSave: (AppState.Bookmark) -> Void

    init(bookmark: AppState.Bookmark, onSave: @escaping (AppState.Bookmark) -> Void) {
        self.bookmarkID = bookmark.id
        self.onSave = onSave
        _name = State(initialValue: bookmark.name)
        _url = State(initialValue: bookmark.url)
    }

    var body: some View {
        NavigationView {
            Form {
                TextField("名称", text: $name)
                TextField("网址", text: $url)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
            }
            .navigationTitle(name.isEmpty ? "添加书签" : "编辑书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        onSave(AppState.Bookmark(id: bookmarkID, name: name, url: url))
                        dismiss()
                    }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
