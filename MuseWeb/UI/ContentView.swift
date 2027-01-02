import SwiftUI
import UIKit

/// 根视图：保活账号 WebView 叠放 + 悬浮入口 + 弹窗缩小底栏 + 覆盖层。
/// 所有状态读 AppState 单一状态机。
struct ContentView: View {
    @StateObject private var state = AppState.shared
    @State private var dragOffset: CGSize = .zero
    /// 堆叠展开/收起：收起=每条只露上沿16pt堆叠，展开=全部完整纵排
    @State private var stackExpanded = false
    /// 冷启动闪屏：盖住网页空白加载期，只播一次（切账号/保活不重播）。
    @State private var showSplash = true
    @State private var splashStart = Date()

    var body: some View {
        ZStack {
            // 保活：访问过的账号实例常驻，非当前透明且不吃触摸，秒切不重载
            ForEach(state.accounts.filter { state.visitedIDs.contains($0.id) }) { account in
                MainWebView(account: account,
                            isActive: account.id == state.currentID,
                            state: state)
                    .id("\(account.id.uuidString)-\(state.instanceEpoch)")
                    .opacity(account.id == state.currentID ? 1 : 0)
                    .allowsHitTesting(account.id == state.currentID)
                    .zIndex(account.id == state.currentID ? 1 : 0)
            }
            .offset(y: -state.firstKeyboardOffset)
            .ignoresSafeArea(edges: [.bottom])

            if state.progress > 0 && state.progress < 1 {
                VStack {
                    ProgressView(value: state.progress)
                        .progressViewStyle(.linear)
                        .frame(height: 3)
                    Spacer()
                }
                .zIndex(5)
            }

            if let error = state.errorText {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text(error).font(.system(size: 14))
                        Button("重试") { state.send(.retry) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 90)
                }
                .zIndex(6)
            }

            floatingEntry.zIndex(8)
            miniBar.zIndex(11)

            if let toast = state.toast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 14))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 150 + state.keyboardHeight)
                }
                .zIndex(12)
                .transition(.opacity)
            }

            if showSplash {
                Image("LaunchLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .ignoresSafeArea()
                    .background(Color.black)
                    .zIndex(20)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: state.toast)
        .onChange(of: state.mainLoaded) { loaded in
            if loaded { scheduleSplashDismiss() }
        }
        .onChange(of: state.progress) { value in
            // didFinish 兜底：进度到 1 也视为首次加载完成
            if value >= 1 { scheduleSplashDismiss() }
        }
        .sheet(isPresented: $state.panelPresented) {
            ToolPanel(state: state)
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $state.exportPayload) { payload in
            ExportSheet(payload: payload)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
            let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
            state.keyboardWillShow(frame: frame, duration: duration, curve: curve)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
            let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
            state.keyboardWillChangeFrame(frame: frame, duration: duration, curve: curve)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { note in
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
            let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
            state.keyboardWillHide(duration: duration, curve: curve)
        }
        .onAppear {
            DiagLog.shared.logLaunchOnce()
            splashStart = Date()
            // 最长 4 秒强制淡出，防加载失败/无 didFinish 时闪屏卡死
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                dismissSplash()
            }
            if state.mainLoaded { scheduleSplashDismiss() }
        }
    }

    /// 网页首次加载完成：保证闪屏至少停留 1.2 秒后淡出。
    private func scheduleSplashDismiss() {
        guard showSplash else { return }
        let elapsed = Date().timeIntervalSince(splashStart)
        let delay = max(0, 1.2 - elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            dismissSplash()
        }
    }

    private func dismissSplash() {
        guard showSplash else { return }
        withAnimation(.easeOut(duration: 0.35)) {
            showSplash = false
        }
    }

    // MARK: 悬浮入口（半透明可拖，默认右上角礼物图标下方，54pt 热区，
    // 长按刷新，位置持久化。缩小条 zIndex 更高，不被入口挡住。）

    private var floatingEntry: some View {
        GeometryReader { geo in
            let base = CGPoint(x: geo.size.width - 44, y: 118)
            let pos = CGPoint(x: base.x + state.entryOffset.width + dragOffset.width,
                              y: base.y + state.entryOffset.height + dragOffset.height)
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .frame(width: 34, height: 34)
                    .shadow(radius: 3)
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .medium))
            }
            .frame(width: 54, height: 54)
            .contentShape(Rectangle())
            .position(x: min(max(pos.x, 30), geo.size.width - 30),
                      y: min(max(pos.y, 60),
                             geo.size.height - geo.safeAreaInsets.bottom - 30))
            .onTapGesture { state.panelPresented = true }
            .onLongPressGesture(minimumDuration: 0.5) {
                state.send(.refresh)
                state.showToast("已刷新")
            }
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { dragOffset = $0.translation }
                    .onEnded { value in
                        state.entryOffset.width += value.translation.width
                        state.entryOffset.height += value.translation.height
                        dragOffset = .zero
                        state.saveEntryOffset()
                    }
            )
        }
    }

    // MARK: 多弹窗缩小条堆叠 + 贴边隐藏
    // 缩小条向下堆叠（新在上、旧在下露出下沿）；右滑贴边隐藏、左滑关闭，
    // 点标签或左滑标签滑回。短按打开、长按上下移动整组、水平居中。

    private func clampedMiniOffsetY(_ offsetY: CGFloat, geoHeight: CGFloat,
                                    safeBottom: CGFloat) -> CGFloat {
        // 锚点固定=最上（最新）条中心，默认固定在底部导航栏上方同一
        // 位置，不随堆叠条数漂移（钳制与条数无关）；下限条底贴屏底。
        let defaultCenterY = geoHeight - safeBottom - 122
        let maxCenterY = geoHeight - 26
        return min(max(offsetY, 40 - defaultCenterY), maxCenterY - defaultCenterY)
    }

    @ViewBuilder
    private var miniBar: some View {
        let minimized = state.currentPopups.filter { $0.phase == .minimized }
        let edgeHidden = state.currentPopups.filter { $0.phase == .edgeHidden }
        // 容器常驻（不随条数增删）：条插入/移除的 transition 才能触发，
        // 旧写法 if 包住整个 GeometryReader，首条出现时整容器插入、无动画。
        GeometryReader { geo in
            let barWidth = geo.size.width - 24
            let safeBottom = geo.safeAreaInsets.bottom
            // 收起：向下堆叠只露下沿14pt（样式不变）；
            // 展开：向上排，锚点=最新条，旧条在上方步距60pt（条高52）
            let step: CGFloat = stackExpanded ? -60 : 14
            let liveOffsetY = clampedMiniOffsetY(state.miniBarOffsetY,
                                                 geoHeight: geo.size.height,
                                                 safeBottom: safeBottom)
            let bottomCenterY = geo.size.height - safeBottom - 122 + liveOffsetY
            ZStack {
                // 收起堆叠向下露下沿、越旧越窄；点堆叠按钮向上展开，
                // 旧条排到最新条上方，不遮底部输入区。
                ForEach(Array(minimized.enumerated()), id: \.element.id) { index, item in
                    let depth = minimized.count - 1 - index
                    MiniBarView(item: item,
                                barWidth: barWidth - CGFloat(depth) * (stackExpanded ? 0 : 14),
                                showStackButton: depth == 0 && minimized.count > 1,
                                stackExpanded: stackExpanded,
                                minimizedCount: minimized.count,
                                onToggleStack: {
                                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                                        stackExpanded.toggle()
                                    }
                                    DiagLog.shared.log("多弹窗", "堆叠\(stackExpanded ? "展开" : "收起") 共\(minimized.count)条 按钮显示=\(minimized.count > 1)")
                                },
                                onRestore: { state.restorePopupDirect(item.id) },
                                onClose: { state.closePopupDirect(item.id) },
                                onEdgeHide: { state.setPopupEdgeHidden(item.id, hidden: true) },
                                onMoveCommit: { dy in
                                    state.miniBarOffsetY = clampedMiniOffsetY(
                                        state.miniBarOffsetY + dy,
                                        geoHeight: geo.size.height,
                                        safeBottom: safeBottom)
                                    state.saveMiniBarOffset()
                                })
                    // 每条独立定位（旧写法.position加在ForEach上，各条
                    // 全屏frame互相覆盖，后面的条手势像没点到）；
                    // 收起态只有顶条可命中，展开态逐条完整命中。
                    .allowsHitTesting(stackExpanded || depth == 0)
                    .zIndex(Double(index))
                    .position(x: geo.size.width / 2,
                              y: bottomCenterY + CGFloat(depth) * step)
                    // 回弹：从下方40pt上弹过冲落定，spring由phase发布
                    // 的withAnimation(0.45/0.65)驱动，无冲突animation。
                    .transition(.asymmetric(
                        insertion: .offset(y: 40).combined(with: .opacity),
                        removal: .offset(y: 24).combined(with: .opacity)))
                }
                // 贴边小标签（右侧，与右滑滑出方向一致，只露图标+^，点按/左滑滑回）
                VStack(spacing: 8) {
                    ForEach(edgeHidden) { item in
                        EdgeTagView(item: item,
                                    onShow: { state.setPopupEdgeHidden(item.id, hidden: false) })
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                // 贴边标签上移到缩小条上方，zIndex高于缩小条，确保可点不被挡
                .position(x: geo.size.width - 22,
                          y: bottomCenterY - 64 - CGFloat(max(edgeHidden.count - 1, 0)) * 26)
                .zIndex(40)
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: stackExpanded)
        }
        // 全屏坐标：GeometryReader默认在安全区内，钳制贴的是安全区底
        // 不是屏幕底，缩小条拖不到最底部覆盖导航栏。忽略安全区后
        // geo为全屏尺寸，底边可贴屏底/home indicator区。
        .ignoresSafeArea()
    }
}

