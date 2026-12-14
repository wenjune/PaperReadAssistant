import AppKit
import PaperCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct PaperReaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var state = AppState(secrets: ProcessInfo.processInfo.environment["PAPER_NO_KEYCHAIN"] == nil ? FileSecrets() : MemorySecrets())

    init() {
        // 自检用的是和正式 App 同一份偏好设置：在窗口创建之前记下窗口位置，退出时原样写回，不改动研究者自己的窗口大小和位置
        if ProcessInfo.processInfo.environment["PAPER_SNAPSHOT"] != nil {
            SelfTest.savedFrames = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("NSWindow Frame") || $0.key.hasPrefix("NSSplitView") }
        }
    }

    var body: some Scene {
        Window("论文带读助手", id: "main") {
            RootView().environmentObject(state)
                .background(GraphOpener())
                .onAppear {
                    delegate.state = state
                    state.engine.openReviewFetch = { forum, wantPDF, log in
                        try await OpenReviewSession.shared.fetch(forumID: forum, wantPDF: wantPDF, log: log)
                    }
                    delegate.selfTestIfRequested()
                }
        }
        .defaultSize(width: 1280, height: 820)

        // 整个资料库的关系图：单独一个窗口，不挤在阅读页面里
        Window("关系图谱", id: "graph") {
            GraphPage().environmentObject(state)
        }
        .defaultSize(width: 1100, height: 720)

        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { Task { await state.checkForUpdates(manual: true) } }
            }
            CommandGroup(replacing: .newItem) {
                Button("导入论文…") { state.sheet = .importer }.keyboardShortcut("i")
                Button("资料库检索…") { state.sheet = .search }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button("打标签…") { state.openTags() }.keyboardShortcut("t")
                Button("检查所有论文的来源和等级") { state.engine.identifyVenues(nil, force: true) }
                Button("关闭当前标签页") { if let c = state.currentID { state.closeTab(c) } }.keyboardShortcut("w", modifiers: [.command, .shift])
                Button("检索论文…") { state.discoverSource = "find"; state.sheet = .discover }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
            CommandMenu("阅读") {
                Button("新对话") { state.setTab("read"); state.newThread() }.keyboardShortcut("n", modifiers: [.command, .shift])
                Button("上一个标签") { state.stepTab(-1) }.keyboardShortcut("[")
                Button("下一个标签") { state.stepTab(1) }.keyboardShortcut("]")
                Divider()
                Button("上一篇") { state.stepPaper(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("下一篇") { state.stepPaper(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Divider()
                Button("显示或隐藏原文") { state.togglePDF() }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button("沉浸阅读") { if state.currentID != nil { state.immersive.toggle() } }.keyboardShortcut("f", modifiers: [.command, .control])
                Button("框选图表提问") { if !state.showPDF { state.togglePDF() }; state.regionMode = true }.keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("存储管理…") { state.sheet = .storage }
            }
        }
        Settings { SettingsView().environmentObject(state) }
    }
}

/// 界面自检：PAPER_SHOW_GRAPH=1 时启动后打开关系图谱窗口
struct GraphOpener: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.onAppear {
            if ProcessInfo.processInfo.environment["PAPER_SHOW_GRAPH"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { openWindow(id: "graph") } }
        }
    }
}

enum SelfTest {
    nonisolated(unsafe) static var savedFrames: [String: Any] = [:]
    static func restoreFrames() {
        for (k, v) in savedFrames { UserDefaults.standard.set(v, forKey: k) }
        UserDefaults.standard.synchronize()
    }
}

/// 主窗口不应该比所在屏幕的可用区域还大（系统全屏除外）。
/// 换显示器或分辨率、退出全屏、系统的窗口吸附都可能让窗口留在比屏幕高的尺寸上：底部的输入框和状态栏跑到屏幕外面，而且拖不回来。
/// 发现这种情况就把窗口收回到屏幕里，并在本机记一行日志方便排查。
@MainActor final class WindowGuard {
    static let shared = WindowGuard()
    private var transitioning = Set<Int>()
    private var fitting = false
    private var lastLog = ""

