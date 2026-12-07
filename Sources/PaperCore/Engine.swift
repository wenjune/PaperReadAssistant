import Combine
import CryptoKit
import Foundation
import PDFKit

public struct OpenReviewPayload: Sendable {
    public var notesJSON: Data
    public var pdf: Data?
    public init(notesJSON: Data, pdf: Data?) {
        self.notesJSON = notesJSON
        self.pdf = pdf
    }
}

/// 论文阅读：获取全文、论文档案、按对话阅读（见 Conversation.swift）、图表提问、批量获取全文。
/// 不依赖界面，自测时可以直接驱动。
@MainActor
public final class Engine: ObservableObject {
    public let store: Store
    public let prompts: PromptLibrary
    public var secrets: SecretStore
    public var client: LLMClient
    public var fetcher: Fetcher
    /// WebDAV 归档用的网络会话（自测时替换）
    public var archiveSession: URLSession?
    public var config: AppConfig {
        didSet {
            if config.concurrency != oldValue.concurrency { Task { await limiter.set(config.concurrency) } }
            if config.archive != oldValue.archive {
                if let oldTarget = Self.archiveIdentifier(oldValue.archive) {
                    for (id, paper) in store.library().papers where paper.pdfState == "archived" && paper.archiveName != nil && paper.archiveTarget == nil {
                        store.updateMeta(id) { $0.archiveTarget = oldTarget }
                    }
                }
                let state = syncState()
                if !state.files.isEmpty || !state.cloud.isEmpty || store.fm.fileExists(atPath: syncURL.path) { saveSync(state) }
            }
        }
    }

    @Published public private(set) var runs: [LiveRun] = []
    @Published public private(set) var quota: [String: PlanQuota] = [:]
    /// 额度用尽、暂时改用备用模型的主模型（键是 服务商 id|模型名）
    @Published public internal(set) var fallbacks: [String: Fallback] = [:]
    public struct Fallback: Equatable, Sendable {
        public var primary: String
        public var backup: String
        public var until: Date
        var checked: Date
    }
    private var active: [String: LiveRun] = [:]
    private let limiter: Limiter
    private var pagesCache: [(id: String, pages: PaperPages)] = []
    private var activity: NSObjectProtocol?

    /// 论文的内容变了（全文、分析、聊天记录），界面据此刷新
    public var onPaperChanged: ((String) -> Void)?
    /// 这次运行里已经自动生成过（或试过）论文档案的论文
    var digestTried = Set<String>()
    /// 从云端采用了别的设备的个性化设置
    public var onConfigPulled: ((AppConfig) -> Void)?
    public var onRunFinished: ((LiveRun) -> Void)?
    /// OpenReview 需要过人机验证，由界面层用内置浏览器实现后注入
    public var openReviewFetch: ((_ forumID: String, _ wantPDF: Bool, _ log: @escaping @MainActor (String) -> Void) async throws -> OpenReviewPayload)?
    /// 额度等待时间的倍率，自测时调小
    public var quotaWaitScale: Double = 1
    /// 云端同步的状态（见 CloudSync.swift）
    @Published public internal(set) var syncStatus = ""
    var syncing = false
    var triedTextLayer = Set<String>()
    /// PDF 文件被替换（加了文字层）时加一，界面据此重新载入 PDF
    @Published public internal(set) var pdfVersion = 0
    /// 这次运行里已经让模型整理过的论文（避免导入后反复问）
    var organized = Set<String>()
    /// 关系有更新时加一（关系图据此刷新）
    @Published public internal(set) var linksVersion = 0
    /// 最近一次整理里没有给出新建议的论文：模型的说法
    public internal(set) var organizeNotes: [String: String] = [:]
    /// 最近一次 AI 整理时模型的原始回复（排查用）
    public internal(set) var lastOrganizeReply = ""
    /// 正在让模型分类的论文（变化时界面跟着刷新）
    @Published public internal(set) var organizing = Set<String>()
    var pendingSync = Set<String>()
    var syncTimer: Task<Void, Never>?
    var localTasks: [String: Task<Void, Error>] = [:]
    /// 自测时缩短恢复等待
    public var recoveryScale: Double = 1

    public init(store: Store = .shared, secrets: SecretStore, client: LLMClient = LLMClient(), fetcher: Fetcher = Fetcher()) {
        self.store = store
        self.prompts = PromptLibrary(store: store)
        self.secrets = secrets
        self.client = client
        self.fetcher = fetcher
        self.config = store.loadConfig()
        self.limiter = Limiter(config.concurrency)
        if store.fm.fileExists(atPath: syncURL.path) { saveSync(syncState()) }
    }

    // MARK: 任务管理

    public func activeRun(_ pid: String, _ what: String) -> LiveRun? {
        guard let r = active["\(pid):\(what)"], r.isActive else { return nil }
        return r
    }

