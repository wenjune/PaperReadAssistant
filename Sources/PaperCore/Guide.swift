import Foundation

/// 0.8.3 的阅读记忆（按画像分开、分四栏）。只用于读取旧配置并迁移成一个文本框
public struct ReadingPreferences: Codable, Equatable, Sendable {
    public var background = ""
    public var focus = ""
    public var style = ""
    public var transfer = ""
    public init() {}
    public var text: String {
        [("读者背景", background), ("关注重点", focus), ("讲解方式", style), ("研究联系", transfer)]
            .filter { !$0.1.isEmpty }.map { "- \($0.0)：\($0.1)" }.joined(separator: "\n")
    }
}

public struct ReadingMemory: Codable, Equatable, Sendable {
    public var instructions = ""
    public var preferences = ReadingPreferences()
    public init() {}
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        instructions = (try? c.decodeIfPresent(String.self, forKey: .instructions)) ?? ""
        preferences = (try? c.decodeIfPresent(ReadingPreferences.self, forKey: .preferences)) ?? ReadingPreferences()
    }
}

/// 使用痕迹：发送的问题、加入笔记的内容、要求解释的概念等。阅读记忆据此更新
public struct UsageEvent: Codable, Sendable {
    public var kind: String
    public var text: String
    public var time: Double
    public var scope: String?
    public var paper: String?
}

extension Store {
    var usageURL: URL { root.appendingPathComponent("usage.json") }

    public func usage() -> [UsageEvent] { readJSON([UsageEvent].self, from: usageURL) ?? [] }

    public func logUsage(_ kind: String, _ text: String, scope: String? = nil, paper: String? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var all = usage()
        all.append(UsageEvent(kind: kind, text: String(text.prefix(200)), time: Date().timeIntervalSince1970, scope: scope, paper: paper))
        writeJSON(Array(all.suffix(300)), to: usageURL)
    }
}

