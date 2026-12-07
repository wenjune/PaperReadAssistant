import Foundation

/// 一篇论文和其他工作、理论的关系：AI 从正文和参考文献里整理出来，存在论文文件夹的 links.json。
/// 资料库里所有论文的 links 合起来就是关系图：论文—理论/方法、论文—论文（引用关系），以及"多篇都引用、但你还没有"的推荐。
public struct PaperLinks: Codable, Equatable, Sendable {
    public struct Concept: Codable, Hashable, Sendable {
        public var name: String
        /// 理论 / 方法 / 概念 / 数据
        public var kind: String
        public var note: String
        public init(name: String, kind: String, note: String) { self.name = name; self.kind = kind; self.note = note }
    }
    public struct Related: Codable, Hashable, Sendable {
        public var title: String
        public var authors: String
        public var year: String
        /// 继承 / 改进 / 对比 / 反驳 / 应用 / 背景
        public var relation: String
        public var why: String
        public init(title: String, authors: String = "", year: String = "", relation: String = "", why: String = "") { self.title = title; self.authors = authors; self.year = year; self.relation = relation; self.why = why }
    }
    public var concepts: [Concept] = []
    public var related: [Related] = []
    /// 研究者让 AI 解释过的内容：概念的解释、在本文中的应用、相关论文的介绍（键见 Engine.explainKey）
    public var explains: [String: String]?
    public var updated: Double = 0
    public init() {}
}

public struct GraphNode: Identifiable, Hashable, Sendable {
    public var id: String
    public var label: String
    /// paper（资料库里的论文）/ concept（理论、方法、概念）/ ref（被引用、但不在资料库里的论文）
    public var kind: String
    public var sub: String
    /// 连着几篇论文
    public var weight: Int
    public init(id: String, label: String, kind: String, sub: String, weight: Int) { self.id = id; self.label = label; self.kind = kind; self.sub = sub; self.weight = weight }
}

public struct GraphEdge: Hashable, Sendable {
    public var from: String
    public var to: String
    public var label: String
    public init(from: String, to: String, label: String) { self.from = from; self.to = to; self.label = label }
}

public struct RelationGraph: Sendable {
    public var nodes: [GraphNode] = []
    public var edges: [GraphEdge] = []
    public init() {}
}

/// "多篇论文都引用、但资料库里没有"的推荐
public struct ReadNext: Identifiable, Hashable, Sendable {
    public var id: String { key }
    public var key: String
    public var item: PaperLinks.Related
    /// 资料库里哪些论文引用了它
    public var citedBy: [String]
}

extension Store {
    public func links(_ id: String) -> PaperLinks? { readJSON(PaperLinks.self, from: paperDir(id).appendingPathComponent("links.json")) }
    func saveLinks(_ id: String, _ l: PaperLinks) { writeJSON(l, to: paperDir(id).appendingPathComponent("links.json")) }
}