    func install() {
        let nc = NotificationCenter.default
        func on(_ n: Notification.Name, _ f: @escaping @MainActor (NSWindow) -> Void) {
            nc.addObserver(forName: n, object: nil, queue: .main) { note in
                guard let w = note.object as? NSWindow else { return }
                Task { @MainActor in f(w) }
            }
        }
        on(NSWindow.willEnterFullScreenNotification) { self.transitioning.insert($0.windowNumber) }
        on(NSWindow.didEnterFullScreenNotification) { self.transitioning.remove($0.windowNumber) }
        on(NSWindow.willExitFullScreenNotification) { self.transitioning.insert($0.windowNumber) }
        on(NSWindow.didExitFullScreenNotification) { self.transitioning.remove($0.windowNumber); self.schedule($0) }
        for n in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification, NSWindow.didChangeScreenNotification, NSWindow.didBecomeMainNotification, NSWindow.didMoveNotification] {
            on(n) { self.schedule($0) }
        }
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in NSApp.windows.forEach { self.schedule($0) } }
        }
    }

    private func schedule(_ w: NSWindow) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak w] in if let w { self?.fit(w) } }
    }

    func fit(_ w: NSWindow) {
        guard !fitting, w.isVisible, !(w is NSPanel), w.styleMask.contains(.titled), w.styleMask.contains(.resizable), !w.styleMask.contains(.fullScreen),
              !transitioning.contains(w.windowNumber), !w.inLiveResize, NSEvent.pressedMouseButtons == 0, let vis = (w.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = w.frame
        guard f.height > vis.height + 1 || f.width > vis.width + 1 else { return }
        // 界面要求的最小尺寸本身就比屏幕大时收不回来（这是界面布局的问题）：只记一次日志，不反复尝试
        let minTooBig = w.contentMinSize.height > vis.height || w.contentMinSize.width > vis.width
        let line = "窗口比屏幕大：frame=\(f) 屏幕可用区域=\(vis) 最小内容尺寸=\(w.contentMinSize)" + (minTooBig ? "（界面要求的最小尺寸超过了屏幕）" : "，已收回到屏幕内")
        if line != lastLog { lastLog = line; Self.log(line) }
        guard !minTooBig else { return }
        f.size.width = min(f.width, vis.width)
        f.size.height = min(f.height, vis.height)
        f.origin.x = min(max(f.minX, vis.minX), vis.maxX - f.width)
        f.origin.y = min(max(f.minY, vis.minY), vis.maxY - f.height)
        fitting = true
        w.setFrame(f, display: true, animate: false)
        fitting = false
    }

    /// 本机的小日志（最多保留 200 行），只记窗口异常，方便以后排查
    static func log(_ line: String) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("com.wenjune.paperreader")
        let url = dir.appendingPathComponent("window.log")
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").suffix(199).map(String.init)
        lines.append(ISO8601DateFormatter().string(from: Date()) + " " + line)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var state: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 鼠标停在按钮上 0.35 秒就显示说明（系统默认要等一秒多）
        UserDefaults.standard.set(350, forKey: "NSInitialToolTipDelay")
        Task { @MainActor in WindowGuard.shared.install() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 把 PDF 拖到 Dock 图标上
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in urls.filter { $0.pathExtension.lowercased() == "pdf" }.forEach { self.state?.importFile($0) } }
    }

    /// 开发自检：PAPER_SNAPSHOT=目录 时把主窗口渲染成图片后退出；PAPER_OPENREVIEW_TEST=论文id 时在后台试一次 OpenReview 获取
    @MainActor func selfTestIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if env["PAPER_LIGHT"] != nil { NSApp.appearance = NSAppearance(named: .aqua) }
        if let pid = env["PAPER_OPEN"], let state {
            state.selection = [pid]
            state.open(pid, tab: env["PAPER_TAB"])
            if (env["PAPER_SHOW_PDF"] != nil) != state.showPDF { state.togglePDF() }
        if env["PAPER_IMMERSIVE"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak state] in state?.immersive = true } }
            if let p = env["PAPER_CITE_PAGE"].flatMap(Int.init), let q = env["PAPER_CITE_QUOTE"], let pages = state.pages {
                let c = pages.check(Citation(page: p, label: "", quote: q))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { state.jump(CiteTarget(page: c.page, range: c.range, found: c.range != nil)) }
            }
        }
        if env["PAPER_SHEET"] == "discover" { state?.sheet = .discover }
        // 自检：模拟"主模型额度用尽、暂用备用模型"时侧边栏底部的提示
        if env["PAPER_TEST_FALLBACK"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak state] in state?.fallbackLine = "MiniMax-M4 额度用尽，暂用 deepseek-flash，12 月 12 日 02:27 后自动切回" } }
        // 自检：在回答里选中一段文字，看操作条是不是贴着选区
        if env["PAPER_TEST_ACTION"] == "textsel" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                func find(_ v: NSView) -> ReaderTextView? { (v as? ReaderTextView) ?? v.subviews.lazy.compactMap(find).first }
                guard let tv = NSApp.windows.compactMap({ $0.contentView.flatMap(find) }).first else { FileHandle.standardError.write(Data("TEXTSEL 没找到文字视图\n".utf8)); return }
                let r = NSRange(location: 20, length: 30)
                tv.setSelectedRange(r)
                tv.showSelectionBar()
                let sel = tv.firstRect(forCharacterRange: NSRange(location: NSMaxRange(r) - 1, length: 1), actualRange: nil)
                FileHandle.standardError.write(Data("TEXTSEL selLastLine=\(sel) bar=\(FloatingBar.shared.frame) text=\(tv.selectedText.prefix(20))\n".utf8))
            }
        }
        // 自检：启动后相当于点一次"AI 整理"
        if env["PAPER_TEST_ACTION"] == "locate" { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak state] in state?.locateCurrent() } }
        if env["PAPER_TEST_ACTION"] == "organize" { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak state] in state?.organize() } }
        if env["PAPER_SHOW_SETTINGS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                // 设置窗口的菜单项在应用菜单里，直接触发它
                if let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }), let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                } else {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
            }
        }
        if let dir = env["PAPER_SNAPSHOT"] {
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in SelfTest.restoreFrames() }
            // PAPER_TEST_OVERSIZE：把窗口设成比屏幕高（底部在屏幕外），看能不能自动收回来
            if env["PAPER_TEST_OVERSIZE"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.styleMask.contains(.titled) }), let vis = w.screen?.visibleFrame else { return }
                    w.setFrame(NSRect(x: vis.minX, y: vis.minY - 109, width: vis.width, height: vis.height + 109), display: true)
                    FileHandle.standardError.write(Data("OVERSIZE set=\(w.frame)\n".utf8))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { FileHandle.standardError.write(Data("OVERSIZE after=\(w.frame) visible=\(vis)\n".utf8)) }
                }
            }
            // PAPER_TEST_LAYOUT：打印窗口大小、最小内容尺寸和每一栏想要的高度，查窗口为什么会比屏幕高
            if env["PAPER_TEST_LAYOUT"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + (Double(env["PAPER_SNAPSHOT_DELAY"] ?? "") ?? 2.5) - 0.3) {
                    guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { return }
                    var out = "FULLSCREEN=\(w.styleMask.contains(.fullScreen)) contentLayoutRect=\(w.contentLayoutRect) screen=\(w.screen?.frame ?? .zero) contentView=\(w.contentView?.frame ?? .zero)\n"
                    out += "WINDOW frame=\(w.frame) contentMin=\(w.contentMinSize) min=\(w.minSize) screenVisible=\(w.screen?.visibleFrame ?? .zero)\n"
                    func walk(_ v: NSView, _ depth: Int) {
                        let name = String(describing: type(of: v))
                        if depth <= 7, name.contains("Hosting") || name.contains("Split") || depth <= 1 {
                            out += String(repeating: "  ", count: depth) + "\(name.prefix(60)) frame=\(v.frame.size) fitting=\(v.fittingSize)\n"
                        }
                        v.subviews.forEach { walk($0, depth + 1) }
                    }
                    if let c = w.contentView { walk(c, 0) }
                    FileHandle.standardError.write(Data(out.utf8))
                }
            }
            // PAPER_TEST_ZOOM：相当于双击标题栏或点"缩放"
            if env["PAPER_TEST_ZOOM"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { return }
                    w.setFrame(NSRect(x: 200, y: 150, width: 1300, height: 800), display: true)
                    FileHandle.standardError.write(Data("ZOOM before=\(w.frame) contentMax=\(w.contentMaxSize) isZoomed=\(w.isZoomed)\n".utf8))
                    w.zoom(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { FileHandle.standardError.write(Data("ZOOM after=\(w.frame) isZoomed=\(w.isZoomed)\n".utf8)) }
                }
            }
            // PAPER_TEST_FULLSCREEN：进入系统全屏后再检查
            if env["PAPER_TEST_FULLSCREEN"] != nil {
                func mainWin() -> NSWindow? { NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.styleMask.contains(.titled) }) }
                func note(_ tag: String) { if let w = mainWin() { FileHandle.standardError.write(Data("FS \(tag) frame=\(w.frame) fullscreen=\(w.styleMask.contains(.fullScreen)) screen=\(w.screen?.frame ?? .zero) contentMin=\(w.contentMinSize)\n".utf8)) } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { if env["PAPER_TEST_SCREEN0"] != nil, let s = NSScreen.screens.first { mainWin()?.setFrame(s.visibleFrame, display: true) } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { NSApp.activate(ignoringOtherApps: true); note("before"); mainWin()?.toggleFullScreen(nil) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { note("in") }
                if env["PAPER_TEST_FULLSCREEN"] == "exit" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { mainWin()?.toggleFullScreen(nil) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) { note("after-exit") }
                }
            }
            // 界面自检：PAPER_WINDOW_SIZE=宽x高 把主窗口调到指定大小，检查小窗口下有没有挤出、截断
            if let sz = env["PAPER_WINDOW_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), sz.count == 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if let w = NSApp.windows.first(where: { $0.isVisible }) { w.setContentSize(NSSize(width: sz[0], height: sz[1])) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(env["PAPER_SNAPSHOT_DELAY"] ?? "") ?? 2.5)) {
                for (i, w) in NSApp.windows.enumerated() where w.isVisible {
                    guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                    v.cacheDisplay(in: v.bounds, to: rep)
                    // 视图本身不带窗口底色，补上再保存
                    let img = NSImage(size: v.bounds.size)
                    img.lockFocus()
                    NSColor.windowBackgroundColor.setFill()
                    v.bounds.fill()
                    rep.draw(in: v.bounds)
                    img.unlockFocus()
                    if let tiff = img.tiffRepresentation, let out = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? out.write(to: URL(fileURLWithPath: dir).appendingPathComponent("window\(i).png"))
                    }
                }
                // 记录原文面板的状态，确认引文跳转真的生效了
                func find(_ v: NSView) -> ReaderPDFView? { (v as? ReaderPDFView) ?? v.subviews.lazy.compactMap(find).first }
                if let pv = NSApp.windows.compactMap({ $0.contentView.flatMap(find) }).first, let doc = pv.document {
                    let page = pv.currentPage.map { doc.index(for: $0) + 1 } ?? 0
                    let hl = pv.highlightedSelections?.first?.string ?? ""
                    try? "pdf_pages=\(doc.pageCount) current_page=\(page) highlight=\(hl.prefix(60))\n".write(to: URL(fileURLWithPath: dir).appendingPathComponent("pdf.txt"), atomically: true, encoding: .utf8)
                }
                if self.state?.sheet != nil { SelfTest.restoreFrames(); exit(0) }   // 开着弹窗时正常退出会被拦住
                NSApp.terminate(nil)
            }
        }
        if let forum = env["PAPER_OPENREVIEW_TEST"], let out = env["PAPER_OPENREVIEW_OUT"] {
            Task { @MainActor in
                var lines: [String] = []
                do {
                    let p = try await OpenReviewSession.shared.fetch(forumID: forum, wantPDF: true, interactive: false) { lines.append($0) }
                    let r = OpenReviewFormat.format(notesJSON: p.notesJSON, forumID: forum)
                    lines.append("OK title=\(r?.title ?? "-") scores=\(r?.scores ?? "-") reviews=\(r?.reviewCount ?? 0) pdf=\(p.pdf?.count ?? 0)")
                } catch { lines.append("FAIL \(error.localizedDescription)") }
                try? lines.joined(separator: "\n").write(to: URL(fileURLWithPath: out), atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var state: AppState
    @State private var showJobs = false

    var body: some View {
        if state.immersive, state.detail != nil {
            // 沉浸阅读：只留原文，铺满窗口；Esc 或右上角按钮退出
            PDFPane()
                .toolbar(.hidden, for: .windowToolbar)
                .background(Color(nsColor: .windowBackgroundColor))
                .background(EscKey { state.immersive = false })
        } else {
            main
        }
    }

    var main: some View {
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 420)
        } detail: {
            Group {
                if state.detail != nil { PaperView() } else { WelcomeView() }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { state.sheet = .importer } label: { Label("导入", systemImage: "plus") }.help("导入论文（⌘I）")
            }
            ToolbarItemGroup {
                if let pid = state.currentID, state.detail != nil {
                    Button { state.immersive = true } label: { Label("沉浸阅读", systemImage: "book.pages") }
                        .help("沉浸阅读：原文铺满窗口，专心看论文（Esc 退出）")
                    Button { state.togglePDF() } label: { Label(state.showPDF ? "收起原文" : "显示原文", systemImage: state.showPDF ? "sidebar.trailing" : "doc.text.magnifyingglass") }
                        .help(state.showPDF ? "收起右侧的原文（⇧⌘P）" : "在右侧显示原文（⇧⌘P）")
                    Menu {
                        Button("编辑论文信息…") { state.sheet = .editMeta }
                        Button("重新获取全文") { state.fetchText() }.disabled(state.detail?.hasText == true)
                        Button("导出 Markdown") { state.export([pid]) }
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([state.store.paperDir(pid)]) }
                    } label: { Label("更多", systemImage: "ellipsis.circle") }
                }
                Button { showJobs.toggle() } label: {
                    Label("任务", systemImage: state.engine.activeCount > 0 ? "arrow.triangle.2.circlepath.circle.fill" : "list.bullet.circle")
                }
                .help("后台任务").popover(isPresented: $showJobs) { JobsPopover().environmentObject(state) }
            }
        }
        .sheet(item: $state.sheet) { kind in
            Group {
                switch kind {
                case .importer: ImportSheet()
                case .search: SearchSheet()
                case .storage: StorageSheet()
                case .editMeta: EditMetaSheet()
                case .discover: DiscoverSheet()
                case .tags: TagsSheet()
                }
            }.environmentObject(state)
        }
        .overlay(alignment: .bottom) {
            if let t = state.toast {
                Text(t).font(.callout).padding(.horizontal, 14).padding(.vertical, 9).foregroundStyle(.white)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 9)).padding(.bottom, 46).frame(maxWidth: 520)
                    .onTapGesture { state.toast = nil }.transition(.opacity)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        if url.pathExtension.lowercased() == "csv", let s = try? String(contentsOf: url, encoding: .utf8) {
                            state.importRows(CSVImport.parse(s), fetch: state.config.autoFetch)
                        } else { state.importFile(url) }
                    }
                }
            }
            return true
        }
    }
}

