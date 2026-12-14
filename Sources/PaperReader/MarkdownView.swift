import AppKit
import PaperCore
import SwiftUI

/// 点击引文标签时传出的信息
struct CiteTarget: Equatable {
    var id = UUID()
    var page: Int
    var range: NSRange?
    var found: Bool
}

final class ReaderTextView: NSTextView {
    var onAsk: ((String) -> Void)?
    var onExcerpt: ((String) -> Void)?
    /// 不为空时，选中文字后在旁边弹出操作条（引用提问、解释、摘录、复制）
    var onExplain: ((String) -> Void)?
    var maxLine: CGFloat = 860

    /// 文字视图在 mouseDown 里跟踪拖选，松开鼠标才返回：这时如果选中了文字，就在选区最后一行下面弹出操作条
    override func mouseDown(with event: NSEvent) {
        FloatingBar.shared.close()
        super.mouseDown(with: event)
        showSelectionBar()
    }

    func showSelectionBar() {
        let text = selectedText
        guard onExplain != nil, text.count > 1, let w = window else { return }
        let sel = selectedRange()
        // firstRect 给的是屏幕坐标：取选区最后一个字所在的那一行
        let last = firstRect(forCharacterRange: NSRange(location: max(sel.location, NSMaxRange(sel) - 1), length: 1), actualRange: nil)
        guard last.height > 0, w.screen != nil else { return }
        let up = NSEvent.mouseLocation
        let bar = TextSelBar { [weak self] key in
            FloatingBar.shared.close()
            switch key {
            case "ask": self?.onAsk?(String(text.prefix(1500)))
            case "explain": self?.onExplain?(String(text.prefix(1500)))
            case "excerpt": self?.onExcerpt?(String(text.prefix(3000)))
            default:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        FloatingBar.shared.show(bar, at: CGPoint(x: min(max(up.x, last.minX), last.maxX + 40), y: last.minY - 4), below: true, parent: w)
    }

    /// 窗口很宽时把正文收窄到适合阅读的行宽，居中显示
    /// 宽度变了（问答记录要重排气泡）
    var onWidthChange: (() -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        let old = frame.width
        super.setFrameSize(newSize)
        let inset = max(22, (newSize.width - maxLine) / 2)
        if abs(textContainerInset.width - inset) > 0.5 { textContainerInset = NSSize(width: inset, height: 16) }
        if abs(old - newSize.width) > 4 { DispatchQueue.main.async { [weak self] in self?.onWidthChange?() } }
    }

    var selectedText: String {
        guard selectedRange().length > 0, let s = textStorage?.string as NSString? else { return "" }
        return s.substring(with: selectedRange()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard selectedText.count > 1 else { return menu }
        let ask = NSMenuItem(title: "追问选中内容", action: #selector(askSelected), keyEquivalent: "")
        let note = NSMenuItem(title: "摘录到笔记", action: #selector(excerptSelected), keyEquivalent: "")
        ask.target = self
        note.target = self
        menu.insertItem(ask, at: 0)
        menu.insertItem(note, at: 1)
        menu.insertItem(.separator(), at: 2)
        return menu
    }

    @objc func askSelected() { onAsk?(String(selectedText.prefix(1500))) }
    @objc func excerptSelected() { onExcerpt?(String(selectedText.prefix(3000))) }
}

/// 在回答或笔记里选中文字后弹出的操作条
struct TextSelBar: View {
    var act: (String) -> Void
    var body: some View {
        HStack(spacing: 4) {
            Button { act("ask") } label: { Label("引用提问", systemImage: "quote.bubble") }.help("把这段话引用到下面的问答框，接着输入你的问题")
            Button("解释") { act("explain") }.help("直接让 AI 用通俗的话解释这段内容")
            Button("摘录到笔记") { act("excerpt") }
            Button("复制") { act("copy") }
        }
        .controlSize(.small).padding(7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.15)))
        .padding(6)
    }
}

/// 显示 Markdown 文档或对话记录的原生文本视图
struct MarkdownView: NSViewRepresentable {
    enum Source: Equatable {
        case doc(String, streaming: Bool)
        case chat([ChatMsg], live: String?, note: String, dir: URL)
    }

    var source: Source
    var pages: PaperPages?
    /// 换了论文或模块时变化，用来重置滚动位置和答案折叠状态
    var identity: String
    var onCite: (CiteTarget) -> Void = { _ in }
    var onAsk: (String) -> Void = { _ in }
    var onExcerpt: (String) -> Void = { _ in }
    /// 不为空时，选中文字后弹出操作条，其中"解释"走这里
    var onExplain: ((String) -> Void)?
    /// 对话记录里每条回答下面的操作（加入笔记、复制、重新回答、处理笔记草稿）：动作和消息 id
    var onAction: ((String, String) -> Void)?
    /// 提问导航：跳到某个提问（id，换一次 token 跳一次）；滚动时报告当前看到的是哪个提问
    var jump: (id: String, token: Int)? = nil
    var onVisibleQuestion: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        // 表格需要 TextKit 1
        let tv = ReaderTextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = true
        tv.textContainerInset = NSSize(width: 22, height: 16)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        tv.delegate = context.coordinator
        tv.displaysLinkToolTips = false
        scroll.documentView = tv
        context.coordinator.tv = tv
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.scrollToken = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak c = context.coordinator] _ in
            c?.reportVisibleQuestion()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = c.tv else { return }
        tv.onAsk = onAsk
        tv.onExcerpt = onExcerpt
        tv.onExplain = onExplain
        tv.onWidthChange = { [weak c] in
            guard let c, c.isChat, let w = c.tv?.textContainer?.size.width, abs(w - 2 * (c.tv?.textContainer?.lineFragmentPadding ?? 5) - c.renderedWidth) > 4 else { return }
            c.rerender(scrollToTop: false)
        }
        if let j = jump, j.token != c.jumpToken { c.jumpToken = j.token; DispatchQueue.main.async { c.scrollToQuestion(j.id) } }
        let fresh = c.identity != identity
        if fresh { c.identity = identity; c.revealed = [] }
        guard fresh || c.source != source || c.hadPages != (pages != nil) else { return }
        c.source = source
        c.hadPages = pages != nil
        // 正在生成回答时最多每 0.2 秒重排一次，长对话不卡
        if !fresh, case let .chat(_, live, _, _) = source, live != nil {
            c.throttledRerender()
            return
        }
        c.pending?.cancel(); c.pending = nil
        c.rerender(scrollToTop: fresh)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownView?
        weak var tv: ReaderTextView?
        var source: Source?
        var identity = ""
        var hadPages = false
        var revealed = Set<Int>()
        /// 上次渲染问答时的文字宽度：窗口宽度变了要重排，气泡才贴着右边
        var renderedWidth: CGFloat = 0
        /// 生成回答时：之前的记录排一次就缓存起来，只重排正在生成的那条
        var historyKey = ""
        var history: NSAttributedString?
        var lastRender = Date.distantPast
        var pending: DispatchWorkItem?
        var scrollToken: NSObjectProtocol?
        var jumpToken = 0
        var lastVisible = ""

        deinit { if let scrollToken { NotificationCenter.default.removeObserver(scrollToken) } }

        /// 每个提问在文本视图里的位置（y，从上往下）
        func questionPositions() -> [(id: String, y: CGFloat)] {
            guard let tv, let lm = tv.layoutManager, let box = tv.textContainer, let storage = tv.textStorage else { return [] }
            var out: [(String, CGFloat)] = []
            storage.enumerateAttribute(MarkdownRenderer.questionKey, in: NSRange(location: 0, length: storage.length)) { v, r, _ in
                guard let id = v as? String else { return }
                if out.last?.0 == id { return }
                let g = lm.glyphRange(forCharacterRange: NSRange(location: r.location, length: 1), actualCharacterRange: nil)
                out.append((id, lm.boundingRect(forGlyphRange: g, in: box).minY + tv.textContainerOrigin.y))
            }
            return out.map { (id: $0.0, y: $0.1) }
        }

        /// 滚到某个提问：问题停在可见区域顶部附近
        func scrollToQuestion(_ id: String) {
            guard let tv, let clip = tv.enclosingScrollView?.contentView, let y = questionPositions().first(where: { $0.id == id })?.y else { return }
            let target = max(0, min(y - 14, tv.frame.height - clip.bounds.height))
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                clip.animator().setBoundsOrigin(NSPoint(x: 0, y: target))
            }
            tv.enclosingScrollView?.reflectScrolledClipView(clip)
            lastVisible = id
            parent?.onVisibleQuestion?(id)
        }

        /// 当前看到的是哪个提问：可见区域上部最后一个已经出现的提问
        func reportVisibleQuestion() {
            guard isChat, let cb = parent?.onVisibleQuestion, let clip = tv?.enclosingScrollView?.contentView else { return }
            let top = clip.bounds.minY + clip.bounds.height * 0.3
            let qs = questionPositions()
            guard let cur = qs.last(where: { $0.y <= top })?.id ?? qs.first?.id, cur != lastVisible else { return }
            lastVisible = cur
            cb(cur)
        }

        func throttledRerender() {
            guard pending == nil else { return }
            let wait = max(0, 0.2 - Date().timeIntervalSince(lastRender))
            let w = DispatchWorkItem { [weak self] in self?.pending = nil; self?.rerender(scrollToTop: false) }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: w)
        }

