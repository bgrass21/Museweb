import Foundation

/// 注入脚本集中管理。铁律：
/// - 主页面脚本只跑 muse.ai（host 守卫），弹窗继承 user scripts 也不会误注入授权页；
/// - 纯净浏览器不注入任何脚本；
/// - 不做 refocus/blur/选区干预（光标教训）；唯一例外是首次 focus
///   且 DPI<0.95 时的 vv 收缩修复 + 选区原样设回强制光标重绘
///   （见 mainFix）。
enum Scripts {

    /// UA 伪装 iOS 26（documentStart，主页面与弹窗一致）。
    static let uaOverride = """
    try{Object.defineProperty(navigator,'userAgent',{get:function(){return '\(kTargetUA)'}})}catch(e){}
    """

    /// 主页面修复（documentEnd）：JS 错误上报 + 头像防误触遮罩。
    static let mainFix = """
    (function(){
      if (!/(^|\\.)muse\\.ai$/.test(location.hostname)) return;
      if (!window.__museDiagInstalled) {
        window.__museDiagInstalled = true;
        var reportErr = function(kind, msg, src, line){
          try {
            var s = String(src || '').split('?')[0].split('#')[0];
            window.webkit.messageHandlers.museDiag.postMessage(
              {kind: kind, message: String(msg || '').slice(0, 200), source: s.slice(0, 160), line: line || 0});
          } catch(e) {}
        };
        window.addEventListener('error', function(e){ reportErr('error', e.message, e.filename, e.lineno); });
        window.addEventListener('unhandledrejection', function(e){
          var r = e.reason;
          reportErr('rejection', (r && r.message) ? r.message : String(r), '', 0);
        });
      }
      // 键盘弹起时机器人头像上盖透明遮罩防误触（纯事件驱动，无轮询）
      if (!window.__museAvatarShield) {
        window.__museAvatarShield = true;
        var shield = document.createElement('div');
        shield.style.cssText = 'position:fixed;left:50%;top:8px;width:72px;height:72px;'
          + 'margin-left:-36px;z-index:2147483646;display:none;background:transparent;';
        var attach = function(){ if (document.body && !shield.parentNode) document.body.appendChild(shield); };
        attach();
        var sync = function(){
          attach();
          var kb = window.visualViewport && (window.innerHeight - window.visualViewport.height > 120);
          shield.style.display = kb ? 'block' : 'none';
        };
        document.addEventListener('focusin', sync, true);
        document.addEventListener('focusout', function(){ setTimeout(sync, 80); }, true);
        if (window.visualViewport) window.visualViewport.addEventListener('resize', sync);
      }
      // 光标诊断+首次修复（不 refocus/blur）：日志证实 DPI<0.95 首次
      // focus 时 visualViewport 不收缩（键盘已弹、输入框在键盘下，
      // 光标不可见），第二次 focus 才收缩正常；DPI≥0.95 首次即正常。
      // 修法：只首次 focus 且 dpi<0.95，按期望收缩量判定（键盘约
      // 405pt，布局收缩应≥405/dpi*0.85；真机派发一次只收缩
      // 1060->734、正常应554，部分收缩不算达标），+300/+800/+1300
      // 检查，不足继续派发 resize + scrollIntoView，最多 3 次。
      // 诊断采样保留。DPI 取原生注入的 window.__museDPI（真值）。
      if (!window.__museCaretDiag && !window.opener) {
        window.__museCaretDiag = true;
        var r0 = function(n){ return Math.round(n || 0); };
        var sample = function(tag){
          try {
            var el = document.activeElement;
            var sel = 'none', caret = 'none';
            if (el && typeof el.selectionStart === 'number') {
              sel = el.selectionStart + '-' + el.selectionEnd;
            }
            var gs = window.getSelection ? window.getSelection() : null;
            if (gs && gs.rangeCount > 0) {
              if (sel === 'none') sel = gs.anchorOffset + '-' + gs.focusOffset;
              var rects = gs.getRangeAt(0).getClientRects();
              if (rects.length > 0) {
                var cr = rects[0];
                caret = r0(cr.left) + ',' + r0(cr.top) + ' ' + r0(cr.width) + 'x' + r0(cr.height);
              }
            }
            if (caret === 'none' && el && el.getBoundingClientRect) {
              var er = el.getBoundingClientRect();
              caret = 'elRect ' + r0(er.left) + ',' + r0(er.top) + ' ' + r0(er.width) + 'x' + r0(er.height);
            }
            var vv = window.visualViewport;
            var msg = tag
              + ' dpi=' + (typeof window.__museDPI === 'number' ? window.__museDPI : '?')
              + ' el=' + (el ? el.tagName : 'none')
              + ' sel=' + sel
              + ' caret=' + caret
              + ' vv=' + (vv ? r0(vv.width) + 'x' + r0(vv.height)
                              + ' offTop=' + r0(vv.offsetTop)
                              + ' scale=' + vv.scale : 'none')
              + ' innerH=' + window.innerHeight;
            window.webkit.messageHandlers.museDiag.postMessage(
              {kind: '光标', message: msg.slice(0, 240), source: '', line: 0});
          } catch(e) {}
        };
        var fixLog = function(msg){
          try {
            window.webkit.messageHandlers.museDiag.postMessage(
              {kind: '光标', message: ('修复 ' + msg).slice(0, 240), source: '', line: 0});
          } catch(e) {}
        };
        document.addEventListener('focusin', function(e){
          var t = e.target;
          if (!t || !t.tagName) return;
          var editable = t.tagName === 'INPUT' || t.tagName === 'TEXTAREA'
            || t.isContentEditable;
          if (!editable) return;
          sample('focusin');
          setTimeout(function(){ sample('+300ms'); }, 300);
          setTimeout(function(){ sample('+800ms'); }, 800);
          setTimeout(function(){ sample('+1300ms'); }, 1300);
          // 首次 focus 且 dpi<0.95 才修；dpi≥0.95 不消耗首次标记
          var dpi = window.__museDPI;
          if (window.__museCaretFixDone) return;
          if (typeof dpi !== 'number' || dpi >= 0.95) return;
          window.__museCaretFixDone = true;
          var vv0 = window.visualViewport;
          var baseInnerH = window.innerHeight;
          var baseVvH = vv0 ? vv0.height : baseInnerH;
          // 期望收缩量：键盘约 405pt，布局像素收缩应≥405/dpi*0.85
          // （0.85 留余量；dpi0.8 期望≈430，正常收缩 506 达标，
          // 部分收缩 326 不达标须继续派发）
          var expect = 405 / dpi * 0.85;
          var fullH = (window.screen && dpi > 0)
            ? window.screen.height / dpi : baseVvH;
          var dispatched = 0;
          var tryFix = function(tag){
            try {
              if (document.activeElement !== t) return;
              var vv = window.visualViewport;
              var vvH = vv ? vv.height : window.innerHeight;
              var shrunkBy = baseVvH - vvH;
              // 守卫：focusin 时 vv 已达期望收缩（键盘本就打开），不干预
              var alreadyOk = baseVvH <= fullH - expect;
              if (alreadyOk || shrunkBy >= expect) {
                fixLog(tag + ' vv收缩达标 vvH=' + r0(vvH)
                  + ' baseVvH=' + r0(baseVvH)
                  + ' 已收缩=' + r0(shrunkBy)
                  + ' 期望≥' + r0(expect)
                  + ' innerH=' + window.innerHeight + ' 不干预');
                return;
              }
              if (dispatched >= 3) {
                fixLog(tag + ' vv收缩不足 vvH=' + r0(vvH)
                  + ' 已收缩=' + r0(shrunkBy)
                  + ' 期望≥' + r0(expect) + ' 已派发3次上限 停止');
                return;
              }
              dispatched++;
              window.dispatchEvent(new Event('resize'));
              if (vv) vv.dispatchEvent(new Event('resize'));
              if (t.scrollIntoView) {
                t.scrollIntoView({block: 'center', behavior: 'auto'});
              }
              fixLog(tag + ' vv收缩不足 vvH=' + r0(vvH)
                + ' baseVvH=' + r0(baseVvH)
                + ' 已收缩=' + r0(shrunkBy)
                + ' 期望≥' + r0(expect)
                + ' innerH=' + window.innerHeight
                + ' 已派发resize+scrollIntoView 第' + dispatched + '次');
            } catch(err) {}
          };
          setTimeout(function(){ tryFix('+300ms'); }, 300);
          setTimeout(function(){ tryFix('+800ms'); }, 800);
          setTimeout(function(){ tryFix('+1300ms'); }, 1300);
          // 光标重绘：视口收缩已达标但 80/90% 光标仍不显示（85/95/
          // 100 正常），是 transform 缩放下光标层没重绘。+400ms 把
          // 选区原样设回当前光标位，强制系统重画光标，不改内容。
          setTimeout(function(){
            try {
              if (document.activeElement !== t) return;
              var selInfo = 'none';
              if (typeof t.selectionStart === 'number'
                  && t.setSelectionRange) {
                var s = t.selectionStart;
                selInfo = s + '-' + t.selectionEnd;
                t.setSelectionRange(s, s);
              } else if (t.isContentEditable && window.getSelection) {
                var gs2 = window.getSelection();
                if (gs2 && gs2.anchorNode) {
                  selInfo = gs2.anchorOffset + '-' + gs2.focusOffset;
                  gs2.collapse(gs2.anchorNode, gs2.anchorOffset);
                }
              }
              fixLog('重绘 +400ms dpi=' + dpi + ' sel=' + selInfo
                + ' el=' + t.tagName);
            } catch(err) {
              fixLog('重绘 +400ms dpi=' + dpi + ' 失败 '
                + String(err && err.message ? err.message : err));
            }
          }, 400);
        }, true);
      }
    })();
    """

