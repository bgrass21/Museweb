import UIKit
import WebKit

/// DPI transform 整页缩放容器（定论方案，勿换）：
/// WKWebView bounds 放大为容器尺寸/scale，anchorPoint=(0,0)，
/// transform=scale 缩回铺满。页面布局宽=屏宽/scale，文字真缩小、
/// 抽屉随布局、原生渲染无发丝横线。边缘手势挂不缩放的容器上。
final class ScaledContainerView: UIView {
    let webView: WKWebView
    var scale: CGFloat = 1 {
        didSet {
            lockPinch()
            if abs(scale - oldValue) > 0.0001 { setNeedsLayout() }
        }
    }
    /// 仅弹窗放行横向滚动（桌面页宽表可左右滑看全）；主页面保持默认关。
    var allowsHorizontalScroll = false {
        didSet { applyHorizontalScroll() }
    }
    /// 仅弹窗放行捏合缩放（方案2：移动版排版 + 用户自己放大看）；
    /// 主页面保持默认关，任何 DPI 本体都不能捏合（铁律不变）。
    var allowsPinchZoom = false {
        didSet { applyPinchPolicy() }
    }

    func applyHorizontalScroll() {
        let sv = webView.scrollView
        sv.isScrollEnabled = true
        sv.alwaysBounceHorizontal = allowsHorizontalScroll
        sv.showsHorizontalScrollIndicator = allowsHorizontalScroll
    }

    /// 捏合策略：主页面锁死，弹窗放行。layoutSubviews/scale 变化每次都调
    /// lockPinch() 重申，弹窗模式下它只重申放行范围、绝不重置用户已捏的
    /// zoomScale，否则一 layout 缩放就被打回 1（闪现/捏不动的根源）。
    func applyPinchPolicy() {
        if webView.pageZoom != 1 { webView.pageZoom = 1 }
        let sv = webView.scrollView
        if allowsPinchZoom {
            sv.minimumZoomScale = 0.5
            sv.maximumZoomScale = 3
            sv.pinchGestureRecognizer?.isEnabled = true
            // 只钳制越界，不重置：保留用户当前缩放
            if sv.zoomScale < 0.5 { sv.setZoomScale(0.5, animated: false) }
            if sv.zoomScale > 3 { sv.setZoomScale(3, animated: false) }
        } else {
            sv.minimumZoomScale = 1
            sv.maximumZoomScale = 1
            if sv.zoomScale != 1 { sv.setZoomScale(1, animated: false) }
            sv.pinchGestureRecognizer?.isEnabled = false
        }
    }

    /// 任何 DPI（80–100 全档）本体都不能捏合：zoom 锁 1 + pinch 手势禁用。
    /// 弹窗 allowsPinchZoom=true 时转为重申放行（见 applyPinchPolicy）。
    func lockPinch() { applyPinchPolicy() }

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        webView.layer.anchorPoint = CGPoint(x: 0, y: 0)
        addSubview(webView)
        // 全 DPI 锁死捏放（100% 也不能双指缩放）
        lockPinch()
        webView.scrollView.bounces = true
        webView.scrollView.alwaysBounceVertical = true
        applyHorizontalScroll()
        webView.scrollView.contentInset = .zero
        webView.scrollView.scrollIndicatorInsets = .zero
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        lockPinch()
        let s = max(scale, 0.5)
        let w = bounds.width / s
        let h = bounds.height / s
        webView.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        webView.layer.position = CGPoint(x: 0, y: 0)
        webView.transform = CGAffineTransform(scaleX: s, y: s)
        // 滚到底部后改 DPI 不超界卡住：非拖动/减速时钳制 contentOffset。
        // 仅 zoomScale≈1 时钳制：弹窗捏合放大后 contentSize/bounds 关系
        // 变化，钳制会抢用户平移、把放大后的位置拽回。
        let sv = webView.scrollView
        if !sv.isDragging && !sv.isDecelerating && abs(sv.zoomScale - 1) < 0.001 {
            let maxY = max(0, sv.contentSize.height - sv.bounds.height)
            if sv.contentOffset.y > maxY {
                sv.contentOffset.y = maxY
            }
            if allowsHorizontalScroll {
                let maxX = max(0, sv.contentSize.width - sv.bounds.width)
                if sv.contentOffset.x > maxX {
                    sv.contentOffset.x = maxX
                }
            }
        }
    }
}

/// JS 桥弱引用代理，防 userContentController 循环保留 Coordinator。
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

extension UIViewController {
    /// 当前最顶层 VC（跟随 presented 链，跳过正在 dismiss 的）。
    static func topMost(from root: UIViewController? = nil) -> UIViewController? {
        var vc = root ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed {
            vc = presented
        }
        return vc
    }
}
