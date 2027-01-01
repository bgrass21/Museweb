import SwiftUI
import UIKit

/// 工具面板：账号 / DPI / 快捷站点 / 诊断。字体 15pt 一档。
struct ToolPanel: View {
    @ObservedObject var state: AppState
    @State private var renameTarget: Account? = nil
    @State private var renameText = ""
    @State private var importTarget: Account? = nil
    @State private var showDiag = false
    @State private var confirmSwap = false
    @State private var deleteTarget: Account? = nil
    @State private var editingBookmark: AppState.Bookmark? = nil

    var body: some View {
        NavigationView {
            List {
                accountSection
                dpiSection
                siteSection
                diagSection
            }
            .font(.system(size: 15))
            .navigationTitle("工具")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { state.send(.refresh) } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { state.panelPresented = false }
                }
            }
        }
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

    // MARK: 账号（点行=自由切换保活秒切；按钮=主账号切换互换槽位）

    private var accountSection: some View {
        Section("账号") {
            ForEach(state.accounts) { account in
                HStack(spacing: 10) {
                    Image(systemName: account.id == state.currentID
                          ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(account.id == state.currentID ? .accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.name)
                        if account.isMain {
                            Text("主账号").font(.system(size: 12)).foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        renameText = account.name
                        renameTarget = account
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    Button {
                        state.markVisited(account.id)
                        state.panelPresented = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            state.send(.exportCookies(account.id))
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    state.switchAccount(to: account.id)
                    state.panelPresented = false
                }
                .swipeActions(edge: .trailing) {
                    if !account.isMain {
                        Button(role: .destructive) { deleteTarget = account } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    Button { importTarget = account } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                    }
                }
            }

            if state.currentID != state.mainAccount.id {
                Button {
                    confirmSwap = true
                } label: {
                    Label("主账号切换", systemImage: "arrow.left.arrow.right")
                }
            }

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
                Label("添加账号", systemImage: "plus.circle")
            }

            if !AccountStore.supportsIsolation {
                Text("当前系统低于 iOS 17，多账号隔离不可用（共用登录状态）。")
                    .font(.system(size: 13)).foregroundColor(.orange)
            }
        }
    }

    // MARK: DPI 80–100 无极

    private var dpiSection: some View {
        Section("显示缩放 DPI") {
            HStack {
                Text("80%").font(.system(size: 13)).foregroundColor(.secondary)
                Slider(value: $state.dpiPercent, in: 80...100)
                Text("100%").font(.system(size: 13)).foregroundColor(.secondary)
                Text("\(Int(state.dpiPercent.rounded()))%")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 48)
            }
            HStack(spacing: 10) {
                ForEach([80.0, 85.0, 90.0, 95.0, 100.0], id: \.self) { preset in
                    Button("\(Int(preset))%") { state.dpiPercent = preset }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: 快捷站点（书签式可编辑 + 最近打开，弹窗浏览器打开）

    @ViewBuilder
    private var siteSection: some View {
        Section("快捷站点") {
            ForEach(state.bookmarks) { bookmark in
                Button {
                    state.panelPresented = false
                    if let url = URL(string: bookmark.url) { state.openBrowser(url) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "bookmark")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(bookmark.name).foregroundColor(.primary)
                            Text(bookmark.url).font(.system(size: 12))
                                .foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) { state.deleteBookmark(bookmark.id) } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button { editingBookmark = bookmark } label: {
                        Label("编辑", systemImage: "square.and.pencil")
                    }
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
                Label("添加书签", systemImage: "plus.circle")
            }
            Button {
                state.panelPresented = false
                if let url = URL(string: "https://example.com/") { state.openBrowser(url) }
            } label: {
                Label("打开弹窗浏览器", systemImage: "safari")
            }
        }
        if !state.recents.isEmpty {
            Section {
                ForEach(state.recents) { recent in
                    Button {
                        state.panelPresented = false
                        if let url = URL(string: recent.url) { state.openBrowser(url) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(recent.title).foregroundColor(.primary).lineLimit(1)
                                Text(recent.host).font(.system(size: 12))
                                    .foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer()
                        }
                    }
                }
            } header: {
                HStack {
                    Text("最近打开")
                    Spacer()
                    Button("清空") { state.clearRecents() }
                        .font(.system(size: 13))
                }
            }
        }
    }

    // MARK: 登录恢复 / 诊断

    private var diagSection: some View {
        Section("登录恢复与诊断") {
            Button {
                importTarget = state.currentAccount
            } label: {
                Label("导入登录状态到「\(state.currentAccount.name)」",
                      systemImage: "square.and.arrow.down")
            }
            Button {
                showDiag = true
            } label: {
                Label("诊断日志（最近 \(DiagLog.shared.entries.count) 条）",
                      systemImage: "doc.text.magnifyingglass")
            }
            Button(role: .destructive) {
                state.send(.clearCache)
            } label: {
                Label("清理缓存", systemImage: "trash")
            }
        }
    }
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
