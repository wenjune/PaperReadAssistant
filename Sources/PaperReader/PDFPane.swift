import AppKit
import PaperCore
import PDFKit
import SwiftUI

/// 在 PDF 上拖出一个矩形（框选图表提问时盖在 PDFView 上）
final class RegionOverlay: NSView {
    var onDone: ((CGRect) -> Void)?
    private var start: CGPoint?
    private var rect: CGRect = .zero

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with e: NSEvent) { start = convert(e.locationInWindow, from: nil); rect = .zero }

    override func mouseDragged(with e: NSEvent) {
        guard let s = start else { return }
        let p = convert(e.locationInWindow, from: nil)
        rect = CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        let r = rect
        start = nil
        rect = .zero
        needsDisplay = true
        if r.width > 12, r.height > 12 { onDone?(r) }
    }

    override func draw(_ dirty: NSRect) {
        NSColor.black.withAlphaComponent(0.06).setFill()
        bounds.fill()
        guard rect.width > 0 else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
        rect.fill()
        NSColor.controlAccentColor.setStroke()
        let p = NSBezierPath(rect: rect)
        p.lineWidth = 1.5
        p.stroke()
    }
}

final class ReaderPDFView: PDFView {
    var onAction: ((String, String, Int) -> Void)?
    /// 当前的批注工具（例如 "mark:highlight:yellow"）。选了工具后，松开鼠标时如果选中了文字就直接标注
    var tool: String?

    /// 点到自己的批注时回调批注 id
    var onNoteHit: ((String) -> Void)?
    var isOwnNote: ((PDFAnnotation) -> Bool)?

    // PDFView 在 mouseDown 里自己跟踪拖选，一直到松开鼠标才返回，子类收不到 mouseUp。
    // 所以在 super.mouseDown 返回之后（也就是松开鼠标时）检查有没有选中文字，有就按当前工具标注。
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if tool == nil, event.clickCount == 1, let page = page(for: p, nearest: false) {
            let pt = convert(p, to: page)
            // 翻译标记：点「译」字标签或竖线直接看译文；点在译过的文字上时，没有拖选（只是单击）才看译文，拖选照常选文字
            if let m = page.annotations.compactMap({ $0 as? TransMark }).first(where: { $0.hit(pt) != nil && (isOwnNote?($0) ?? false) }), let id = m.userName {
                if m.hit(pt) == "tag" { showTranslation(String(id.dropFirst(3)), near: m, on: page); return }
                super.mouseDown(with: event)
                if selectionInfo == nil || (currentSelection?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { showTranslation(String(id.dropFirst(3)), near: m, on: page) }
                else if tool == nil { showSelectionBar() }
                return
            }
            if let a = page.annotations.first(where: { !($0 is TransMark) && $0.bounds.insetBy(dx: -1, dy: -2).contains(pt) && (isOwnNote?($0) ?? false) }), let id = a.userName {
                onNoteHit?(id)
                return
            }
        }
        // PDFView 在 mouseDown 里自己跟踪拖选，松开鼠标才返回；返回时 NSApp.currentEvent 就是那次松开
        super.mouseDown(with: event)
        if let t = tool, let s = selectionInfo { onAction?(t, s.text, s.page); return }
        if tool == nil { showSelectionBar() }
    }

    private var zoomMonitor: Any?

    let badges = TransBadges()
    private var badgeTokens: [NSObjectProtocol] = []

