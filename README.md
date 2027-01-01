# MuseWeb 2（从头重做）

muse.ai 网页套壳，iOS 16 部署，bundle `com.yg.museweb`。
与旧版同 bundle id，覆盖安装保留默认 store 登录状态；
多账号记录用新 key（`museweb2.*`），旧版账号列表不迁移，主账号登录沿用。

## 架构

单一 `AppState` 状态机管弹窗 / 键盘 / 底栏 / 面板 / 浏览器 / 账号 / DPI，
视图只读状态发事件；命令走带序号总线，带目标账号的只由该实例执行。

- `Core/AppState.swift` — 状态机、账号操作、主账号切换、键盘处理（无 refocus）
- `Core/AccountStore.swift` — 账号模型/持久化/store 分配
- `Core/CookieService.swift` — Cookie 导出/导入核心（原样保留旧版验证逻辑）
- `Core/DiagLog.swift` — 500 条环形诊断日志，脱敏
- `Web/MainWebView.swift` — 主页面、导航分流、弹窗、下载、抽屉手势
- `Web/BrowserView.swift` — 纯净浏览器（nonPersistent、零 JS 注入）
- `Web/ScaledContainer.swift` — DPI transform 整页缩放容器
- `Web/Scripts.swift` — 注入脚本集中管理（host 守卫）
- `UI/` — 根视图、工具面板、导出/导入/日志 sheet

## 铁律（旧版教训）

- 弹窗最简直接 present，强引用 nav，僵尸不复用；下拉=缩回底栏
- 键盘只首次 offset 上移，不 resize、不 focus、不改选区
- 主页面脚本只跑 muse.ai；纯净浏览器零注入
- Cookie 导出核心不动