    /// DPI 辅助（documentEnd + DPI 变化时重跑）：本体缩放走原生 transform 容器，
    /// 这里只锁 viewport 缩放、清 px 级 max-width、锁输入框视觉字号 ≥16pt。
    static func dpi(scale: Double) -> String {
        return """
        (function(){
          if (window.opener) return;
          if (!/(^|\\.)muse\\.ai$/.test(location.hostname)) return;
          var scale = \(scale);
          window.__museDPI = scale;
          if (!window.__museNoPinch) {
            window.__museNoPinch = true;
            ['gesturestart','gesturechange','gestureend'].forEach(function(n){
              document.addEventListener(n, function(e){ e.preventDefault(); }, {passive:false});
            });
            // 不拦 touchmove：原生 pinch 锁已够，拦了会误伤长按选字
          }
          var meta = document.querySelector('meta[name="viewport"]');
          if (!meta) {
            meta = document.createElement('meta');
            meta.name = 'viewport';
            document.head.appendChild(meta);
          }
          meta.setAttribute('content', 'width=device-width, initial-scale=1'
            + ', maximum-scale=1, minimum-scale=1, user-scalable=no, viewport-fit=cover');
          var style = document.getElementById('__muse_dpi_style');
          if (!style) {
            style = document.createElement('style');
            style.id = '__muse_dpi_style';
            document.head.appendChild(style);
          }
          style.textContent = 'html,body{overscroll-behavior-y:auto!important;-webkit-user-select:text;-webkit-touch-callout:default;width:100%!important;max-width:none!important;margin-left:0!important;margin-right:0!important}'
            + 'body>*{max-width:none!important}'
            + '[class*="max-w-["][class*="px]"]{max-width:none!important}'
            + (scale < 0.999 ? 'input,textarea,select,[contenteditable="true"]{font-size:' + Math.ceil(16 / scale) + 'px!important}' : '');
        })();
        """
    }