    func layoutBadges() {
        if badges.superview !== self { badges.frame = bounds; badges.autoresizingMask = [.width, .height]; addSubview(badges, positioned: .above, relativeTo: nil) }
        badges.frame = bounds
        badges.layout(in: self)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutBadges()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        badgeTokens.forEach { NotificationCenter.default.removeObserver($0) }
        badgeTokens = []
        if window != nil {
            for name in [Notification.Name.PDFViewScaleChanged, .PDFViewPageChanged, .PDFViewDocumentChanged, .PDFViewDisplayModeChanged] {
                badgeTokens.append(NotificationCenter.default.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in self?.layoutBadges() })
            }
            if let clip = (subviews.first { $0 is NSScrollView } as? NSScrollView)?.contentView {
                clip.postsBoundsChangedNotifications = true
                badgeTokens.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in self?.layoutBadges() })
            }
        }
        if let m = zoomMonitor { NSEvent.removeMonitor(m); zoomMonitor = nil }
        guard window != nil else { return }
        // 滚轮事件由里面的滚动视图直接处理，到不了这个类，所以用事件监听：鼠标在原文上、按住 Control 或 Command 滚动时缩放
        zoomMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self, let w = self.window, e.modifierFlags.contains(.control) || e.modifierFlags.contains(.command),
                  e.window == nil || e.window === w else { return e }
            let inWin = e.window == nil ? w.convertPoint(fromScreen: e.locationInWindow) : e.locationInWindow
            guard self.bounds.contains(self.convert(inWin, from: nil)) else { return e }
            let d = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.004 : e.scrollingDeltaY * 0.06
            if d != 0 { self.zoom(by: 1 + max(-0.3, min(0.3, d))) }
            return nil
        }
    }

    /// 缩放原文（30%–600%）；缩放后不再自动适应宽度
    func zoom(by f: CGFloat) {
        autoScales = false
        scaleFactor = min(max(scaleFactor * f, 0.3), 6)
    }

    var lookupTranslation: ((String) -> String?)?
    var onTranslate: ((String, Int, [[Double]], @escaping (String?) -> Void) -> Void)?
    /// 翻译记录（点标记时显示）和对它的操作：note（加入笔记）/ copy / delete
    var transByID: ((String) -> TransNote?)?
    var onTransAction: ((String, TransNote) -> Void)?

    /// 点到原文上的翻译标记：在标记旁边显示原文和译文，可以加入笔记
    func showTranslation(_ id: String, near a: PDFAnnotation, on page: PDFPage) {
        FloatingBar.shared.close()
        guard let w = window, let t = transByID?(id) else { return }
        let r = w.convertToScreen(convert(convert(a.bounds, from: page), to: nil))
        let view = TransPopover(note: t) { [weak self] key in
            FloatingBar.shared.close()
            self?.onTransAction?(key, t)
        }
        FloatingBar.shared.show(view, at: CGPoint(x: r.midX, y: r.minY - 5), below: true, parent: w)
    }

    /// 当前选区每一行的位置（只取第一页），翻译时记下来，原文上据此画标记
    var selectionRects: [[Double]] {
        guard let sel = currentSelection, let first = sel.selectionsByLine().first?.pages.first else { return [] }
        return sel.selectionsByLine().filter { $0.pages.first == first }.map { l in
            let b = l.bounds(for: first)
            return [b.minX, b.minY, b.width, b.height].map { Double($0) }
        }
    }

    /// 选中文字后在选区旁边弹出操作条。
    /// 位置全部用屏幕坐标算：选区每一行换算到屏幕上，面板贴在离鼠标松开处最近的那一行外侧（往下选在下方，往上选在上方）。
    /// 不用 NSPopover：它在多显示器、窗口不在主屏时会把位置算偏。
    func showSelectionBar(autoTranslate: Bool = false) {
        FloatingBar.shared.close()
        guard let w = window, let s = selectionInfo, let sel = currentSelection else { return }
        let visible = w.convertToScreen(convert(bounds, to: nil))
        let rects = sel.selectionsByLine().compactMap { l -> CGRect? in
            guard let pg = l.pages.first else { return nil }
            let r = w.convertToScreen(convert(convert(l.bounds(for: pg), from: pg), to: nil)).intersection(visible)
            return r.isNull || r.height < 1 ? nil : r
        }
        guard let top = rects.max(by: { $0.maxY < $1.maxY }), let bottom = rects.min(by: { $0.minY < $1.minY }) else { return }
        let up = NSApp.currentEvent.flatMap { $0.type == .leftMouseUp && $0.window === w ? w.convertPoint(toScreen: $0.locationInWindow) : nil } ?? NSEvent.mouseLocation
        let below = abs(up.y - bottom.midY) <= abs(up.y - top.midY)
        let line = below ? bottom : top
        let x = min(max(up.x, line.minX), line.maxX)
        let model = SelBarModel()
        model.translation = lookupTranslation?(s.text) ?? ""
        let pdfRects = selectionRects
        let translate: () -> Void = { [weak self] in
            guard !model.busy else { return }
            model.busy = true
            self?.onTranslate?(s.text, s.page, pdfRects) { t in model.busy = false; model.translation = t ?? "翻译失败，请再试一次" }
        }
        let view = SelectionBar(model: model) { [weak self] key in
            if key == "translate" { translate(); return }
            if key == "trnote" {
                FloatingBar.shared.close()
                self?.onTransAction?("note", TransNote(text: s.text, translation: model.translation, page: s.page))
                return
            }
            FloatingBar.shared.close()
            self?.onAction?(key, s.text, s.page)
        }
        FloatingBar.shared.show(view, at: CGPoint(x: x, y: below ? line.minY - 5 : line.maxY + 5), below: below, parent: w)
        if ProcessInfo.processInfo.environment["PAPER_TEST_ANNOT"] != nil {
            FileHandle.standardError.write(Data("BAR up=\(up) line=\(line) below=\(below) panel=\(FloatingBar.shared.frame)\n".utf8))
        }
        if autoTranslate, model.translation.isEmpty { translate() }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if tool != nil { addCursorRect(bounds, cursor: .iBeam) }
    }

    var selectionInfo: (text: String, page: Int)? {
        guard let sel = currentSelection, let s = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines), s.count > 1,
              let page = sel.pages.first, let doc = document else { return nil }
        return (s, doc.index(for: page) + 1)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard selectionInfo != nil else { return menu }
        var items: [NSMenuItem] = []
        func add(_ title: String, _ key: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(fire(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            return item
        }
        let hl = NSMenuItem(title: "高亮", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (name, c) in [("黄色", "yellow"), ("绿色", "green"), ("蓝色", "blue"), ("粉色", "pink"), ("紫色", "purple")] { sub.addItem(add(name, "mark:highlight:\(c)")) }
        hl.submenu = sub
        items += [hl, add("下划线", "mark:underline:blue"), add("删除线", "mark:strike:red"), add("高亮并写批注…", "mark:highlight:yellow:edit"), .separator(),
                  add("追问选中内容", "ask"), add("解释这段话", "explain"), add("翻译", "translate"), add("摘录到笔记", "excerpt"), .separator()]
        for (i, it) in items.enumerated() { menu.insertItem(it, at: i) }
        return menu
    }

    @objc func fire(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String, let s = selectionInfo else { return }
        if key == "translate" { showSelectionBar(autoTranslate: true); return }
        onAction?(key, s.text, s.page)
    }
}

struct PDFKitView: NSViewRepresentable {
    let url: URL
    var target: CiteTarget?
    var regionMode: Bool
    var findText: String
    var findToken: Int
    var onAction: (String, String, Int) -> Void
    var onRegion: (Data, Int) -> Void
    var onEdited: () -> Void
    var onFound: (Int) -> Void
    /// 批注（存在 annotations.json，显示时叠加到页面上）
    var notes: [PDFNote] = []
    var onMark: (PDFNote, Bool) -> Void = { _, _ in }
    var onNoteClick: (String) -> Void = { _ in }
    var tool: String? = nil
    var translationFor: (String) -> String? = { _ in nil }
    var onTranslate: (String, Int, [[Double]], @escaping (String?) -> Void) -> Void = { _, _, _, done in done(nil) }
    /// 翻译记录：有位置的在页面上画标记
    var transNotes: [TransNote] = []
    var onTransAction: (String, TransNote) -> Void = { _, _ in }
    /// 左右对照时用来同步页码
    var syncPage: Int? = nil
    var onPage: (Int) -> Void = { _ in }
    /// 记住阅读位置用的键：重新打开、来回切换时回到上次看到的地方
    var positionKey: String = ""
    /// 当前第几页（从 1 开始）、共几页
    var onPageInfo: (Int, Int) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ReaderPDFView {
        let v = ReaderPDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.backgroundColor = .underPageBackgroundColor
        context.coordinator.view = v
        return v
    }

    func updateNSView(_ v: ReaderPDFView, context: Context) {
        let c = context.coordinator
        c.parent = self
        v.onAction = { [weak c] key, text, page in c?.action(key, text, page) }
        v.onNoteHit = { [weak c] id in c?.parent?.onNoteClick(id) }
        v.lookupTranslation = translationFor
        v.onTranslate = onTranslate
        v.transByID = { [weak c] id in c?.shownTrans.first { $0.id == id } }
        v.onTransAction = onTransAction
        v.isOwnNote = { [weak c] a in c?.added.contains(a) ?? false }
        if v.tool != tool { v.tool = tool; v.window?.invalidateCursorRects(for: v) }
        if c.url != url {
            c.url = url
            // 换论文时先放掉上一份文档，再加载新的
            v.document = nil
            v.document = PDFDocument(url: url)
            c.added = []
            c.renderNotes()
            c.observe()
            c.restorePosition()
            // 界面自检：模拟"选了高亮工具后拖选一段文字再松开"
            if let t = ProcessInfo.processInfo.environment["PAPER_TEST_ANNOT"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak v] in
                    guard let v, let page = v.document?.page(at: 0), let sel = page.selection(for: NSRange(location: 0, length: 60)) else { return }
                    v.setCurrentSelection(sel, animate: false)
                    if t == "zoom" {
                        // 投三次"按住 Control 往上滚"的事件，看缩放比例有没有变
                        NSApp.activate(ignoringOtherApps: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            guard let w = v.window else { return }
                            let before = v.scaleFactor
                            let c = w.convertPoint(toScreen: v.convert(CGPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil))
                            let h = NSScreen.screens.first?.frame.height ?? 0
                            for _ in 0..<3 {
                                guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0, wheel3: 0) else { continue }
                                ev.flags = .maskControl
                                ev.location = CGPoint(x: c.x, y: h - c.y)
                                if let ne = NSEvent(cgEvent: ev) { NSApp.postEvent(ne, atStart: false) }
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { FileHandle.standardError.write(Data("ZOOM before=\(before) after=\(v.scaleFactor)\n".utf8)) }
                        }
                    } else if t == "drag" {
                        // 用真实的事件流程模拟一次往下拖选（事件直接投进窗口的队列，不动系统鼠标）
                        NSApp.activate(ignoringOtherApps: true)
                        if let p2 = v.document?.page(at: 1) { v.go(to: p2) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            guard let w = v.window else { return }
                            let a = v.convert(CGPoint(x: v.bounds.midX - 120, y: v.bounds.midY + 40), to: nil), b = v.convert(CGPoint(x: v.bounds.midX + 120, y: v.bounds.midY - 20), to: nil)
                            func ev(_ t: NSEvent.EventType, _ p: CGPoint) -> NSEvent { NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }
                            w.postEvent(ev(.leftMouseDown, a), atStart: false)
                            for i in 1...8 { let f = CGFloat(i) / 8; w.postEvent(ev(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)), atStart: false) }
                            w.postEvent(ev(.leftMouseUp, b), atStart: false)
                            // 再点一下面板第二行的「翻译」，看面板会不会按结果变大
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { FloatingBar.shared.testClick(CGPoint(x: 120, y: 24)) }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { FileHandle.standardError.write(Data("BAR2 panel=\(FloatingBar.shared.frame)\n".utf8)) }
                        }
                    } else if let s = v.selectionInfo { v.onAction?(t, s.text, s.page) }
                }
            }
            c.lastTarget = nil
            c.matches = []
        }
        if c.shownNotes != notes || c.shownTrans != transNotes { c.shownNotes = notes; c.shownTrans = transNotes; c.renderNotes() }
        if let sp = syncPage, let doc = v.document, let cur = v.currentPage, doc.index(for: cur) != sp, let pg = doc.page(at: sp) { v.go(to: pg) }
        if let t = target, c.lastTarget != t.id { c.lastTarget = t.id; c.jump(t) }
        if regionMode != (c.overlay != nil) { c.setOverlay(regionMode) }
        if c.findToken != findToken { c.findToken = findToken; c.find(findText) }
    }

    final class Coordinator {
        var parent: PDFKitView?
        weak var view: ReaderPDFView?
        var url: URL?
        var lastTarget: UUID?
        var overlay: RegionOverlay?
        var findToken = 0
        var matches: [PDFSelection] = []
        var matchIndex = 0
        var lastFind = ""
        var shownNotes: [PDFNote] = []
        var scrollToken: NSObjectProtocol?
        var saveWork: DispatchWorkItem?
        /// 恢复位置之前不记录（刚加载时会先停在第一页）
        var restoring = false

        /// 回到上次看到的位置（页、页内位置、缩放）
        func restorePosition() {
            guard let v = view, let doc = v.document, let key = parent?.positionKey, !key.isEmpty else { reportPage(); return }
            guard let p = UserDefaults.standard.dictionary(forKey: "pdfpos:" + key), let i = p["page"] as? Int, let page = doc.page(at: min(max(i, 0), doc.pageCount - 1)) else { reportPage(); return }
            restoring = true
            if let s = p["scale"] as? Double, p["auto"] as? Bool == false { v.autoScales = false; v.scaleFactor = CGFloat(s) }
            let pt = CGPoint(x: p["x"] as? Double ?? 0, y: p["y"] as? Double ?? Double(page.bounds(for: .cropBox).maxY))
            // 等视图有了尺寸再跳，否则会被系统的初始布局拉回第一页
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak v] in
                v?.go(to: PDFDestination(page: page, at: pt))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    if let v, v.currentPage != page { v.go(to: PDFDestination(page: page, at: pt)) }
                    self?.restoring = false
                    self?.reportPage()
                }
            }
        }

        func savePosition() {
            guard !restoring, let v = view, let doc = v.document, let key = parent?.positionKey, !key.isEmpty, let dest = v.currentDestination, let page = dest.page else { return }
            UserDefaults.standard.set(["page": doc.index(for: page), "x": Double(dest.point.x), "y": Double(dest.point.y), "scale": Double(v.scaleFactor), "auto": v.autoScales], forKey: "pdfpos:" + key)
        }

        func reportPage() {
            guard let v = view, let doc = v.document else { return }
            parent?.onPageInfo((v.currentPage.map { doc.index(for: $0) } ?? 0) + 1, doc.pageCount)
        }
        var shownTrans: [TransNote] = []
        var added: [PDFAnnotation] = []
        var token: NSObjectProtocol?
        var pageToken: NSObjectProtocol?

        static func color(_ name: String) -> NSColor {
            switch name {
            case "green": return .systemGreen
            case "blue": return .systemBlue
            case "pink": return .systemPink
            case "purple": return .systemPurple
            case "red": return .systemRed
            default: return .systemYellow
            }
        }

        /// 把批注画到页面上：先拿掉上次画的，再按 annotations.json 重画。不写回 PDF 文件
        func renderNotes() {
            guard let v = view, let doc = v.document else { return }
            for a in added { a.page?.removeAnnotation(a) }
            added = []
            for n in shownNotes {
                guard let page = doc.page(at: n.page - 1) else { continue }
                for r in n.rects where r.count == 4 {
                    let type: PDFAnnotationSubtype = n.kind == "underline" ? .underline : n.kind == "strike" ? .strikeOut : .highlight
                    let a = PDFAnnotation(bounds: CGRect(x: r[0], y: r[1], width: r[2], height: r[3]), forType: type, withProperties: nil)
                    a.color = Self.color(n.color).withAlphaComponent(n.kind == "highlight" ? 0.45 : 0.9)
                    a.userName = n.id
                    page.addAnnotation(a)
                    added.append(a)
                }
            }
            // 翻译过的文字：浅色底标出每一行，左边一条竖线，竖线顶端挂一个「译」字标签；点任何一处都能再看译文
            for t in shownTrans {
                guard let page = doc.page(at: t.page - 1) else { continue }
                let lines = (t.rects ?? []).filter { $0.count == 4 }.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
                guard !lines.isEmpty else { continue }
                let mark = TransMark(lines: lines)
                mark.userName = "tr:" + t.id
                page.addAnnotation(mark)
                added.append(mark)
            }
            v.badges.reload(v)
            v.layoutBadges()
        }

        /// 点到批注时打开它的编辑
        func observe() {
            guard token == nil, let v = view else { return }
            pageToken = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: v, queue: .main) { [weak self] _ in
                guard let self, let v = self.view, let doc = v.document, let cur = v.currentPage else { return }
                self.parent?.onPage(doc.index(for: cur))
                self.reportPage()
            }
            // 滚动时（停下 0.4 秒后）记下位置
            if let clip = v.documentView?.enclosingScrollView?.contentView ?? (v.subviews.first as? NSScrollView)?.contentView {
                clip.postsBoundsChangedNotifications = true
                scrollToken = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                    self?.saveWork?.cancel()
                    let w = DispatchWorkItem { self?.savePosition() }
                    self?.saveWork = w
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
                }
            }
            token = NotificationCenter.default.addObserver(forName: .PDFViewAnnotationHit, object: v, queue: .main) { [weak self] note in
                guard let a = note.userInfo?["PDFAnnotationHit"] as? PDFAnnotation, let id = a.userName, !id.hasPrefix("tr:"), self?.added.contains(a) == true else { return }
                self?.parent?.onNoteClick(id)
            }
        }

        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
            if let scrollToken { NotificationCenter.default.removeObserver(scrollToken) }
        }

        func jump(_ t: CiteTarget) {
            guard let v = view, let doc = v.document, let page = doc.page(at: min(max(t.page, 1), doc.pageCount) - 1) else { return }
            if let r = t.range, let sel = page.selection(for: r) {
                sel.color = NSColor.systemYellow.withAlphaComponent(0.6)
                // 引句本身用深色，所在的句子和前后各一句用浅色一起标出来，方便看上下文
                var hl = [sel]
                if let text = page.string as NSString? {
                    let ctx = Self.contextRange(r, in: text)
                    if ctx != r, let c = page.selection(for: ctx) { c.color = NSColor.systemYellow.withAlphaComponent(0.22); hl.insert(c, at: 0) }
                }
                v.highlightedSelections = hl
                v.go(to: sel)
                // 让高亮的句子落在视野中间而不是贴着顶边
                let b = sel.bounds(for: page)
                v.go(to: CGRect(x: b.minX, y: b.minY - 140, width: b.width, height: b.height + 280), on: page)
            } else {
                v.highlightedSelections = nil
                v.go(to: page)
            }
        }

        /// 把引句的范围扩到它所在的句子，再向前、向后各带一句（每边最多 320 个字符）
        static func contextRange(_ r: NSRange, in s: NSString) -> NSRange {
            let stops: Set<unichar> = Set(".。！？!?；;".utf16)
            func isStop(_ i: Int) -> Bool {
                let c = s.character(at: i)
                guard stops.contains(c) else { return false }
                if c == 46, i + 1 < s.length { let n = s.character(at: i + 1); return n == 32 || n == 10 || n == 13 }   // 小数点、缩写里的点不算
                return true
            }
            var a = r.location, b = min(r.location + r.length, s.length), seen = 0
            while a > 0, r.location - a < 320 { if isStop(a - 1), a < r.location { seen += 1; if seen == 2 { break } }; a -= 1 }
            seen = 0
            while b < s.length, b - (r.location + r.length) < 320 { b += 1; if isStop(b - 1) { seen += 1; if seen == 2 { break } } }
            while a < r.location, let u = UnicodeScalar(s.character(at: a)), CharacterSet.whitespacesAndNewlines.contains(u) { a += 1 }
            return NSRange(location: a, length: max(b - a, r.length))
        }

        func setOverlay(_ on: Bool) {
            guard let v = view else { return }
            overlay?.removeFromSuperview()
            overlay = nil
            guard on else { return }
            let o = RegionOverlay(frame: v.bounds)
            o.autoresizingMask = [.width, .height]
            o.onDone = { [weak self] rect in self?.capture(rect) }
            v.addSubview(o)
            overlay = o
        }

        func capture(_ rect: CGRect) {
            guard let v = view, let o = overlay, let doc = v.document else { return }
            let inView = v.convert(rect, from: o)
            guard let page = v.page(for: CGPoint(x: inView.midX, y: inView.midY), nearest: true) else { return }
            let pr = v.convert(inView, to: page)
            guard let png = PDFText.regionPNG(page, rect: pr) else { return }
            parent?.onRegion(png, doc.index(for: page) + 1)
        }

        func action(_ key: String, _ text: String, _ page: Int) {
            if key.hasPrefix("mark:"), let v = view, let sel = v.currentSelection, let doc = v.document {
                let parts = key.split(separator: ":").map(String.init)
                let lines = sel.selectionsByLine()
                guard let first = lines.first?.pages.first else { return }
                let rects = lines.filter { $0.pages.first == first }.map { l -> [Double] in
                    let b = l.bounds(for: first)
                    return [b.minX, b.minY, b.width, b.height].map { Double($0) }
                }
                let n = PDFNote(kind: parts[safe: 1] ?? "highlight", color: parts[safe: 2] ?? "yellow", page: doc.index(for: first) + 1, rects: rects, text: text)
                v.clearSelection()
                parent?.onMark(n, parts.count > 3)
                return
            }
            if key == "copy" { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string); return }
            parent?.onAction(key, text, page)
        }

        func find(_ text: String) {
            guard let v = view, let doc = v.document else { return }
            let q = text.trimmingCharacters(in: .whitespaces)
            if q.isEmpty { matches = []; v.highlightedSelections = nil; parent?.onFound(0); return }
            if q != lastFind {
                lastFind = q
                matches = doc.findString(q, withOptions: [.caseInsensitive])
                matchIndex = 0
            } else if !matches.isEmpty {
                matchIndex = (matchIndex + 1) % matches.count
            }
            parent?.onFound(matches.count)
            guard !matches.isEmpty else { return }
            let sel = matches[matchIndex]
            sel.color = NSColor.systemYellow.withAlphaComponent(0.6)
            v.highlightedSelections = [sel]
            v.go(to: sel)
        }
    }
}