        func rerender(scrollToTop: Bool) {
            guard let tv, let parent, let scroll = tv.enclosingScrollView else { return }
            let clip = scroll.contentView
            let nearBottom = clip.bounds.maxY >= tv.frame.height - 60
            let text: NSAttributedString
            var streaming = false
            switch parent.source {
            case let .doc(md, s):
                streaming = s
                text = MarkdownRenderer.render(md, pages: parent.pages, .init(streaming: s, revealed: revealed))
            case let .chat(msgs, live, note, dir):
                streaming = live != nil
                let w = (tv.textContainer?.size.width ?? 700) - 2 * (tv.textContainer?.lineFragmentPadding ?? 5)
                renderedWidth = w
                if let live {
                    let key = "\(msgs.count)|\(msgs.last?.id ?? "")|\(msgs.last?.content.count ?? 0)|\(Int(w))|\(parent.pages != nil)"
                    if key != historyKey || history == nil {
                        history = MarkdownRenderer.renderChat(Array(msgs.dropLast()), live: nil, liveNote: "", pages: parent.pages, dir: dir, actions: parent.onAction != nil, width: w)
                        historyKey = key
                    }
                    let m = NSMutableAttributedString(attributedString: history ?? NSAttributedString())
                    m.append(MarkdownRenderer.renderChat(msgs.suffix(1).map { $0 }, live: live, liveNote: note, pages: parent.pages, dir: dir, actions: false, width: w, continuing: !msgs.dropLast().isEmpty))
                    text = m
                } else {
                    history = nil; historyKey = ""
                    text = MarkdownRenderer.renderChat(msgs, live: live, liveNote: note, pages: parent.pages, dir: dir, actions: parent.onAction != nil, width: w)
                }
                lastRender = Date()
            }
            tv.textStorage?.setAttributedString(text)
            if scrollToTop, !isChat {
                tv.scroll(.zero)
            } else if (streaming && nearBottom) || (isChat && (scrollToTop || !streaming)) {
                // 问答记录总是停在最新一条。刚创建时视图还没有尺寸，等布局完成后再滚一次
                let toEnd = { [weak tv] in
                    guard let tv, let box = tv.textContainer else { return }
                    tv.layoutManager?.ensureLayout(for: box)
                    tv.scrollToEndOfDocument(nil)
                }
                toEnd()
                // 气泡（文本块）的高度要等排版全部完成才准：刚打开时再补滚两次，保证停在最新一条
                if scrollToTop || (isChat && !streaming) {
                    DispatchQueue.main.async(execute: toEnd)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: toEnd)
                }
            }
        }

        var isChat: Bool { if case .chat = parent?.source { return true }; return false }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return false }
            if url.scheme == MarkdownRenderer.revealScheme, let n = Int(url.host ?? "") {
                if !revealed.insert(n).inserted { revealed.remove(n) }
                rerender(scrollToTop: false)
                return true
            }
            if url.scheme == MarkdownRenderer.actionScheme {
                if let a = url.host, let m = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "m" })?.value { parent?.onAction?(a, m) }
                return true
            }
            if url.scheme == MarkdownRenderer.citeScheme {
                let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
                let s = Int(q["s"] ?? "") ?? -1, l = Int(q["l"] ?? "") ?? 0
                parent?.onCite(CiteTarget(page: Int(q["p"] ?? "") ?? 1, range: s >= 0 && l > 0 ? NSRange(location: s, length: l) : nil,
                                          found: ["exact", "approx"].contains(q["st"] ?? "")))
                return true
            }
            return false
        }
    }
}
