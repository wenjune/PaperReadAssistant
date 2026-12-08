import Foundation

public enum FetchError: LocalizedError {
    case failed(String)
    public var errorDescription: String? { if case let .failed(m) = self { return m }; return nil }
}

public struct Fetcher: Sendable {
    public let session: URLSession
    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    public init(session: URLSession? = nil) {
        if let session { self.session = session; return }
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 300
        c.urlCache = nil
        c.httpAdditionalHeaders = ["User-Agent": Fetcher.ua, "Accept": "application/pdf,*/*"]
        self.session = URLSession(configuration: c)
    }

    public func downloadPDF(_ url: String) async throws -> Data {
        guard let u = URL(string: url) else { throw FetchError.failed("链接无效") }
        let (data, resp): (Data, URLResponse)
        do { (data, resp) = try await session.data(from: u) } catch { throw FetchError.failed(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) else {
            throw FetchError.failed("HTTP \(code)" + (url.contains("openreview") && [403, 429].contains(code) ? "（OpenReview 人机验证拦截）" : ""))
        }
        guard data.prefix(4) == Data("%PDF".utf8) else { throw FetchError.failed("返回的不是 PDF（可能需要登录或人机验证）") }
        return data
    }

    /// 从一段文字里取出 DOI
    public static func doi(in s: String) -> String? {
        guard let r = s.range(of: #"10\.\d{4,9}/[^\s?#"<>]+"#, options: .regularExpression) else { return nil }
        return String(s[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;)"))
    }

    /// 从网页里找可能是全文 PDF 的链接：先看学术网站通用的 citation_pdf_url 标记（可信），再看指向 PDF 的普通链接
    public static func pdfLinks(html: String, base: URL) -> [(url: String, cited: Bool)] {
        var out: [(String, Bool)] = []
        func add(_ raw: String, _ cited: Bool) {
            let t = raw.replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, let u = URL(string: t, relativeTo: base)?.absoluteURL, ["http", "https"].contains(u.scheme ?? ""), !out.contains(where: { $0.0 == u.absoluteString }) else { return }
            out.append((u.absoluteString, cited))
        }
        for rx in [#"<meta[^>]+name=["']citation_pdf_url["'][^>]+content=["']([^"']+)["']"#, #"<meta[^>]+content=["']([^"']+)["'][^>]+name=["']citation_pdf_url["']"#] {
            for m in Rx(rx, [.caseInsensitive]).all(html) { if let r = Range(m.range(at: 1), in: html) { add(String(html[r]), true) } }
        }
        let skip = ["policy", "terms", "guide", "help", "license", "licence", "coversheet", "privacy", "cv.pdf", "resume", "slides", "poster", "supp"]
        for m in Rx(#"href=["']([^"'#]+)["']"#, [.caseInsensitive]).all(html) {
            guard let r = Range(m.range(at: 1), in: html) else { continue }
            let h = String(html[r]), low = h.lowercased()
            let looksPDF = low.range(of: #"\.pdf($|\?)"#, options: .regularExpression) != nil || low.contains("/bitstream") || low.hasSuffix("/document") || low.contains("/retrieve/") || low.hasSuffix("/content")
            if looksPDF, !skip.contains(where: { low.contains($0) }) { add(h, false) }
            if out.count >= 6 { break }
        }
        return out
    }

    func get(_ url: String, referer: String?) async throws -> (Data, HTTPURLResponse) {
        guard let u = URL(string: url) ?? url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:)) else { throw FetchError.failed("链接无效") }
        var req = URLRequest(url: u)
        req.timeoutInterval = 40
        req.setValue("application/pdf,text/html;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        do {
            let (d, r) = try await session.data(for: req)
            guard let h = r as? HTTPURLResponse else { throw FetchError.failed("没有响应") }
            return (d, h)
        } catch let e as FetchError { throw e } catch { throw FetchError.failed(error.localizedDescription) }
    }

    /// 下载一个链接：是 PDF 就返回；是网页（论文的介绍页、机构知识库的条目页）就从里面找 PDF 链接再下载。
    /// viaMeta 表示 PDF 是直接给的，或者来自网页的 citation_pdf_url 标记（可以认为就是这篇论文）
    public func resolvePDF(_ url: String, referer: String? = nil, depth: Int = 0) async throws -> (data: Data, url: String, viaMeta: Bool) {
        var (data, resp) = try await get(url, referer: referer)
        if [401, 403].contains(resp.statusCode), referer == nil, let u = URL(string: url), let host = u.host {
            // 有的站点要求带来源页
            (data, resp) = try await get(url, referer: "\(u.scheme ?? "https")://\(host)/")
        }
        guard (200..<300).contains(resp.statusCode) else {
            throw FetchError.failed("HTTP \(resp.statusCode)" + ([401, 403].contains(resp.statusCode) ? "（需要登录，或者站点拦截了自动下载）" : ""))
        }
        if data.prefix(1024).range(of: Data("%PDF".utf8)) != nil { return (data, resp.url?.absoluteString ?? url, true) }
        guard depth < 1, data.count < 3_000_000, let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1), html.contains("<") else {
            throw FetchError.failed("返回的不是 PDF（可能需要登录或人机验证）")
        }
        let base = resp.url ?? URL(string: url)!
        var last = "网页里没有找到可以下载的 PDF"
        var links = Fetcher.pdfLinks(html: html, base: base)
        if !links.contains(where: { $0.cited }) { links = (await dspaceFiles(base)).map { ($0, true) } + links }
        for l in links.prefix(4) {
            do {
                let r = try await resolvePDF(l.url, referer: base.absoluteString, depth: depth + 1)
                return (r.data, r.url, l.cited)
            } catch { last = error.localizedDescription }
        }
        throw FetchError.failed(last)
    }

    /// 很多机构知识库用 DSpace（7 以上），条目页是脚本渲染的，网页源码里没有文件链接：改用它的接口查这个条目下的 PDF
    func dspaceFiles(_ page: URL) async -> [String] {
        guard let host = page.host else { return [] }
        let origin = "\(page.scheme ?? "https")://\(host)", path = page.path
        var item: String?
        if let h = Rx(#"/handle/([^/]+/[^/?#]+)"#).groups(path)?[1] { item = origin + "/server/api/pid/find?id=" + h }
        else if let u = Rx(#"/(?:items|entities/[^/]+)/([0-9a-fA-F-]{36})"#).groups(path)?[1] { item = origin + "/server/api/core/items/" + u }
        func json(_ u: String) async -> [String: Any]? {
            guard let (d, r) = try? await get(u, referer: nil), r.statusCode == 200 else { return nil }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
        guard let item, let obj = await json(item), let uuid = obj["uuid"] as? String,
              let bundles = (await json(origin + "/server/api/core/items/\(uuid)/bundles")?["_embedded"] as? [String: Any])?["bundles"] as? [[String: Any]],
              let orig = bundles.first(where: { $0["name"] as? String == "ORIGINAL" }),
              let bl = ((orig["_links"] as? [String: Any])?["bitstreams"] as? [String: Any])?["href"] as? String,
              let bits = (await json(bl)?["_embedded"] as? [String: Any])?["bitstreams"] as? [[String: Any]] else { return [] }
        return bits.filter { ($0["name"] as? String ?? "").lowercased().hasSuffix(".pdf") }
            .compactMap { (($0["_links"] as? [String: Any])?["content"] as? [String: Any])?["href"] as? String }
    }

    public struct Candidate: Sendable, Equatable {
        public var url: String
        /// 是按 DOI 对上的那篇论文的开放获取副本
        public var trusted: Bool
    }

    /// 向 OpenAlex 查这篇论文的所有存放位置（出版社、机构知识库、预印本站点）：先是开放获取的 PDF 直链，再是开放获取的条目页，最后是其他条目页
    public func openAlexLocations(doi: String?, title: String, apiKey: String) async -> [Candidate] {
        var work: [String: Any]?
        func load(_ path: String, _ items: [URLQueryItem]) async -> [String: Any]? {
            guard var c = URLComponents(string: Finder.openAlexBase + path) else { return nil }
            c.queryItems = items + (apiKey.isEmpty ? [] : [URLQueryItem(name: "api_key", value: apiKey)])
            guard let u = c.url, let (d, r) = try? await session.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
        if let doi { work = await load("/works/https://doi.org/\(doi)", [URLQueryItem(name: "select", value: "id,title,locations")]) }
        var byDOI = work != nil
        if work == nil, title.count > 8, !title.hasPrefix("http") {
            let res = await load("/works", [URLQueryItem(name: "search", value: title), URLQueryItem(name: "per-page", value: "5"), URLQueryItem(name: "select", value: "id,title,locations")])
            let want = Fetcher.norm(title)
            work = (res?["results"] as? [[String: Any]] ?? []).first { Fetcher.similarity(Fetcher.norm($0["title"] as? String ?? ""), want) >= 0.9 }
            byDOI = false
        }
        let locs = work?["locations"] as? [[String: Any]] ?? []
        var out: [Candidate] = []
        func add(_ u: String?, _ trusted: Bool) {
            guard let u, u.hasPrefix("http"), !out.contains(where: { $0.url == u }), !u.contains("citeseerx"), !u.contains("ci.nii.ac.jp") else { return }
            out.append(Candidate(url: u, trusted: trusted))
        }
        let oa = locs.filter { $0["is_oa"] as? Bool == true }, closed = locs.filter { $0["is_oa"] as? Bool != true }
        oa.forEach { add($0["pdf_url"] as? String, true) }
        oa.forEach { add($0["landing_page_url"] as? String, true) }
        closed.forEach { l in if let u = l["landing_page_url"] as? String, !u.contains("doi.org/") { add(u, false) } }
        _ = byDOI
        return out
    }

    static func norm(_ s: String) -> String {
        Rx(#"[^a-z0-9]+"#).replace(s.lowercased(), " ").trimmingCharacters(in: .whitespaces)
    }

    /// 编辑距离换算的相似度（0–1）
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a.utf8), y = Array(b.utf8)
        if x.isEmpty || y.isEmpty { return x.count == y.count ? 1 : 0 }
        var prev = Array(0...y.count), cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
    }

    static func entries(_ xml: String) -> [(id: String, title: String)] {
        let entryRx = Rx(#"<entry>([\s\S]*?)</entry>"#)
        return entryRx.all(xml).compactMap { m in
            guard let r = Range(m.range(at: 1), in: xml) else { return nil }
            let e = String(xml[r])
            guard let id = Rx(#"<id>[^<]*/abs/([^<]+)</id>"#).groups(e)?[1],
                  let title = Rx(#"<title>([\s\S]*?)</title>"#).groups(e)?[1] else { return nil }
            return (id, Rx(#"\s+"#).replace(title, " ").trimmingCharacters(in: .whitespaces))
        }
    }

    /// 按标题在 arXiv 找预印本，标题相似度足够高才算命中
    public func arxivSearch(title: String) async -> (id: String, title: String, sim: Double)? {
        let words = Fetcher.norm(title).split(separator: " ").prefix(14)
        guard words.count >= 2 else { return nil }
        var comps = URLComponents(string: "https://export.arxiv.org/api/query")!
        comps.queryItems = [URLQueryItem(name: "search_query", value: "ti:\"\(words.joined(separator: " "))\""),
                            URLQueryItem(name: "max_results", value: "5")]
        guard let u = comps.url, let (data, _) = try? await session.data(from: u),
              let xml = String(data: data, encoding: .utf8) else { return nil }
        let want = Fetcher.norm(title)
        let best = Fetcher.entries(xml).map { ($0.id, $0.title, Fetcher.similarity(Fetcher.norm($0.title), want)) }.max { $0.2 < $1.2 }
        guard let best, best.2 >= 0.88 else { return nil }
        return best
    }

    /// 用 arXiv 编号查标题（粘贴链接导入时用）
    public func arxivTitle(id: String) async -> String? {
        guard let u = URL(string: "https://export.arxiv.org/api/query?id_list=\(id)"),
              let (data, _) = try? await session.data(from: u), let xml = String(data: data, encoding: .utf8) else { return nil }
        return Fetcher.entries(xml).first?.title
    }

    /// 依次尝试：原链接 → 按标题检索 arXiv
    public func fetch(_ meta: PaperMeta, log: @Sendable (String) -> Void) async throws -> (data: Data, source: String) {
        var tried: [String] = []
        if !meta.pdfURL.isEmpty {
            log("下载 \(meta.pdfURL)")
            do { let r = try await resolvePDF(meta.pdfURL); return (r.data, r.url) } catch {
                tried.append("原始链接：\(error.localizedDescription)")
                log("失败：\(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        if !meta.title.hasPrefix("http") {
            log("按标题在 arXiv 检索预印本…")
            if let hit = await arxivSearch(title: meta.title) {
                let url = "https://arxiv.org/pdf/\(hit.id)"
                log(String(format: "找到 arXiv:%@（标题相似度 %.2f）", hit.id, hit.sim))
                try await Task.sleep(nanoseconds: 1_000_000_000)
                do { return (try await downloadPDF(url), url) } catch { tried.append("arXiv：\(error.localizedDescription)") }
            } else {
                tried.append("arXiv：没有找到标题匹配的预印本")
            }
        }
        throw FetchError.failed(tried.isEmpty ? "没有可用链接" : tried.joined(separator: "；"))
    }
}

// MARK: - OpenReview 数据整理

/// 从 OpenReview API 返回的 notes 里取出论文标题和审稿评分（列表里显示的"评分"）。
/// 不同会议和年份的表单字段不一样，评分取 rating 字段开头的数字。
public enum OpenReviewFormat {
    public struct Result {
        public var title: String?
        public var scores: String?
        public var reviewCount: Int
    }

    static func value(_ any: Any?) -> String {
        guard let any else { return "" }
        if let d = any as? [String: Any] { return value(d["value"]) }
        if let s = any as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let a = any as? [Any] { return a.map { value($0) }.joined(separator: "; ") }
        if let n = any as? NSNumber { return n.stringValue }
        return "\(any)"
    }

    public static func format(notesJSON: Data, forumID: String) -> Result? {
        guard let root = try? JSONSerialization.jsonObject(with: notesJSON) as? [String: Any],
              let notes = root["notes"] as? [[String: Any]], !notes.isEmpty else { return nil }
        let cdate: ([String: Any]) -> Double = { ($0["cdate"] as? NSNumber)?.doubleValue ?? 0 }
        let title = notes.first { ($0["id"] as? String) == forumID }.map { value(($0["content"] as? [String: Any])?["title"]) }
        let reviews = notes.filter { ($0["id"] as? String) != forumID && ((($0["invitations"] as? [String]) ?? []).joined(separator: " ")).contains("Official_Review") }
            .sorted { cdate($0) < cdate($1) }
        let ratings = reviews.map { Rx(#"^\s*(\d+(?:\.\d+)?)"#).groups(value(($0["content"] as? [String: Any])?["rating"]))?[1] ?? "" }.filter { !$0.isEmpty }
        return Result(title: (title ?? "").isEmpty ? nil : title, scores: ratings.isEmpty ? nil : ratings.joined(separator: "/"), reviewCount: reviews.count)
    }
}