/// 右侧的原文面板：PDF 阅读、查找、框选图表提问。PDF 不在本地时自动取回。
struct PDFPane: View {
    @EnvironmentObject var state: AppState
    @State private var find = ""
    @State private var findToken = 0
    @State private var found = -1
    @State private var region: (data: Data, page: Int)?
    @State private var question = ""
    @State private var showNotes = ProcessInfo.processInfo.environment["PAPER_TEST_DRAWER"] != nil
    /// 批注工具：nil 是普通选择
    @State private var tool: String?
    /// 0 原文，1 译文
    @State private var viewMode = 0
    /// 当前第几页、共几页
    @State private var pageInfo = (0, 0)
    @State private var editing: String?

    var findField: some View {
        HStack(spacing: 6) {
            TextField("在原文中查找", text: $find).textFieldStyle(.roundedBorder).frame(minWidth: 90, maxWidth: 150).onSubmit { findToken += 1 }
            if found >= 0, !find.isEmpty { Text(found == 0 ? "没有找到" : "\(found) 处").font(.caption).foregroundStyle(.secondary).fixedSize() }
        }
    }

    func hasTranslated(_ pid: String) -> Bool { FileManager.default.fileExists(atPath: state.store.translatedPDFURL(pid).path) }

    /// 全文翻译：没翻译过时是"翻译全文"按钮；翻译过之后是 原文 | 译文 | 对照 三个切换
    @ViewBuilder var pdfTools: some View {
        if let pid = state.currentID {
            let translating = state.engine.activeRun(pid, "trpdf") != nil
            if hasTranslated(pid) {
                Picker("", selection: $viewMode) { Text("原文").tag(0); Text("译文").tag(1) }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("在原文和译文之间切换。右键可以重新翻译、换成别的译文或删除译文")
                    .contextMenu { TranslationMenu(ids: [pid]) }
            } else {
                Button { if state.needModel() { state.engine.translatePDF(pid) } } label: { Label("翻译全文", systemImage: "translate") }
                    .disabled(translating).help("用读论文的模型逐页翻译，默认英译中；插图和公式保留，译文重新排版。扫描件会先自动识别文字")
            }
        }
    }

