import AppKit
import PaperCore
import SwiftUI
import UniformTypeIdentifiers

struct PaperView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Group {
            if state.showPDF {
                SplitBox(vertical: false, key: "pdf", fraction: 0.5, minFirst: 380, minSecond: 360) { main } second: { PDFPane() }
            } else {
                main
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            _ = providers.first?.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in state.importFile(url, into: state.detail?.hasText == true ? nil : state.currentID) }
            }
            return true
        }
    }

    var main: some View {
        VStack(spacing: 0) {
            if state.openTabs.count > 1 { TabStrip() }
            HeaderView()
            TabBar()
            Divider()
            // 内容区占剩下的空间
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) { content.frame(maxWidth: .infinity, maxHeight: .infinity) }
                .clipped()
        }
    }

    @ViewBuilder var content: some View {
        if let d = state.detail, !d.hasText {
            NoTextView()
        } else {
            switch state.tab {
            case "notes": NotesTab()
            case "links": LinksTab()
            default: ReadingTab()
            }
        }
    }
}

/// 论文阅读 | 关联 | 笔记
struct TabBar: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        HStack(spacing: 4) {
            ForEach(AppState.tabs, id: \.0) { t in
                let on = state.tab == t.0
                Button { state.setTab(t.0) } label: {
                    HStack(spacing: 4) {
                        Text(t.1).font(.callout)
                        if busy(t.0) { Circle().fill(Color.orange).frame(width: 6, height: 6) }
                        else if t.0 == "notes", state.detail?.notes.isEmpty == false { Circle().fill(on ? Color.white : Color.secondary).frame(width: 5, height: 5) }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 5)
                    .background(on ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.primary.opacity(0.06)), in: Capsule())
                    .foregroundStyle(on ? .white : .primary)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer()
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    /// 这个标签下有正在回答的对话
    func busy(_ tab: String) -> Bool {
        guard let pid = state.currentID else { return false }
        let ids = (state.detail?.threads ?? []).filter { tab == "read" ? $0.kind == "read" : $0.kind == tab }.map(\.id)
        return ids.contains { state.engine.activeRun(pid, "ask:\($0)") != nil }
    }
}

/// 还没有全文
struct NoTextView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let pid = state.currentID, let d = state.detail {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "arrow.down.doc").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("暂无全文").font(.headline)
                if Finder.entryOnly(d.meta.url) {
                    // 只有题录的中文文献：全文要自己登录下载
                    Text("这是一条只有题录的文献。知网、万方、维普这类站点需要登录才能下载全文：\n在来源页面下载 PDF（不要选 CAJ），再拖到这个窗口里。").multilineTextAlignment(.center).foregroundStyle(.secondary)
                    if !d.meta.note.isEmpty { Text(d.meta.note).font(.callout).frame(maxWidth: 520).padding(10).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8)) }
                    HStack {
                        if let u = URL(string: d.meta.url) { Button("打开来源页面") { NSWorkspace.shared.open(u) } }
                        Button("选择文件…") { pickFile() }
                    }
                } else {
                    Text("点「获取全文」自动查找并下载（原链接、arXiv、开放获取的存放位置、联网搜索），\n或者把 PDF 拖到这个窗口里。").multilineTextAlignment(.center).foregroundStyle(.secondary)
                    HStack {
                        Button("获取全文") { state.fetchText() }.disabled(state.engine.activeRun(pid, "fetch") != nil)
                        Button("选择文件…") { pickFile() }
                    }
                }
                Spacer()
            }.frame(maxWidth: .infinity).padding()
        }
    }

    func pickFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.pdf, .plainText]
        if p.runModal() == .OK, let u = p.url { state.importFile(u, into: state.currentID) }
    }
}

// MARK: - 论文阅读：多个对话，像标签页

struct ReadingTab: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let pid = state.currentID, let d = state.detail {
            let saved = d.threads.filter { $0.kind == "read" }
            let threads = saved.isEmpty ? [Engine.defaultThread("t_1")] : saved
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(threads) { t in ThreadTab(pid: pid, thread: t, on: t.id == state.currentThread, closable: threads.count > 1) }
                        Button { state.newThread() } label: { Image(systemName: "plus").font(.caption.weight(.semibold)).padding(5) }
                            .buttonStyle(.borderless).help("新对话：之前的对话都还在，可以随时切回去接着问")
                    }.padding(.horizontal, 14).padding(.vertical, 5)
                }
                Divider()
                if let t = threads.first(where: { $0.id == state.currentThread }) ?? threads.last {
                    ChatPanel(pid: pid, thread: t)
                } else {
                    Spacer()
                }
            }
        }
    }
}

