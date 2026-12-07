import Foundation

// 论文阅读以对话进行。每篇论文可以有多个阅读对话（像标签页），另外"笔记"和"关联"各有一个对话。
//
// 上下文管理参考主流 agent 的做法：
// 1. 固定前缀：同一篇论文的所有对话，开头（读者信息 + 论文信息、档案、全文）完全一样，变化的内容都放在后面，
//    服务商的提示词缓存可以命中（DeepSeek、OpenAI 自动；Anthropic 协议加 cache_control）。
// 2. 论文档案（digest.md）：每篇只生成一次的索引：一段话总结、章节、图表、关键术语。
// 3. 按需取页：笔记、关联的对话在模型没有确认支持缓存时，只带档案和最相关的几页。
// 4. 对话压缩和论文日志：长对话较早的部分压缩成摘要；每轮问答记一行要点到 log.json，其他对话据此知道之前讨论过什么。

public struct ChatThread: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    /// read（论文阅读）/ notes（笔记）/ links（关联）
    public var kind: String
    public var title: String
    public var created: Double
    public var messages: [ChatMsg] = []
    /// 较早部分的摘要，以及它覆盖了 messages 的前多少条
    public var summary: String?
    public var summarized: Int?
    /// AI 建议的追问（只对应最新一条回答）
    public var suggestions: [String]?

    public init(id: String = "t_" + UUID().uuidString.prefix(8).lowercased(), kind: String, title: String) {
        self.id = id
        self.kind = kind
        self.title = title
        self.created = Date().timeIntervalSince1970
    }
}

public struct PaperLogEntry: Codable, Hashable, Sendable {
    public var time: Double
    /// 来自哪个对话（对话标题、笔记、关联）
    public var source: String
    public var text: String
}

extension ChatMsg: @unchecked Sendable {}

extension Store {
    func threadsURL(_ id: String) -> URL { paperDir(id).appendingPathComponent("threads.json") }

    /// 这篇论文的所有对话。旧版的问答记录（chat.json）第一次读到时变成"对话 1"
    public func threads(_ id: String) -> [ChatThread] {
        if let t = readJSON([ChatThread].self, from: threadsURL(id)) { return t }
        let old = readJSON([ChatMsg].self, from: paperDir(id).appendingPathComponent("chat.json")) ?? []
        guard !old.isEmpty else { return [] }
        var t = ChatThread(id: "t_1", kind: "read", title: "对话 1")
        t.messages = old
        saveThreads(id, [t])
        try? fm.removeItem(at: paperDir(id).appendingPathComponent("chat.json"))
        return [t]
    }

    public func saveThreads(_ id: String, _ t: [ChatThread]) { writeJSON(t, to: threadsURL(id)) }

    /// 阅读对话里的所有消息（给导出、搜索、阅读记忆用）
    public func chat(_ id: String) -> [ChatMsg] { threads(id).filter { $0.kind == "read" }.flatMap(\.messages) }

    public func paperLog(_ id: String) -> [PaperLogEntry] { readJSON([PaperLogEntry].self, from: paperDir(id).appendingPathComponent("log.json")) ?? [] }

    public func appendLog(_ id: String, source: String, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var all = paperLog(id)
        all.append(PaperLogEntry(time: Date().timeIntervalSince1970, source: source, text: String(t.prefix(160))))
        writeJSON(Array(all.suffix(200)), to: paperDir(id).appendingPathComponent("log.json"))
    }

    public func digest(_ id: String) -> String { readString(id, "digest.md") }

