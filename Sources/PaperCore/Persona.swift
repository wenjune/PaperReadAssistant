import Foundation

struct ReadingPlan: Codable {
    struct Anchor: Codable {
        var page: Int
        var question: String
        var visual: Bool
    }

    var lens: String
    var types: [String]
    var criteria: [String]
    var anchors: [Anchor]
    var uncertainty: String

    var text: String {
        var parts = ["**身份**：\(lens)"]
        if !types.isEmpty { parts.append("**论文类型**：\(types.joined(separator: "、"))") }
        if !criteria.isEmpty { parts.append("**查证重点**：\n" + criteria.map { "- \($0)" }.joined(separator: "\n")) }
        if !anchors.isEmpty {
            parts.append("**建议先读**：\n" + anchors.map { "- \($0.question)【P\($0.page)】" }.joined(separator: "\n"))
        }
        if !uncertainty.isEmpty { parts.append("**待核实**：\(uncertainty)") }
        return parts.joined(separator: "\n\n")
    }
}

extension Engine {
    static let fallbackPersona = "**身份**：熟悉学术研究的阅读助手，按论文实际的论证和材料解释。"

    public func persona(_ pid: String) -> String {
        store.readString(pid, "persona.md").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func readingPlan(_ pid: String) -> ReadingPlan? {
        store.readJSON(ReadingPlan.self, from: store.paperDir(pid).appendingPathComponent("reading-plan.json"))
    }

    public func savePersona(_ pid: String, _ text: String) {
        store.writeString(pid, "persona.md", text.trimmingCharacters(in: .whitespacesAndNewlines))
        try? store.fm.removeItem(at: store.paperDir(pid).appendingPathComponent("reading-plan.json"))
        onPaperChanged?(pid)
    }

    func ensurePersona(_ run: LiveRun, _ pid: String) async {
        guard persona(pid).isEmpty, config.isConfigured, store.hasText(pid) else { return }
        if let t = personaTasks[pid] { await t.value; return }
        let t = Task { @MainActor [weak self] in
            _ = await self?.buildPersona(run, pid)
        }
        personaTasks[pid] = t
        await t.value
        personaTasks[pid] = nil
    }

    @discardableResult
    func buildPersona(_ run: LiveRun, _ pid: String) async -> Bool {
        guard let meta = store.meta(pid), let info = store.textInfo(pid) else { return false }
        run.addLog("先看题目、摘要和章节线索，拟定阅读计划…")
        let body = info.sections.filter { $0.kind != "references" }
        let all = body.map(\.text).joined(separator: "\n")
        let facts = Engine.metaBlock(meta) + "\n共 \(info.nPages) 页"
        let titles = body.prefix(40).map { "\($0.title)（第 \($0.page) 页起）" }.joined(separator: "\n")
        let tail = body.last { $0.kind == "conclusion" }.map { String($0.text.prefix(1500)) } ?? String(all.suffix(1500))
        let user = "<论文信息>\n\(facts)\n</论文信息>\n\n<开头>\n\(all.prefix(3200))\n</开头>\n\n<章节标题>\n\(titles)\n</章节标题>\n\n<结尾>\n\(tail)\n</结尾>"
        do {
            let call = try await call(run, role: "fast", messages: [LLMMessage(role: "system", text: prompts.text("_persona.md")), LLMMessage(role: "user", text: user)]) { _ in }
            try Task.checkCancellation()
            guard !call.result.cut, let data = Engine.jsonObjectData(call.result.text),
                  var plan = try? JSONDecoder().decode(ReadingPlan.self, from: data),
                  !plan.lens.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  store.textInfo(pid)?.time == info.time else {
                run.addLog("阅读计划格式无效，沿用已有视角")
                return false
            }
            plan.lens = String(plan.lens.prefix(130))
            plan.types = plan.types.prefix(4).map { String($0.prefix(45)) }
            plan.criteria = plan.criteria.prefix(5).map { String($0.prefix(140)) }
            plan.anchors = plan.anchors.filter { (1...max(info.nPages, 1)).contains($0.page) && !$0.question.isEmpty }.prefix(4)
                .map { ReadingPlan.Anchor(page: $0.page, question: String($0.question.prefix(140)), visual: $0.visual) }
            plan.uncertainty = String(plan.uncertainty.prefix(220))
            store.writeJSON(plan, to: store.paperDir(pid).appendingPathComponent("reading-plan.json"))
            store.writeString(pid, "persona.md", plan.text)
            onPaperChanged?(pid)
            return true
        } catch {
            run.addLog("阅读计划没有生成，沿用已有视角：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    public func regeneratePersona(_ pid: String) -> LiveRun {
        start(kind: "persona", pid: pid, title: "确定阅读身份", key: "\(pid):persona") { [unowned self] run in
            guard self.store.hasText(pid) else { throw FetchError.failed("还没有全文") }
            if let pending = self.personaTasks[pid] { await pending.value }
            guard await self.buildPersona(run, pid) else { throw FetchError.failed("没有生成新的阅读计划，已保留原有设置") }
        }
    }

    public nonisolated static func personaLine(_ text: String) -> String {
        guard let g = Rx(#"\*\*身份\*\*[:：]\s*([^\n]+)"#).groups(text), let line = g[1] else { return "" }
        var s = line.trimmingCharacters(in: .whitespaces)
        for p in ["你是一位", "你是一名", "你是"] where s.hasPrefix(p) { s.removeFirst(p.count); break }
        return s.split(whereSeparator: { "，。；,;".contains($0) }).first.map(String.init) ?? s
    }
}