struct ThreadTab: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var thread: ChatThread
    var on: Bool
    var closable: Bool

    var body: some View {
        HStack(spacing: 5) {
            if state.engine.activeRun(pid, "ask:\(thread.id)") != nil { Circle().fill(Color.orange).frame(width: 6, height: 6) }
            Text(thread.title).font(.caption).lineLimit(1).frame(maxWidth: 150, alignment: .leading)
            if closable {
                Button { state.deleteThread(thread.id) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("删除这个对话")
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(on ? Color(nsColor: .textBackgroundColor) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.accentColor.opacity(0.45) : .clear))
        .contentShape(Rectangle())
        // 双击改名，单击切换
        .onTapGesture(count: 2) { if let n = askName("重命名对话", thread.title) { state.engine.renameThread(pid, thread.id, n) } }
        .onTapGesture { if !on { state.selectThread(thread.id) } }
        .contextMenu {
            Button("重命名…") { if let n = askName("重命名对话", thread.title) { state.engine.renameThread(pid, thread.id, n) } }
            Button("删除这个对话…", role: .destructive) { state.deleteThread(thread.id) }
        }
        .help(thread.title + "（双击改名，右键可以删除）")
    }
}

// MARK: - 对话框（论文阅读、笔记、关联共用）

struct ChatPanel: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var thread: ChatThread
    /// 输入框上方的额外按钮（例如笔记的"一键整理"）
    var tools: AnyView? = nil
    @FocusState private var focused: Bool
    /// 提问导航：要跳到的提问、当前看到的提问
    @State private var jump: (id: String, token: Int)?
    @State private var jumpToken = 0
    @State private var visibleQuestion: String?

    var draft: Binding<String> { Binding(get: { state.drafts[thread.id] ?? "" }, set: { state.drafts[thread.id] = $0 }) }

    var body: some View {
        let run = state.engine.activeRun(pid, "ask:\(thread.id)")
        VStack(spacing: 0) {
            Group {
                if thread.messages.isEmpty, run == nil {
                    empty
                } else if let run {
                    LiveAnswer(run: run, thread: thread, pending: state.pending[thread.id] ?? "")
                } else {
                    MarkdownView(source: .chat(thread.messages, live: nil, note: "", dir: state.store.paperDir(pid)), pages: state.pages, identity: "\(pid)/\(thread.id)",
                                 onCite: state.jump, onAsk: state.ask, onExcerpt: { state.excerpt($0) }, onExplain: { state.explainSelection($0) },
                                 onAction: { a, mid in state.messageAction(a, thread: thread.id, message: mid) },
                                 jump: jump, onVisibleQuestion: { id in if visibleQuestion != id { visibleQuestion = id } })
                    .overlay(alignment: .trailing) {
                        let qs = thread.messages.filter { $0.role == "user" }
                        if qs.count >= 2 {
                            QuestionNav(questions: qs, current: visibleQuestion ?? qs.last?.id) { id in
                                jumpToken += 1
                                jump = (id, jumpToken)
                            }
                            .padding(.trailing, 14)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if run == nil { followUps }
            composer(running: run != nil)
        }
        .onChange(of: state.chatFocus) { _, _ in focused = true }
    }

    @ViewBuilder var empty: some View {
        VStack(spacing: 10) {
            Spacer()
            switch thread.kind {
            case "notes":
                Image(systemName: "note.text").font(.title2).foregroundStyle(.tertiary)
                Text("让 AI 整理笔记：点「整理笔记」，或者写下要求，例如「按研究问题重新分组」「把疑问单独列出来」「把批注整理进笔记」。\n整理结果会先给你看，由你决定替换、加入还是放弃。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 460)
            case "links":
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.title2).foregroundStyle(.tertiary)
                Text("在上面点一个概念或相关论文，让 AI 解释；问题和回答会出现在这里，可以接着追问。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 460)
            default:
                Image(systemName: "bubble.left.and.text.bubble.right").font(.title2).foregroundStyle(.tertiary)
                Text("想知道什么就问。选中原文或回答里的一段话可以引用提问，在原文上框选图表可以让 AI 讲解。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 460)
                if !state.config.quickAsks.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(state.config.quickAsks, id: \.self) { q in chip(q, color: .accentColor) }
                    }.frame(maxWidth: 520)
                }
            }
            Spacer()
        }.frame(maxWidth: .infinity).padding(.horizontal, 20)
    }

    /// AI 建议的追问：点一下放进输入框，不直接发送
    @ViewBuilder var followUps: some View {
        let thinking = state.engine.activeRun(pid, "followup:\(thread.id)") != nil
        if let list = thread.suggestions, !list.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "lightbulb").font(.caption).foregroundStyle(.orange).padding(.top, 4)
                FlowLayout(spacing: 5) { ForEach(list, id: \.self) { q in chip(q, color: .orange) } }
                Spacer(minLength: 0)
            }.padding(.horizontal, 16).padding(.top, 6)
        } else if thinking, state.config.followUps, !thread.messages.isEmpty {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("正在生成追问建议…").font(.caption2).foregroundStyle(.tertiary); Spacer() }
                .padding(.horizontal, 16).padding(.top, 6)
        }
    }

    func chip(_ q: String, color: Color) -> some View {
        Button { draft.wrappedValue = q; focused = true } label: {
            Text(q).font(.caption).multilineTextAlignment(.leading).padding(.horizontal, 9).padding(.vertical, 4)
                .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).help("放进输入框，可以改了再发")
    }

    func composer(running: Bool) -> some View {
        let text = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            if let tools { tools }
            if !state.quote.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "quote.opening").font(.caption).foregroundStyle(Color.accentColor)
                    Text(state.quote).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                    Spacer()
                    Button { state.quote = "" } label: { Image(systemName: "xmark.circle.fill") }.help("取消引用").buttonStyle(.borderless).foregroundStyle(.secondary)
                }.padding(7).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(placeholder, text: draft, axis: .vertical).lineLimit(1...6).textFieldStyle(.plain)
                    .focused($focused).onSubmit { send() }
                if running {
                    Button { state.engine.activeRun(pid, "ask:\(thread.id)")?.cancel() } label: { Image(systemName: "stop.circle.fill").font(.system(size: 21)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("停止")
                } else {
                    Button { send() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 21)) }
                        .buttonStyle(.plain).foregroundStyle(text.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))
                        .disabled(text.isEmpty).help("发送（回车）")
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(focused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.1)))
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    var placeholder: String {
        if !state.quote.isEmpty { return "针对引用的这段文字提问…" }
        switch thread.kind {
        case "notes": return "写下整理要求，或者问关于笔记的问题…（回车发送，⌥ 回车换行）"
        case "links": return "接着问这些概念或相关论文…（回车发送，⌥ 回车换行）"
        default: return "问这篇论文…（回车发送，⌥ 回车换行）"
        }
    }

    func send() {
        let t = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || !state.quote.isEmpty else { return }
        if state.send(t, thread: thread.id) { draft.wrappedValue = "" }
    }
}