    public func activeKeys(_ pid: String) -> [String: LiveRun] {
        var out: [String: LiveRun] = [:]
        for (k, r) in active where r.isActive && k.hasPrefix(pid + ":") { out[String(k.dropFirst(pid.count + 1))] = r }
        return out
    }

    public func isBusy(_ pid: String) -> Bool { active.contains { $0.value.isActive && $0.key.hasPrefix(pid + ":") } }
    public var activeCount: Int { runs.filter(\.isActive).count }

    @discardableResult
    func start(kind: String, pid: String?, module: String? = nil, title: String, key: String?,
               _ body: @escaping @MainActor (LiveRun) async throws -> Void) -> LiveRun {
        if let key, let r = active[key], r.isActive { return r }
        let run = LiveRun(kind: kind, paperID: pid, moduleID: module, title: title)
        runs.insert(run, at: 0)
        if runs.count > 60 {
            // 只保留进行中的任务和最近 40 条已结束的
            var kept = 0
            runs = runs.filter { r in
                if r.isActive { return true }
                kept += 1
                return kept <= 40
            }
        }
        if let key { active[key] = run }
        holdAwake()
        run.task = Task { @MainActor [weak self] in
            run.status = .running
            do {
                // 论文只在云端时，先取回本地
                if let pid, kind != "local", let self { try await self.ensureLocal(pid, run) }
                try await body(run)
                run.finish(Task.isCancelled ? .cancelled : .done)
            } catch {
                if Task.isCancelled || error is CancellationError { run.finish(.cancelled) }
                else { run.finish(.error, error.localizedDescription) }
            }
            guard let self else { return }
            if let key, self.active[key] === run { self.active[key] = nil }
            self.objectWillChange.send()
            if let pid { self.onPaperChanged?(pid) }
            self.onRunFinished?(run)
            run.releaseBuffers()
            self.holdAwake()
        }
        return run
    }