    /// 一个 PDF 视图。译文上可以做和原文一样的操作（高亮、批注、追问、翻译、框选提问）；译文上的批注单独记，切回原文时不会错位
    func pdfView(_ pid: String, _ d: PaperDetail, translated: Bool) -> some View {
        PDFKitView(url: translated ? state.store.translatedPDFURL(pid) : state.store.pdfURL(pid), target: translated ? nil : state.citeTarget,
                   regionMode: state.regionMode, findText: find, findToken: findToken,
                   onAction: handle, onRegion: { data, page in region = (data, page); question = ""; state.regionMode = false },
                   onEdited: { state.store.updateMeta(pid) { $0.pdfEdited = true } }, onFound: { found = $0 },
                   notes: d.notesList.filter { ($0.layer == "tr") == translated && $0.canLocate(in: d.sourceTime) },
                   onMark: { n, edit in var n = n; n.layer = translated ? "tr" : nil; state.engine.addNote(pid, n); if edit { editing = n.id; showNotes = true } },
                   onNoteClick: { id in editing = id; showNotes = true }, tool: tool,
                   translationFor: { state.engine.savedTranslation(pid, $0) },
                   onTranslate: { text, page, rects, done in state.engine.translateSnippet(pid, text: text, page: page, rects: rects, layer: translated ? "tr" : nil) { done($0) } },
                   transNotes: d.translations.filter { ($0.layer == "tr") == translated && $0.rects != nil },
                   onTransAction: { key, t in transAction(pid, key, t) },
                   positionKey: pid + (translated ? ":tr" : ""),
                   onPageInfo: { cur, total in if pageInfo != (cur, total) { pageInfo = (cur, total) } })
            .id(pid + (translated ? ":tr" : "") + ":\(state.engine.pdfVersion)")
            // 右下角：当前第几页 / 共几页
            .overlay(alignment: .bottomTrailing) {
                if pageInfo.1 > 0 {
                    Text("\(pageInfo.0) / \(pageInfo.1) 页").font(.caption.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
                        .padding(12).allowsHitTesting(false)
                }
            }
    }

    var toolButtons: some View {
        HStack(spacing: 6) {
            pdfTools
            Toggle(isOn: $showNotes) { Label("\(state.detail?.notesList.count ?? 0)", systemImage: "list.bullet.rectangle") }
                .toggleStyle(.button).help("批注列表：写批注内容、让 AI 总结、存入笔记")
            Toggle(isOn: $state.regionMode) { Image(systemName: "rectangle.dashed") }.toggleStyle(.button)
                .help("框选提问：在页面上拖出一块区域（图、表、公式），让模型讲解")
            // 显示、收起原文和进入沉浸阅读都在窗口顶部的工具栏；沉浸阅读时工具栏隐藏，这里放一个退出按钮
            if state.immersive {
                Button { state.immersive = false } label: { Label("退出沉浸", systemImage: "arrow.down.right.and.arrow.up.left") }
                    .help("退出沉浸阅读（Esc）")
            }
        }.fixedSize()
    }

    var body: some View {
        VStack(spacing: 0) {
            // 原文栏宽时一行放下；窄时批注工具换到第二行，什么都不会被挤出去
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { findField; Spacer(minLength: 4); AnnotTools(tool: $tool); toolButtons }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) { findField; Spacer(minLength: 4); toolButtons }
                    AnnotTools(tool: $tool)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            if let pid = state.currentID, let run = state.engine.activeRun(pid, "trpdf") ?? state.engine.activeRun(pid, "ocrpdf") {
                HStack(spacing: 8) {
                    ProgressView(value: Double(run.done), total: Double(max(run.total, 1))).frame(width: 110)
                    Text("\(run.title) \(run.done)/\(run.total) 页").font(.caption)
                    Spacer()
                    Button("停止") { run.cancel() }.controlSize(.small)
                }.padding(.horizontal, 10).padding(.vertical, 4).background(Color.accentColor.opacity(0.08))
            }
            if tool != nil {
                HStack(spacing: 6) {
                    Image(systemName: "highlighter")
                    Text(tool?.hasSuffix(":edit") == true ? "拖选文字即可高亮，松开后在下方写批注" : "拖选文字即可标注，可以连续标").font(.caption)
                    Spacer()
                    Button("完成（Esc）") { tool = nil }.controlSize(.small)
                }.padding(.horizontal, 10).padding(.vertical, 4).background(Color.accentColor.opacity(0.12))
            }
            content
        }
        .sheet(isPresented: Binding(get: { region != nil }, set: { if !$0 { region = nil } })) { regionSheet }
        .onExitCommand { if tool != nil { tool = nil } else if state.immersive { state.immersive = false } }
    }