/// 提问导航：对话右侧一列短横线，每条是一次提问；悬停显示问题，点一下跳过去。当前看到的那条更长、更亮
struct QuestionNav: View {
    var questions: [ChatMsg]
    var current: String?
    var go: (String) -> Void
    @State private var hover: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: questions.count > 24 ? 3 : 7) {
            ForEach(questions) { q in
                let on = q.id == current, h = q.id == hover
                HStack(spacing: 8) {
                    if h {
                        Text(Self.preview(q))
                            .font(.caption).lineLimit(2).frame(maxWidth: 260, alignment: .trailing)
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12)))
                            .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
                            .transition(.opacity)
                    }
                    Capsule()
                        .fill(on || h ? Color.accentColor : Color.secondary.opacity(0.45))
                        .frame(width: on ? 22 : h ? 18 : 12, height: on ? 3 : 2.5)
                }
                .frame(height: 8)
                .contentShape(Rectangle())
                .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hover = inside ? q.id : (hover == q.id ? nil : hover) } }
                .onTapGesture { go(q.id) }
            }
        }
        .padding(.vertical, 10).padding(.horizontal, 6)
        .background(Color(nsColor: .textBackgroundColor).opacity(hover == nil ? 0 : 0.6), in: RoundedRectangle(cornerRadius: 8))
        .animation(.easeOut(duration: 0.15), value: current)
        .help("提问导航：悬停看问题，点一下跳过去")
    }

    static func preview(_ q: ChatMsg) -> String {
        var t = q.content
        if t.hasPrefix("> "), let r = t.range(of: "\n\n") { t = String(t[r.upperBound...]) }
        t = t.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? (q.image != nil ? "框选的图表" : "（引用提问）") : String(t.prefix(80))
    }
}

