import Foundation

// MARK: - 全库搜索

public struct SearchHit: Identifiable, Hashable {
    public var id: String { "\(paperID)|\(place)|\(snippet.hashValue)" }
    public var paperID: String
    public var title: String
    /// title / notes / chat / reviews / 模块 id
    public var place: String
    public var label: String
    public var snippet: String
}

public enum LibrarySearch {
    /// 直接扫描磁盘上的文件，不在内存里常驻索引。几百篇论文的规模下足够快。
    public static func search(_ query: String, store: Store, limit: Int = 200) -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else { return [] }
        let lib = store.library()
        var hits: [SearchHit] = []

        func snippet(_ text: String, _ r: Range<String.Index>) -> String {
            let a = text.index(r.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            let b = text.index(r.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
            return (a > text.startIndex ? "…" : "") + text[a..<b].replacingOccurrences(of: "\n", with: " ") + (b < text.endIndex ? "…" : "")
        }
        func scan(_ pid: String, _ title: String, _ place: String, _ label: String, _ text: String, max: Int = 3) {
            var from = text.startIndex, n = 0
            while n < max, let r = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
                hits.append(SearchHit(paperID: pid, title: title, place: place, label: label, snippet: snippet(text, r)))
                from = r.upperBound
                n += 1
            }
        }

        for pid in lib.order {
            guard let m = lib.papers[pid] else { continue }
            if hits.count >= limit { break }
            let meta = [m.title, m.tags.joined(separator: " "), m.note].joined(separator: " · ")
            scan(pid, m.title, "title", "标题与标签", meta, max: 1)
            scan(pid, m.title, "summary", "一段话总结", store.readString(pid, "summary.txt"), max: 1)
            scan(pid, m.title, "notes", "笔记", store.readString(pid, "notes.md"))
            for a in store.annotations(pid) where !a.note.isEmpty { scan(pid, m.title, "notes", "批注", a.note, max: 1) }
            for t in store.threads(pid) { for c in t.messages { scan(pid, m.title, "chat", t.kind == "notes" ? "笔记对话" : t.kind == "links" ? "关联对话" : t.title, c.content, max: 1) } }
        }
        return Array(hits.prefix(limit))
    }
}

// MARK: - 从网页版迁移

public enum Migration {
    public struct Report {
        public var papers = 0
        public var analyses = 0
        public var providers = 0
        public var needsText: [String] = []
    }

    /// 网页版的数据目录里有 papers.json 和 papers/<id>/。分析、笔记、问答直接搬过来；全文由调用方用 PDF 重新解析。
    public static func importWebData(from dir: URL, store: Store, secrets: SecretStore?) -> Report {
        var rep = Report()
        let fm = FileManager.default
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("papers.json")),
              let idx = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let papers = idx["papers"] as? [String: [String: Any]] else { return rep }
        let order = (idx["order"] as? [String]) ?? Array(papers.keys)
        var rows: [PaperMeta] = []
        for pid in order {
            guard let p = papers[pid] else { continue }
            var m = PaperMeta(id: pid, title: p["title"] as? String ?? pid)
            m.url = p["url"] as? String ?? ""
            m.pdfURL = p["pdf_url"] as? String ?? ""
            m.tags = p["tags"] as? [String] ?? []
            m.note = p["note"] as? String ?? ""
            m.venue = p["venue"] as? String ?? ""
            m.score = p["score"] as? String ?? ""
            m.extra = (p["extra"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
            m.added = p["added"] as? Double ?? Date().timeIntervalSince1970
            rows.append(m)
        }
        store.upsert(rows)
        for m in rows {
            let src = dir.appendingPathComponent("papers/\(m.id)"), dst = store.paperDir(m.id)
            guard fm.fileExists(atPath: src.path) else { continue }
            rep.papers += 1
            for name in ["paper.pdf", "notes.md", "reviews.md"] {
                let a = src.appendingPathComponent(name), b = dst.appendingPathComponent(name)
                if fm.fileExists(atPath: a.path), !fm.fileExists(atPath: b.path) { try? fm.copyItem(at: a, to: b) }
            }
            if fm.fileExists(atPath: dst.appendingPathComponent("paper.pdf").path), !store.hasText(m.id) { rep.needsText.append(m.id) }
            if store.chat(m.id).isEmpty, let cd = try? Data(contentsOf: src.appendingPathComponent("chat.json")),
               let arr = try? JSONSerialization.jsonObject(with: cd) as? [[String: Any]] {
                var t = ChatThread(id: "t_1", kind: "read", title: "对话 1")
                t.messages = arr.map { c in
                    var msg = ChatMsg(role: c["role"] as? String ?? "user", content: c["content"] as? String ?? "", model: c["model"] as? String)
                    msg.time = c["ts"] as? Double ?? msg.time
                    return msg
                }
                store.saveThreads(m.id, [t])
            }
            if let pd = try? Data(contentsOf: src.appendingPathComponent("progress.json")),
               let pj = try? JSONSerialization.jsonObject(with: pd) as? [String: Any], store.progress(m.id).read.isEmpty {
                var pr = Progress()
                pr.read = pj["read"] as? [String] ?? []
                pr.finished = pj["finished"] as? Bool ?? false
                store.saveProgress(m.id, pr)
            }
        }
        // 服务商和 Key
        if let cd = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
           let cj = try? JSONSerialization.jsonObject(with: cd) as? [String: Any] {
            var cfg = store.loadConfig()
            for p in cj["providers"] as? [[String: Any]] ?? [] {
                guard let id = p["id"] as? String, cfg.provider(id) == nil else { continue }
                cfg.providers.append(Provider(id: id, name: p["name"] as? String ?? id, kind: p["type"] as? String ?? "openai", baseURL: p["base_url"] as? String ?? ""))
                if let k = p["api_key"] as? String, !k.isEmpty { secrets?.setKey(k, for: id) }
                rep.providers += 1
            }
            for (name, v) in cj["roles"] as? [String: [String: Any]] ?? [:] where (cfg.roles[name]?.model ?? "").isEmpty {
                var r = cfg.roles[name] ?? RoleConfig()
                r.provider = v["provider"] as? String ?? ""
                r.model = v["model"] as? String ?? ""
                cfg.roles[name] = r
            }
            if let f = cj["focus"] as? String, !f.isEmpty { cfg.focus = f }
            store.saveConfig(cfg)
        }
        return rep
    }
}
