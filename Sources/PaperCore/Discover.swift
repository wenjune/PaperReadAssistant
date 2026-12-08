import Foundation

/// "发现"里的一条论文：来自 arXiv 每日更新、顶会顶刊检索或 CVF 官方列表
public struct FeedItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var authors: String
    public var abstract: String
    public var url: String
    public var pdfURL: String
    public var venue: String
    public var date: String
    /// 模型筛选的结果：相关度 0–5、一句话总结、与研究方向的关系
    public var score: Int?
    public var summary: String?
    public var reason: String?
    /// 被引次数（OpenAlex 提供）
    public var cited: Int?
    /// 这一条来自哪个检索源
    public var source: String?
}

public enum Discover {
    public static let categories: [(id: String, name: String)] = [
        ("cs.CV", "计算机视觉"), ("cs.GR", "图形学"), ("cs.LG", "机器学习"), ("cs.AI", "人工智能"), ("cs.CL", "自然语言处理"),
        ("cs.RO", "机器人"), ("cs.HC", "人机交互"), ("cs.MM", "多媒体"), ("cs.SI", "社会与信息网络"), ("cs.CY", "计算机与社会"),
    ]
    public static let venues = ["CVPR", "ICCV", "ECCV", "NeurIPS", "ICML", "ICLR", "SIGGRAPH", "SIGGRAPH Asia", "ACM TOG", "TPAMI", "IJCV", "3DV", "AAAI", "ACL", "CHI"]
    public static let cvfConfs = ["CVPR", "ICCV", "WACV"]

