import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Cookie 导出 sheet（SwiftUI 呈现，避免 UIKit present 撞面板收起动画闪退）。
struct ExportSheet: View {
    let payload: ExportPayload
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                Text("账号「\(payload.accountName)」共 \(payload.cookieCount) 条 Cookie + localStorage。妥善保管，含登录凭证。")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                ScrollView {
                    Text(payload.json)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = payload.json
                        copied = true
                    } label: {
                        Label(copied ? "已复制" : "复制全部", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    ShareLink(item: payload.json) {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding()
            .navigationTitle("导出登录状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// Cookie 导入 sheet：文案写明目标账号，防灌错账号。
struct ImportSheet: View {
    @ObservedObject var state: AppState
    let target: Account
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var showFileImporter = false
    @State private var fileError: String?

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                Text("将导入到账号「\(target.name)」，覆盖其当前登录状态。粘贴导出 JSON、从剪贴板读取，或选择 Cookie 文件导入。")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                TextEditor(text: $text)
                    .font(.system(size: 11, design: .monospaced))
                    .border(Color.secondary.opacity(0.3))
                if let fileError {
                    Text(fileError)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                }
                HStack(spacing: 12) {
                    Button {
                        text = UIPasteboard.general.string ?? ""
                    } label: {
                        Label("剪贴板", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("选文件", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        // 先切到目标账号确保实例存在，再发带目标的导入命令
                        state.switchAccount(to: target.id)
                        state.panelPresented = false
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            state.send(.importCookies(text, target.id))
                        }
                    } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.isEmpty)
                }
            }
            .padding()
            .navigationTitle("导入登录状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
            .fileImporter(isPresented: $showFileImporter,
                          allowedContentTypes: [.json, .plainText, .text, .data],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        if let s = String(data: data, encoding: .utf8), !s.isEmpty {
                            text = s
                            fileError = nil
                        } else {
                            fileError = "文件不是 UTF-8 文本，无法导入"
                        }
                    } catch {
                        fileError = "读取文件失败：\(error.localizedDescription)"
                    }
                case .failure(let error):
                    fileError = "选择文件失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

/// 诊断日志查看：最近在上、等宽小字、可选中、复制全部/清除日志。
struct DiagLogView: View {
    @ObservedObject private var log = DiagLog.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                Text(log.entries.reversed().joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("清除日志", role: .destructive) { log.clear() }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button("复制全部") {
                        UIPasteboard.general.string = log.allText
                    }
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