    @ViewBuilder var content: some View {
        if let pid = state.currentID, let d = state.detail {
            if !d.isPDF {
                hint("这篇论文导入的是文本文件，没有 PDF 可以显示。", icon: "doc.plaintext")
            } else if state.pdfSuspended {
                hint("为了节省内存，原文已暂时卸载，回到窗口后自动恢复。", icon: "moon.zzz")
            } else if state.store.hasPDF(pid) {
pdfView(pid, d, translated: viewMode == 1 && hasTranslated(pid))
                if showNotes { NotesDrawer(pid: pid, notes: d.notesList, editing: $editing) }
            } else if let run = state.engine.activeRun(pid, "pdf") {
                RunStatusView(run: run, title: "正在取回 PDF…")
            } else {
                EmptyState(icon: d.pdfState == "archived" ? "icloud.and.arrow.down" : "arrow.down.doc",
                           title: d.pdfState == "archived" ? "PDF 在云端" : d.pdfState == "released" ? "PDF 已从本地释放" : "本地没有 PDF",
                           detail: d.pdfState == "archived" ? "为了节省本地空间，这篇论文的 PDF 归档到了云端。取回后就能看原文、批注和翻译。" : "取回后就能看原文、批注和翻译。",
                           action: ("取回 PDF", "arrow.down.circle.fill", { state.ensurePDFForViewing() }))
            }
        } else { Spacer() }
    }