    /// 弹窗尺寸诊断（只读，不改页面）：验证布局是否被 viewport 锁死、
    /// 是否存在横向溢出可滚。didFinish 后采样，SPA 延迟再采一次。
    static let popupMetrics = """
    (function(){
      var de = document.documentElement, b = document.body;
      var meta = document.querySelector('meta[name="viewport"]');
      var vv = window.visualViewport;
      return 'inner=' + window.innerWidth + 'x' + window.innerHeight
        + ' docScroll=' + (de ? de.scrollWidth + 'x' + de.scrollHeight : 'none')
        + ' bodyScrollW=' + (b ? b.scrollWidth : 'none')
        + ' vvScale=' + (vv ? vv.scale : 'none')
        + ' dpr=' + window.devicePixelRatio
        + ' meta="' + (meta ? meta.getAttribute('content') : 'none') + '"';
    })();
    """

    /// B窄列基：窄屏说明列塌陷修复。
    /// OAuth/授权页两列布局在窄屏下右边说明列被挤成窄条撑高行距。
    /// 启发式：近叶子（子元素 ≤3、后代 ≤6）文本 ≥40 字、宽 10–90
    /// 高 >30 判定塌陷，向上 ≤6 层找 grid/flex 祖先改单列（名称在上、
    /// 说明在下），不写死站点选择器。防重复注入、muse.ai 守卫（UCC
    /// 共享防误注入主页面）、MutationObserver+300ms 防抖、已处理祖先
    /// 打 data 标记、只注入主框架、全程 try/catch。
    /// 命中日志经 museDiag 桥回传（kind=narrow）：命中/候选数变化才发，
    /// 未命中也报候选数，区分「没扫到」与「扫到但没改成」；不含页面文本。
    static let popupNarrowFix = """
    (function(){
      try {
        if (window.__museNarrowFix) return;
        if (/(^|\\.)muse\\.ai$/.test(location.hostname)) return;
        window.__museNarrowFix = true;
        var totalHits = 0, lastSig = '';
        function report(candidates, firstSize){
          try {
            var sig = totalHits + '/' + candidates;
            if (sig === lastSig) return;
            lastSig = sig;
            window.webkit.messageHandlers.museDiag.postMessage(
              {kind: 'narrow',
               message: '命中' + totalHits + '处 候选' + candidates
                 + ' host=' + location.hostname
                 + (firstSize ? ' 首候选=' + firstSize : '')});
          } catch(e) {}
        }
        function fix(){
          try {
            var els = document.querySelectorAll('div,span,p,td,li');
            var candidates = 0, firstSize = '';
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              if (el.children.length > 3) continue;
              if (el.querySelectorAll('*').length > 6) continue;
              var t = (el.textContent || '').trim();
              if (t.length < 40) continue;
              var r = el.getBoundingClientRect();
              if (!(r.width > 10 && r.width < 90 && r.height > 30)) continue;
              candidates++;
              if (!firstSize) firstSize = Math.round(r.width) + 'x' + Math.round(r.height);
              var p = el.parentElement, d = 0;
              while (p && d < 6) {
                if (p.getAttribute('data-muse-narrow-fixed')) break;
                var s = getComputedStyle(p);
                if (s.display.indexOf('grid') >= 0) {
                  p.style.gridTemplateColumns = '1fr';
                  p.setAttribute('data-muse-narrow-fixed', '1');
                  totalHits++;
                  break;
                }
                if (s.display.indexOf('flex') >= 0) {
                  p.style.flexDirection = 'column';
                  p.style.alignItems = 'stretch';
                  p.setAttribute('data-muse-narrow-fixed', '1');
                  totalHits++;
                  break;
                }
                p = p.parentElement; d++;
              }
            }
            report(candidates, firstSize);
          } catch(e) {}
        }
        fix();
        var timer = null;
        var mo = new MutationObserver(function(){
          if (timer) return;
          timer = setTimeout(function(){ timer = null; fix(); }, 300);
        });
        mo.observe(document.documentElement, { childList: true, subtree: true });
      } catch(e) {}
    })();
    """