    /// 论文档案里的"一段话总结"
    public nonisolated static func digestSummary(_ digest: String) -> String {
        guard let r = digest.range(of: "## 一段话总结") else { return "" }
        let rest = digest[r.upperBound...]
        let end = rest.range(of: "\n## ")?.lowerBound ?? rest.endIndex
        return rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Engine {
    static let cutNote = "\n\n> 注意：回答达到长度上限被截断了。可以让我接着说，或者在设置里调大最大输出。"

    // MARK: 对话的增删

    /// 阅读对话（没有时建一个）
    public func readThreads(_ pid: String) -> [ChatThread] {
        let all = store.threads(pid).filter { $0.kind == "read" }
        if !all.isEmpty { return all }
        let t = ChatThread(kind: "read", title: "对话 1")
        store.saveThreads(pid, store.threads(pid) + [t])
        return [t]
    }

    @discardableResult
    public func newThread(_ pid: String) -> ChatThread {
        let n = store.threads(pid).filter { $0.kind == "read" }.count + 1
        let t = ChatThread(kind: "read", title: "对话 \(n)")
        store.saveThreads(pid, store.threads(pid) + [t])
        onPaperChanged?(pid)
        return t
    }

    /// 笔记、关联的对话：每篇各一个，id 固定
    public func thread(_ pid: String, kind: String) -> ChatThread {
        if let t = store.threads(pid).first(where: { $0.id == kind }) { return t }
        let t = ChatThread(id: kind, kind: kind, title: kind == "notes" ? "笔记" : "关联")
        store.saveThreads(pid, store.threads(pid) + [t])
        return t
    }

    public func renameThread(_ pid: String, _ tid: String, _ title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        updateThread(pid, tid) { $0.title = String(t.prefix(40)) }
    }

    public func deleteThread(_ pid: String, _ tid: String) {
        store.saveThreads(pid, store.threads(pid).filter { $0.id != tid })
        onPaperChanged?(pid)
    }

    /// 清空一个对话的记录（笔记、关联的对话用）
    public func clearThread(_ pid: String, _ tid: String) {
        updateThread(pid, tid) { $0.messages = []; $0.summary = nil; $0.summarized = nil; $0.suggestions = nil }
    }

    public func updateThread(_ pid: String, _ tid: String, _ change: (inout ChatThread) -> Void) {
        var all = store.threads(pid)
        guard let i = all.firstIndex(where: { $0.id == tid }) else { return }
        change(&all[i])
        store.saveThreads(pid, all)
        onPaperChanged?(pid)
    }

    /// 处理笔记草稿：替换笔记（可以撤销）、加入笔记或放弃
    public func resolveProposal(_ pid: String, _ tid: String, _ mid: String, _ action: String) {
        guard let msg = store.threads(pid).first(where: { $0.id == tid })?.messages.first(where: { $0.id == mid }), let p = msg.proposal else { return }
        switch action {
        case "replace":
            store.writeString(pid, "notes.bak.md", store.readString(pid, "notes.md"))
            store.writeString(pid, "notes.md", p.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
        case "append": appendToNotes(pid, p)
        default: break
        }
        updateThread(pid, tid) { t in
            if let i = t.messages.firstIndex(where: { $0.id == mid }) { t.messages[i].proposalState = action }
        }
    }

    /// 撤销上一次"替换笔记"
    public func undoNotesReplace(_ pid: String) {
        let bak = store.readString(pid, "notes.bak.md")
        guard !bak.isEmpty else { return }
        store.writeString(pid, "notes.md", bak)
        try? store.fm.removeItem(at: store.paperDir(pid).appendingPathComponent("notes.bak.md"))
        onPaperChanged?(pid)
    }

    /// 研究者点了"加入笔记"
    public func appendToNotes(_ pid: String, _ text: String, heading: String? = nil) {
        var notes = store.readString(pid, "notes.md")
        if !notes.isEmpty, !notes.hasSuffix("\n") { notes += "\n" }
        notes += (notes.isEmpty ? "" : "\n") + (heading.map { "### \($0)\n" } ?? "") + text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        store.writeString(pid, "notes.md", notes)
        store.logUsage("saved", String(text.prefix(200)), paper: pid)
        onPaperChanged?(pid)
    }

    // MARK: 论文档案

    /// 生成论文档案（章节、图表、关键术语的索引）。不再自动生成；有的话对话会带上
    @discardableResult
    public func makeDigest(_ pid: String) -> LiveRun {
        start(kind: "digest", pid: pid, title: "生成论文档案", key: "\(pid):digest") { [unowned self] run in
            try await self.buildDigest(run, pid)
        }
    }

    func buildDigest(_ run: LiveRun, _ pid: String) async throws {
        guard let meta = store.meta(pid), let info = store.textInfo(pid) else { throw FetchError.failed("还没有全文") }
        run.addLog("通读全文，整理论文档案…")
        let (paper, _) = Engine.paperContext(info, focus: ["all"], budget: config.maxChars)
        let c = try await call(run, role: "strong", messages: [
            LLMMessage(role: "system", text: system(pid) + "\n\n" + prompts.text("_digest.md")),
            LLMMessage(role: "user", text: "<论文信息>\n\(Engine.metaBlock(meta))\n共 \(info.nPages) 页\n</论文信息>\n\n<论文全文>\n\(paper)\n</论文全文>")])
        let text = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = Store.digestSummary(text)
        guard !summary.isEmpty else { throw FetchError.failed("论文档案的格式不对，可以再试一次") }
        // 列表和标题下面的概览不从这里来，而是根据阅读对话总结（见 afterAnswer）
        store.writeString(pid, "digest.md", text + "\n")
        onPaperChanged?(pid)
    }

    /// 正在看的论文有全文、还没有档案时生成一次。只对打开的论文做；同一次运行里失败过就不再自动重试（可以在标题下面手动生成）
    public func ensureDigest(_ pid: String) {
        guard config.isConfigured, !digestTried.contains(pid), store.hasText(pid), store.digest(pid).isEmpty, activeRun(pid, "digest") == nil else { return }
        digestTried.insert(pid)
        makeDigest(pid)
    }

    // MARK: 提问

    /// 模型是否确认支持提示词缓存（见到过命中）
    func cachingKnown(_ role: String) -> Bool {
        let rc = config.role(role)
        return cachingModels().contains(Engine.modelKey(rc))
    }

    func cachingModels() -> Set<String> { Set(store.readJSON([String].self, from: store.root.appendingPathComponent("cache-models.json")) ?? []) }

    func noteCaching(_ c: Call) {
        guard (c.result.usage.cached ?? 0) > 0 else { return }
        var s = cachingModels()
        if s.insert(Engine.modelKey(c.role)).inserted { store.writeJSON(Array(s).sorted(), to: store.root.appendingPathComponent("cache-models.json")) }
    }

    /// 和问题最相关的几页：问题、引用的文字里的词在页面里出现得越多、越少见，分越高
    public func relevantPages(_ pid: String, query: String, limit: Int = 4) -> [Int] {
        guard let raw = pages(for: pid)?.raw, !raw.isEmpty else { return [] }
        func terms(_ s: String) -> [String] {
            let low = s.lowercased()
            var out: [String] = []
            var word = "", run: [Character] = []
            func flush() {
                if word.count >= 3 { out.append(word) }
                if run.count >= 2 { for i in 0..<(run.count - 1) { out.append(String(run[i...i + 1])) } }
                word = ""; run = []
            }
            for ch in low {
                let v = ch.unicodeScalars.first!.value
                if v >= 0x4E00 && v <= 0x9FFF { if !word.isEmpty { if word.count >= 3 { out.append(word) }; word = "" }; run.append(ch) }
                else if ch.isLetter || ch.isNumber { if !run.isEmpty { if run.count >= 2 { for i in 0..<(run.count - 1) { out.append(String(run[i...i + 1])) } }; run = [] }; word.append(ch) }
                else { flush() }
            }
            flush()
            return out
        }
        let q = Set(terms(query)).subtracting(["the", "and", "for", "with", "this", "that", "are", "论文", "这个", "什么", "怎么", "为什么"])
        guard !q.isEmpty else { return [] }
        let pageTerms = raw.map { Set(terms($0)) }
        let n = Double(raw.count)
        var score = [Double](repeating: 0, count: raw.count)
        for t in q {
            let df = Double(pageTerms.filter { $0.contains(t) }.count)
            guard df > 0, df < n || n == 1 else { continue }
            let idf = log((n + 1) / df)
            for i in raw.indices where pageTerms[i].contains(t) { score[i] += idf }
        }
        return raw.indices.filter { score[$0] > 0 }.sorted { score[$0] > score[$1] }.prefix(limit).map { $0 + 1 }.sorted()
    }

    /// 研究者在某个对话里发了一条消息。display 是记录里显示的文字（例如按钮"一键整理笔记"），message 是实际的要求
    @discardableResult
    public func ask(_ pid: String, thread tid: String, message: String, display: String? = nil, quote: String = "", image: Data? = nil, page: Int? = nil,
                    material: String = "", extra: (@MainActor () async -> String)? = nil) -> LiveRun {
        start(kind: "chat", pid: pid, module: tid, title: image == nil ? "回答" : "图表讲解", key: "\(pid):ask:\(tid)") { [unowned self] run in
            guard let meta = self.store.meta(pid), let info = self.store.textInfo(pid) else { throw FetchError.failed("还没有全文：请先获取全文或拖入 PDF") }
            guard let thread = self.store.threads(pid).first(where: { $0.id == tid }) else { throw FetchError.failed("这个对话已经不存在了") }
            await self.ensurePersona(run, pid)
            try Task.checkCancellation()
            let kind = thread.kind
            let role = image == nil ? "strong" : "vision"
            // 笔记、关联的对话：模型确认支持缓存时带全文（和阅读对话共用缓存），否则只带档案和相关的几页
            // 笔记、关联的对话：模型确认支持缓存时带全文（和阅读对话共用缓存），否则只带相关的几页
            let full = kind == "read" || self.cachingKnown(role)
            let digest = self.store.digest(pid).trimmingCharacters(in: .whitespacesAndNewlines)
            var paperBlock = "<论文信息>\n\(Engine.metaBlock(meta))\n共 \(info.nPages) 页\n</论文信息>"
            if !digest.isEmpty { paperBlock += "\n\n<论文档案>\n\(digest.prefix(6000))\n</论文档案>" }
            var contextNote = "全文"
            var pagesBlock = ""
            if full {
                let (paper, cut) = Engine.paperContext(info, focus: ["all"], budget: self.config.maxChars)
                paperBlock += "\n\n<论文全文>\n\(paper)\n</论文全文>"
                if cut { contextNote = "全文（超长，按章节截取）" }
            } else {
                var want = self.relevantPages(pid, query: [message, quote, material.prefix(600).description].joined(separator: "\n"))
                if let page, !want.contains(page) { want.insert(page, at: 0) }
                let raw = self.pages(for: pid)?.raw ?? []
                pagesBlock = want.prefix(5).compactMap { p in raw[safe: p - 1].map { "[[P \(p)]]\n\($0.prefix(7000))" } }.joined(separator: "\n\n")
                contextNote = want.isEmpty ? "论文档案" : "论文档案 + 第 " + want.prefix(5).map(String.init).joined(separator: "、") + " 页"
            }
            var msgs = [LLMMessage(role: "system", text: self.system(pid) + "\n\n" + self.readingContext(pid), cache: true),
                        LLMMessage(role: "user", text: paperBlock, cache: true),
                        LLMMessage(role: "assistant", text: "好的，我已经看过这篇论文的材料。")]
            // 这个对话的记录：较早的部分用摘要，最近的原文
            let from = min(thread.summarized ?? 0, thread.messages.count)
            if let s = thread.summary, !s.isEmpty, from > 0 {
                msgs.append(LLMMessage(role: "user", text: "<这个对话较早部分的摘要>\n\(s)\n</这个对话较早部分的摘要>"))
                msgs.append(LLMMessage(role: "assistant", text: "好的，我记得之前讨论的内容。"))
            }
            for h in thread.messages[from...].suffix(16) {
                var t = h.role == "assistant" ? h.answerBody : h.content
                if h.proposal != nil { t += "\n（这一轮给出了一份新笔记的草稿）" }
                msgs.append(LLMMessage(role: h.role, text: t))
            }
            // 最后一条：论文日志、本次任务、这类对话需要的材料、问题
            var last: [String] = []
            let log = self.store.paperLog(pid).suffix(15)
            if !log.isEmpty { last.append("<论文日志>\n这篇论文之前在各个对话里讨论过的要点（较早到较新）：\n" + log.map { "- 〔\($0.source)〕\($0.text)" }.joined(separator: "\n") + "\n</论文日志>") }
            let taskFile = kind == "notes" ? "_ask_notes.md" : kind == "links" ? "_ask_links.md" : "_ask.md"
            var task = self.prompts.text(taskFile)
            if let image, let page {
                _ = image
                let pageText = self.pages(for: pid)?.raw[safe: page - 1] ?? ""
                task += "\n\n" + self.prompts.text("_figure.md").replacingOccurrences(of: "{{page}}", with: "\(page)")
                    + "\n\n<第 \(page) 页的文字>\n[[P\(page)]]\n\(pageText.prefix(12000))\n</第 \(page) 页的文字>"
                contextNote += " + 第 \(page) 页框选的区域"
            }
            last.append("<本次任务>\n\(task)\n</本次任务>")
            if kind == "notes" {
                let notes = self.store.readString(pid, "notes.md").trimmingCharacters(in: .whitespacesAndNewlines)
                last.append("<当前笔记>\n\(notes.isEmpty ? "（还没有笔记）" : String(notes.prefix(30000)))\n</当前笔记>")
                let ann = self.store.annotations(pid).filter { !$0.text.isEmpty || !$0.note.isEmpty }.prefix(60)
                if !ann.isEmpty {
                    last.append("<研究者的批注>\n" + ann.enumerated().map { i, n in "[\(i + 1)] 第 \(n.page) 页：\(n.text.prefix(300))" + (n.note.isEmpty ? "" : "\n    批注：\(n.note.prefix(300))") }.joined(separator: "\n") + "\n</研究者的批注>")
                }
            }
            if kind == "links", let l = self.store.links(pid) {
                let concepts = l.concepts.map { "- [\($0.kind)] \($0.name)：\($0.note)" }.joined(separator: "\n")
                let related = l.related.map { "- 〔\($0.relation)〕\($0.title)（\([$0.authors, $0.year].filter { !$0.isEmpty }.joined(separator: " "))）：\($0.why)" }.joined(separator: "\n")
                last.append("<关联整理>\n理论、方法和概念：\n\(concepts)\n\n相关论文：\n\(related)\n</关联整理>")
            }
            if !material.isEmpty { last.append(material) }
            if let extra { let m = await extra(); if !m.isEmpty { last.append(m) } }
            if !pagesBlock.isEmpty { last.append("<论文原文（相关的几页）>\n\(pagesBlock)\n</论文原文>") }
            var q = message
            if !quote.isEmpty { q = "引用：\n> " + quote.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n" + (message.isEmpty ? "请解释这段内容。" : message) }
            if image != nil, q.isEmpty { q = "请讲解这块区域。" }
            last.append("研究者的消息：\n\(q)")
            msgs.append(LLMMessage(role: "user", text: last.joined(separator: "\n\n"), images: image.map { [$0] } ?? []))

            let c = try await self.callStrippingImages(run, role: role, messages: msgs)
            try Task.checkCancellation()
            self.noteCaching(c)
            var answer = CiteParser.repairBrackets(c.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !answer.isEmpty else { throw LLMError.empty }
            if c.result.cut { answer += Engine.cutNote }
            var proposal: String?
            if kind == "notes", let r = answer.range(of: "<新笔记>") {
                let after = answer[r.upperBound...]
                let end = after.range(of: "</新笔记>")
                proposal = String(after[..<(end?.lowerBound ?? after.endIndex)]).trimmingCharacters(in: .whitespacesAndNewlines)
                answer = (String(answer[..<r.lowerBound]) + (end.map { String(after[$0.upperBound...]) } ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
                if answer.isEmpty { answer = "整理好了，见下面的草稿。" }
                if proposal?.isEmpty == true { proposal = nil }
            }
            if let cached = c.result.usage.cached, cached > 0, c.result.usage.input > 0 { contextNote += "（缓存命中 \(min(100, cached * 100 / c.result.usage.input))%）" }
            var imagePath: String?
            if let image {
                let name = "figures/\(Int(Date().timeIntervalSince1970 * 1000)).png"
                self.store.write(image, to: self.store.paperDir(pid).appendingPathComponent(name))
                imagePath = name
            }
            let shown = display ?? (quote.isEmpty ? (message.isEmpty && page != nil ? "请讲解第 \(page!) 页框选的这块区域。" : message) : "> " + quote.prefix(400).replacingOccurrences(of: "\n", with: " ") + "\n\n" + (message.isEmpty ? "请解释这段内容。" : message))
            var reply = ChatMsg(role: "assistant", content: answer, model: c.role.model)
            reply.proposal = proposal
            reply.contextNote = contextNote
            reply.usage = c.result.usage
            let userMsg = ChatMsg(role: "user", content: shown, image: imagePath, page: page)
            var title = thread.title
            self.updateThread(pid, tid) { t in
                t.messages.append(userMsg)
                t.messages.append(reply)
                t.suggestions = nil
                // 默认的"对话 N"换成第一个问题
                if kind == "read", t.messages.count == 2, Rx(#"^对话 \d+$"#).test(t.title) {
                    let src = display ?? (message.isEmpty ? shown : message)
                    t.title = String(Rx(#"\s+"#).replace(MarkdownPlain.strip(src), " ").trimmingCharacters(in: .whitespaces).prefix(16))
                }
                title = t.title
            }
            // 只记研究者自己打的问题；按钮发出的固定要求（一键整理、解释概念等）不算 TA 的偏好
            if !message.isEmpty, display == nil { self.store.logUsage("question", message, paper: pid) }
            self.afterAnswer(pid, tid, kind: kind, source: kind == "notes" ? "笔记" : kind == "links" ? "关联" : title, question: shown, answer: answer)
        }
    }

    /// 回答之后：杂活模型写一行日志、想几个追问；对话太长时压缩较早的部分
    /// 回答之后：杂活模型写一行日志、想几个追问；阅读对话还顺带更新这篇论文的概览（只根据读过、问过的内容，读得越多越完整）
    func afterAnswer(_ pid: String, _ tid: String, kind: String = "read", source: String, question: String, answer: String) {
        start(kind: "followup", pid: pid, module: tid, title: "整理这一轮问答", key: "\(pid):followup:\(tid)") { [unowned self] run in
            let digestSummary = Store.digestSummary(self.store.digest(pid))
            let recent = (self.store.threads(pid).first { $0.id == tid }?.messages ?? []).filter { $0.role == "user" }.suffix(6).map { "- \($0.content.prefix(80))" }
            var user = "论文：\(self.store.meta(pid)?.title ?? "")" + (digestSummary.isEmpty ? "" : "\n论文概要：\(digestSummary.prefix(300))")
            let memory = self.config.readingMemory.trimmingCharacters(in: .whitespacesAndNewlines)
            if !memory.isEmpty { user += "\n\n研究者的阅读记忆：\n\(memory.prefix(600))" }
            if !recent.isEmpty { user += "\n\n这个对话里研究者问过：\n" + recent.joined(separator: "\n") }
            user += "\n\n<这一轮>\n研究者：\(question.prefix(600))\n\nAI：\(answer.prefix(3500))\n</这一轮>"
            let oldOverview = self.store.readString(pid, "summary.txt").trimmingCharacters(in: .whitespacesAndNewlines)
            if kind == "read" { user += "\n\n<现有概览>\n\(oldOverview.isEmpty ? "（还没有）" : oldOverview)\n</现有概览>\n这是阅读对话，请同时给出 overview。" }
            if let c = try? await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_followup.md")), LLMMessage(role: "user", text: user)]),
               let data = Engine.jsonObjectData(c.result.text), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let line = obj["log"] as? String { self.store.appendLog(pid, source: source, line) }
                let next = (obj["next"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 4 }.prefix(3)
                if self.config.followUps, !next.isEmpty { self.updateThread(pid, tid) { $0.suggestions = Array(next) } }
                if kind == "read", let ov = (obj["overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), ov.count >= 10, ov != oldOverview {
                    self.store.writeString(pid, "summary.txt", String(CiteParser.citeRx.replace(ov, "").prefix(320)))
                    self.onPaperChanged?(pid)
                    // 第一次有概览：顺便看一下文件夹是否合适、整理这篇论文的关联
                    if oldOverview.isEmpty { self.organize([pid]); if self.store.links(pid) == nil { self.extractLinks(pid) } }
                }
            } else {
                self.store.appendLog(pid, source: source, "问：" + String(question.prefix(60)))
            }
            try? await self.compactIfNeeded(run, pid, tid)
        }
    }

    /// 对话超过 16 条（不算已经压缩的）时，把较早的部分并进摘要，最近 8 条保留原文
    func compactIfNeeded(_ run: LiveRun, _ pid: String, _ tid: String) async throws {
        guard let t = store.threads(pid).first(where: { $0.id == tid }) else { return }
        let from = min(t.summarized ?? 0, t.messages.count)
        guard t.messages.count - from > 16 else { return }
        let upto = t.messages.count - 8
        let chunk = t.messages[from..<upto].map { "\($0.role == "user" ? "研究者" : "AI")：\($0.answerBody.prefix(2500))" }.joined(separator: "\n\n")
        let user = (t.summary.map { "<已有摘要>\n\($0)\n</已有摘要>\n\n" } ?? "") + "<要压缩的对话>\n\(chunk)\n</要压缩的对话>"
        let c = try await call(run, role: "util", messages: [LLMMessage(role: "system", text: prompts.text("_compact.md")), LLMMessage(role: "user", text: user)])
        let s = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 20 else { return }
        updateThread(pid, tid) { $0.summary = String(s.prefix(2500)); $0.summarized = upto }
    }

    /// 重新回答某个问题：去掉这一问一答，用同样的问题再问一次
    public func reanswer(_ pid: String, _ tid: String, _ mid: String) {
        guard let t = store.threads(pid).first(where: { $0.id == tid }), let i = t.messages.firstIndex(where: { $0.id == mid }), i > 0,
              t.messages[i - 1].role == "user", activeRun(pid, "ask:\(tid)") == nil else { return }
        let q = t.messages[i - 1]
        updateThread(pid, tid) { th in th.messages.removeSubrange((i - 1)...i); if (th.summarized ?? 0) > th.messages.count { th.summarized = th.messages.count } }
        var message = q.content, quote = ""
        if message.hasPrefix("> "), let r = message.range(of: "\n\n") { quote = String(message[message.index(message.startIndex, offsetBy: 2)..<r.lowerBound]); message = String(message[r.upperBound...]) }
        ask(pid, thread: tid, message: message, quote: quote)
    }
}
