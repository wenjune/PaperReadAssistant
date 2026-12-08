import Foundation

/// 一条检索式和它的执行结果
public struct FindQuery: Codable, Hashable, Sendable, Identifiable {
    public var id: String = UUID().uuidString
    /// openalex 或 arxiv
    public var source: String
    public var q: String
    public var yearFrom: Int?
    /// relevance（默认）、cited、recent
    public var sort: String?
    /// arXiv 分类
    public var cat: String?
    public var hits: Int?
    public var error: String?
    /// 第几轮检索：1 是最初的计划，2 是模型看过第一轮结果后补的
    public var round: Int?

    public init(source: String, q: String, yearFrom: Int? = nil, sort: String? = nil, cat: String? = nil) {
        self.source = source
        self.q = q
        self.yearFrom = yearFrom
        self.sort = sort
        self.cat = cat
    }
}

/// 找论文的计划：模型对要求的理解、入选标准、检索式。研究者能看到并修改每一项
public struct FindPlan: Codable, Hashable, Sendable {
    public var understanding = ""
    public var criteria: [String] = []
    public var queries: [FindQuery] = []
    /// 知网专业检索式（知网没有开放接口，由研究者自己去检索）
    public var cnki = ""
    /// 补充检索的理由（每一轮一句）
    public var note = ""
    /// 检索结束后模型写的检索报告：分主题梳理、推荐阅读顺序、还缺什么
    public var report = ""
    /// 按标题或链接直接查：不补搜、不按标准打分，按和输入的相似程度排序
    public var direct = false
    public init() {}
}

