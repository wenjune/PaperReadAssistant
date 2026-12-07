import Foundation
import PDFKit

/// AI 整理：模型按内容给论文建议文件夹（已有的或新建的），也可以建议给已有文件夹改名。
/// 建议只是记在论文信息里，等研究者接受；接受时才真正移动或新建文件夹。移动只改分类，论文的笔记、分析、批注都不受影响。
public struct FolderSuggestion: Codable, Hashable, Sendable {
    public var folder: String
    public var isNew: Bool
    public var reason: String
    public init(folder: String, isNew: Bool, reason: String) { self.folder = folder; self.isNew = isNew; self.reason = reason }
}

public struct FolderRename: Codable, Hashable, Identifiable, Sendable {
    /// 文件夹的 id
    public var id: String
    public var from: String
    public var to: String
    public var reason: String
}

extension Store {
    public func renames() -> [FolderRename] { library().renames ?? [] }

    public func setRenames(_ r: [FolderRename]) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        lib.renames = r.isEmpty ? nil : r
        saveLibrary(lib)
    }

    /// 接受建议：移到建议的文件夹（没有就新建），原来的文件夹里不再有它
    public func acceptSuggestion(_ pid: String) {
        guard let s = meta(pid)?.suggest else { return }
        // 建议的是完整路径（例如"三维重建 / 建筑立面"）：有就用，没有的层级新建
        guard let c = collections().first(where: { collectionPath($0.id) == s.folder }) ?? collection(path: s.folder) else { return }
        updateMeta(pid) { $0.collections = [c.id]; $0.suggest = nil; $0.ignoredSuggest = nil }
    }

    /// 一篇论文只属于一个文件夹：移到指定的文件夹（nil 表示移到未分类）。只改分类，不动论文的任何文件
    public func moveToCollection(_ ids: [String], _ cid: String?) {
        for pid in ids { updateMeta(pid) { $0.collections = cid.map { [$0] } ?? []; if let s = $0.suggest, let c = cid, self.collections().first(where: { $0.id == c })?.name == s.folder { $0.suggest = nil } } }
    }

    /// 忽略建议：同一个文件夹不再建议
    public func ignoreSuggestion(_ pid: String) {
        updateMeta(pid) { $0.ignoredSuggest = $0.suggest?.folder; $0.suggest = nil }
    }

    /// 接受改名：文件夹改名，还没处理的建议里的旧名字一起换成新名字
    public func acceptRename(_ id: String) {
        guard let r = renames().first(where: { $0.id == id }) else { return }
        renameCollection(id, r.to)
        for pid in library().order where meta(pid)?.suggest?.folder.contains(r.from) == true { updateMeta(pid) { m in let f = (m.suggest?.folder ?? "").replacingOccurrences(of: r.from, with: r.to); m.suggest?.folder = f } }
        setRenames(renames().filter { $0.id != id })
    }
}