    func hint(_ s: String, icon: String) -> some View {
        EmptyState(icon: icon, title: s, detail: "", action: nil)
    }

    /// 翻译记录的操作：加入笔记、复制译文、删除标记
    func transAction(_ pid: String, _ key: String, _ t: TransNote) {
        switch key {
        case "note":
            state.flushNotes()
            state.engine.appendToNotes(pid, "> " + t.text.replacingOccurrences(of: "\n", with: "\n> ") + "【P\(t.page)】\n\n译文：" + t.translation)
            state.show("已加入笔记")
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(t.translation, forType: .string)
            state.show("已复制译文")
        case "delete": state.engine.deleteTranslation(pid, t.id)
        default: break
        }
    }

    func handle(_ key: String, _ text: String, _ page: Int) {
        switch key {
        case "ask": state.ask(text)
        case "explain": state.quote = text; if state.tab != "read" { state.setTab("read") }; state.send("用通俗的话解释这段内容（原文第 \(page) 页），并说明它在论文里的作用。")
        case "translate": break   // 翻译在原文选中的位置显示（见 ReaderPDFView.showSelectionBar）
        case "excerpt": state.excerpt(text, page: page)
        default: break
        }
    }

    var regionSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("讲解框选的区域（第 \(region?.page ?? 0) 页）").font(.headline)
            if let d = region?.data, let img = NSImage(data: d) {
                Image(nsImage: img).resizable().scaledToFit().frame(maxWidth: 520, maxHeight: 300)
                    .border(Color.secondary.opacity(0.3))
            }
            TextField("想问什么？留空则完整讲解这张图、表或公式", text: $question, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
            Text(state.config.visionNote.isEmpty ? "需要支持图像输入的模型" : state.config.visionNote).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { region = nil }.keyboardShortcut(.cancelAction)
                Button("讲解") {
                    if let r = region { state.askRegion(image: r.data, page: r.page, question: question) }
                    region = nil
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(minWidth: 460, idealWidth: 560, maxWidth: .infinity)
    }
}

/// 显示一个进行中任务的状态和日志
/// 空状态：图标、标题、说明和一个主要按钮，整体在区域中间略偏上，按钮紧跟在说明下面
struct EmptyState: View {
    var icon: String
    var title: String
    var detail: String
    var action: (String, String, () -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 40, weight: .light)).foregroundStyle(.secondary)
                    .frame(width: 76, height: 76).background(Color.primary.opacity(0.05), in: Circle())
                Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                if !detail.isEmpty {
                    Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 320)
                }
                if let action {
                    Button(action: action.2) { Label(action.0, systemImage: action.1).padding(.horizontal, 6) }
                        .buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 6)
                }
            }.padding(24)
            Spacer(minLength: 0)
            Spacer(minLength: 0)   // 两份下方留白：整体略偏上，视线更自然
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RunStatusView: View {
    @ObservedObject var run: LiveRun
    var title: String

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(title).font(.title3.weight(.semibold))
                if let last = run.log.last { Text(last).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: 320) }
                Button("取消") { run.cancel() }.controlSize(.large).padding(.top, 4)
            }.padding(24)
            Spacer(minLength: 0)
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


/// 批注列表：写批注内容、让 AI 总结、跳到原文、存入笔记、删除
struct NotesDrawer: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var notes: [PDFNote]
    @Binding var editing: String?
    @State private var mode = 0
    @AppStorage("notesDrawerHeight") private var height = 260.0
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 0) {
            // 上沿可以拖动调整高度
            Rectangle().fill(Color.primary.opacity(0.001)).frame(height: 9)
                .overlay(Capsule().fill(Color.primary.opacity(0.22)).frame(width: 36, height: 4))
                .overlay(alignment: .top) { Divider() }
                .gesture(DragGesture().onChanged { g in
                    if dragStart == nil { dragStart = height }
                    height = min(max((dragStart ?? height) - g.translation.height, 120), 640)
                }.onEnded { _ in dragStart = nil })
                .help("拖动调整高度")
            HStack {
                Picker("", selection: $mode) { Text("批注 \(notes.count)").tag(0); Text("翻译 \(state.detail?.translations.count ?? 0)").tag(1) }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                Text("选中文字后右键标注").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("把批注整理进笔记…") {
                    state.setTab("notes")
                    state.send("把我的批注按主题整理成读书笔记，并和现有笔记合在一起。", thread: state.engine.thread(pid, kind: "notes").id, display: "把批注整理进笔记")
                }.controlSize(.small).disabled(notes.isEmpty).help("在笔记的对话里整理，结果先给你看，由你决定替换、加入还是放弃")
            }.padding(.horizontal, 10).padding(.vertical, 6)
            if mode == 1 {
                let items = state.detail?.translations ?? []
                if items.isEmpty {
                    Text("还没有翻译笔记。在原文里选中文字，点「翻译」，译过的句子会记在这里；再次选中同一句时直接显示译文。").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60).padding(.horizontal, 10)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(items.reversed()) { t in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text("第 \(t.page) 页").font(.caption2).foregroundStyle(.secondary)
                                        Spacer()
                                        Button { state.jump(CiteTarget(page: t.page, range: nil, found: false)) } label: { Image(systemName: "arrow.right.doc.on.clipboard") }.help("跳到原文")
                                        Button { state.excerpt(t.text + "\n\n译文：" + t.translation, page: t.page) } label: { Image(systemName: "note.text.badge.plus") }.help("存入笔记")
                                        Button(role: .destructive) { state.engine.deleteTranslation(pid, t.id) } label: { Image(systemName: "trash") }.help("删除")
                                    }.buttonStyle(.borderless).font(.caption)
                                    Text(t.text).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                    Text(t.translation).font(.caption).textSelection(.enabled)
                                }.padding(8).background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }.padding(10)
                    }
                }
            } else if notes.isEmpty {
                Text("还没有批注。在原文里选中一段文字，右键选择高亮、下划线或删除线。").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(notes) { n in NoteCard(pid: pid, note: n, focused: editing == n.id).id(n.id) }
                        }.padding(10)
                    }
                    .onChange(of: editing) { _, id in if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } } }
                    .onAppear { if let id = editing { proxy.scrollTo(id, anchor: .center) } }
                }
            }
        }
        .frame(height: height)
        .background(.bar)
    }
}