    /// 有任务在跑时阻止系统因空闲而睡眠（长时间批量带读时很重要）
    private func holdAwake() {
        let busy = runs.contains(where: \.isActive)
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "论文带读进行中")
        } else if !busy, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    public func clearFinishedRuns() { runs.removeAll { !$0.isActive } }

    /// 放掉页面文字缓存（只留当前这篇）
    public func dropCaches(keep: String?) { pagesCache.removeAll { $0.id != keep } }

    // MARK: 全文

    /// 提示词：都用随 App 自带的（研究者能改的只有阅读记忆和阅读边界）
    public func promptText(_ name: String) -> String { prompts.text(name) }

    /// 正在生成身份设定的论文（见 Persona.swift）
    var personaTasks: [String: Task<Void, Never>] = [:]

    /// 导入 PDF 或文本文件作为论文全文
    @discardableResult
    public func ingest(_ pid: String, data: Data, source: String, inserting newPaper: PaperMeta? = nil) async throws -> TextInfo {
        let isPDF = data.prefix(4) == Data("%PDF".utf8)
        let parsed: PDFText.Extracted = try await Task.detached(priority: .userInitiated) {
            if isPDF {
                guard let doc = PDFDocument(data: data) else { throw FetchError.failed("这个 PDF 打不开") }
                var ex = PDFText.extract(doc: doc)
                // 几乎没有文字层：当作扫描件，用系统文字识别
                if ex.pages.reduce(0, { $0 + $1.count }) < max(300, doc.pageCount * 80) {
                    let raw = PDFText.ocr(doc: doc)
                    ex.raw = raw
                    ex.pages = raw.map(PDFText.clean)
                    ex.toc = nil
                    ex.ocr = true
                    if ex.title == nil { ex.title = raw.first?.split(separator: "\n").first { $0.count >= 6 }.map(String.init) }
                }
                return ex
            }
            if data.prefix(3) == Data("CAJ".utf8) || data.prefix(2) == Data("HN".utf8) {
                throw FetchError.failed("这是知网的 CAJ 格式，无法解析。请在知网的下载页选择「PDF 下载」")
            }
            let pages = PDFText.pages(fromText: String(decoding: data, as: UTF8.self))
            return PDFText.Extracted(pages: pages, toc: nil, title: nil, raw: pages)
        }.value
        guard parsed.pages.reduce(0, { $0 + $1.count }) >= 500 else {
            throw FetchError.failed("几乎没有提取到文本（可能是扫描版 PDF），请换成可以复制文字的 PDF 或文本文件")
        }
        try Task.checkCancellation()
        let previous = store.textInfo(pid)
        var info = PDFText.build(pages: parsed.pages, toc: parsed.toc, source: parsed.ocr ? source + "（扫描件，文字由系统识别）" : source, isPDF: isPDF)
        info.revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let previous, previous.revision == info.revision ||
            (previous.revision == nil && previous.isPDF == info.isPDF && store.pageStrings(pid) == parsed.raw &&
             (!isPDF || (try? Data(contentsOf: store.pdfURL(pid), options: .mappedIfSafe)) == data)) {
            info.time = previous.time
        }
        let replacing = previous.map { $0.time != info.time } == true
        var inserted = false
        if store.meta(pid) == nil, let newPaper, newPaper.id == pid {
            inserted = store.upsert([newPaper]).added > 0
        }
        guard store.meta(pid) != nil else { throw FetchError.failed("论文条目不存在") }
        do {
            let dir = store.paperDir(pid)
            try store.fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if isPDF { try data.write(to: store.pdfURL(pid), options: .atomic) }
            else if store.hasPDF(pid) { try store.fm.removeItem(at: store.pdfURL(pid)) }
        } catch {
            if inserted { store.deletePaper(pid) }
            throw error
        }
        if replacing, readingPlan(pid) != nil {
            try? store.fm.removeItem(at: store.paperDir(pid).appendingPathComponent("reading-plan.json"))
            try? store.fm.removeItem(at: store.paperDir(pid).appendingPathComponent("persona.md"))
        }
        if replacing { pdfVersion += 1 }
        if let t = parsed.title, let m = store.meta(pid), m.title.hasPrefix("http") || m.title.isEmpty || m.title.lowercased().hasSuffix(".pdf") {
            store.updateMeta(pid) { $0.title = t }
        }
        if !isBusyExceptFetch(pid) { store.syncFolderName(pid) }
        store.saveTextInfo(pid, info)
        // 图片 PDF：稍后自动加上文字层，这样可以选中、标注和翻译
        if isPDF { Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 1_200_000_000); self?.autoTextLayer(pid) } }
        store.savePageStrings(pid, parsed.raw)
        // arXiv 的 PDF 页边有版本戳，记下带版本号的链接，以后重新下载时拿到的是同一个版本
        var src = source
        if src.contains("arxiv.org"), let v = Rx(#"arXiv:(\d{4}\.\d{4,5}v\d+)"#).groups(parsed.raw.first ?? "")?[1] { src = "https://arxiv.org/pdf/\(v)" }
        store.updateMeta(pid) { m in
            m.pdfState = isPDF ? "local" : nil
            m.pdfBytes = isPDF ? data.count : nil
            m.pdfSource = isPDF ? src : nil
            m.pdfEdited = nil
            m.archiveName = nil
            m.archiveTarget = nil
        }
        pagesCache.removeAll { $0.id == pid }
        // 换了全文：旧的论文档案作废，下次打开这篇论文时重新生成（不在导入时生成：批量导入时会产生大量调用）
        if replacing { try? store.fm.removeItem(at: store.paperDir(pid).appendingPathComponent("digest.md")); digestTried.remove(pid) }
        onPaperChanged?(pid)
        return info
    }

    /// 除了"获取全文"之外还有别的任务在处理这篇论文（这时不能改文件夹名）
    func isBusyExceptFetch(_ pid: String) -> Bool {
        activeKeys(pid).keys.contains { !["fetch", "pipeline", "pdf"].contains($0) }
    }

    func ensureText(_ pid: String, _ run: LiveRun) async throws {
        if store.hasText(pid) { return }
        guard let meta = store.meta(pid) else { throw FetchError.failed("论文不存在") }
        var errors: [String] = []
        if let forum = CSVImport.openReviewID(meta.url), let fetch = openReviewFetch {
            run.addLog("通过内置浏览器从 OpenReview 获取…")
            do {
                let payload = try await fetch(forum, true) { [weak run] s in run?.addLog(s) }
                applyOpenReview(pid, payload, run)
                if let pdf = payload.pdf {
                    let info = try await ingest(pid, data: pdf, source: "https://openreview.net/pdf?id=\(forum)")
                    run.addLog("全文就绪：\(info.nPages) 页")
                    return
                }
                errors.append("OpenReview：没有拿到 PDF")
            } catch {
                if Task.isCancelled { throw CancellationError() }
                errors.append("OpenReview：\(error.localizedDescription)")
                run.addLog("OpenReview 获取失败：\(error.localizedDescription)")
            }
        }
        if Finder.entryOnly(meta.url) {
            throw FetchError.failed("这是一条只有题录的中文文献：知网、万方、维普这类站点需要登录才能下载全文。请在来源页面下载 PDF（不要选 CAJ），再拖到这篇论文上")
        }
        do {
            let f = fetcher
            let (data, src) = try await f.fetch(meta) { [weak run] s in Task { @MainActor in run?.addLog(s) } }
            run.addLog("解析 PDF…")
            let info = try await ingest(pid, data: data, source: src)
            run.addLog("全文就绪：\(info.nPages) 页，\(info.nChars) 字符")
        } catch {
            if Task.isCancelled { throw CancellationError() }
            errors.append(error.localizedDescription)
            // 原始链接和 arXiv 都拿不到：先试这篇论文其他开放获取的存放位置（机构知识库、作者存档），再让模型联网搜索
            for find in [fetchFromLocations, searchFullText] {
                if Task.isCancelled { throw CancellationError() }
                if let (data, src) = await find(meta, run), let info = try? await ingest(pid, data: data, source: src) {
                    run.addLog("全文就绪：\(info.nPages) 页（来自 \(URL(string: src)?.host ?? src)）")
                    return
                }
            }
            throw FetchError.failed(errors.joined(separator: "；") + "；其他开放获取的位置和联网搜索也没有找到能直接下载的全文。可以在浏览器里下载 PDF，再拖到这篇论文上")
        }
    }

    /// 下载到的 PDF 是不是这篇论文：前两页的文字要能对上标题
    public nonisolated static func isPaper(_ data: Data, title: String) -> Bool {
        guard let doc = PDFDocument(data: data) else { return false }
        return titleMatches(title, (0..<min(2, doc.pageCount)).compactMap { doc.page(at: $0)?.string }.joined(separator: "\n"))
    }

    /// 这篇论文其他开放获取的存放位置（向 OpenAlex 查），以及它自己的介绍页：逐个尝试，介绍页会从里面找 PDF 链接
    func fetchFromLocations(_ meta: PaperMeta, _ run: LiveRun) async -> (Data, String)? {
        run.addLog("查找其他开放获取的存放位置…")
        var cands = await fetcher.openAlexLocations(doi: Fetcher.doi(in: meta.url) ?? Fetcher.doi(in: meta.pdfURL), title: meta.title, apiKey: secrets.key(for: "openalex"))
        if meta.url.hasPrefix("http"), !["arxiv.org", "openreview.net", "cnki"].contains(where: { meta.url.contains($0) }), !cands.contains(where: { $0.url == meta.url }) {
            cands.append(Fetcher.Candidate(url: meta.url, trusted: false))
        }
        for c in cands.filter({ $0.url != meta.pdfURL }).prefix(8) {
            if Task.isCancelled { return nil }
            run.addLog("尝试 \(URL(string: c.url)?.host ?? String(c.url.prefix(60)))")
            do {
                let r = try await fetcher.resolvePDF(c.url)
                if (c.trusted && r.viaMeta) || Engine.isPaper(r.data, title: meta.title) { return (r.data, r.url) }
                run.addLog("下载到的不是这篇论文，跳过")
            } catch { run.addLog("没有拿到：\(error.localizedDescription)") }
        }
        return nil
    }

    /// 联网搜索这篇论文的全文：搜索 → 模型从结果里挑出最可能的链接 → 逐个下载（网页会从里面找 PDF 链接），前两页和标题对得上才算
    func searchFullText(_ meta: PaperMeta, _ run: LiveRun) async -> (Data, String)? {
        guard config.isConfigured, let web = Finder.webSearch(config, secrets: secrets), meta.title.count > 6, !meta.title.hasPrefix("http") else { return nil }
        run.addLog("联网搜索全文…")
        var hits: [FeedItem] = []
        for q in ["\"\(meta.title.prefix(100))\" pdf", "\(meta.title.prefix(100)) paper full text pdf download"] {
            hits += (try? await Finder.web(FindQuery(source: "web", q: q), web, question: "", session: fetcher.session)) ?? []
        }
        guard !hits.isEmpty else { run.addLog("联网搜索没有结果"); return nil }
        let list = hits.prefix(20).map { "- \($0.title)\n  \($0.pdfURL.isEmpty ? $0.url : $0.pdfURL)\n  \($0.abstract.prefix(120))" }.joined(separator: "\n")
        guard let c = try? await call(run, role: "util", messages: [LLMMessage(role: "system", text: prompts.text("_fulltext.md")),
                                                                    LLMMessage(role: "user", text: "要找的论文：\(meta.title)\n\n搜索结果：\n\(list)")]),
              let a = c.result.text.firstIndex(of: "{"), let b = c.result.text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(c.result.text[a...b].utf8)) as? [String: Any], let urls = d["urls"] as? [String] else { return nil }
        for u in urls.prefix(6) {
            if Task.isCancelled { return nil }
            var link = u
            if let g = Finder.arxivIDRx.groups(u), let ax = g[1] ?? g[2] { link = "https://arxiv.org/pdf/\(ax)" }
            run.addLog("尝试 \(URL(string: link)?.host ?? String(link.prefix(60)))")
            do {
                let r = try await fetcher.resolvePDF(link)
                if Engine.isPaper(r.data, title: meta.title) { return (r.data, r.url) }
                run.addLog("下载到的不是这篇论文，跳过")
            } catch { run.addLog("没有拿到：\(error.localizedDescription)") }
        }
        return nil
    }

    /// 标题里的词大部分都出现在首页开头
    nonisolated static func titleMatches(_ title: String, _ head: String) -> Bool {
        let h = head.prefix(3000).lowercased()
        if title.unicodeScalars.contains(where: { $0.value >= 0x4E00 && $0.value <= 0x9FFF }) {
            let t = title.filter { !$0.isWhitespace && !$0.isPunctuation }
            return h.filter { !$0.isWhitespace }.contains(t.prefix(8).lowercased())
        }
        let words = title.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 2 }
        guard !words.isEmpty else { return false }
        return Double(words.filter { h.contains($0) }.count) / Double(words.count) >= 0.7
    }

    @discardableResult
    public func fetchText(_ pid: String) -> LiveRun {
        start(kind: "fetch", pid: pid, title: "获取全文", key: "\(pid):fetch") { [unowned self] run in
            try await self.ensureText(pid, run)
        }
    }

    // MARK: OpenReview

    func applyOpenReview(_ pid: String, _ payload: OpenReviewPayload, _ run: LiveRun) {
        guard let meta = store.meta(pid), let forum = CSVImport.openReviewID(meta.url),
              let r = OpenReviewFormat.format(notesJSON: payload.notesJSON, forumID: forum) else { return }
        store.updateMeta(pid) { m in
            if let s = r.scores { m.score = s }
            if let t = r.title, m.title.hasPrefix("http") || m.title.isEmpty { m.title = t }
        }
    }

    // MARK: 上下文拼装

    /// 全文超过字符预算时：优先保留本模块关注的章节，其余章节按比例各保留开头一段
    /// 论文够长（值得省），而且这一步关注的章节确实能认出来、占了相当的篇幅时，才只发这些章节
    public static func canFocus(_ info: TextInfo, focus: [String]) -> Bool {
        guard !focus.contains("all") else { return false }
        let body = info.sections.filter { $0.kind != "references" }
        let total = body.reduce(0) { $0 + $1.text.count }
        let hit = body.filter { focus.contains($0.kind) }.reduce(0) { $0 + $1.text.count }
        return total > 40000 && hit >= 6000 && Double(hit) >= Double(total) * 0.2 && hit < total * 4 / 5
    }

    public static func paperContext(_ info: TextInfo, focus: [String], budget: Int, focusOnly: Bool = false) -> (text: String, truncated: Bool) {
        let budget = max(0, budget)
        let wantRefs = focus.contains("references")
        let use = info.sections.filter { $0.kind != "references" || wantRefs }
        let sizes = use.map { $0.kind == "references" ? min($0.text.count, 8000) : $0.text.count }
        let total = sizes.reduce(0, +)
        var allow = sizes
        if total > budget {
            let all = focus.contains("all")
            let prio = use.indices.filter { all || focus.contains(use[$0].kind) || ["abstract", "front", "body"].contains(use[$0].kind) }
            let rest = use.indices.filter { !prio.contains($0) }
            let prioTotal = prio.reduce(0) { $0 + sizes[$1] }
            var left = budget - prioTotal
            if Double(prioTotal) > Double(budget) * 0.85 {
                let ratio = Double(budget) * 0.85 / Double(max(1, prioTotal))
                for i in prio { allow[i] = Int(Double(sizes[i]) * ratio) }
                left = budget - prio.reduce(0) { $0 + allow[$1] }
            }
            let restTotal = rest.reduce(0) { $0 + sizes[$1] }
            for i in rest { allow[i] = restTotal > 0 ? max(600, Int(Double(sizes[i]) * Double(left) / Double(restTotal))) : 0 }
        }
        if focusOnly, total <= budget {
            for i in use.indices where !(focus.contains(use[i].kind) || ["abstract", "front", "body"].contains(use[i].kind)) { allow[i] = min(sizes[i], 600) }
        }
        var parts: [String] = []
        for (i, s) in use.enumerated() {
            let body = allow[i] < s.text.count ? String(s.text.prefix(allow[i])) + "\n……[本节已截断，原文约 \(s.text.count) 字符]" : s.text
            parts.append("<<§ \(s.title)（\(s.kind)，第 \(s.page) 页起）>>\n\(body)")
        }
        return (parts.joined(separator: "\n\n"), use.indices.contains { allow[$0] < use[$0].text.count })
    }

    static func metaBlock(_ m: PaperMeta) -> String {
        var lines = ["标题：\(m.title)"]
        if !m.venue.isEmpty { lines.append("来源：\(m.venue)") }
        if !m.score.isEmpty { lines.append("评分：\(m.score)") }
        if !m.url.isEmpty { lines.append("链接：\(m.url)") }
        if !m.tags.isEmpty { lines.append("标签：" + m.tags.joined(separator: "、")) }
        if !m.note.isEmpty { lines.append("研究者备注：\(m.note)") }
        for (k, v) in m.extra.sorted(by: { $0.key < $1.key }) { lines.append("\(k)：\(v)") }
        return lines.joined(separator: "\n")
    }

    /// 固定的流程与工具约定。论文、画像和记忆作为本次任务的资料传入。
    public func system(_ pid: String) -> String { prompts.text("_system.md") }

    /// 读者信息：阅读身份、研究方向、研究画像、阅读记忆和阅读边界。同一篇论文的各个对话完全一样（可以命中提示词缓存）
    public func readingContext(_ pid: String) -> String {
        let meta = store.meta(pid)
        var parts: [String] = []
        let persona = persona(pid)
        parts.append("<阅读身份>\n\(persona.isEmpty ? Engine.fallbackPersona : String(persona.prefix(3000)))\n</阅读身份>")
        var reader: [String] = []
        let focus = config.focus.trimmingCharacters(in: .whitespacesAndNewlines)
        if !focus.isEmpty { reader.append("研究方向：\(focus.prefix(1200))") }
        if let p = config.profile(for: meta?.profile), !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reader.append("研究画像「\(p.name)」：\n\(p.text.prefix(2400))")
        }
        let memory = config.readingMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !memory.isEmpty { reader.append("阅读记忆（从研究者的使用习惯里总结的偏好）：\n\(memory.prefix(800))") }
        if !reader.isEmpty {
            parts.append("<读者>\n" + reader.joined(separator: "\n\n")
                + "\n用法：这些信息只用来决定讲解的深浅、哪些概念需要解释，以及在明显相关时最后用一两句联系研究者的研究。问什么答什么，不要因为研究背景缩小回答范围，也不要把每个回答都引到研究者的领域上。\n</读者>")
        }
        return parts.joined(separator: "\n\n") + prompts.rulesBlock()
    }

    // MARK: 模型调用

    func backupRole(for rc: RoleConfig) -> RoleConfig? {
        guard let b = config.roles["backup"], !b.model.isEmpty, config.provider(b.provider) != nil,
              b.provider != rc.provider || b.model != rc.model else { return nil }
        return config.role("backup")
    }

    struct Call {
        var result: LLMResult
        var provider: Provider
        var role: RoleConfig
    }

    static func modelKey(_ rc: RoleConfig) -> String { rc.provider + "|" + rc.model }

    /// 调用模型。
    /// - 主模型额度用尽（或者限流）时切到备用模型，并记下主模型什么时候恢复；恢复之前直接用备用模型，到点后自动切回主模型
    /// - 主模型出别的错时，这一次改用备用模型
    /// - 没有备用模型、而 MiniMax 订阅额度用尽时，等到额度重置后自动继续
    func call(_ run: LiveRun, role: String, messages: [LLMMessage], onEvent: (@Sendable (LLMEvent) -> Void)? = nil) async throws -> Call {
        let primary = config.role(role)
        let backup = backupRole(for: primary)
        let key = Engine.modelKey(primary)
        if let fb = fallbacks[key], let backup {
            if await stillExhausted(fb, primary) {
                run.addLog("\(primary.model) 额度用尽，暂用备用模型 \(backup.model)（\(Engine.hm(fb.until)) 后自动切回）")
                return try await callOnce(run, backup, messages, onEvent: onEvent, allowWait: true)
            }
            fallbacks[key] = nil
            run.addLog("\(primary.model) 的额度已恢复，切回主模型")
        }
        do {
            return try await callOnce(run, primary, messages, onEvent: onEvent, allowWait: backup == nil)
        } catch let e as LLMError {
            if Task.isCancelled { throw CancellationError() }
            guard let backup else { throw e }
            if e.isRateOrQuota {
                let until = await recoveryTime(primary)
                fallbacks[key] = Fallback(primary: primary.model, backup: backup.model, until: until, checked: Date())
                run.addLog("\(primary.model) 额度用尽或被限流，切到备用模型 \(backup.model)，\(Engine.hm(until)) 后自动切回")
            } else {
                run.addLog("主模型失败（\(e.localizedDescription)），这一次改用备用模型 \(backup.model)")
            }
            if onEvent == nil { run.resetLive() }
            return try await callOnce(run, backup, messages, onEvent: onEvent, allowWait: true)
        }
    }

    /// 让所有"暂用备用模型"的记录到期，下一次调用会先试主模型（设置里可以手动触发）
    public func expireFallbacks() {
        for k in fallbacks.keys { fallbacks[k]?.until = Date().addingTimeInterval(-1) }
    }

    public static func hm(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "M 月 d 日 HH:mm"
        return f.string(from: d)
    }

    /// 主模型什么时候能再用：MiniMax 订阅查额度接口拿到重置时间；只是临时限流时 2 分钟后再试；其他服务商 15 分钟后再试
    func recoveryTime(_ rc: RoleConfig) async -> Date {
        guard let prov = config.provider(rc.provider) else { return Date().addingTimeInterval(15 * 60) }
        if prov.isMiniMax, let q = try? await PlanQuota.fetch(provider: prov, apiKey: secrets.key(for: prov.id), session: client.session) {
            quota[prov.id] = q
            return q.exhaustedUntil(model: rc.model).map { $0.addingTimeInterval(20) } ?? Date().addingTimeInterval(120 * recoveryScale)
        }
        return Date().addingTimeInterval(15 * 60 * recoveryScale)
    }

    /// 还在等恢复吗。MiniMax 每 10 分钟查一次额度，提前恢复（例如续费、窗口提前重置）就提前切回
    func stillExhausted(_ fb: Fallback, _ rc: RoleConfig) async -> Bool {
        guard Date() < fb.until else { return false }
        guard let prov = config.provider(rc.provider), prov.isMiniMax, Date().timeIntervalSince(fb.checked) > 600 * recoveryScale else { return true }
        let key = Engine.modelKey(rc)
        fallbacks[key]?.checked = Date()
        guard let q = try? await PlanQuota.fetch(provider: prov, apiKey: secrets.key(for: prov.id), session: client.session) else { return true }
        quota[prov.id] = q
        if let until = q.exhaustedUntil(model: rc.model) { fallbacks[key]?.until = until.addingTimeInterval(20); return true }
        return false
    }

    func callOnce(_ run: LiveRun, _ rc: RoleConfig, _ messages: [LLMMessage], onEvent: (@Sendable (LLMEvent) -> Void)?, allowWait: Bool) async throws -> Call {
        guard let prov = config.provider(rc.provider), !rc.model.isEmpty else {
            throw LLMError.config("还没有配置模型：请在设置里配置读论文的模型")
        }
        run.model = "\(prov.name) / \(rc.model)"
        let key = secrets.key(for: prov.id)
        var req = LLMRequest(provider: prov, apiKey: key, model: rc.model, messages: messages,
                             temperature: rc.temperature, maxTokens: rc.maxTokens, effort: config.effectiveEffort(rc))
        // 订阅套餐遇到限流时，先查额度再决定怎么等，不在客户端里盲目重试
        let planAware = allowWait && config.waitForQuota && prov.isMiniMax
        if planAware { req.maxRetries = 1 }
        // 有备用模型时不在主模型上反复重试，尽快切过去
        if !allowWait { req.maxRetries = 1 }
        // 调用方自己处理输出时，重试之类的提示仍然记到任务日志里，否则卡住了也看不出原因
        let cb: @Sendable (LLMEvent) -> Void = { [weak run] ev in
            guard let onEvent else { run?.feed(ev); return }
            if case .note = ev { run?.feed(ev) }
            onEvent(ev)
        }
        var rateRetries = 0
        while true {
            await limiter.acquire()
            if Task.isCancelled { await limiter.release(); throw CancellationError() }
            run.addLog("生成中…")
            do {
                let res = try await client.stream(req, onEvent: cb)
                await limiter.release()
                run.flush()
                return Call(result: res, provider: prov, role: rc)
            } catch {
                await limiter.release()
                if Task.isCancelled { throw CancellationError() }
                guard planAware, let e = error as? LLMError, e.isRateOrQuota else { throw error }
                let q = try? await PlanQuota.fetch(provider: prov, apiKey: key, session: client.session)
                if let q { quota[prov.id] = q }
                var wait: Double
                if let until = q?.exhaustedUntil(model: rc.model) {
                    wait = max(2, until.timeIntervalSinceNow + 20)
                    guard wait < 8 * 86400 else { throw error }
                    let f = DateFormatter()
                    f.dateFormat = "M 月 d 日 HH:mm"
                    run.addLog("MiniMax 订阅额度已用尽，等到 \(f.string(from: until)) 额度重置后自动继续")
                    run.waitingUntil = until
                } else {
                    // 额度还有，只是临时限流
                    guard rateRetries < 3 else { throw error }
                    rateRetries += 1
                    wait = Double(15 * rateRetries)
                    run.addLog("服务端限流，\(Int(wait)) 秒后重试…")
                }
                try await Task.sleep(nanoseconds: UInt64(wait * quotaWaitScale * 1e9))
                run.waitingUntil = nil
                if onEvent == nil { run.resetLive() }
            }
        }
    }

    /// 带图片的调用：模型不支持图像输入时，去掉图片重试
    func callStrippingImages(_ run: LiveRun, role: String, messages: [LLMMessage]) async throws -> Call {
        guard messages.contains(where: { !$0.images.isEmpty }) else { return try await call(run, role: role, messages: messages) }
        do { return try await call(run, role: role, messages: messages) } catch let e as LLMError {
            guard case let .http(code, _) = e, [400, 404, 415, 422].contains(code) else { throw e }
            run.addLog("当前模型不接受图像输入，改为只用文字")
            run.resetLive()
            return try await call(run, role: role, messages: messages.map {
                LLMMessage(role: $0.role, text: $0.text + ($0.images.isEmpty ? "" : "\n\n本次未提供图像。只依据文字回答，并说明无法核对的图中信息。"))
            })
        }
    }

    @discardableResult
    public func refreshQuota(_ providerID: String) async -> PlanQuota? {
        guard let p = config.provider(providerID), p.isMiniMax else { return nil }
        let key = secrets.key(for: p.id)
        guard !key.isEmpty, let q = try? await PlanQuota.fetch(provider: p, apiKey: key, session: client.session) else { return nil }
        quota[p.id] = q
        return q
    }

    @discardableResult
    public func runBatch(_ pids: [String], fetchOnly: Bool = true, modeID: String? = nil) -> LiveRun {
        let title = "批量获取全文（\(pids.count) 篇）"
        return start(kind: "batch", pid: nil, title: title, key: nil) { [unowned self] run in
            run.total = pids.count
            var bad: [String] = []
            for pid in pids {
                try Task.checkCancellation()
                let name = String((self.store.meta(pid)?.title ?? pid).prefix(50))
                if self.store.hasText(pid) { run.done += 1; continue }
                run.addLog("[\(run.done + 1)/\(pids.count)] \(name)")
                let sub = self.fetchText(pid)
                run.children.append(sub)
                await sub.task?.value
                run.done += 1
                if sub.status == .error { bad.append("\(name)：\(sub.error.split(separator: "\n").first ?? "")") }
                if sub.status == .cancelled, Task.isCancelled { throw CancellationError() }
            }
            if !bad.isEmpty { throw FetchError.failed("\(bad.count) 篇没有完成：\n" + bad.joined(separator: "\n")) }
        }
    }

    // MARK: 多篇对比

    // MARK: 引文核验用的页面文本

    /// 只缓存最近两篇，避免占内存
    public func pages(for pid: String) -> PaperPages? {
        if let hit = pagesCache.first(where: { $0.id == pid }) { return hit.pages }
        var pp: PaperPages?
        if let raw = store.pageStrings(pid) {
            pp = PaperPages(pages: raw)
        } else if store.hasPDF(pid), let fromPDF = PaperPages(pdf: store.pdfURL(pid)) {
            // 旧数据没有 pages.json：从 PDF 提取一次并存下来
            store.savePageStrings(pid, fromPDF.raw)
            pp = fromPDF
        }
        guard let pp else { return nil }
        pagesCache.insert((pid, pp), at: 0)
        if pagesCache.count > 2 { pagesCache.removeLast() }
        return pp
    }

    // MARK: 导出

    public func exportMarkdown(_ pid: String) -> String {
        guard let meta = store.meta(pid) else { return "" }
        var out = ["# \(meta.title)\n"]
        if !meta.url.isEmpty { out.append("链接：\(meta.url)\n") }
        out.append("```\n\(Engine.metaBlock(meta))\n```\n")
        let summary = store.readString(pid, "summary.txt").trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty { out.append("> \(summary)\n") }
        let notes = store.readString(pid, "notes.md").trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { out.append("\n---\n\n# 我的笔记\n\n\(notes)\n") }
        let ann = store.annotations(pid).filter { !$0.note.isEmpty || !$0.text.isEmpty }
        if !ann.isEmpty {
            out.append("\n---\n\n# 批注\n")
            for a in ann { out.append("- 第 \(a.page) 页：\(a.text.prefix(300))" + (a.note.isEmpty ? "" : "\n  - \(a.note)")) }
        }
        for t in store.threads(pid) where !t.messages.isEmpty {
            out.append("\n---\n\n# \(t.kind == "notes" ? "笔记对话" : t.kind == "links" ? "关联对话" : t.title)\n")
            for h in t.messages { out.append("\n**\(h.role == "user" ? "我" : "AI")：**\n\n\(h.answerBody)\n") }
        }
        return out.joined(separator: "\n")
    }

    /// 导出到数据目录的 exports/<时间> 下，返回目录
    public func exportAll(_ pids: [String]) -> (dir: URL, count: Int) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = store.exportsDir.appendingPathComponent(f.string(from: Date()))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var n = 0
        for pid in pids {
            let name = Rx(#"[\\/:*?"<>|]"#).replace(store.meta(pid)?.title ?? pid, "_").prefix(80)
            try? exportMarkdown(pid).write(to: dir.appendingPathComponent("\(name).md"), atomically: true, encoding: .utf8)
            n += 1
        }
        return (dir, n)
    }
}

public extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}


enum MarkdownPlain {
    /// 去掉引文占位符和常见的 Markdown 记号，得到给模型看的纯文字
    static func strip(_ s: String) -> String {
        Rx(#"⟦C\d+⟧|[*`#>|]"#).replace(s, "").trimmingCharacters(in: .whitespaces)
    }
}