/// 正在回答：之前的记录 + 刚发的问题 + 正在生成的回答
struct LiveAnswer: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var run: LiveRun
    var thread: ChatThread
    var pending: String

    var body: some View {
        let note = run.text.isEmpty ? (run.log.last.map { $0 == "生成中…" ? "思考中…" : $0 } ?? "思考中…") : run.text
        MarkdownView(source: .chat(thread.messages + [ChatMsg(role: "user", content: pending.isEmpty ? "（正在回答…）" : pending)], live: note, note: run.model, dir: state.store.paperDir(run.paperID ?? "")),
                     pages: state.pages, identity: "\(run.paperID ?? "")/\(thread.id)", onCite: state.jump)
    }
}

// MARK: - 笔记：上面是笔记，下面是笔记对话

struct NotesTab: View {
    @EnvironmentObject var state: AppState
    @State private var text = ""
    @State private var editing = false

    var body: some View {
        if let pid = state.currentID {
            let t = state.detail?.threads.first { $0.id == "notes" } ?? state.engine.thread(pid, kind: "notes")
            SplitBox(key: "notes", fraction: 0.55, minFirst: 120, minSecond: 170) {
                notesPane(pid).padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 6)
            } second: {
                ChatPanel(pid: pid, thread: t, tools: AnyView(tools(pid, t)))
            }
            .onAppear(perform: load)
            .onChange(of: state.currentID) { _, _ in load() }
            .onChange(of: state.detail?.notes) { _, n in if let n, n != text { text = n } }
        }
    }

    func tools(_ pid: String, _ t: ChatThread) -> some View {
        HStack(spacing: 8) {
            Button { state.send("把这份笔记整理一下：按主题重新组织，合并重复的内容，保留我写的每个想法、疑问、摘录和页码。", thread: t.id, display: "一键整理笔记") } label: { Label("整理笔记", systemImage: "wand.and.stars") }
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).count < 20 || state.engine.activeRun(pid, "ask:\(t.id)") != nil)
                .help("让 AI 按主题整理这份笔记；结果先给你看，由你决定替换、加入还是放弃")
            // 按钮不能点时说明原因（不能点的按钮不显示悬停提示）
            if text.trimmingCharacters(in: .whitespacesAndNewlines).count < 20 {
                Text(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "还没有笔记，写一些或加入几条回答后可以整理" : "笔记少于 20 个字，再写一些后可以整理").font(.caption2).foregroundStyle(.tertiary)
            }
            if !(state.detail?.notesList.isEmpty ?? true) {
                Button("把批注整理进笔记") { state.send("把我的批注按主题整理成读书笔记，并和现有笔记合在一起。", thread: t.id, display: "把批注整理进笔记") }
                    .disabled(state.engine.activeRun(pid, "ask:\(t.id)") != nil)
            }
            Spacer()
            if !t.messages.isEmpty { Button("清空对话") { state.clearThread(t.id) }.buttonStyle(.link).font(.caption) }
        }.controlSize(.small)
    }

    @ViewBuilder func notesPane(_ pid: String) -> some View {
        let hasBackup = FileManager.default.fileExists(atPath: state.store.paperDir(pid).appendingPathComponent("notes.bak.md").path)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("阅读笔记").font(.headline)
                Text("自动保存为论文文件夹里的 notes.md").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                if hasBackup { Button("撤销上次替换") { state.engine.undoNotesReplace(pid) }.controlSize(.small).help("回到 AI 整理替换之前的笔记") }
                Button(editing ? "完成" : "编辑") { editing.toggle() }.controlSize(.small).keyboardShortcut("e")
            }
            if editing || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                TextEditor(text: $text).font(.system(size: 14)).scrollContentBackground(.hidden)
                    .padding(8).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .onChange(of: text) { _, t in if t != state.detail?.notes { state.saveNotes(t) } }
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty { Text("在这里写笔记。对话里的回答、选中的文字都可以点「加入笔记」放到这里。").font(.callout).foregroundStyle(.tertiary).padding(14).allowsHitTesting(false) }
                    }
            } else {
                MarkdownView(source: .doc(text, streaming: false), pages: state.pages, identity: "\(pid)/notes", onCite: state.jump, onAsk: state.ask, onExplain: { state.explainSelection($0) })
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    func load() { text = state.detail?.notes ?? "" }
}