struct NoteCard: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var note: PDFNote
    var focused: Bool
    @State private var draft = ""
    @FocusState private var editingText: Bool

    var body: some View {
        let running = state.engine.activeRun(pid, "note:\(note.id)") != nil
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(Color(nsColor: PDFKitView.Coordinator.color(note.color))).frame(width: 4)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("第 \(note.page) 页 · " + (["highlight": "高亮", "underline": "下划线", "strike": "删除线"][note.kind] ?? note.kind) + (note.layer == "tr" ? " · 译文" : "")).font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button { state.jump(CiteTarget(page: note.page, range: nil, found: false)) } label: { Image(systemName: "arrow.right.doc.on.clipboard") }.help("跳到原文")
                        .disabled(!note.canLocate(in: state.detail?.sourceTime))
                    if !note.canLocate(in: state.detail?.sourceTime) { Text("旧版原文").font(.caption2).foregroundStyle(.secondary) }
                    Button { state.excerpt(note.text + (note.note.isEmpty ? "" : "\n\n批注：" + note.note), page: note.page) } label: { Image(systemName: "note.text.badge.plus") }.help("存入笔记")
                    Button { state.engine.summarizeNote(pid, note.id) } label: { if running { ProgressView().controlSize(.mini) } else { Image(systemName: "sparkles") } }.help("让 AI 总结这段").disabled(running)
                    Button(role: .destructive) { state.engine.deleteNote(pid, note.id) } label: { Image(systemName: "trash") }.help("删除批注")
                }.buttonStyle(.borderless).font(.caption)
                Text(note.text).font(.caption).lineLimit(3).foregroundStyle(.primary.opacity(0.85))
                TextField("写批注…（回车保存）", text: $draft, axis: .vertical).font(.caption).lineLimit(1...4).textFieldStyle(.roundedBorder)
                    .focused($editingText)
                    .onSubmit { save() }
                    .onChange(of: editingText) { _, f in if !f { save() } }
                if !note.summary.isEmpty {
                    Text("AI：" + note.summary.replacingOccurrences(of: #"【[^】]*】"#, with: "", options: .regularExpression)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(focused ? 0.07 : 0.03), in: RoundedRectangle(cornerRadius: 8))
        .onAppear { draft = note.note; if focused { editingText = true } }
        .onChange(of: note.note) { _, v in if !editingText { draft = v } }
    }

    func save() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if t != note.note { state.engine.updateNote(pid, note.id) { $0.note = t } }
    }
}


/// 批注工具栏：点一个工具，然后在原文上选中文字，松开鼠标就标注好；再点一次工具回到普通选择
struct AnnotTools: View {
    @Binding var tool: String?
    static let colors: [(String, Color)] = [("yellow", .yellow), ("green", .green), ("blue", .blue), ("pink", .pink), ("purple", .purple)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.colors, id: \.0) { name, c in
                let key = "mark:highlight:\(name)"
                Button { tool = tool == key ? nil : key } label: {
                    Circle().fill(c.opacity(0.85)).frame(width: 13, height: 13)
                        .overlay(Circle().strokeBorder(tool == key ? Color.primary : .clear, lineWidth: 2))
                        .padding(3)
                }.buttonStyle(.plain).help("高亮（\(name)）：选中后在原文上选文字")
            }
            Divider().frame(height: 14).padding(.horizontal, 2)
            toolButton("mark:underline:blue", "underline", "下划线")
            toolButton("mark:strike:red", "strikethrough", "删除线")
            toolButton("mark:highlight:yellow:edit", "text.bubble", "高亮并写批注")
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .background(tool == nil ? Color.clear : Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }

    func toolButton(_ key: String, _ icon: String, _ help: String) -> some View {
        Button { tool = tool == key ? nil : key } label: {
            Image(systemName: icon).frame(width: 20, height: 18)
                .foregroundStyle(tool == key ? Color.white : Color.primary)
                .background(tool == key ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 4))
        }.buttonStyle(.plain).help(help + "：选中后在原文上选文字")
    }
}


/// 翻译标记：每一行淡淡的底色、左边一条竖线。竖线顶端的翻译标签不画在页面上（页面上的小图形会被按低分辨率缓存、放大后发糊），
/// 而是由 `TransBadges` 在界面层按屏幕分辨率画，大小固定、始终清晰
final class TransMark: PDFAnnotation {
    static let ink = NSColor(srgbRed: 0.27, green: 0.35, blue: 0.86, alpha: 1)
    let lines: [CGRect]
    let barX: CGFloat
    let top: CGFloat, bottom: CGFloat
    static let tagW: CGFloat = 13, tagH: CGFloat = 10

    init(lines: [CGRect]) {
        self.lines = lines
        let minX = lines.map(\.minX).min() ?? 0
        barX = minX - 3.5
        top = lines.map(\.maxY).max() ?? 0
        bottom = lines.map(\.minY).min() ?? 0
        let union = lines.reduce(lines[0]) { $0.union($1) }
        let b = CGRect(x: barX - Self.tagW - 2, y: bottom - 1, width: union.maxX - (barX - Self.tagW - 2) + 1, height: top - bottom + 2)
        super.init(bounds: b, forType: .square, withProperties: nil)
        color = .clear
        let nb = PDFBorder(); nb.lineWidth = 0; border = nb
    }

    required init?(coder: NSCoder) { nil }

    /// 点到哪里："tag"（标签或竖线）、"line"（译过的文字）或不在标记上
    func hit(_ pt: CGPoint) -> String? {
        if pt.x <= barX + 1.5, pt.x >= barX - 2.5, pt.y >= bottom - 1, pt.y <= top + 1 { return "tag" }
        return lines.contains { $0.insetBy(dx: -1, dy: -1).contains(pt) } ? "line" : nil
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        // 每一行的底色
        Self.ink.withAlphaComponent(0.10).setFill()
        for r in lines { NSBezierPath(roundedRect: r.insetBy(dx: -1, dy: -0.5), xRadius: 1.5, yRadius: 1.5).fill() }
        // 左边的竖线
        Self.ink.setFill()
        NSBezierPath(roundedRect: CGRect(x: barX - 1, y: bottom - 0.5, width: 2, height: top - bottom + 1), xRadius: 1, yRadius: 1).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// 点原文上的翻译标记后显示：原文、译文，以及加入笔记、复制、删除标记
struct TransPopover: View {
    var note: TransNote
    var act: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(note.text).font(.caption).foregroundStyle(.secondary).lineLimit(6).textSelection(.enabled)
            Divider()
            Text(note.translation).font(.callout).textSelection(.enabled).lineLimit(16).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("加入笔记") { act("note") }
                Button("复制译文") { act("copy") }
                Spacer()
                Button("删除标记") { act("delete") }.foregroundStyle(.red)
            }.controlSize(.small)
        }
        .frame(width: 340, alignment: .leading)
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.15)))
        .padding(6)
    }
}