    static func clean(_ s: String) -> String {
        Rx(#"\s+"#).replace(s, " ").trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
    }

    public static func parseArxiv(_ xml: String) -> [FeedItem] {
        Rx(#"<entry>([\s\S]*?)</entry>"#).all(xml).compactMap { m in
            guard let r = Range(m.range(at: 1), in: xml) else { return nil }
            let e = String(xml[r])
            func tag(_ t: String) -> String { Rx("<\(t)[^>]*>([\\s\\S]*?)</\(t)>").groups(e)?[1].map(clean) ?? "" }
            guard let id = Rx(#"<id>[^<]*/abs/([^<v]+)(?:v\d+)?</id>"#).groups(e)?[1] else { return nil }
            let authors = Rx(#"<name>([^<]+)</name>"#).all(e).compactMap { Range($0.range(at: 1), in: e).map { String(e[$0]) } }
            let comment = tag("arxiv:comment")
            return FeedItem(id: "ax_\(id)", title: tag("title"), authors: authors.prefix(6).joined(separator: ", ") + (authors.count > 6 ? " 等" : ""),
                            abstract: tag("summary"), url: "https://arxiv.org/abs/\(id)", pdfURL: "https://arxiv.org/pdf/\(id)",
                            venue: comment.isEmpty ? "arXiv" : String(comment.prefix(80)), date: String(tag("published").prefix(10)))
        }
    }

    /// arXiv 接口要求请求之间留出间隔，这里每页 200 条、间隔 3 秒
    public static func arxivQuery(_ query: String, max: Int, session: URLSession, stopBefore: String? = nil, sortBy: String = "submittedDate") async throws -> [FeedItem] {
        var out: [FeedItem] = []
        var start = 0
        while start < max {
            var c = URLComponents(string: "https://export.arxiv.org/api/query")!
            c.queryItems = [URLQueryItem(name: "search_query", value: query), URLQueryItem(name: "sortBy", value: sortBy),
                            URLQueryItem(name: "sortOrder", value: "descending"), URLQueryItem(name: "start", value: "\(start)"),
                            URLQueryItem(name: "max_results", value: "\(min(200, max - start))")]
            let (data, resp) = try await session.data(from: c.url!)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw FetchError.failed("arXiv 返回 HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)，稍后再试") }
            let page = parseArxiv(String(decoding: data, as: UTF8.self))
            out += page
            if page.count < 200 { break }
            if let stop = stopBefore, let last = page.last, last.date < stop { break }
            start += 200
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        return out
    }

    /// 某个分类最近几天新提交的论文
    public static func arxivDaily(category: String, days: Int, session: URLSession) async throws -> [FeedItem] {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        let all = try await arxivQuery("cat:\(category)", max: days <= 1 ? 400 : days <= 3 ? 1000 : 2000, session: session,
                                       stopBefore: f.string(from: Date().addingTimeInterval(-Double(days + 3) * 86400)))
        // 周末不发布：以最新一篇的日期为准往前数
        guard let newest = all.first?.date, let d0 = f.date(from: newest) else { return all }
        let cutoff = f.string(from: d0.addingTimeInterval(-Double(days - 1) * 86400))
        return all.filter { $0.date >= cutoff }
    }

    /// 顶会顶刊：检索 arXiv 上作者在备注里写明被该会议或期刊录用的论文（开放获取，带摘要和 PDF）
    public static func arxivVenue(venue: String, year: Int, keyword: String, max: Int = 600, session: URLSession) async throws -> [FeedItem] {
        var q = "co:\"\(venue) \(year)\""
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        if !kw.isEmpty { q += " AND all:\"\(kw)\"" }
        return try await arxivQuery(q, max: max, session: session).map { var x = $0; x.venue = "\(venue) \(year)"; return x }
    }

    public static func parseCVF(_ html: String, conf: String, year: Int) -> [FeedItem] {
        var out: [FeedItem] = []
        let parts = html.components(separatedBy: "<dt class=\"ptitle\">").dropFirst()
        for p in parts {
            guard let g = Rx(#"<a href="([^"]+)">([^<]+)</a>"#).groups(p), let href = g[1], let title = g[2] else { continue }
            let pdf = Rx(#"href="([^"]+\.pdf)""#).groups(p)?[1] ?? ""
            let authors = Rx(#"name="query_author" value="([^"]+)""#).all(p).compactMap { Range($0.range(at: 1), in: p).map { String(p[$0]) } }
            let base = "https://openaccess.thecvf.com"
            out.append(FeedItem(id: "cvf_" + String(href.split(separator: "/").last ?? "").replacingOccurrences(of: ".html", with: ""),
                                title: clean(title), authors: authors.prefix(6).joined(separator: ", "), abstract: "",
                                url: base + href, pdfURL: pdf.isEmpty ? "" : base + pdf, venue: "\(conf) \(year)", date: "\(year)"))
        }
        return out
    }

    /// CVF 开放获取站上的完整录用列表（CVPR、ICCV、WACV），带 PDF 直链，没有摘要
    public static func cvf(conf: String, year: Int, session: URLSession) async throws -> [FeedItem] {
        guard let u = URL(string: "https://openaccess.thecvf.com/\(conf)\(year)?day=all") else { return [] }
        let (data, resp) = try await session.data(from: u)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw FetchError.failed("CVF 开放获取站上没有 \(conf) \(year) 的列表") }
        let items = parseCVF(String(decoding: data, as: UTF8.self), conf: conf, year: year)
        guard !items.isEmpty else { throw FetchError.failed("没有解析到论文，可能这一届还没有上线") }
        return items
    }

    /// 本地关键词筛选：逗号或换行分隔，命中任意一个即可；不区分大小写
    public static func filter(_ items: [FeedItem], keywords: String) -> [FeedItem] {
        let kws = keywords.lowercased().split(whereSeparator: { ",，;；\n".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !kws.isEmpty else { return items }
        return items.filter { it in
            let hay = (it.title + " " + it.abstract + " " + it.authors).lowercased()
            return kws.contains { hay.contains($0) }
        }
    }

    public static func digest(_ items: [FeedItem], title: String) -> String {
        var out = ["# \(title)\n", "共 \(items.count) 篇，按相关度排序。\n"]
        for it in items.sorted(by: { ($0.score ?? -1) > ($1.score ?? -1) }) {
            out.append("## \(it.title)\n\n- 相关度：\(it.score.map { "\($0)/5" } ?? "未评")　来源：\(it.venue) \(it.date)\n- 作者：\(it.authors)\n- 链接：\(it.url)"
                + (it.summary.map { "\n- 一句话：\($0)" } ?? "") + (it.reason.map { "\n- 与我的方向：\($0)" } ?? "") + "\n")
        }
        return out.joined(separator: "\n")
    }
}

extension Engine {
    /// 让读论文的模型（低思考强度）按研究方向给一批论文打相关度并写一句话总结。每 20 篇一次调用，边出结果边回调。
    @discardableResult
    public func screen(_ items: [FeedItem], onUpdate: @escaping @MainActor ([FeedItem]) -> Void) -> LiveRun {
        start(kind: "screen", pid: nil, title: "AI 筛选与总结（\(items.count) 篇）", key: nil) { [unowned self] run in
            run.total = (items.count + 19) / 20
            _ = try await self.screenBatches(run, items, target: "研究者的研究方向：\(self.config.focus)", countProgress: true, onUpdate: onUpdate)
        }
    }

    /// 每 20 篇一次调用，按 target（研究方向，或者这次要找的论文和入选标准）打相关度
    func screenBatches(_ run: LiveRun, _ items: [FeedItem], target: String, countProgress: Bool = false,
                       onUpdate: @escaping @MainActor ([FeedItem]) -> Void) async throws -> [FeedItem] {
        do {
            var result = items
            let batches = stride(from: 0, to: items.count, by: 20).map { Array(items[$0..<min($0 + 20, items.count)]) }
            let system = self.prompts.text("_screen.md").replacingOccurrences(of: "{{focus}}", with: target)
            // 各批互不依赖，同时发出去（同时进行的调用数由设置里的并发数限制）
            try await withThrowingTaskGroup(of: String.self) { group in
                for (b, batch) in batches.enumerated() {
                    let list = batch.enumerated().map { i, it in
                        "[\(b * 20 + i)] \(it.title)\n\(it.abstract.isEmpty ? "（没有摘要，只根据标题判断）" : String(it.abstract.prefix(1500)))"
                    }.joined(separator: "\n\n")
                    group.addTask { @MainActor in
                        try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: list)]) { _ in }.result.text
                    }
                }
                var finished = 0
                for try await text in group {
                    for (i, score, summary, reason) in Engine.parseScreen(text) where result.indices.contains(i) {
                        result[i].score = score
                        result[i].summary = summary
                        result[i].reason = reason
                    }
                    finished += 1
                    if countProgress { run.done = finished }
                    onUpdate(result)
                }
            }
            return result
        }
    }

    /// 模型输出是 JSON 数组；容忍前后多余的文字和代码块标记
    public nonisolated static func parseScreen(_ text: String) -> [(Int, Int, String, String)] {
        guard let a = text.firstIndex(of: "["), let b = text.lastIndex(of: "]"), a < b,
              let arr = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [[String: Any]] else { return [] }
        return arr.compactMap { d in
            guard let i = (d["i"] as? Int) ?? (d["i"] as? String).flatMap(Int.init) else { return nil }
            let s = (d["score"] as? Int) ?? Int((d["score"] as? Double) ?? 0)
            return (i, min(5, max(0, s)), d["summary"] as? String ?? "", d["reason"] as? String ?? "")
        }
    }

    /// 把选中的论文加入资料库。摘要和筛选结论写进备注，方便之后阅读时参考。
    @discardableResult
    public func addFeedItems(_ items: [FeedItem]) -> [String] {
        let rows = items.map { it -> PaperMeta in
            var m = PaperMeta(id: it.id.hasPrefix("ax_") ? it.id : CSVImport.paperID(title: it.title, url: it.url), title: it.title)
            m.url = it.url
            m.pdfURL = it.pdfURL
            m.venue = it.venue
            m.note = it.summary ?? String(it.abstract.prefix(300))
            if let r = it.reason, !r.isEmpty, r != "无关" { m.extra["入选理由"] = r }
            if let c = it.cited { m.extra["被引"] = "\(c)" }
            if !it.authors.isEmpty { m.extra["作者"] = it.authors }
            if let s = it.score { m.extra["筛选相关度"] = "\(s)/5" }
            return m
        }
        return store.upsert(rows).ids
    }

    public func saveFeed(_ key: String, _ items: [FeedItem]) {
        store.writeJSON(items, to: store.root.appendingPathComponent("feeds/\(key).json"))
    }

    /// 上一次找论文的计划（要求的理解、入选标准、检索式），重新打开时还能看到是怎么找的
    public func savePlan(_ key: String, _ plan: FindPlan) {
        store.writeJSON(plan, to: store.root.appendingPathComponent("feeds/\(key)-plan.json"))
    }

    public func loadPlan(_ key: String) -> FindPlan? {
        store.readJSON(FindPlan.self, from: store.root.appendingPathComponent("feeds/\(key)-plan.json"))
    }

    public func loadFeed(_ key: String) -> [FeedItem] {
        store.readJSON([FeedItem].self, from: store.root.appendingPathComponent("feeds/\(key).json")) ?? []
    }
}