struct Chip: View {
    var text: String
    var color: Color = .secondary
    var body: some View {
        // 不换行：窄窗口下整颗标签换到下一行，而不是被压成一列一个字
        Text(text).font(.caption).lineLimit(1).fixedSize().padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.13), in: Capsule()).foregroundStyle(color)
    }
}

struct HeaderView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let d = state.detail, let pid = state.currentID {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(d.meta.title).font(.system(size: 21, weight: .bold, design: .serif)).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    ImportanceDots(level: d.meta.importance ?? 0, editable: true, size: 9) { state.setImportance([pid], $0) }.help("重要程度：点第几个就是几分，再点一次清除")
                    Button { state.setFinished(!d.progress.finished) } label: { Image(systemName: d.progress.finished ? "checkmark.circle.fill" : "checkmark.circle") }
                        .buttonStyle(.borderless).foregroundStyle(d.progress.finished ? .green : .secondary).help(d.progress.finished ? "已读完（点一下取消）" : "标记为读完")
                    Button { state.toggleStar(pid) } label: { Image(systemName: d.meta.starred == true ? "star.fill" : "star") }
                        .buttonStyle(.borderless).foregroundStyle(d.meta.starred == true ? .yellow : .secondary).help("星标")
                }
                FlowLayout(spacing: 6) {
                    if d.hasText {
                        Chip(text: "全文 \(d.nPages) 页", color: .green)
                        if d.isPDF, d.pdfState != "local" { Chip(text: d.pdfState == "archived" ? "PDF 在云端" : d.pdfState == "released" ? "PDF 已释放" : "无 PDF", color: .blue) }
                    } else { Chip(text: "缺全文", color: .orange) }
                    ProfileMenu(pid: pid, current: d.meta.profile).help("读这篇论文时用哪份研究画像：AI 据此决定讲解深浅、必要时联系你的研究。在设置 → 个性化里新建和修改")
                    if !d.meta.score.isEmpty { Chip(text: "评分 \(d.meta.score)") }
                    if !d.meta.venue.isEmpty { Chip(text: d.meta.venue) }
                    ForEach(d.meta.tags, id: \.self) { Chip(text: $0) }
                    ForEach(d.meta.collections ?? [], id: \.self) { cid in
                        Button { state.locateCurrent() } label: {
                            Label(state.store.collectionPath(cid), systemImage: "folder").font(.caption).lineLimit(1).truncationMode(.head)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(Color.accentColor.opacity(0.1), in: Capsule())
                        }.buttonStyle(.plain).foregroundStyle(Color.accentColor).help("所在文件夹，点一下在左侧定位这篇论文")
                    }
                    Button { state.openTags([pid]) } label: { Image(systemName: "tag").font(.caption) }.buttonStyle(.borderless).help("打标签（⌘T）")
                    if d.usage.input + d.usage.output > 0 { Chip(text: "\(kilo(d.usage.input)) / \(kilo(d.usage.output)) tok").help("已用 token（输入 / 输出）") }
                    if !d.meta.url.isEmpty, let u = URL(string: d.meta.url) { Link("原始链接", destination: u).font(.caption) }
                }
                if d.hasText { PersonaLine(pid: pid, persona: d.persona) }
                if let run = state.engine.activeRun(pid, "local") ?? state.engine.activeRun(pid, "fetch") ?? state.engine.activeRun(pid, "openreview") { FetchLine(run: run) }
                if !d.summary.isEmpty {
                    // 论文概览：根据阅读对话总结，读过、问过的论文才有
                    Text(d.summary).font(.callout).foregroundStyle(.primary.opacity(0.8))
                        .lineLimit(7).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 6).padding(.horizontal, 10)
                        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                } else if !d.meta.note.isEmpty { Text(d.meta.note).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            }
            .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 10)
            .background(LinearGradient(colors: [Color.accentColor.opacity(0.07), .clear], startPoint: .top, endPoint: .bottom))
        }
    }

    func kilo(_ n: Int) -> String { n >= 10000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)" }
}