/// 原文上方透明的一层，放翻译标签：跟着页面滚动、缩放移动位置，但始终按屏幕分辨率绘制（矢量图标，不会糊）
final class TransBadges: NSView {
    final class Badge: NSView {
        var onClick: () -> Void = {}
        override var isFlipped: Bool { true }
        override func draw(_ dirty: NSRect) {
            let r = bounds.insetBy(dx: 0.5, dy: 0.5)
            TransMark.ink.setFill()
            NSBezierPath(roundedRect: r, xRadius: 3.5, yRadius: 3.5).fill()
            // 系统的"翻译"矢量图标，白色
            let cfg = NSImage.SymbolConfiguration(pointSize: r.height * 0.62, weight: .semibold).applying(.init(paletteColors: [.white]))
            if let img = NSImage(systemSymbolName: "translate", accessibilityDescription: "译文")?.withSymbolConfiguration(cfg) {
                let s = img.size
                img.draw(in: CGRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
            }
        }
        override func mouseDown(with event: NSEvent) { onClick() }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override var isFlipped: Bool { false }
    /// 只有标签本身接收点击，其余地方让给下面的原文
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        return subviews.first { !$0.isHidden && $0.frame.contains(p) }
    }

    /// 页面上的翻译标记（重画标记时更新，滚动时不用再逐页去找）
    var marks: [(PDFPage, TransMark)] = []

    func reload(_ pdf: ReaderPDFView) {
        marks = (pdf.document.map { doc in (0..<doc.pageCount).compactMap { doc.page(at: $0) } } ?? []).flatMap { page in
            page.annotations.compactMap { $0 as? TransMark }.map { (page, $0) }
        }
    }

    /// 按当前的滚动和缩放重新摆放标签
    func layout(in pdf: ReaderPDFView) {
        while subviews.count < marks.count { addSubview(Badge()) }
        let visible = bounds
        for (i, v) in subviews.enumerated() {
            guard let b = v as? Badge, i < marks.count else { v.isHidden = true; continue }
            let (page, m) = marks[i]
            let anchor = convert(pdf.convert(CGPoint(x: m.barX, y: m.top), from: page), from: pdf)
            let w: CGFloat = 20, h: CGFloat = 16
            b.frame = CGRect(x: anchor.x - w - 3, y: anchor.y - h + 1, width: w, height: h)
            b.isHidden = !visible.intersects(b.frame)
            b.toolTip = "看译文"
            b.onClick = { [weak pdf] in if let id = m.userName { pdf?.showTranslation(String(id.dropFirst(3)), near: m, on: page) } }
            b.needsDisplay = true
        }
        if ProcessInfo.processInfo.environment["PAPER_TEST_BADGES"] != nil {
            FileHandle.standardError.write(Data("BADGES marks=\(marks.count) frames=\(subviews.prefix(marks.count).map { "\($0.frame) hidden=\($0.isHidden)" }) bounds=\(bounds) super=\(String(describing: superview))\n".utf8))
        }
    }
}

final class SelBarModel: ObservableObject {
    @Published var translation = ""
    @Published var busy = false
}

/// 选中文字后弹出的操作条：高亮颜色、下划线、删除线、写批注，以及追问、解释、翻译、摘录、复制；翻译结果直接显示在下面
struct SelectionBar: View {
    @ObservedObject var model: SelBarModel
    var act: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach(AnnotTools.colors, id: \.0) { name, c in
                    Button { act("mark:highlight:\(name)") } label: { Circle().fill(c.opacity(0.85)).frame(width: 16, height: 16).padding(2) }
                        .buttonStyle(.plain).help("高亮")
                }
                Divider().frame(height: 16)
                icon("underline", "下划线", "mark:underline:blue")
                icon("strikethrough", "删除线", "mark:strike:red")
                icon("text.bubble", "高亮并写批注", "mark:highlight:yellow:edit")
            }
            HStack(spacing: 4) {
                text("追问", "ask"); text("解释", "explain"); text(model.translation.isEmpty ? "翻译" : "重新翻译", "translate"); text("摘录", "excerpt"); text("复制", "copy")
            }
            if model.busy { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("翻译中…").font(.caption).foregroundStyle(.secondary) } }
            if !model.translation.isEmpty {
                Divider()
                Text(model.translation).font(.callout).textSelection(.enabled).lineLimit(16)
                    .frame(width: 340, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                if !model.busy {
                    HStack(spacing: 6) {
                        Button("加入笔记") { act("trnote") }.controlSize(.small)
                        Text("原文上已加标记，以后点标记就能再看").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.15)))
        .padding(6)
        .onChange(of: model.translation) { _, _ in DispatchQueue.main.async { FloatingBar.shared.refit() } }
        .onChange(of: model.busy) { _, _ in DispatchQueue.main.async { FloatingBar.shared.refit() } }
    }

    func icon(_ name: String, _ help: String, _ key: String) -> some View {
        Button { act(key) } label: { Image(systemName: name).frame(width: 22, height: 20) }.buttonStyle(.borderless).help(help)
    }

    func text(_ title: String, _ key: String) -> some View {
        Button(title) { act(key) }.controlSize(.small)
    }
}

final class FirstMouseHost<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 贴着选区的浮动面板：位置用屏幕坐标直接指定；点别处、滚动、按键或切到别的 App 时自动收起
@MainActor final class FloatingBar {
    static let shared = FloatingBar()
    private var panel: NSPanel?
    private var monitor: Any?
    private var observer: NSObjectProtocol?
    private var anchor = CGPoint.zero
    private var below = true

    var frame: CGRect { panel?.frame ?? .zero }

    func show<V: View>(_ view: V, at point: CGPoint, below: Bool, parent: NSWindow) {
        close()
        let host = FirstMouseHost(rootView: view)
        let p = NSPanel(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.contentView = host
        panel = p
        anchor = point
        self.below = below
        place()
        parent.addChildWindow(p, ordered: .above)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] e in
            if e.window !== self?.panel { self?.close() }
            return e
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
    }

    /// 面板放在锚点的下方（或上方），水平居中；超出屏幕时挪回来，下方放不下就换到上方
    private func place() {
        guard let p = panel, let host = p.contentView else { return }
        let size = host.fittingSize
        let screen = (NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        var y = below ? anchor.y - size.height : anchor.y
        if below, y < screen.minY + 4 { y = anchor.y + 28 }
        if !below, y + size.height > screen.maxY - 4 { y = anchor.y - size.height - 28 }
        let x = min(max(anchor.x - size.width / 2, screen.minX + 4), screen.maxX - size.width - 4)
        p.setFrame(CGRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    /// 自检用：往面板里投一次点击，确认按钮在不激活的浮动面板里也点得动
    func testClick(_ pt: CGPoint) {
        guard let p = panel else { return }
        func ev(_ t: NSEvent.EventType) -> NSEvent { NSEvent.mouseEvent(with: t, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: p.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }
        p.postEvent(ev(.leftMouseDown), atStart: false)
        p.postEvent(ev(.leftMouseUp), atStart: false)
    }

    /// 内容变了（例如出了翻译结果）之后按新的大小重新摆放
    func refit() { place() }

    func close() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        if let p = panel { p.parent?.removeChildWindow(p); p.orderOut(nil) }
        panel = nil
    }
}