/// 单个缩小条：手势方向判定分离——
/// 短按打开；右滑贴边隐藏；左滑关闭；长按≥0.35s 上下移动整组。
private struct MiniBarView: View {
    let item: PopupItem
    let barWidth: CGFloat
    /// 堆叠按钮做进条内HStack（外部overlay真机不显示）：仅顶条且多条时显示
    let showStackButton: Bool
    let stackExpanded: Bool
    let minimizedCount: Int
    let onToggleStack: () -> Void
    let onRestore: () -> Void
    let onClose: () -> Void
    let onEdgeHide: () -> Void
    let onMoveCommit: (CGFloat) -> Void
    @State private var touchStart: Date? = nil
    @State private var moveArmed = false
    @State private var armTranslationY: CGFloat = 0
    @State private var dragY: CGFloat = 0
    @State private var dragX: CGFloat = 0
    /// 方向早锁定：0未定 1横向 2纵向，锁定后不再反复判定防卡手跳变
    @State private var axisLock = 0

    var body: some View {
        let isAuthHost = item.host.contains("meta.com") || item.host.contains("meta.ai")
            || item.host.contains("facebook.com") || item.host.contains("instagram.com")
        let barTitle = isAuthHost ? "登录 / 授权已缩小"
            : (item.title.isEmpty ? item.host : item.title)
        HStack(spacing: 10) {
            Image(systemName: isAuthHost
                  ? "person.crop.circle.badge.checkmark" : "globe")
                .font(.system(size: 20))
                .foregroundColor(.secondary)
                .frame(width: 32, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text(barTitle).font(.subheadline).lineLimit(1)
                Text(item.host).font(.caption)
                    .foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            // 堆叠按钮在条内、^左边同排，26pt circle.fill与^统一；
            // list.bullet.circle.fill为iOS13+确定存在的符号。
            // 点按由整条手势按坐标判定（Button会被DragGesture吞掉）。
            if showStackButton {
                Image(systemName: stackExpanded
                      ? "chevron.down.circle.fill" : "list.bullet.circle.fill")
                    .font(.system(size: 26))
                    .foregroundColor(.primary)
                    .frame(width: 44, height: 44)
            }
            // 无关闭按钮：左滑关闭。
            Image(systemName: "chevron.up.circle.fill")
                .font(.system(size: 26))
                .foregroundColor(.primary)
                .frame(width: 44, height: 44)
        }
        .padding(.horizontal, 14)
        .frame(width: barWidth, height: 52)
        .background(Color(.secondarySystemBackground).opacity(0.97),
                    in: RoundedRectangle(cornerRadius: 26))
        .shadow(color: Color.black.opacity(0.22), radius: 10, x: 0, y: 3)
        .scaleEffect(moveArmed ? 1.02 : 1)
        .offset(x: dragX, y: dragY)
        .contentShape(RoundedRectangle(cornerRadius: 26))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if touchStart == nil { touchStart = Date() }
                    let held = Date().timeIntervalSince(touchStart ?? Date())
                    let tx = value.translation.width
                    let ty = value.translation.height
                    if axisLock == 0 {
                        if abs(tx) > 12 && abs(tx) > abs(ty) { axisLock = 1 }
                        else if abs(ty) > 12 && abs(ty) >= abs(tx) { axisLock = 2 }
                    }
                    if held >= 0.35 && !moveArmed && axisLock != 1 && abs(ty) >= abs(tx) {
                        moveArmed = true
                        armTranslationY = ty
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        DiagLog.shared.log("多弹窗", "缩底条长按移动 id=\(item.id.uuidString.prefix(8))")
                    }
                    var tx2 = Transaction(); tx2.disablesAnimations = true
                    withTransaction(tx2) {
                        if moveArmed {
                            dragY = ty - armTranslationY
                        } else if axisLock == 1 {
                            // 横滑1:1直接跟手，无阻尼无动画：右滑贴边/左滑关闭
                            dragX = tx
                        }
                    }
                }
                .onEnded { value in
                    let held = Date().timeIntervalSince(touchStart ?? Date())
                    let tx = value.translation.width
                    let ty = value.translation.height
                    let moved = abs(tx) + abs(ty)
                    DiagLog.shared.log("多弹窗", "缩底条松手 id=\(item.id.uuidString.prefix(8)) held=\(String(format: "%.2f", held)) tx=\(Int(tx)) ty=\(Int(ty)) armed=\(moveArmed)")
                    if moveArmed {
                        onMoveCommit(ty - armTranslationY)
                    } else if tx > 60 && axisLock == 1 {
                        // 右滑贴边：先spring滑出屏幕右侧，再切phase露右侧标签
                        DiagLog.shared.log("多弹窗", "缩底条右滑贴边 id=\(item.id.uuidString.prefix(8))")
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                            dragX = barWidth
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                            onEdgeHide()
                        }
                    } else if tx < -60 && axisLock == 1 {
                        // 左滑关闭：spring滑出屏幕左侧，再真正关闭
                        DiagLog.shared.log("多弹窗", "缩底条左滑关闭 id=\(item.id.uuidString.prefix(8))")
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                            dragX = -barWidth
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                            onClose()
                        }
                    } else if held < 0.35 && moved < 10 {
                        // 堆叠按钮区：条右内边距14 + ^44 + 间距10 + 按钮44
                        // => x 在 barWidth-112 ..< barWidth-68
                        if showStackButton,
                           value.startLocation.x >= barWidth - 112,
                           value.startLocation.x < barWidth - 68 {
                            DiagLog.shared.log("多弹窗", "堆叠按钮点按 minimized=\(minimizedCount)条 显示=true")
                            onToggleStack()
                        } else {
                            DiagLog.shared.log("多弹窗", "缩底条点按还原 id=\(item.id.uuidString.prefix(8)) minimized=\(minimizedCount)条 堆叠按钮显示=\(showStackButton)")
                            onRestore()
                        }
                    }
                    moveArmed = false
                    dragY = 0
                    // 未达横滑阈值spring弹回原位（贴边/关闭已滑出不弹回）
                    if !(abs(tx) > 60 && axisLock == 1) {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                            dragX = 0
                        }
                    }
                    touchStart = nil
                    armTranslationY = 0
                    axisLock = 0
                }
        )
    }
}