    /// 抽屉跟手侧滑：begin 找抽屉元素（排除含 textarea 的整页容器、
    /// 只收离屏侧栏或语义明确元素），move 跟手 translateX，
    /// end 按 open/close 吸附或退回 click 菜单键。
    /// 身份用 data-muse-drawer 标记缓存，不靠位置猜。
    static let drawer = """
    (function(){
      if (window.__museDrawer) return;
      function visible(el){
        if (!el) return false;
        var r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return false;
        var cs = window.getComputedStyle(el);
        return cs.display !== 'none' && cs.visibility !== 'hidden';
      }
      function label(el){
        return ((el.getAttribute('aria-label') || '') + ' ' + (el.getAttribute('title') || '')).trim();
      }
      function findMenuButton(){
        var btns = document.querySelectorAll('button,[role="button"]');
        for (var i = 0; i < btns.length; i++) {
          if (/menu|菜单|侧边栏|sidebar/i.test(label(btns[i])) && visible(btns[i])) return btns[i];
        }
        // 顶栏最左按钮兜底
        var best = null, bestX = 1e9;
        for (var j = 0; j < btns.length; j++) {
          var r = btns[j].getBoundingClientRect();
          if (visible(btns[j]) && r.top < 90 && r.left < bestX) { bestX = r.left; best = btns[j]; }
        }
        return best;
      }
      function findDrawer(){
        var marked = document.querySelector('[data-muse-drawer="1"]');
        if (marked && document.contains(marked)) return marked;
        var cands = document.querySelectorAll('aside,nav,[role="navigation"],[role="complementary"]');
        var vw = window.innerWidth, vh = window.innerHeight;
        for (var i = 0; i < cands.length; i++) {
          var el = cands[i];
          if (el.querySelector('textarea')) continue; // 整页容器排除
          var r = el.getBoundingClientRect();
          var cs = window.getComputedStyle(el);
          if (cs.position !== 'fixed' && cs.position !== 'absolute') continue;
          if (r.width < 200 || r.width > Math.min(420, vw * 0.92)) continue;
          if (r.height < vh * 0.6) continue;
          // 离屏（关闭态）或贴左（打开态）才算抽屉
          if (r.right < 40 || (r.left > -20 && r.left < 40)) {
            el.setAttribute('data-muse-drawer', '1');
            return el;
          }
        }
        return null;
      }
      var state = null;
      window.__museDrawer = {
        begin: function(open){
          var el = findDrawer();
          if (!el) return 'no-drawer';
          var r = el.getBoundingClientRect();
          state = { el: el, open: open, width: r.width,
                    baseX: open ? -r.width : 0,
                    prevTransition: el.style.transition,
                    prevTransform: el.style.transform };
          el.style.transition = 'none';
          return 'ok width=' + Math.round(r.width);
        },
        move: function(dxLayout){
          if (!state) return 'no-state';
          var x = state.baseX + dxLayout;
          if (x > 0) x = x * 0.25;                    // 橡皮筋
          if (x < -state.width) x = -state.width + (x + state.width) * 0.25;
          state.el.style.transform = 'translateX(' + x + 'px)';
          return 'ok';
        },
        end: function(open){
          if (!state) {
            var btn = findMenuButton();
            if (btn) { btn.click(); return 'click-fallback'; }
            return 'no-state';
          }
          var el = state.el;
          el.style.transition = 'transform 0.28s cubic-bezier(0.22,1,0.36,1)';
          el.style.transform = open ? 'translateX(0px)' : 'translateX(' + (-state.width) + 'px)';
          var cleanup = function(){
            el.style.transition = state ? state.prevTransition : '';
            if (open) el.style.transform = '';
            state = null;
          };
          setTimeout(cleanup, 320);
          // 同步页面自身状态：若页面认为抽屉状态与目标不一致，点菜单键对齐
          setTimeout(function(){
            var r = el.getBoundingClientRect();
            var isOpen = r.left > -20 && r.right > 40;
            if (isOpen !== open) {
              var btn = findMenuButton();
              if (btn) btn.click();
            }
          }, 340);
          return 'ok';
        },
        cancel: function(){
          if (!state) return 'no-state';
          var el = state.el;
          el.style.transition = state.prevTransition;
          el.style.transform = state.prevTransform;
          state = null;
          return 'ok';
        }
      };
    })();
    """

    static func drawerCall(_ expr: String) -> String {
        drawer + "\nwindow.__museDrawer ? String(window.__museDrawer.\(expr)) : 'no-api';"
    }
}