struct WelcomeView: View {
    @EnvironmentObject var state: AppState
    static let steps: [(String, String)] = [
        ("配置模型", "在设置里粘贴一个 API Key 就能用：自动识别服务商、选好模型和支持的思考强度。支持 MiniMax、DeepSeek、OpenAI、Claude、Gemini、Kimi、通义、智谱等，以及任何兼容 OpenAI 或 Anthropic 协议的服务。"),
        ("检索与导入", "左上角「检索论文」：输入标题、链接或一段研究要求，大模型联网检索并筛选。也可以把 PDF 拖进窗口，或导入知网、Zotero 的题录。"),
        ("以对话读论文", "打开论文，标题下面是一段话总结；想知道什么就在「论文阅读」里问，可以开多个对话，像标签页一样切换。每次回答后 AI 会建议几个可以接着问的问题。"),
        ("对照原文", "每个判断都附原文引句并自动核对：绿色表示核对到了，红色表示可能是模型编的。点击跳到原文并高亮那句话。"),
        ("批注与笔记", "在原文上选中文字就能高亮、写批注、翻译；觉得有用的回答点「加入笔记」。笔记下方的对话框可以一键整理笔记，或者按你的要求整理。"),
        ("知识关联与关系图谱", "AI 整理每篇论文用到的理论、方法和相关论文，画出资料库的关系图，并按引用推荐接着读什么；点一个概念就能在关联的对话里让 AI 解释、接着追问。"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("论文带读助手").font(.largeTitle.weight(.semibold))
            Text("以对话的方式读懂论文，用得越多越懂你。").foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 12)], spacing: 12) {
                ForEach(Array(Self.steps.enumerated()), id: \.0) { i, s in
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(i + 1)  \(s.0)").font(.headline)
                        Text(s.1).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12).frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            HStack {
                SettingsLink { Text(state.config.isConfigured ? "模型设置" : "第一步：配置模型") }
                Button("导入论文…") { state.sheet = .importer }
            }
            Spacer()
        }.padding(30).frame(maxWidth: 940, alignment: .leading)
    }
}

/// 监听 Esc：沉浸阅读时按 Esc 退出（PDF 视图拿着焦点时也能收到）
struct EscKey: NSViewRepresentable {
    var action: () -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { DispatchQueue.main.async { context.coordinator.action() }; return nil }
            return e
        }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { context.coordinator.action = action }
    func makeCoordinator() -> Coordinator { Coordinator(action: action) }
    final class Coordinator {
        var action: () -> Void
        var monitor: Any?
        init(action: @escaping () -> Void) { self.action = action }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