public enum Relations {
    /// 用来比较名字是不是同一个：小写，去掉空白和标点
    public static func key(_ s: String) -> String {
        String(String.UnicodeScalarView(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    /// 参考文献里的标题对上资料库里的哪一篇
    public static func match(_ title: String, in papers: [(id: String, title: String)]) -> String? {
        let k = key(title)
        guard k.count >= 6 else { return nil }
        var best: (String, Double)?
        for p in papers {
            let pk = key(p.title)
            guard !pk.isEmpty else { continue }
            let sim = pk == k ? 1 : ((pk.hasPrefix(k) || k.hasPrefix(pk)) && min(pk.count, k.count) >= 16 ? 0.95 : Fetcher.similarity(pk, k))
            if sim >= 0.88, sim > (best?.1 ?? 0) { best = (p.id, sim) }
        }
        return best?.0
    }

    /// 解析模型整理的关系（容忍多余文字）
    public static func parse(_ text: String) -> PaperLinks? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return nil }
        func s(_ o: [String: Any], _ k: String) -> String { ((o[k] as? String) ?? (o[k] as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        var l = PaperLinks()
        l.concepts = (d["concepts"] as? [[String: Any]] ?? []).compactMap { o in
            let n = s(o, "name"); return n.isEmpty ? nil : PaperLinks.Concept(name: n, kind: s(o, "kind"), note: s(o, "note"))
        }
        l.related = (d["related"] as? [[String: Any]] ?? []).compactMap { o in
            let t = s(o, "title"); return t.count < 4 ? nil : PaperLinks.Related(title: t, authors: s(o, "authors"), year: s(o, "year"), relation: s(o, "relation"), why: s(o, "why"))
        }
        return l.concepts.isEmpty && l.related.isEmpty ? nil : l
    }

    /// 把各篇论文的关系合成一张图。focus 给定时只画这篇论文周围的；否则画整个资料库：
    /// 理论/方法只保留连着两篇以上的（focus 模式全部保留），不在资料库里的被引论文只保留被两篇以上引用的
    public static func graph(papers: [(id: String, title: String)], links: [String: PaperLinks], focus: String? = nil) -> RelationGraph {
        var g = RelationGraph()
        var concept: [String: (name: String, kind: String, papers: Set<String>)] = [:]
        var refs: [String: (item: PaperLinks.Related, papers: Set<String>)] = [:]
        var cite: [GraphEdge] = []
        for (pid, l) in links {
            for c in l.concepts {
                let k = "c:" + key(c.name)
                concept[k, default: (c.name, c.kind, [])].papers.insert(pid)
            }
            for r in l.related {
                if let to = match(r.title, in: papers), to != pid { cite.append(GraphEdge(from: pid, to: to, label: r.relation)) }
                else { refs["r:" + key(r.title), default: (r, [])].papers.insert(pid) }
            }
        }
        var keep = Set<String>()
        if let f = focus {
            keep.insert(f)
            cite.filter { $0.from == f || $0.to == f }.forEach { keep.insert($0.from); keep.insert($0.to) }
            for (k, c) in concept where c.papers.contains(f) { keep.insert(k); c.papers.forEach { keep.insert($0) } }
            for (k, r) in refs where r.papers.contains(f) { keep.insert(k) }
        } else {
            links.keys.forEach { keep.insert($0) }
            for (k, c) in concept where c.papers.count >= 2 { keep.insert(k) }
            for (k, r) in refs where r.papers.count >= 2 { keep.insert(k) }
        }
        let titles = Dictionary(papers.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        for id in keep.sorted() {
            if let c = concept[id] { g.nodes.append(GraphNode(id: id, label: c.name, kind: "concept", sub: c.kind, weight: c.papers.count)) }
            else if let r = refs[id] { g.nodes.append(GraphNode(id: id, label: r.item.title, kind: "ref", sub: [r.item.authors, r.item.year].filter { !$0.isEmpty }.joined(separator: " "), weight: r.papers.count)) }
            else if let t = titles[id] { g.nodes.append(GraphNode(id: id, label: t, kind: "paper", sub: "", weight: 1)) }
        }
        let ids = Set(g.nodes.map(\.id))
        var seen = Set<GraphEdge>()
        func add(_ e: GraphEdge) { if ids.contains(e.from), ids.contains(e.to), seen.insert(e).inserted { g.edges.append(e) } }
        cite.forEach(add)
        for (k, c) in concept where ids.contains(k) { c.papers.sorted().forEach { add(GraphEdge(from: $0, to: k, label: "")) } }
        for (k, r) in refs where ids.contains(k) { r.papers.sorted().forEach { p in add(GraphEdge(from: p, to: k, label: links[p]?.related.first { key($0.title) == String(k.dropFirst(2)) }?.relation ?? "")) } }
        return g
    }

    /// 推荐接着读：被资料库里的论文引用、但资料库里没有的，按被几篇引用排序
    public static func readNext(papers: [(id: String, title: String)], links: [String: PaperLinks]) -> [ReadNext] {
        var refs: [String: ReadNext] = [:]
        for (pid, l) in links {
            for r in l.related where match(r.title, in: papers) == nil {
                let k = key(r.title)
                if refs[k] == nil { refs[k] = ReadNext(key: k, item: r, citedBy: []) }
                // 各篇给的信息不一样全：缺的作者、年份从别的论文那里补上
                if refs[k]?.item.authors.isEmpty == true { refs[k]?.item.authors = r.authors }
                if refs[k]?.item.year.isEmpty == true { refs[k]?.item.year = r.year }
                if refs[k]?.item.why.isEmpty == true { refs[k]?.item.why = r.why }
                if refs[k]?.citedBy.contains(pid) == false { refs[k]?.citedBy.append(pid) }
            }
        }
        return refs.values.sorted { ($0.citedBy.count, $1.item.title) > ($1.citedBy.count, $0.item.title) }
    }

    /// 力导向布局：连着的节点互相拉近，所有节点互相推开。结果在 [-1, 1] 的方框里，同样的输入得到同样的结果
    public static func layout(_ g: RelationGraph, iterations: Int = 300) -> [String: CGPoint] {
        let n = g.nodes.count
        guard n > 0 else { return [:] }
        if n == 1 { return [g.nodes[0].id: .zero] }
        let index = Dictionary(uniqueKeysWithValues: g.nodes.enumerated().map { ($1.id, $0) })
        var pos = (0..<n).map { i -> CGPoint in
            // 起点放在一圈螺旋上（不用随机数，保证每次一样）
            let a = Double(i) * 2.399963, r = 0.9 * (Double(i + 1) / Double(n)).squareRoot()
            return CGPoint(x: r * cos(a), y: r * sin(a))
        }
        let k = 1.6 / Double(n).squareRoot()
        let es = g.edges.compactMap { e -> (Int, Int)? in guard let a = index[e.from], let b = index[e.to], a != b else { return nil }; return (a, b) }
        var temp = 0.25
        for _ in 0..<iterations {
            var disp = [CGPoint](repeating: .zero, count: n)
            for i in 0..<n {
                for j in (i + 1)..<max(i + 1, n) {
                    var dx = pos[i].x - pos[j].x, dy = pos[i].y - pos[j].y
                    var d = (dx * dx + dy * dy).squareRoot()
                    if d < 1e-4 { dx = 0.01 * Double(i - j); dy = 0.01; d = (dx * dx + dy * dy).squareRoot() }
                    let f = k * k / d
                    disp[i].x += dx / d * f; disp[i].y += dy / d * f
                    disp[j].x -= dx / d * f; disp[j].y -= dy / d * f
                }
            }
            for (a, b) in es {
                let dx = pos[a].x - pos[b].x, dy = pos[a].y - pos[b].y
                let d = max((dx * dx + dy * dy).squareRoot(), 1e-4), f = d * d / k
                disp[a].x -= dx / d * f; disp[a].y -= dy / d * f
                disp[b].x += dx / d * f; disp[b].y += dy / d * f
            }
            for i in 0..<n {
                // 轻轻拉向中心，孤立的节点不会飘走
                disp[i].x -= pos[i].x * k * 0.6; disp[i].y -= pos[i].y * k * 0.6
                let d = max((disp[i].x * disp[i].x + disp[i].y * disp[i].y).squareRoot(), 1e-6)
                pos[i].x += disp[i].x / d * min(d, temp); pos[i].y += disp[i].y / d * min(d, temp)
            }
            temp = max(temp * 0.985, 0.003)
        }
        // 缩放到 [-1, 1]
        let xs = pos.map(\.x), ys = pos.map(\.y)
        let cx = (xs.min()! + xs.max()!) / 2, cy = (ys.min()! + ys.max()!) / 2
        let half = max((xs.max()! - xs.min()!) / 2, (ys.max()! - ys.min()!) / 2, 1e-6)
        return Dictionary(uniqueKeysWithValues: g.nodes.enumerated().map { ($1.id, CGPoint(x: (pos[$0].x - cx) / half, y: (pos[$0].y - cy) / half)) })
    }
}

// MARK: - 让模型整理关系

extension Engine {
    /// 给模型看的内容：开头部分加结尾部分（参考文献在最后），太长时去掉中间
    func linkSource(_ pid: String) -> String {
        let pages = self.pages(for: pid)?.raw ?? []
        let all = pages.enumerated().map { "[[P \($0 + 1)]]\n\($1)" }.joined(separator: "\n\n")
        let budget = min(config.maxChars, 70_000)
        return all.count <= budget ? all : String(all.prefix(budget / 2)) + "\n\n…（中间部分省略）…\n\n" + String(all.suffix(budget / 2))
    }

    /// 整理这篇论文和其他工作、理论的关系
    @discardableResult
    public func extractLinks(_ pid: String) -> LiveRun {
        start(kind: "links", pid: pid, title: "整理关联", key: "\(pid):links") { [unowned self] run in
            try await self.ensureText(pid, run)
            let brief = self.store.readString(pid, "summary.txt")
            let user = "论文题目：\(self.store.meta(pid)?.title ?? "")\n\n" + (brief.isEmpty ? "" : "<一段话总结>\n\(brief.prefix(1000))\n</一段话总结>\n\n") + "<论文原文>\n\(self.linkSource(pid))\n</论文原文>"
            let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_links.md")), LLMMessage(role: "user", text: user)])
            guard var l = Relations.parse(c.result.text) else { throw FetchError.failed("模型没有给出可用的结果，可以再试一次") }
            l.updated = Date().timeIntervalSince1970
            l.explains = self.store.links(pid)?.explains   // 重新整理时，解释过的内容留着
            self.store.saveLinks(pid, l)
            self.linksVersion += 1
            self.onPaperChanged?(pid)
        }
    }

    /// 给还没有整理过关系的论文逐篇整理（只处理已经有全文的）
    @discardableResult
    public func extractAllLinks() -> LiveRun {
        start(kind: "linksAll", pid: nil, title: "整理全部论文的关联", key: "linksAll") { [unowned self] run in
            let todo = self.store.library().order.filter { self.store.hasText($0) && self.store.links($0) == nil }
            run.total = todo.count
            for (i, pid) in todo.enumerated() {
                try Task.checkCancellation()
                await self.extractLinks(pid).wait()
                run.done = i + 1
            }
        }
    }

    /// 资料库里所有论文的关系
    public func allLinks() -> (papers: [(id: String, title: String)], links: [String: PaperLinks]) {
        let lib = store.library()
        let papers = lib.order.compactMap { id in lib.papers[id].map { (id, $0.title) } }
        var links: [String: PaperLinks] = [:]
        for (id, _) in papers { if let l = store.links(id) { links[id] = l } }
        return (papers, links)
    }
}

extension Engine {
    /// 把推荐的相关论文加进资料库（只有题目、作者、年份；之后自动找全文）。已经有同名的就返回那一篇
    public func addRelated(_ r: PaperLinks.Related) -> String {
        let lib = store.library()
        if let hit = Relations.match(r.title, in: lib.order.compactMap { id in lib.papers[id].map { (id, $0.title) } }) { return hit }
        var m = PaperMeta(id: CSVImport.paperID(title: r.title, url: ""), title: r.title)
        m.note = r.why
        if !r.authors.isEmpty { m.extra["作者"] = r.authors }
        if !r.year.isEmpty { m.extra["年份"] = r.year }
        store.upsert([m])
        linksVersion += 1
        return m.id
    }
}

// MARK: - 关联对话里的解释

extension Engine {
    /// 在"关联"的对话里解释：concept（解释这个概念）/ usage（它在这篇论文里怎么用）/ paper（介绍这篇相关论文）。
    /// 问题和回答都显示在关联对话里，可以接着追问；研究者点"加入笔记"才会记进笔记
    @discardableResult
    public func explainInLinks(_ pid: String, kind: String, name: String, related: PaperLinks.Related? = nil) -> LiveRun {
        let tid = thread(pid, kind: "links").id
        let title = store.meta(pid)?.title ?? ""
        store.logUsage("explain", name, paper: pid)
        switch kind {
        case "usage":
            return ask(pid, thread: tid, message: "「\(name)」在这篇论文里是怎么用的？用在哪一步、起什么作用、和通常的用法有什么不同。", display: "「\(name)」在这篇论文里怎么用？")
        case "paper":
            let r = related
            return ask(pid, thread: tid, message: "介绍一下论文《\(name)》，以及它和《\(title)》的关系。", display: "介绍一下《\(name)》", extra: { [weak self] in
                guard let self else { return "" }
                var abstract = ""
                if let hits = try? await Finder.run(FindQuery(source: "openalex", q: String(name.prefix(180))), apiKey: self.secrets.key(for: "openalex"), session: self.fetcher.session),
                   let best = hits.first(where: { Relations.match(name, in: [("x", $0.title)]) != nil }) { abstract = best.abstract }
                return "<相关论文《\(name)》>\n" + (abstract.isEmpty ? "（没有查到摘要）" : "摘要：\(abstract.prefix(3000))")
                    + "\n当前论文引用它的说明：\(r.map { "\($0.relation)。\($0.why)" } ?? "（无）")\n</相关论文>"
            })
        default:
            return ask(pid, thread: tid, message: "解释「\(name)」：它是什么、要解决什么问题、核心想法是什么；读懂这篇论文需要知道它的哪一点。", display: "解释「\(name)」")
        }
    }
}