/// 按要求找论文。论文只来自检索接口，模型只负责拟检索式和按摘要筛选，不会凭记忆列论文。
public enum Finder {
    nonisolated(unsafe) public static var openAlexBase = "https://api.openalex.org"
    nonisolated(unsafe) public static var retryScale = 1.0
    static let arxivIDRx = Rx(#"arxiv\.org/(?:abs|pdf)/(\d{4}\.\d{4,5})|10\.48550/arxiv\.(\d{4}\.\d{4,5})"#, [.caseInsensitive])

    /// 模型输出的计划是一个 JSON 对象；容忍前后多余的文字和代码块标记
    public static func parsePlan(_ text: String) -> FindPlan? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return nil }
        var p = FindPlan()
        p.understanding = d["understanding"] as? String ?? ""
        p.criteria = (d["criteria"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        p.cnki = (d["cnki"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        for q in d["queries"] as? [[String: Any]] ?? [] {
            let src = (q["source"] as? String ?? "openalex").lowercased(), text = (q["q"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard ["openalex", "arxiv", "web"].contains(src), !text.isEmpty else { continue }
            let year = (q["year_from"] as? Int) ?? (q["year_from"] as? String).flatMap(Int.init)
            p.queries.append(FindQuery(source: src, q: text, yearFrom: year.flatMap { (1900...2100).contains($0) ? $0 : nil },
                                       sort: q["sort"] as? String, cat: (q["cat"] as? String).flatMap { $0.isEmpty ? nil : $0 }))
        }
        p.queries = Array(p.queries.prefix(7))
        return p.queries.isEmpty ? nil : p
    }

    /// 没有配置模型、或者模型没给出可用的计划时：直接拿原话当检索词
    /// 输入是链接、DOI、arXiv 编号或者一个论文标题时，直接查，不用模型拟检索式
    public static func directPlan(_ input: String, force: Bool = false) -> FindPlan? {
        let t = (force ? input.replacingOccurrences(of: "\n", with: " ") : input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains("\n") else { return nil }
        var p = FindPlan()
        p.direct = true
        p.criteria = ["和输入的标题或链接对应的论文"]
        let low = t.lowercased()
        if low.hasPrefix("http") || low.hasPrefix("www.") || low.hasPrefix("doi:") || t.range(of: #"^10\.\d{4,9}/\S+$"#, options: .regularExpression) != nil
            || t.range(of: #"^(arxiv:)?\d{4}\.\d{4,5}(v\d+)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            p.understanding = "按链接或编号直接查找"
            let id = t.replacingOccurrences(of: "arxiv:", with: "", options: .caseInsensitive)
            if let g = arxivIDRx.groups(t), let ax = g[1] ?? g[2] { p.queries.append(FindQuery(source: "arxiv", q: "id:" + ax)) }
            else if id.range(of: #"^\d{4}\.\d{4,5}"#, options: .regularExpression) != nil { p.queries.append(FindQuery(source: "arxiv", q: "id:" + id)) }
            if let d = t.range(of: #"10\.\d{4,9}/[^\s?#]+"#, options: .regularExpression) { p.queries.append(FindQuery(source: "openalex", q: String(t[d]))) }
            p.queries.append(FindQuery(source: "web", q: String(t.prefix(120))))
            return p
        }
        // 像一个标题：不长、没有"找/关于/近几年"这类描述要求的词
        let wantWords = ["找", "关于", "有关", "相关的", "近年", "近几年", "近三年", "近五年", "近十年", "最近", "推荐", "哪些", "帮我", "要求", "最好", "综述类", "方面的", "论文", "文献", "有没有"]
        let ascii = t.unicodeScalars.allSatisfy { $0.isASCII }
        let looksTitle = ascii ? (t.split(separator: " ").count >= 3 && t.count <= 250 && !["papers", "find ", "studies on", "work on", "recent ", "that use", "looking for", "related to", "in the last"].contains { low.contains($0) }) : (t.count <= 80 && !wantWords.contains { t.contains($0) })
        guard looksTitle || force else { return nil }
        p.understanding = "按标题查找（也会列出标题相近的论文）"
        p.queries = [FindQuery(source: "openalex", q: String(t.prefix(200))), FindQuery(source: "web", q: "\"" + String(t.prefix(110)) + "\"")]
        if ascii { p.queries.append(FindQuery(source: "arxiv", q: "ti:\"" + t.replacingOccurrences(of: "\"", with: "") + "\"")) }
        return p   // 中文标题会在 applySources 里补上勾选的中文来源
    }


    /// 检索来源清单。接口类（arXiv、OpenAlex）直接查它们的接口；站点类用网络搜索加 site: 限定到这个站点。
    /// 研究者在设置里勾选用哪些：关掉的来源不会去查，也不会让模型为它拟检索式，省时间和额度
    public struct Source: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        /// 站点域名（接口类和"不限站点"为空）
        public var site: String
        public var chinese = false
        public var hint = ""
    }
    public static let sources: [Source] = [
        Source(id: "openalex", name: "OpenAlex", site: "", hint: "各学科的期刊和会议论文（接口）"),
        Source(id: "arxiv", name: "arXiv", site: "", hint: "预印本（接口）"),
        Source(id: "web", name: "网络搜索（不限站点）", site: "", hint: "覆盖面最广，也最杂"),
        Source(id: "openreview", name: "OpenReview", site: "openreview.net"),
        Source(id: "acm", name: "ACM Digital Library", site: "dl.acm.org"),
        Source(id: "cvf", name: "CVF Open Access", site: "openaccess.thecvf.com"),
        Source(id: "ieee", name: "IEEE Xplore", site: "ieeexplore.ieee.org"),
        Source(id: "springer", name: "Springer", site: "link.springer.com"),
        Source(id: "sciencedirect", name: "ScienceDirect", site: "sciencedirect.com"),
        Source(id: "wiley", name: "Wiley", site: "onlinelibrary.wiley.com"),
        Source(id: "tandf", name: "Taylor & Francis", site: "tandfonline.com"),
        Source(id: "sage", name: "SAGE", site: "journals.sagepub.com"),
        Source(id: "pubmed", name: "PubMed", site: "pubmed.ncbi.nlm.nih.gov"),
        Source(id: "ssrn", name: "SSRN", site: "ssrn.com"),
        Source(id: "semantic", name: "Semantic Scholar", site: "semanticscholar.org"),
        Source(id: "dblp", name: "DBLP", site: "dblp.org"),
        Source(id: "gscholar", name: "Google 学术", site: "scholar.google.com", hint: "网络搜索不一定收录它的结果页"),
        Source(id: "cnki", name: "知网", site: "cnki.net", chinese: true),
        Source(id: "wanfang", name: "万方", site: "wanfangdata.com.cn", chinese: true),
        Source(id: "cqvip", name: "维普", site: "cqvip.com", chinese: true),
        Source(id: "baidu", name: "百度学术", site: "xueshu.baidu.com", chinese: true),
        Source(id: "cssci", name: "国家哲学社会科学文献中心", site: "ncpssd.cn", chinese: true),
    ]

    /// 链接属于来源清单里的哪个站点（用清单里的名字，比网页自己报的站名干净）
    public static func siteName(_ url: String) -> String? {
        guard let host = URL(string: url)?.host else { return nil }
        return sources.first { !$0.site.isEmpty && (host == $0.site || host.hasSuffix("." + $0.site) || host.hasSuffix($0.site)) }?.name
    }

    /// 只能看到题录、全文要研究者自己登录下载的站点
    public static func entryOnly(_ url: String) -> Bool {
        ["cnki.net", "cnki.com.cn", "wanfangdata", "cqvip.com", "xueshu.baidu.com", "ncpssd.cn"].contains(where: url.contains)
    }

    /// 给模型看的"可以用哪些来源"
    public static func sourceLine(off: Set<String>) -> String {
        let on = sources.filter { !off.contains($0.id) }
        let apis = on.filter { ["openalex", "arxiv"].contains($0.id) }.map(\.id)
        let sites = on.filter { !$0.site.isEmpty }.map { "\($0.site)（\($0.name)）" }
        return "这次可以用的来源（没有列出的不要用）：" + (apis + (on.contains { $0.id == "web" } ? ["web（不限站点）"] : [])).joined(separator: "、")
            + (sites.isEmpty ? "" : "；web 加 site: 可以限定到：" + sites.joined(separator: "、"))
    }

    /// 按来源清单筛掉不该查的检索式，并保证用中文找时到勾选的中文来源各查一次
    public static func applySources(_ plan: inout FindPlan, off: Set<String>, requirement: String, hasWeb: Bool) {
        func site(_ q: String) -> String? { Rx(#"site:\s*([A-Za-z0-9.\-]+)"#).groups(q)?[1] }
        plan.queries.removeAll { q in
            switch q.source {
            case "openalex", "arxiv": return off.contains(q.source)
            case "web":
                guard hasWeb else { return true }
                guard let d = site(q.q) else { return off.contains("web") }
                // 限定到某个站点：这个站点在清单里而且被关掉了，就不查
                if let s = sources.first(where: { !$0.site.isEmpty && (d.hasSuffix($0.site) || $0.site.hasSuffix(d)) }) { return off.contains(s.id) }
                return off.contains("web")
            default: return false
            }
        }
        guard hasWeb, hasChinese(requirement) else { return }
        let kw = String(requirement.replacingOccurrences(of: "\n", with: " ").prefix(plan.direct ? 90 : 40))
        for s in sources where s.chinese && !off.contains(s.id) && !plan.queries.contains(where: { $0.q.contains(s.site) }) {
            plan.queries.append(FindQuery(source: "web", q: "\(kw) site:\(s.site)"))
        }
    }
    static func hasChinese(_ s: String) -> Bool { s.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF } }

    /// 标题和输入有多像（0–1），按词重合
    public static func similarity(_ a: String, _ b: String) -> Double {
        func toks(_ s: String) -> Set<String> {
            let l = s.lowercased()
            if l.unicodeScalars.contains(where: { $0.value > 0x2E80 }) { return Set(l.map(String.init).filter { $0.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)).count > 0 }) }
            return Set(l.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        }
        let x = toks(a), y = toks(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        return Double(x.intersection(y).count) / Double(max(x.count, y.count))
    }

    public static func fallbackPlan(_ requirement: String) -> FindPlan {
        var p = FindPlan()
        let q = requirement.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        p.understanding = "直接用你输入的文字检索（没有经过模型拟定检索式）"
        p.queries = [FindQuery(source: "openalex", q: String(q.prefix(200)))]
        let ascii = q.unicodeScalars.allSatisfy { $0.isASCII }
        if ascii { p.queries.append(FindQuery(source: "arxiv", q: "all:" + q.split(separator: " ").prefix(6).joined(separator: " AND all:"))) }
        return p
    }

    /// 网络搜索用的服务：目前是 DeepSeek 的搜索接口（POST /v1/tools/search）
    public struct WebSearch: Sendable {
        public var endpoint: URL
        public var apiKey: String
        public init(endpoint: URL, apiKey: String) { self.endpoint = endpoint; self.apiKey = apiKey }
    }

    /// 从已配置的服务商里找一个能做网络搜索的
    public static func webSearch(_ cfg: AppConfig, secrets: SecretStore) -> WebSearch? {
        for p in cfg.providers {
            guard let u = URL(string: p.baseURL), let host = u.host, host.hasSuffix("deepseek.com") || p.preset == "deepseek" else { continue }
            let key = secrets.key(for: p.id)
            guard !key.isEmpty, let ep = URL(string: "\(u.scheme ?? "https")://\(host)/v1/tools/search") else { continue }
            return WebSearch(endpoint: ep, apiKey: key)
        }
        return nil
    }

    public static func run(_ q: FindQuery, apiKey: String, web: WebSearch? = nil, question: String = "", session: URLSession) async throws -> [FeedItem] {
        switch q.source {
        case "arxiv": return try await arxiv(q, session: session)
        case "web":
            guard let web else { throw FetchError.failed("网络搜索需要 DeepSeek 的 Key（在设置里添加 DeepSeek 服务商）") }
            return try await self.web(q, web, question: question, session: session)
        case "cites", "refs":
            // 顺着引用找：cites = 引用了这篇的后续工作，refs = 这篇引用的前作。q 是 OpenAlex 的编号（W 开头）
            guard let w = q.q.split(separator: "_").last.map(String.init), w.hasPrefix("W") else { throw FetchError.failed("顺着引用找需要 OpenAlex 的论文编号") }
            return try await openAlex(q, apiKey: apiKey, session: session, filter: (q.source == "cites" ? "cites:" : "cited_by:") + w)
        default: return try await openAlex(q, apiKey: apiKey, session: session)
        }
    }

    static func web(_ q: FindQuery, _ ws: WebSearch, question: String, session: URLSession) async throws -> [FeedItem] {
        var req = URLRequest(url: ws.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 40
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(ws.apiKey)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = ["query": String(q.q.prefix(128)), "count": 20]
        let ori = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ori.isEmpty { body["ori_question"] = String(ori.prefix(128)) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw FetchError.failed("网络搜索返回 HTTP \(code)：\(LLMClient.errorText(data).prefix(120))") }
        return try parseWeb(data, yearFrom: q.yearFrom)
    }

    /// 网络搜索的结果不一定是论文（也可能是新闻、博客、目录页），后面按入选标准筛选时会剔除
    public static func parseWeb(_ data: Data, yearFrom: Int? = nil) throws -> [FeedItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let results = obj["results"] as? [[String: Any]] else {
            throw FetchError.failed("网络搜索返回的不是预期的数据")
        }
        return results.compactMap { r in
            guard let title = (r["title"] as? String).map(Discover.clean), !title.isEmpty, let url = r["url"] as? String, !url.isEmpty else { return nil }
            let date = String((r["date"] as? String ?? "").prefix(10))
            if let y = yearFrom, date.count >= 4, let year = Int(date.prefix(4)), year < y { return nil }
            let text = (r["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (r["snippet"] as? String ?? "")
            var it = FeedItem(id: "web_" + String(titleKey(url).suffix(40)), title: title, authors: "", abstract: Discover.clean(text), url: url, pdfURL: url.lowercased().hasSuffix(".pdf") ? url : "",
                              venue: [Finder.siteName(url) ?? r["site_name"] as? String ?? URL(string: url)?.host ?? "", String(date.prefix(4))].filter { !$0.isEmpty }.joined(separator: " "), date: date)
            if let g = arxivIDRx.groups(url), let ax = g[1] ?? g[2] {
                it.id = "ax_\(ax)"
                it.pdfURL = "https://arxiv.org/pdf/\(ax)"
                it.url = "https://arxiv.org/abs/\(ax)"
            }
            it.source = "网络"
            return it
        }
    }

    /// 第二轮：模型看过第一轮的结果后补充的检索式。输出 {"note": "...", "queries": [...]}
    public static func parseMore(_ text: String) -> (note: String, queries: [FindQuery]) {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return ("", []) }
        var qs: [FindQuery] = []
        for q in d["queries"] as? [[String: Any]] ?? [] {
            let src = (q["source"] as? String ?? "web").lowercased(), t = (q["q"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard ["openalex", "arxiv", "web", "cites", "refs"].contains(src), !t.isEmpty else { continue }
            var fq = FindQuery(source: src, q: t, yearFrom: (q["year_from"] as? Int) ?? (q["year_from"] as? String).flatMap(Int.init), sort: q["sort"] as? String, cat: q["cat"] as? String)
            fq.round = 2
            qs.append(fq)
        }
        return (d["note"] as? String ?? "", Array(qs.prefix(4)))
    }

    static func arxiv(_ q: FindQuery, session: URLSession) async throws -> [FeedItem] {
        if q.q.hasPrefix("id:") {
            // 按编号直接取
            var c = URLComponents(string: "https://export.arxiv.org/api/query")!
            c.queryItems = [URLQueryItem(name: "id_list", value: String(q.q.dropFirst(3)))]
            let (data, resp) = try await session.data(from: c.url!)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw FetchError.failed("arXiv 返回 HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)") }
            return Discover.parseArxiv(String(decoding: data, as: UTF8.self))
        }
        var query = q.q
        if let c = q.cat, !query.contains("cat:") { query = "(\(query)) AND cat:\(c)" }
        var items = try await Discover.arxivQuery(query, max: 25, session: session, sortBy: q.sort == "recent" ? "submittedDate" : "relevance")
        if let y = q.yearFrom { items = items.filter { $0.date >= "\(y)" } }
        return items.map {
            var it = $0
            it.source = "arXiv"
            // 作者备注里写明了会议或期刊的保留，其余（页数、图表数之类）统一显示成 arXiv 加年份
            if !Discover.venues.contains(where: { it.venue.localizedCaseInsensitiveContains($0) }) { it.venue = "arXiv " + it.date.prefix(4) }
            return it
        }
    }

    static func openAlex(_ q: FindQuery, apiKey: String, session: URLSession, filter: String? = nil) async throws -> [FeedItem] {
        guard var c = URLComponents(string: openAlexBase + "/works") else { throw FetchError.failed("OpenAlex 地址无效") }
        c.queryItems = [URLQueryItem(name: "per-page", value: "25"),
                        URLQueryItem(name: "select", value: "id,title,publication_year,publication_date,cited_by_count,doi,type,best_oa_location,primary_location,abstract_inverted_index,authorships")]
        if filter == nil { c.queryItems?.append(URLQueryItem(name: "search", value: q.q)) }
        let filters = [filter, q.yearFrom.map { "publication_year:>\($0 - 1)" }].compactMap { $0 }
        if !filters.isEmpty { c.queryItems?.append(URLQueryItem(name: "filter", value: filters.joined(separator: ","))) }
        if filter != nil, q.sort == nil { c.queryItems?.append(URLQueryItem(name: "sort", value: "cited_by_count:desc")) }
        if q.sort == "cited" { c.queryItems?.append(URLQueryItem(name: "sort", value: "cited_by_count:desc")) }
        if q.sort == "recent" { c.queryItems?.append(URLQueryItem(name: "sort", value: "publication_date:desc")) }
        if !apiKey.isEmpty { c.queryItems?.append(URLQueryItem(name: "api_key", value: apiKey)) }
        guard let url = c.url else { throw FetchError.failed("检索式无法编码") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        var (data, resp) = try await session.data(for: req)
        var code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        if code == 429 {
            // 429 既可能是一时的限流，也可能是当天的额度用完：先等一下重试一次
            try await Task.sleep(nanoseconds: UInt64(2e9 * retryScale))
            (data, resp) = try await session.data(for: req)
            code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        }
        if code == 429 { throw FetchError.failed(apiKey.isEmpty ? "OpenAlex 限流或额度用完了（没有 Key 时和同一网络的人共用每天的免费额度）。稍后再试，或者点右上角填一个免费的 OpenAlex Key" : "OpenAlex 限流或今天的额度用完了，稍后再试") }
        guard code == 200 else { throw FetchError.failed("OpenAlex 返回 HTTP \(code)") }
        return try parseOpenAlex(data)
    }

    /// 解析 OpenAlex 的检索结果。返回的不是 JSON（例如被拦截返回了网页）时报错，而不是当成"没有结果"
    public static func parseOpenAlex(_ data: Data) throws -> [FeedItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let results = obj["results"] as? [[String: Any]] else {
            throw FetchError.failed("OpenAlex 返回的不是预期的数据")
        }
        return results.compactMap { w in
            guard let title = (w["title"] as? String).map(Discover.clean), !title.isEmpty, let wid = (w["id"] as? String)?.split(separator: "/").last else { return nil }
            let primary = w["primary_location"] as? [String: Any] ?? [:], best = w["best_oa_location"] as? [String: Any] ?? [:]
            let doi = w["doi"] as? String ?? ""
            let landing = [primary["landing_page_url"], best["landing_page_url"]].compactMap { $0 as? String }
            let year = w["publication_year"] as? Int
            var it = FeedItem(id: "oa_\(wid)", title: title, authors: "", abstract: abstract(w["abstract_inverted_index"] as? [String: [Int]]), url: doi.isEmpty ? (landing.first ?? "https://openalex.org/\(wid)") : doi,
                              pdfURL: best["pdf_url"] as? String ?? "", venue: "", date: w["publication_date"] as? String ?? year.map(String.init) ?? "")
            // 预印本在 arXiv 上的，用 arXiv 的编号和 PDF（和从 arXiv 检索到的同一篇能对上）
            if let g = ([doi] + landing).lazy.compactMap({ arxivIDRx.groups($0) }).first, let ax = g[1] ?? g[2] {
                it.id = "ax_\(ax)"
                it.pdfURL = "https://arxiv.org/pdf/\(ax)"
                if doi.isEmpty || doi.lowercased().contains("arxiv") { it.url = "https://arxiv.org/abs/\(ax)" }
            }
            let names = (w["authorships"] as? [[String: Any]] ?? []).compactMap { ($0["author"] as? [String: Any])?["display_name"] as? String }
            it.authors = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? " 等" : "")
            let source = (primary["source"] as? [String: Any])?["display_name"] as? String ?? (it.id.hasPrefix("ax_") ? "arXiv" : "")
            it.venue = [source, year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            it.cited = w["cited_by_count"] as? Int
            it.source = "OpenAlex"
            return it
        }
    }

    /// OpenAlex 的摘要是倒排索引（词 → 出现的位置），还原成文字
    static func abstract(_ inv: [String: [Int]]?) -> String {
        guard let inv, !inv.isEmpty else { return "" }
        var words: [(Int, String)] = []
        for (w, ps) in inv { for p in ps { words.append((p, w)) } }
        return words.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: " ")
    }

    static func titleKey(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// 合并多条检索式的结果：同一篇（编号、DOI 或标题相同）只留一条，保留信息更全的那条。顺序是各检索式的结果轮流取，避免第一条检索式占满前排
    public static func merge(_ lists: [[FeedItem]]) -> [FeedItem] {
        var out: [FeedItem] = [], index: [String: Int] = [:]
        for i in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where i < list.count {
                let it = list[i]
                let keys = [it.id, it.url.lowercased(), "t:" + titleKey(it.title)].filter { $0.count > 3 }
                if let at = keys.lazy.compactMap({ index[$0] }).first {
                    var cur = out[at]
                    if cur.abstract.isEmpty { cur.abstract = it.abstract }
                    if cur.pdfURL.isEmpty { cur.pdfURL = it.pdfURL }
                    if cur.cited == nil { cur.cited = it.cited }
                    if !cur.id.hasPrefix("ax_"), it.id.hasPrefix("ax_") { cur.id = it.id }
                    out[at] = cur
                    for k in keys { index[k] = at }
                } else {
                    for k in keys { index[k] = out.count }
                    out.append(it)
                }
            }
        }
        return out
    }
}

extension Engine {
    /// 按要求找论文：理解要求并拟定检索式 → 执行检索 → 合并去重 → 按入选标准逐篇打分。
    /// 每一步的结果都通过回调交给界面：研究者能看到模型怎么理解的、用了哪些检索式、各命中多少篇，并可以改了检索式重来（传入 plan）。
    @discardableResult
    public func find(_ requirement: String, mode: String = "auto", plan given: FindPlan? = nil,
                     onPlan: @escaping @MainActor (FindPlan) -> Void, onItems: @escaping @MainActor ([FeedItem]) -> Void) -> LiveRun {
        start(kind: "find", pid: nil, title: "找论文", key: "find") { [unowned self] run in
            run.total = 3
            // mode：title 按标题（或链接、编号）直接查；topic 按关键词或要求，由模型拟检索式；auto 自动判断
            let direct = given != nil || mode == "topic" ? nil : Finder.directPlan(requirement, force: mode == "title")
            var plan = given ?? direct ?? Finder.fallbackPlan(requirement)
            if direct != nil { run.addLog(plan.understanding) }
            if given == nil, direct == nil, self.config.isConfigured {
                run.addLog("理解要求，拟定检索式…")
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                let focus = self.config.focus.trimmingCharacters(in: .whitespacesAndNewlines)
                let system = self.prompts.text("_find_plan.md")
                    .replacingOccurrences(of: "{{today}}", with: f.string(from: Date())).replacingOccurrences(of: "{{focus}}", with: focus.isEmpty ? "未填写" : focus)
                do {
                    let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: system + "\n\n" + Finder.sourceLine(off: Set(self.config.sourcesOff))), LLMMessage(role: "user", text: requirement)], onEvent: { _ in })
                    if let p = Finder.parsePlan(c.result.text) { plan = p } else { run.addLog("模型没有给出可用的检索计划，改用原话直接检索") }
                } catch let e as LLMError where e.isAuth {
                    // Key 不对时不要悄悄退回到原话检索，那样结果很差又看不出原因
                    throw FetchError.failed("模型调用失败：\(e.localizedDescription)。请在设置里检查 API Key")
                } catch is CancellationError { throw CancellationError() } catch {
                    run.addLog("拟定检索式失败（\(error.localizedDescription)），改用原话直接检索")
                }
                try Task.checkCancellation()
            }
            let web = Finder.webSearch(self.config, secrets: self.secrets)
            // 按设置里的来源清单筛选；用中文找时，保证到勾选的中文来源各查一次
            if given == nil { Finder.applySources(&plan, off: Set(self.config.sourcesOff), requirement: requirement, hasWeb: web != nil) }
            else if web == nil { plan.queries.removeAll { $0.source == "web" } }
            guard !plan.queries.isEmpty else { throw FetchError.failed("没有可用的检索来源：请在「设置 → 来源」里至少勾选一个" + (web == nil ? "（站点类来源需要配置 DeepSeek 的 Key 才能用网络搜索）" : "")) }
            plan.queries.removeAll { $0.round == 2 }
            for i in plan.queries.indices { plan.queries[i].hits = nil; plan.queries[i].error = nil }
            plan.report = ""
            onPlan(plan)
            run.done = 1

            let key = self.secrets.key(for: "openalex")
            var lists: [[FeedItem]] = []
            func execute(_ range: Range<Int>) async throws {
                for i in range {
                    try Task.checkCancellation()
                    do {
                        let got = try await Finder.run(plan.queries[i], apiKey: key, web: web, question: requirement, session: self.fetcher.session)
                        plan.queries[i].hits = got.count
                        lists.append(got)
                    } catch is CancellationError { throw CancellationError() } catch { plan.queries[i].error = error.localizedDescription }
                    await onPlan(plan)
                }
            }
            run.addLog("检索 \(plan.queries.count) 条检索式" + (web == nil ? "（没有可用的网络搜索）…" : "，包括网络搜索…"))
            try await execute(0..<plan.queries.count)
            var items = Finder.merge(lists)

            // 之后几轮：让模型看已经找到了什么、缺了什么，再补检索式或顺着引用找（像人检索时那样边看结果边调整），最多 3 轮
            if self.config.isConfigured, given == nil, !plan.direct {
                var notes: [String] = []
                for round in 2...4 {
                    try Task.checkCancellation()
                    run.addLog("第 \(round) 轮：看已经找到的结果，判断还缺什么…")
                    let found = items.prefix(50).enumerated().map { i, it in
                        "[\(i)] \(it.title)（\(it.venue)\(it.cited.map { "，被引 \($0)" } ?? "")）" + (it.id.hasPrefix("oa_") ? " 编号 \(it.id.dropFirst(3))" : "")
                    }.joined(separator: "\n")
                    let ran = plan.queries.map { "- [\($0.source)] \($0.q) → \($0.error == nil ? "\($0.hits ?? 0) 条" : "失败")" }.joined(separator: "\n")
                    let user = "研究者的要求：\(requirement)\n入选标准：\n" + plan.criteria.map { "- " + $0 }.joined(separator: "\n")
                        + "\n\n已经执行的检索（共 \(round - 1) 轮）：\n\(ran)\n\n目前找到 \(items.count) 篇，前 50 篇：\n\(found.isEmpty ? "（没有）" : found)"
                    let sys = self.prompts.text("_find_more.md").replacingOccurrences(of: "{{web}}", with: web == nil ? "不可用，不要用 web" : "可用")
                    guard let c = try? await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: sys), LLMMessage(role: "user", text: user)], onEvent: { _ in }) else { break }
                    let more = Finder.parseMore(c.result.text)
                    let add = more.queries.filter { q in (web != nil || q.source != "web") && !plan.queries.contains { $0.source == q.source && $0.q == q.q } }
                        .map { q -> FindQuery in var q = q; q.round = round; return q }
                    guard !add.isEmpty else { if !more.note.isEmpty { run.addLog("不再补搜：\(more.note)") }; break }
                    notes.append(more.note)
                    plan.note = notes.joined(separator: "；")
                    let start = plan.queries.count
                    plan.queries += add
                    onPlan(plan)
                    run.addLog("第 \(round) 轮补充 \(add.count) 条：\(more.note)")
                    try await execute(start..<plan.queries.count)
                    items = Finder.merge(lists)
                }
            }
            guard !items.isEmpty else {
                throw FetchError.failed(plan.queries.compactMap(\.error).first ?? "这些检索式都没有命中。可以把检索词改短、换同义词后再试")
            }
            onItems(items)
            run.done = 2
            run.addLog("检索到 \(lists.reduce(0) { $0 + $1.count }) 条，去重后 \(items.count) 篇")
            if plan.direct {
                // 直接查：按和输入的相似程度排序，最像的放最前面，不再打分
                items = items.sorted { Finder.similarity($0.title, requirement) > Finder.similarity($1.title, requirement) }
                onItems(items)
                run.done = 3
                return
            }
            guard self.config.isConfigured else { run.done = 3; return }

            // 按入选标准逐篇打分：只看前 60 篇，控制调用次数
            let n = min(items.count, 60)
            run.addLog("按入选标准筛选 \(n) 篇…")
            let target = "研究者这次要找的论文：\(requirement)" + (plan.criteria.isEmpty ? "" : "\n入选标准：\n" + plan.criteria.map { "- " + $0 }.joined(separator: "\n"))
            let head = try await self.screenBatches(run, Array(items.prefix(n)), target: target) { scored in
                onItems(scored + items.dropFirst(n))
            }
            items = head.sorted { ($0.score ?? -1, $0.cited ?? 0) > ($1.score ?? -1, $1.cited ?? 0) } + items.dropFirst(n)
            onItems(items)

            // 检索报告：只基于筛选出来的论文，分主题梳理，给出阅读顺序，指出还缺什么
            let good = items.filter { ($0.score ?? 0) >= 3 }.prefix(30)
            if !good.isEmpty {
                run.addLog("写检索报告…")
                let list = good.enumerated().map { i, it in "[\(i + 1)] \(it.title)（\(it.venue)\(it.cited.map { "，被引 \($0)" } ?? "")）相关度 \(it.score ?? 0)/5：\(it.summary ?? "")〔\(it.reason ?? "")〕" }.joined(separator: "\n")
                let user = "研究者的要求：\(requirement)\n入选标准：\n" + plan.criteria.map { "- " + $0 }.joined(separator: "\n") + "\n\n检索过程：\(plan.queries.count) 条检索式，\(plan.queries.filter { $0.round != nil }.count) 条是补搜；找到 \(items.count) 篇，其中下面这些相关度在 3 分以上：\n\(list)"
                if let c = try? await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_find_report.md")), LLMMessage(role: "user", text: user)], onEvent: { _ in }) {
                    plan.report = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    onPlan(plan)
                }
            }
            run.done = 3
            run.addLog("完成：\(head.filter { ($0.score ?? 0) >= 4 }.count) 篇密切相关，\(head.filter { $0.score == 3 }.count) 篇相邻")
        }
    }
}