extension Engine {
    public nonisolated static func parseOrganize(_ text: String) -> (papers: [(id: String, folder: String, isNew: Bool, reason: String)], renames: [(from: String, to: String, reason: String)]) {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return ([], []) }
        let ps = (d["papers"] as? [[String: Any]] ?? []).compactMap { o -> (String, String, Bool, String)? in
            guard let id = o["id"] as? String else { return nil }
            return (id, (o["folder"] as? String ?? "").trimmingCharacters(in: .whitespaces), o["new"] as? Bool ?? false, o["reason"] as? String ?? "")
        }
        let rs = (d["renames"] as? [[String: Any]] ?? []).compactMap { o -> (String, String, String)? in
            guard let f = o["folder"] as? String, let t = o["to"] as? String, !t.trimmingCharacters(in: .whitespaces).isEmpty, f != t else { return nil }
            return (f, t.trimmingCharacters(in: .whitespaces), o["reason"] as? String ?? "")
        }
        return (ps, rs)
    }

    /// 给论文建议文件夹。ids 为空时整理整个资料库；onlyNew 只看还没分类、也没有建议过的（导入后自动跑）
    @discardableResult
    public func organize(_ ids: [String]? = nil, onlyNew: Bool = false, manual: Bool = false, onKept: (@MainActor (Int) -> Void)? = nil) -> LiveRun {
        start(kind: "organize", pid: nil, title: "AI 整理", key: manual ? nil : (ids?.count == 1 ? "organize:\(ids![0])" : "organize")) { [unowned self] run in
            let lib = self.store.library()
            var targets = (ids ?? lib.order).compactMap { lib.papers[$0] }
            if onlyNew { targets = targets.filter { ($0.collections ?? []).isEmpty && $0.suggest == nil && $0.ignoredSuggest == nil && !self.organized.contains($0.id) } }
            guard !targets.isEmpty else { onKept?(0); return }
            targets.forEach { self.organized.insert($0.id) }
            // 标出正在分类的论文，列表里能看到状态
            let tids = targets.map(\.id)
            self.organizing.formUnion(tids)
            defer { self.organizing.subtract(tids) }
            // 研究者主动要求重新推荐：以前忽略过的不再屏蔽
            if manual { targets.forEach { m in self.store.updateMeta(m.id) { $0.ignoredSuggest = nil; $0.suggest = nil } } }
            let cols = self.store.collections()
            func names(_ m: PaperMeta) -> String { (m.collections ?? []).filter { id in cols.contains { $0.id == id } }.map { self.store.collectionPath($0) }.joined(separator: "、") }
            let folders = cols.map { c in
                let inside = lib.order.compactMap { lib.papers[$0] }.filter { ($0.collections ?? []).contains(c.id) }
                // 每个文件夹给几篇代表论文的题目和一句话内容，模型才知道这个文件夹实际装的是什么
                return "- \(self.store.collectionPath(c.id))（\(inside.count) 篇）\n" + inside.prefix(6).map { m in
                    "    · \(m.title.prefix(60))" + { let s = self.store.readString(m.id, "summary.txt"); return s.isEmpty ? "" : "：\(s.prefix(70))" }()
                }.joined(separator: "\n")
            }.joined(separator: "\n")
            var proposed: [String] = []
            var renames = onlyNew ? self.store.renames() : []
            run.total = (targets.count + 19) / 20
            for (n, batch) in stride(from: 0, to: targets.count, by: 20).map({ Array(targets[$0..<min($0 + 20, targets.count)]) }).enumerated() {
                try Task.checkCancellation()
                let items = batch.map { m -> String in
                    var body = self.store.readString(m.id, "summary.txt")
                    if body.isEmpty { body = m.note }
                    if body.isEmpty { body = self.pages(for: m.id)?.raw.first.map { String($0.prefix(500)) } ?? "" }
                    return "<论文 id=\"\(m.id)\">\n题目：\(m.title)\n现在的文件夹：\(names(m).isEmpty ? "（未分类）" : names(m))\n内容：\(body.prefix(600))\n</论文>"
                }.joined(separator: "\n\n")
                let user = "已有的文件夹：\n\(folders.isEmpty ? "（还没有文件夹）" : folders)" + (proposed.isEmpty ? "" : "\n\n这一轮已经提出的新文件夹（合适就继续用，不要再造相近的）：\(proposed.joined(separator: "、"))")
                    + (self.config.focus.isEmpty ? "" : "\n\n研究者的方向：\(self.config.focus)") + (manual ? "\n\n研究者主动要求重新判断这些论文的类别：请给出最合适的文件夹，可以和现在的一样（一样时 folder 写现在的文件夹名）。" : "") + "\n\n待整理的论文：\n\n" + items
                let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_organize.md")), LLMMessage(role: "user", text: user)])
                self.lastOrganizeReply = c.result.text
                let out = Engine.parseOrganize(c.result.text)
                for p in out.papers where batch.contains(where: { $0.id == p.id }) {
                    guard let m = self.store.meta(p.id), !p.folder.isEmpty, names(m) != p.folder, manual || m.ignoredSuggest != p.folder else {
                        if self.store.meta(p.id)?.suggest != nil, !onlyNew { self.store.updateMeta(p.id) { $0.suggest = nil } }
                        // 没给新建议的，记下模型的说法，界面上能告诉研究者为什么
                        self.organizeNotes[p.id] = p.folder.isEmpty ? "没有给出文件夹：\(p.reason)" : "当前类别「\(p.folder)」合适：\(p.reason)"
                        continue
                    }
                    self.organizeNotes[p.id] = nil
                    let exists = cols.contains { self.store.collectionPath($0.id) == p.folder }
                    if !exists, !proposed.contains(p.folder) { proposed.append(p.folder) }
                    self.store.updateMeta(p.id) { $0.suggest = FolderSuggestion(folder: p.folder, isNew: !exists, reason: p.reason) }
                    self.onPaperChanged?(p.id)
                }
                for r in out.renames {
                    guard let col = cols.first(where: { $0.name == r.from || self.store.collectionPath($0.id) == r.from }), !cols.contains(where: { $0.name == r.to }), !r.to.contains("/"), !renames.contains(where: { $0.id == col.id }) else { continue }
                    renames.append(FolderRename(id: col.id, from: col.name, to: r.to, reason: r.reason))
                }
                run.done = n + 1
            }
            self.store.setRenames(renames)
            self.onPaperChanged?(targets[0].id)
            // 模型的回复里漏掉的论文也算没有建议
            let missed = targets.filter { self.store.meta($0.id)?.suggest == nil && self.organizeNotes[$0.id] == nil }
            missed.forEach { self.organizeNotes[$0.id] = "模型没有给出这篇的结果，可以再试一次" }
            onKept?(targets.filter { self.store.meta($0.id)?.suggest == nil }.count)
        }
    }

    /// 这篇论文现在在做什么（列表里显示）；没有任务时返回 nil
    public func activity(_ pid: String) -> String? {
        if organizing.contains(pid) { return "正在执行 AI 分类" }
        let mine = runs.filter { $0.isActive && $0.paperID == pid }
        guard let r = mine.first(where: { $0.kind != "followup" }) else { return nil }
        switch r.kind {
        case "fetch", "local": return "正在获取全文"
        case "restore": return "正在取回 PDF"
        case "trpdf": return "正在翻译全文"
        case "ocrpdf": return "正在识别扫描件的文字"
        case "translate": return "正在翻译"
        case "attach": return "正在识别拖入的 PDF"
        case "note": return "正在总结批注"
        case "links": return "正在整理关联"
        case "chat": return "正在回答"
        case "digest": return "正在生成论文档案"
        case "persona": return "正在确定阅读身份"
        case "batch": return "正在获取全文"
        default: return "正在" + r.title
        }
    }

    public nonisolated static func parseRelation(_ text: String) -> String {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any], let r = d["relation"] as? String,
              ["original", "translation", "other"].contains(r) else { return "unsure" }
        return r
    }

    /// 把 PDF 拖到一个条目上时，判断它和这个条目的关系：original（这篇论文的原文或另一个版本）、translation（译文或双语对照）、other（别的论文）、unsure（判断不了）
    public func classifyAttachment(_ pid: String, url: URL) async -> String {
        guard config.isConfigured, let m = store.meta(pid), let d = PDFDocument(url: url) else { return "unsure" }
        let head = String((0..<min(2, d.pageCount)).compactMap { d.page(at: $0)?.string }.joined(separator: "\n").prefix(1500))
        guard head.trimmingCharacters(in: .whitespacesAndNewlines).count > 80 else { return "unsure" }
        let box = UncheckedBox(NSMutableString(string: "unsure"))
        let run = start(kind: "attach", pid: pid, title: "识别拖入的 PDF", key: "\(pid):attach:\(url.lastPathComponent)") { [unowned self] run in
            let orig = self.pages(for: pid)?.raw.first.map { String($0.prefix(800)) } ?? ""
            let sum = self.store.readString(pid, "summary.txt")
            let user = "条目的标题：\(m.title)\n条目的摘要或总结：\(sum.isEmpty ? m.note.prefix(400) : sum.prefix(400))\n"
                + (orig.isEmpty ? "这个条目还没有原文 PDF。" : "条目已有的原文首页：\n\(orig)") + "\n\n拖进来的 PDF（\(url.lastPathComponent)）的开头：\n\(head)"
            let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_attach.md")), LLMMessage(role: "user", text: user)])
            box.v.setString(Engine.parseRelation(c.result.text))
        }
        await run.wait()
        return box.v as String
    }

    /// 把外部翻译的 PDF 作为这篇论文的译文（和 App 自己翻译的共用一个位置）
    public func setTranslatedPDF(_ pid: String, from url: URL) throws {
        let dest = store.translatedPDFURL(pid)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: url, to: dest)
        onPaperChanged?(pid)
        autoTextLayer(pid)   // 外部翻译的 PDF 常常是图片：自动加文字层
    }

    /// 删除译文 PDF。译文上的批注跟着删掉（没有译文它们就对不上位置了），原文和原文上的批注不动
    public func removeTranslatedPDF(_ pid: String) {
        try? FileManager.default.removeItem(at: store.translatedPDFURL(pid))
        try? FileManager.default.removeItem(at: store.paperDir(pid).appendingPathComponent(".translating.pdf"))
        let notes = store.annotations(pid)
        if notes.contains(where: { $0.layer == "tr" }) { store.saveAnnotations(pid, notes.filter { $0.layer != "tr" }) }
        onPaperChanged?(pid)
    }

    /// 清空选中文字翻译留下的翻译笔记
    public func clearTranslationNotes(_ pid: String) {
        try? FileManager.default.removeItem(at: store.paperDir(pid).appendingPathComponent("translations.json"))
        onPaperChanged?(pid)
    }
}
