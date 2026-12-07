import Foundation
import PaperCore

/// 进程内的模拟模型服务：拦截 URLSession 请求，按路径和模型名返回 OpenAI / Anthropic 格式的流式响应。
final class MockLLM: URLProtocol {
    struct Seen { var method: String; var path: String; var headers: [String: String]; var body: [String: Any] }
    /// 模拟的文件服务（WebDAV 和 PDF 下载）
    nonisolated(unsafe) static var files: [String: Data] = [:]
    nonisolated(unsafe) static var failPut = false
    nonisolated(unsafe) static var repairFix = false
    nonisolated(unsafe) static var personaFail = false
    nonisolated(unsafe) static var tidyShort = false
    nonisolated(unsafe) static var longMemory = false
    nonisolated(unsafe) static var hardQuota = false
    nonisolated(unsafe) static var noIssues = false
    private static let lock = NSLock()
    private static var _seen: [Seen] = []
    private static var counters: [String: Int] = [:]
    static var quotaExhausted = false

    static var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return _seen }
    static func reset() { lock.lock(); _seen = []; counters = [:]; quotaExhausted = false; lock.unlock() }
    func data(_ code: Int, _ d: Data, _ type: String = "application/octet-stream") {
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: d)
        client?.urlProtocolDidFinishLoading(self)
    }
    /// 某次请求里最后一条用户消息的文字
    static func userText(_ s: Seen?) -> String {
        let last = (s?.body["messages"] as? [[String: Any]])?.last?["content"]
        return (last as? String) ?? ((last as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? "")
    }

    static func bump(_ k: String) -> Int { lock.lock(); defer { lock.unlock() }; counters[k, default: 0] += 1; return counters[k]! }

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [MockLLM.self]
        return URLSession(configuration: c)
    }

    override class func canInit(with request: URLRequest) -> Bool { (request.url?.host ?? "").hasSuffix("mock.test") || request.url?.host == "arxiv.org" || request.url?.host == "export.arxiv.org" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    func bodyData() -> Data {
        if let d = request.httpBody { return d }
        guard let s = request.httpBodyStream else { return Data() }
        s.open(); defer { s.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while s.hasBytesAvailable {
            let n = s.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    func respond(_ code: Int, _ type: String, _ chunks: [String]) {
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        for c in chunks { client?.urlProtocol(self, didLoad: Data(c.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    func json(_ code: Int, _ obj: Any) {
        respond(code, "application/json", [String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!])
    }

    override func startLoading() {
        let path = request.url!.path
        let raw = bodyData()
        let method = request.httpMethod ?? "GET"
        let body = (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        MockLLM.lock.lock()
        MockLLM._seen.append(Seen(method: method, path: path, headers: request.allHTTPHeaderFields ?? [:], body: body))
        MockLLM.lock.unlock()

        // 文件服务：WebDAV 的 MKCOL / PUT / GET / HEAD / DELETE，以及普通的 PDF 下载
        if method == "MKCOL" { return data(405, Data()) }
        if method == "PUT" {
            if MockLLM.failPut { return data(507, Data()) }
            MockLLM.files[path] = raw
            return data(201, Data())
        }
        if method == "DELETE" {
            // 删除目录时连同里面的文件一起删（和 WebDAV 服务器一样）
            for k in MockLLM.files.keys where k == path || k.hasPrefix(path.hasSuffix("/") ? path : path + "/") { MockLLM.files[k] = nil }
            return data(204, Data())
        }
        if method == "GET", (request.url?.host ?? "").hasPrefix("dav."), let f = MockLLM.files[path] { return data(200, f) }
        if method == "HEAD" || (method == "GET" && (path.hasSuffix(".pdf") || path.hasPrefix("/pdf/"))) {
            guard let f = MockLLM.files[path] else { return data(404, Data()) }
            return data(200, method == "HEAD" ? Data() : f, "application/pdf")
        }

        // arXiv 按标题检索：自测里一律当作没有同名预印本，不访问真实网络
        if request.url?.host == "export.arxiv.org" { return data(200, Data("<feed></feed>".utf8), "application/atom+xml") }
        // 模拟 OpenAlex 按 DOI 查一篇论文的所有存放位置：第一个直链已经失效，第二个是机构知识库的条目页
        if path.hasPrefix("/works/") {
            return json(200, ["id": "https://openalex.org/W77", "title": "Attention Is All You Need", "locations": [
                ["is_oa": false, "pdf_url": NSNull(), "landing_page_url": "https://doi.org/10.9999/fulltext"],
                ["is_oa": true, "pdf_url": "https://repo.mock.test/gone.pdf", "landing_page_url": "https://repo.mock.test/landing/9"]]])
        }
        if path.hasPrefix("/landing/") {
            return data(200, Data(#"<html><head><meta content="/files/full.pdf" name="citation_pdf_url"></head><body><a href="terms.pdf">条款</a></body></html>"#.utf8), "text/html")
        }
        if path == "/v1/tools/search" {
            let q = body["query"] as? String ?? ""
            return json(200, ["results": [
                ["rerank_score": 2.1, "title": "平台算法可见性与创作者劳动", "url": "https://kns.cnki.net/kcms/detail/abc.html", "snippet": "短", "summary": "本文通过访谈研究创作者如何应对算法可见性。", "content": "", "site_name": "中国知网", "site_icon": NSNull(), "date": "2024-03-01T00:00:00+00:00", "authority": 3],
                ["rerank_score": 1.8, "title": "Urban Gaussians", "url": "https://arxiv.org/abs/2401.01234v2", "snippet": "a", "summary": "", "content": "", "site_name": "arXiv", "site_icon": NSNull(), "date": "2024-01-03T00:00:00+00:00", "authority": 3],
                ["rerank_score": 0.9, "title": "Old news " + q, "url": "https://news.example/x", "snippet": "news", "summary": "", "content": "", "site_name": NSNull(), "site_icon": NSNull(), "date": "2015-01-01T00:00:00+00:00", "authority": 1],
            ]])
        }
        if path == "/works" {
            // 模拟 OpenAlex：三条结果，其中一条是 arXiv 预印本，一条和另一条检索式的结果重复
            let q = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "search" }?.value ?? ""
            if q.contains("blocked") { return data(200, Data("<html>Just a moment...</html>".utf8), "text/html") }
            if q.contains("quota") { return json(429, ["error": "rate"]) }
            func work(_ id: String, _ title: String, _ doi: String, landing: String, pdf: String?, cited: Int) -> [String: Any] {
                ["id": "https://openalex.org/\(id)", "title": title, "publication_year": 2024, "publication_date": "2024-05-01", "cited_by_count": cited, "doi": doi,
                 "primary_location": ["landing_page_url": landing, "source": ["display_name": "New Media & Society"]], "best_oa_location": pdf.map { ["pdf_url": $0, "landing_page_url": landing] } ?? NSNull(),
                 "abstract_inverted_index": ["creators": [1], "Platform": [0], "visibility.": [3], "negotiate": [2]],
                 "authorships": (1...7).map { ["author": ["display_name": "Author \($0)"]] }]
            }
            var results = [work("W1", "Algorithmic visibility and creators", "https://doi.org/10.1/a", landing: "https://journals.example/a", pdf: "https://journals.example/a.pdf", cited: 120),
                           work("W2", "A  Preprint on Urban Gaussians", "https://doi.org/10.48550/arxiv.2401.01234", landing: "https://arxiv.org/abs/2401.01234", pdf: nil, cited: 3)]
            if q.contains("second") { results = [work("W9", "Algorithmic Visibility and Creators", "https://doi.org/10.1/a", landing: "https://journals.example/a", pdf: nil, cited: 120),
                                                 work("W3", "Closed access paper", "https://doi.org/10.1/c", landing: "https://journals.example/c", pdf: nil, cited: 9)] }
            return json(200, ["meta": ["count": results.count], "results": results])
        }
        if path.hasSuffix("/models") { return json(200, ["data": [["id": "mock-strong", "effort": ["supported_levels": ["high", "low"], "default_level": "high"], "input_modalities": ["text"], "max_output_tokens": 65536], ["id": "mock-fast"]]]) }
        if path.hasSuffix("/token_plan/remains") {
            // 查询额度时模拟"额度刚好重置"
            let end = (Date().timeIntervalSince1970 + (MockLLM.hardQuota ? 3600 : 1)) * 1000
            let pct = MockLLM.quotaExhausted || MockLLM.hardQuota ? 0 : 62
            MockLLM.quotaExhausted = false
            return json(200, ["base_resp": ["status_code": 0], "model_remains": [[
                "model_name": "quota-hard", "current_interval_remaining_percent": pct, "current_weekly_remaining_percent": 80,
                "end_time": end, "weekly_end_time": end + 86_400_000, "current_interval_status": 1, "current_weekly_status": 1]]])
        }
        let model = body["model"] as? String ?? ""
        if model == "fail500" { return json(500, ["error": ["message": "internal error"]]) }
        if model == "need-mct", body["max_tokens"] != nil {
            return json(400, ["error": ["message": "Unsupported parameter: 'max_tokens'. Use 'max_completion_tokens' instead."]])
        }
        if model == "no-effort", body["reasoning_effort"] != nil || body["output_config"] != nil {
            return json(400, ["error": ["message": "unknown field output_config / reasoning_effort"]])
        }
        if model == "rate-once", MockLLM.bump("rate") == 1 { return json(429, ["error": ["message": "rate limited"]]) }
        if model == "quota-model", MockLLM.quotaExhausted { return json(429, ["error": ["message": "usage limit exceeded"]]) }
        if model == "quota-hard", MockLLM.hardQuota { return json(429, ["error": ["message": "usage limit exceeded"]]) }
        let hasImage = (body["messages"] as? [[String: Any]] ?? []).contains { m in
            (m["content"] as? [[String: Any]] ?? []).contains { ["image", "image_url"].contains($0["type"] as? String ?? "") }
        }
        if model == "no-vision", hasImage { return json(400, ["error": ["message": "image input not supported"]]) }

        let msgs = body["messages"] as? [[String: Any]] ?? []
        let last = msgs.last?["content"]
        let user = (last as? String) ?? ((last as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? "")
        var task = "问答"
        if let r = user.range(of: "<任务", options: .backwards), let e = user[r.upperBound...].firstIndex(of: ">") {
            task = String(user[r.upperBound..<e]).trimmingCharacters(in: CharacterSet(charactersIn: "：: "))
        }
        var text = "<think>先读全文。</think>## 模拟输出\n\n- 模型：`\(model)`\n- 任务：\(task.isEmpty ? "对比" : task)\n"
        text += "- 证据：并行化更好【P2 \"The Transformer allows for significantly more parallelization\"】，编造的引句【P3 \"this sentence was never written by the authors at all\"】，见【P4·图1】。\n"
        // 系统提示词：Anthropic 协议放在 system 字段（字符串或内容块），OpenAI 协议是第一条消息
        let sysBlocks = (body["system"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
        let sys0 = (body["system"] as? String) ?? sysBlocks ?? ((msgs.first?["role"] as? String) == "system" ? (msgs.first?["content"] as? String ?? "") : "")
        if sys0.contains("逐字存在于原文") || user.contains("<需要修正的出处>") {
            let idx = Rx(#"\[(\d+)\] 说法"#).all(user).compactMap { m in Range(m.range(at: 1), in: user).flatMap { Int(user[$0]) } }
            text = MockLLM.repairFix ? "[" + idx.map { "{\"i\": \($0), \"page\": 2, \"quote\": \"The Transformer allows for significantly more parallelization\"}" }.joined(separator: ",") + "]" : "[]"
        }
        if sys0.contains("身份设定") {
            text = MockLLM.personaFail ? "不知道" : #"{"lens":"序列建模方向的研究者","types":["方法与实验"],"criteria":["消融是否覆盖每个核心设计","对比是否公平"],"anchors":[{"page":2,"question":"并行化的依据是什么？","visual":true}],"uncertainty":""}"#
        }
        if sys0.contains("中英互译") || sys0.contains("原文是中文就译成英文") { text = "这是译文" }
        if sys0.contains("逐段翻译"), let arr = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [[String: Any]] {
            let out = arr.map { ["i": $0["i"] ?? 0, "t": "译文\($0["i"] ?? 0)：注意力机制"] as [String: Any] }
            text = String(decoding: (try? JSONSerialization.data(withJSONObject: out)) ?? Data(), as: UTF8.self)
        }
        if sys0.contains("总结 TA 当前的研究方向") { text = "**研究主题**：平台治理\n**正在做的具体问题**：算法可见性" }
        if sys0.contains("整理这篇论文和其他工作、理论之间的关系") {
            text = "好的 {\"concepts\": [{\"name\": \"Self-Attention\", \"kind\": \"方法\", \"note\": \"核心机制\"}, {\"name\": \"序列转换\", \"kind\": \"概念\", \"note\": \"任务\"}], \"related\": [{\"title\": \"Neural Machine Translation by Jointly Learning to Align and Translate\", \"authors\": \"Bahdanau\", \"year\": 2015, \"relation\": \"继承\", \"why\": \"注意力的来源\"}, {\"title\": \"abc\"}]}"
        }
        if sys0.contains("整理成一张思维导图") { text = "- Transformer\n  - 问题\n    - 循环网络难并行\n  - 思路\n    - 只用注意力\n    - ★我的笔记要点" }
        if sys0.contains("更新阅读偏好") {
            text = #"{"background":"熟悉三维重建","focus":"方法的直觉和适用边界","style":"多举例子","transfer":"读到纹理时联系建筑贴图"}"#
        }
        if sys0.contains("把研究者零散的读书笔记整理成") { text = MockLLM.tidyShort ? "太短" : "## 概念\n" + (user.components(separatedBy: "<笔记>").last ?? "").replacingOccurrences(of: "</笔记>", with: "") }
        if sys0.contains("像给聪明的外行同事解释；能用例子或类比就用") && sys0.contains("任务：") {
            text = sys0.contains("任务：说明") ? "它用在编码器的每一层【P3 \"The encoder is composed of a stack\"】。" : sys0.contains("任务：用一段话介绍论文") ? "这篇论文提出了注意力对齐。" : "自注意力就是让每个词都去看其他词。"
        }
        if sys0.contains("为这篇论文写一份\"论文档案\"") || sys0.contains("论文档案\"。之后研究者") {
            text = "## 一段话总结\n只用注意力机制做序列转换，训练更快、翻译更好；长序列代价高。\n\n## 章节\n- P1–2 引言：为什么不用循环网络\n- P3–5 模型：编码器和解码器\n\n## 图表\n- 图1（P3）：模型结构\n\n## 关键术语\n- 自注意力（self-attention）：每个词看所有词"
        }
        if sys0.contains("根据研究者和 AI 刚才的一轮问答") { text = user.contains("请同时给出 overview") ? #"{"log": "问核心方法；答只用注意力", "next": ["位置编码为什么用正弦？", "多头注意力有什么用？"], "overview": "只用注意力机制做序列转换，研究者关心核心方法。"}"# : #"{"log": "问核心方法；答只用注意力", "next": ["位置编码为什么用正弦？", "多头注意力有什么用？"]}"# }
        if sys0.contains("把下面一段较早的对话压缩成摘要") { text = "- 研究者问过核心方法，结论是只用注意力【P2】" }
        if sys0.contains("更新一份\"阅读记忆\"") || sys0.contains("阅读记忆\"：记下") { text = MockLLM.longMemory ? String(repeating: "- 很长的一条偏好说明，写了很多很多内容。\n", count: 20) : "- 先讲直觉再讲公式\n- 关心方法的适用边界\n- 熟悉三维重建，不熟悉传播学" }
        if user.contains("<本次任务>"), user.contains("<当前笔记>"), user.contains("整理") {
            text = "整理好了：按主题分了两节。\n<新笔记>\n## 方法\n- 位置编码很关键【P6】\n\n## 疑问\n- 为什么用正弦\n</新笔记>"
        }
        if sys0.contains("帮研究者整理论文资料库") {
            let ids = Rx(#"<论文 id="([^"]+)">"#).all(user).compactMap { m in Range(m.range(at: 1), in: user).map { String(user[$0]) } }
            let ps = ids.map { ["id": $0, "folder": "序列建模", "new": !user.contains("- 序列建模"), "reason": "都在做序列建模"] as [String: Any] }
            text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["papers": ps, "renames": [["folder": "杂项", "to": "注意力机制", "reason": "名字太宽"]]])) ?? Data(), as: UTF8.self)
        }
        if sys0.contains("拖到了资料库里的一个条目上") { text = (user.components(separatedBy: "拖进来的 PDF").last ?? "").contains("注意力机制") ? "{\"relation\": \"translation\", \"reason\": \"内容对应\"}" : "{\"relation\": \"original\"}" }
        if sys0.contains("通读阶段") {
            text = #"{"claims":[{"claim":"作者称并行化更好","page":2,"quote":"The Transformer allows for significantly more parallelization","label":""}],"gaps":["长序列代价"]}"#
        }
        if sys0.contains("复核阶段") { text = MockLLM.noIssues ? #"{"issues":[],"gaps":[]}"# : #"{"issues":[{"problem":"漏了作者承认的局限","fix":"第 9 页讨论长序列代价"}],"gaps":[]}"# }
        if user.contains("<复核发现的问题>") { text = "- 稿子漏了局限：作者承认长序列代价【P2 \"The Transformer allows for significantly more parallelization\"】" }
        if sys0.contains("回答研究者本次实际发送的问题") {
            text += "\n\n可以接着问：\n\n1. 尚未发送的建议问题是什么？\n"
        }
        if sys0.contains("检索报告") {
            text = "## 概况\n找到的论文覆盖了主要方面。\n\n## 建议先读\n- [1] 最对题"
        }
        if sys0.contains("已经检索了几轮") {
            text = "{\"note\": \"补中文文献\", \"queries\": [{\"source\": \"web\", \"q\": \"site:cnki.net 算法可见性\"}, {\"source\": \"openalex\", \"q\": \"algorithmic visibility\"}]}"
        }
        if sys0.contains("检索计划") {
            text = "好的：```json\n{\"understanding\": \"找研究算法可见性的论文\", \"criteria\": [\"研究对象是创作者\"], \"queries\": [{\"source\": \"openalex\", \"q\": \"algorithmic visibility\", \"year_from\": \"2022\", \"sort\": \"cited\"}, {\"source\": \"openalex\", \"q\": \"second query\"}, {\"source\": \"scholar\", \"q\": \"x\"}], \"cnki\": \"SU=('算法可见性' + '可见性') * '创作者'\"}\n```"
        }
        if sys0.contains("打分标准") {
            let idx = Rx(#"(?m)^\[(\d+)\] "#).all(user).compactMap { m in Range(m.range(at: 1), in: user).flatMap { Int(user[$0]) } }
            text = "[" + idx.map { "{\"i\": \($0), \"score\": \($0 == 2 ? 5 : $0 == 0 ? 4 : 1), \"summary\": \"总结\($0)\", \"reason\": \"理由\($0)\"}" }.joined(separator: ",") + "]"
        }
        if task.contains("速览") || task.contains("速读") { text += "\n## 这篇论文到底做了什么\n\n只用注意力机制做序列转换。\n" }
        if task.contains("独立审稿") { text += "\n### 评分\n- Rating：3\n" }
        if model == "cut-model" { text += "未完" }
        let chunks = stride(from: 0, to: text.count, by: 9).map { i -> String in
            let a = text.index(text.startIndex, offsetBy: i), b = text.index(a, offsetBy: 9, limitedBy: text.endIndex) ?? text.endIndex
            return String(text[a..<b])
        }
        func enc(_ obj: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)! }
        var out: [String] = []
        if path.hasSuffix("/messages") {
            out.append("event: message_start\ndata: \(enc(["type": "message_start", "message": ["usage": ["input_tokens": model == "cache-model" ? 100 : 1000, "cache_read_input_tokens": model == "cache-model" ? 900 : 0]]]))\n\n")
            out.append("event: content_block_delta\ndata: \(enc(["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "思考中"]]))\n\n")
            for c in chunks { out.append("event: content_block_delta\ndata: \(enc(["type": "content_block_delta", "delta": ["type": "text_delta", "text": c]]))\n\n") }
            out.append("event: message_delta\ndata: \(enc(["type": "message_delta", "delta": ["stop_reason": model == "cut-model" ? "max_tokens" : "end_turn"], "usage": ["output_tokens": 200]]))\n\n")
            out.append("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
        } else {
            out.append("data: \(enc(["choices": [["delta": ["reasoning_content": "推理"]]]]))\n\n")
            for c in chunks { out.append("data: \(enc(["choices": [["delta": ["content": c]]]]))\n\n") }
            out.append("data: \(enc(["choices": [["delta": [:] as [String: Any], "finish_reason": model == "cut-model" ? "length" : "stop"]], "usage": ["prompt_tokens": 1000, "completion_tokens": 200, "prompt_cache_hit_tokens": model == "cache-model" ? 900 : 0]]))\n\n")
            out.append("data: [DONE]\n\n")
        }
        respond(200, "text/event-stream", out)
    }
}