/// 阅读记忆：一个文本框，记研究者读论文时较上层的偏好。AI 每天根据使用痕迹更新一次，也可以手动更新；研究者可以直接改
extension Engine {
    /// 给模型看的材料：研究方向、画像、文件夹、最近的问题、加入笔记的内容、笔记和批注，以及现在的阅读记忆
    public func memoryMaterial() -> String {
        var parts: [String] = []
        let focus = config.focus.trimmingCharacters(in: .whitespacesAndNewlines)
        if !focus.isEmpty { parts.append("研究方向：\(focus.prefix(1000))") }
        for p in config.profiles where !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append("研究画像「\(p.name)」：\n\(p.text.prefix(800))") }
        let folders = store.collections().map { store.collectionPath($0.id) }
        if !folders.isEmpty { parts.append("资料库的文件夹：" + folders.prefix(30).joined(separator: "、")) }
        let labels = ["question": "研究者发的问题", "saved": "研究者加入笔记的内容", "explain": "研究者要求解释的概念", "rewrite": "研究者的改写要求"]
        let events = store.usage().suffix(60)
        for (k, label) in labels {
            let items = events.filter { $0.kind == k }.suffix(k == "question" ? 30 : 12).map { "- \($0.text.prefix(k == "saved" ? 140 : 100))" }
            if !items.isEmpty { parts.append("\(label)：\n" + items.joined(separator: "\n")) }
        }
        let lib = store.library()
        let recent = lib.order.compactMap { lib.papers[$0] }.sorted { ($0.lastOpened ?? 0) > ($1.lastOpened ?? 0) }.prefix(10)
        var notes: [String] = []
        for m in recent {
            notes += store.annotations(m.id).filter { !$0.note.isEmpty }.suffix(3).map { "- 批注：\($0.note.prefix(100))" }
            let n = store.readString(m.id, "notes.md").trimmingCharacters(in: .whitespacesAndNewlines)
            if !n.isEmpty { notes.append("- 笔记（\(m.title.prefix(30))）：\(n.prefix(200).replacingOccurrences(of: "\n", with: " "))") }
        }
        if !notes.isEmpty { parts.append("批注和笔记：\n" + notes.prefix(24).joined(separator: "\n")) }
        let cur = config.readingMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        parts.append("现在的阅读记忆：\n" + (cur.isEmpty ? "（空）" : cur))
        return parts.joined(separator: "\n\n")
    }

    /// 上次更新之后有没有新的使用痕迹
    public var memoryHasNews: Bool {
        let since = config.memoryUpdated
        if store.usage().contains(where: { $0.time > since }) { return true }
        return false
    }

    /// 到了每天自动更新的时候
    public var memoryDue: Bool {
        config.guideAuto && config.isConfigured && Date().timeIntervalSince1970 - config.memoryUpdated > 86400 && memoryHasNews
    }

    /// 把模型的输出整理成 3–6 条、总长不超过约 300 字
    public nonisolated static func tidyMemory(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        lines = lines.map { $0.hasPrefix("- ") ? $0 : "- " + $0.trimmingCharacters(in: CharacterSet(charactersIn: "-*•· ")) }
        var out: [String] = [], total = 0
        for l in lines.prefix(6) {
            guard total + l.count <= 360 else { break }
            out.append(l); total += l.count
        }
        return out.joined(separator: "\n")
    }

    /// 让 AI 更新阅读记忆。结果交给调用方存进配置
    @discardableResult
    public func updateMemory(onDone: @escaping @MainActor (String) -> Void) -> LiveRun {
        start(kind: "guide", pid: nil, title: "更新阅读记忆", key: "guide") { [unowned self] run in
            let before = self.config.readingMemory
            let c = try await self.call(run, role: "strong", messages: [LLMMessage(role: "system", text: self.prompts.text("_guide.md")),
                                                                        LLMMessage(role: "user", text: self.memoryMaterial())])
            try Task.checkCancellation()
            let t = Engine.tidyMemory(c.result.text)
            guard t.count >= 6 else { throw FetchError.failed("模型没有给出可用的阅读记忆，保留原来的") }
            // 等模型的时候研究者改过文本框：不覆盖
            guard self.config.readingMemory == before else { throw FetchError.failed("阅读记忆在更新期间被修改过，保留你改的版本") }
            onDone(t)
        }
    }

    nonisolated static func jsonObjectData(_ text: String) -> Data? {
        guard let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), first < last else { return nil }
        return Data(text[first...last].utf8)
    }
}

extension ChatMsg {
    /// 旧对话正文中仍可能包含建议。读取时识别明确标记的末尾区块。
    public static func splitAnswer(_ text: String) -> (body: String, suggestions: [String]) {
        let lines = text.components(separatedBy: "\n")
        guard let index = lines.lastIndex(where: {
            Rx(#"^\s*(?:#{1,6}\s+)?(?:\*\*)?(?:可以接着问|推荐追问|AI\s*建议的追问)(?:\*\*)?\s*[:：]?\s*(?:\*\*)?\s*$"#).test($0)
        }), index > 0 else { return (text, []) }
        let tail = lines.dropFirst(index + 1).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !tail.isEmpty, tail.count <= 6, tail.allSatisfy({ Rx(#"^(\d+[.、)]\s*|[-*•]\s+)"#).test($0) || $0.hasSuffix("？") || $0.hasSuffix("?") }) else { return (text, []) }
        let suggestions = tail.map(questionText).filter { !$0.isEmpty }
        let body = lines.prefix(index).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? (text, []) : (body, suggestions)
    }

    static func questionText(_ line: String) -> String {
        Rx(#"^\s*(?:\d+[.、)]\s*|[-*•]\s+)"#).replace(line, "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var answerBody: String { role == "assistant" ? Self.splitAnswer(content).body : content }

    /// 显示的正文：追问建议不和回答混在一起，单独显示在最新一条回答下面
    public var displayContent: String { answerBody }
}