/// 阅读目的：快速阅读、学习论文、评审论文，或者自己写一个（写过的会保存，下次直接选）
/// 标题下面快速选研究画像
struct ProfileMenu: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var current: String?

    var body: some View {
        let active = state.config.profile(for: current)
        Menu("画像：" + (active.map { $0.name.isEmpty ? "未命名" : $0.name } ?? "无")) {
            ForEach(state.config.profiles) { p in
                Button((active?.id == p.id ? "✓ " : "　 ") + (p.name.isEmpty ? "未命名" : p.name) + (p.id == state.config.activeProfile ? "（默认）" : "")) { state.setProfile(pid, p.id == state.config.activeProfile ? nil : p.id) }
            }
            if !state.config.profiles.isEmpty {
                Divider()
                Button((active == nil ? "✓ " : "　 ") + "不使用画像") { state.setProfile(pid, "none") }
            }
            Divider()
            SettingsLink { Text(state.config.profiles.isEmpty ? "新建研究画像…" : "管理研究画像…") }
        }
        .menuStyle(.borderlessButton).fixedSize()
    }
}

/// 标题下方的一行：AI 用什么身份读这篇论文。点开可以看完整的设定、修改或重新生成
struct PersonaLine: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var persona: String
    @State private var open = false
    @State private var draft = ""

    var body: some View {
        let busy = state.engine.activeRun(pid, "persona") != nil
        let line = Engine.personaLine(persona)
        Button {
            draft = persona
            open = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "person.text.rectangle").foregroundStyle(Color.accentColor)
                Text(busy ? "正在根据题目、摘要和来源确定阅读身份…" : persona.isEmpty ? "阅读身份：第一次提问时，会先根据题目、摘要和来源确定" : "以「\(line.isEmpty ? "自定义身份" : line)」的身份读这篇论文")
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
            }.font(.caption).foregroundStyle(.secondary).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("AI 读这篇论文时的身份和评价标准。它是看了题目、摘要、章节结构和来源之后定的，可以修改")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("阅读身份").font(.headline)
                Text("读之前，AI 先看题目、来源、摘要和章节结构，确定该以哪一类专家的身份、按什么标准读这篇论文。之后各个对话都以它开头。你可以直接改，比如换一个评审角度，或者补充你关心的标准。").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $draft).font(.system(size: 12)).frame(height: 250)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                HStack {
                    Button("重新生成") { open = false; state.regeneratePersona() }.disabled(busy)
                    Spacer()
                    Button("取消") { open = false }
                    Button("保存") { state.savePersona(draft); open = false }.keyboardShortcut(.defaultAction)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines) == persona)
                }
                Text("修改或重新生成后，之后的回答按新的身份来。").font(.caption2).foregroundStyle(.tertiary)
            }.padding(14).frame(width: 520)
        }
    }
}

struct FetchLine: View {
    @ObservedObject var run: LiveRun
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(run.log.last ?? run.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Button("取消") { run.cancel() }.controlSize(.small)
        }
    }
}

struct TabStrip: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(state.openTabs, id: \.self) { pid in
                    let on = pid == state.currentID
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text").font(.caption2).foregroundStyle(on ? Color.accentColor : .secondary)
                        Text(state.store.meta(pid)?.title ?? pid).font(.caption).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
                        Button { state.closeTab(pid) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                            .buttonStyle(.borderless).foregroundStyle(.secondary).help("关闭")
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(on ? Color(nsColor: .textBackgroundColor) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.accentColor.opacity(0.4) : .clear))
                    .contentShape(Rectangle())
                    .onTapGesture { if !on { state.selection = [pid]; state.open(pid) } }
                    .help(state.store.meta(pid)?.title ?? "")
                }
            }.padding(.horizontal, 10).padding(.vertical, 5)
        }
        .background(.bar)
    }
}