/// 贴边小标签（右侧）：只露图标+^，点按或左滑滑回缩小条。
private struct EdgeTagView: View {
    let item: PopupItem
    let onShow: () -> Void
    @State private var dragX: CGFloat = 0
    var body: some View {
        let isAuthHost = item.host.contains("meta.com") || item.host.contains("meta.ai")
        HStack(spacing: 2) {
            Image(systemName: isAuthHost
                  ? "person.crop.circle.badge.checkmark" : "globe")
                .font(.system(size: 16))
                .foregroundColor(.secondary)
            Image(systemName: "chevron.up")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .frame(width: 44, height: 44)
        .background(Color(.secondarySystemBackground).opacity(0.97),
                    in: RoundedRectangle(cornerRadius: 22))
        .shadow(color: Color.black.opacity(0.22), radius: 8, x: 0, y: 2)
        .offset(x: dragX)
        .contentShape(Rectangle())
        .onTapGesture {
            DiagLog.shared.log("多弹窗", "贴边标签点按滑回 id=\(item.id.uuidString.prefix(8))")
            // 标签spring滑向边缘消失，缩小条随phase spring滑回
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { dragX = 44 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onShow() }
        }
        .gesture(DragGesture(minimumDistance: 4)
            .onChanged { value in
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) { dragX = value.translation.width * 0.85 }
            }
            .onEnded { value in
                if value.translation.width < -20 {
                    // 左滑滑回：标签spring向左让位，缩小条随phase滑回
                    DiagLog.shared.log("多弹窗", "贴边标签左滑滑回 id=\(item.id.uuidString.prefix(8))")
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                        dragX = -44
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onShow() }
                } else {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { dragX = 0 }
                }
            })
    }
}
