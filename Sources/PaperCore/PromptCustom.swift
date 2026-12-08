import Foundation

/// 提示词的修改：每一项都有"默认提示词"（随 App 自带、随更新改进，只读）和"当前提示词"（默认是默认提示词的副本，可以改）。
/// 改过的项单独保存在资料库的 prompts/custom.json（随云端同步），更新 App 不会清掉；每一项单独保存、单独恢复默认。
/// 修改时记下当时默认提示词的指纹：之后 App 更新了这一项的默认提示词，设置里会提示，你可以对照新的默认决定是否恢复。
///
/// 只有和阅读方式、阅读目标直接相关的项可以改；总原则、阅读身份、通读、复核、引文修正、找论文、来源识别这类
/// 系统流程提示词决定了工作流程和输出格式，只读。
public struct PromptEdit: Codable, Equatable, Sendable {
    public var text: String
    /// 修改时默认提示词的指纹
    public var base: String
    public var updated: Double
}

/// 阅读边界：研究者定的"要这样写 / 不要这样写"，每行一条，对所有对话生效。
/// base 记下修改时的默认条目：以后 App 更新了默认条目，新增的会补进来，研究者自己加的和改过的都保留
public struct PromptRules: Codable, Equatable, Sendable {
    public var yes: [String]
    public var no: [String]
    public var baseYes: [String]
    public var baseNo: [String]
}

public struct PromptItem: Identifiable, Hashable, Sendable {
    /// m:模块 id / p:阅读目的 id / 文件名（辅助提示词）
    public var id: String
    public var name: String
    public var group: String
    public var hint: String
}

public struct PromptCustom: Codable, Equatable, Sendable {
    /// 修改：替换这一项的提示词
    public var edits: [String: PromptEdit] = [:]
    /// 补充：接在这一项提示词（默认的或改过的）后面的额外要求；"all" 对所有对话生效（旧版，启动时并进阅读边界）
    public var adds: [String: String] = [:]
    /// 阅读边界；nil 表示用默认的
    public var rules: PromptRules?
    public var updated: Double = 0
    // 0.4.0 的"补充要求"，读进来后合并成当前提示词
    public var global: String?
    public var modules: [String: String]?
    public var sections: [String: [LegacySection]]?
    public var purposes: [String: String]?
    public var tools: [String: String]?
    public init() {}

    // 0.4.0 的文件里没有 edits，缺的字段一律按空处理，不能因为少一个字段就整个读不出来
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        edits = (try? c.decodeIfPresent([String: PromptEdit].self, forKey: .edits)) ?? [:]
        adds = (try? c.decodeIfPresent([String: String].self, forKey: .adds)) ?? [:]
        rules = try? c.decodeIfPresent(PromptRules.self, forKey: .rules)
        updated = (try? c.decodeIfPresent(Double.self, forKey: .updated)) ?? 0
        global = try? c.decodeIfPresent(String.self, forKey: .global)
        modules = try? c.decodeIfPresent([String: String].self, forKey: .modules)
        sections = try? c.decodeIfPresent([String: [LegacySection]].self, forKey: .sections)
        purposes = try? c.decodeIfPresent([String: String].self, forKey: .purposes)
        tools = try? c.decodeIfPresent([String: String].self, forKey: .tools)
    }

    public struct LegacySection: Codable, Equatable, Sendable { public var title: String; public var ask: String }

    /// 可以修改的辅助提示词
    public static let toolFiles: [(file: String, name: String, hint: String)] = []

    /// 补充要求接在提示词后面的写法
    public static func block(_ items: [String]) -> String {
        let t = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return t.isEmpty ? "" : "\n\n<研究者的补充要求（和上面的格式、准确性要求冲突时以上面为准）>\n" + t.joined(separator: "\n") + "\n</研究者的补充要求>"
    }

    static func fingerprint(_ s: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 16)
    }
}

extension PromptLibrary {
    var customURL: URL { store.userPromptsDir.appendingPathComponent("custom.json") }

    public func custom() -> PromptCustom { store.readJSON(PromptCustom.self, from: customURL) ?? PromptCustom() }

    func saveCustomFile(_ c: PromptCustom) {
        var c = c
        c.updated = Date().timeIntervalSince1970
        store.writeJSON(c, to: customURL)
    }

    /// 可以修改的项，按分组排好
    public func editableItems() -> [PromptItem] { [] }

    // MARK: 阅读边界

    static func parseRules(_ text: String) -> (yes: [String], no: [String]) {
        var yes: [String] = [], no: [String] = [], inNo = false
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("不要") && t.hasSuffix("：") { inNo = true; continue }
            if t.hasPrefix("要") && t.hasSuffix("：") { inNo = false; continue }
            guard t.hasPrefix("- ") else { continue }
            let item = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if !item.isEmpty { if inNo { no.append(item) } else { yes.append(item) } }
        }
        return (yes, no)
    }

    /// 把文本框里的内容拆成条目：每行一条，去掉开头的"- "和空行
    public static func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { l -> String in
            let t = l.trimmingCharacters(in: .whitespaces)
            return (t.hasPrefix("- ") ? String(t.dropFirst(2)) : t).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    /// 随 App 自带的默认条目
    public func defaultRules() -> (yes: [String], no: [String]) { PromptLibrary.parseRules(text("_rules.md")) }

    /// 现在生效的条目。研究者改过时：TA 的条目都保留；默认里后来新增的补在后面；默认里后来去掉、TA 又没动过的一起去掉
    public func rules() -> (yes: [String], no: [String]) {
        let d = defaultRules()
        guard let u = custom().rules else { return d }
        func merge(_ user: [String], _ base: [String], _ def: [String]) -> [String] {
            user.filter { !(base.contains($0) && !def.contains($0)) } + def.filter { !base.contains($0) && !user.contains($0) }
        }
        return (merge(u.yes, u.baseYes, d.yes), merge(u.no, u.baseNo, d.no))
    }

    public var rulesEdited: Bool { custom().rules != nil }

    public func saveRules(yes: [String], no: [String]) {
        var c = custom()
        let d = defaultRules()
        c.rules = yes == d.yes && no == d.no ? nil : PromptRules(yes: yes, no: no, baseYes: d.yes, baseNo: d.no)
        saveCustomFile(c)
    }

    public func resetRules() {
        var c = custom()
        c.rules = nil
        saveCustomFile(c)
    }

    /// 接在任务后面的〈边界〉
    public func rulesBlock() -> String {
        let r = rules()
        guard !r.yes.isEmpty || !r.no.isEmpty else { return "" }
        return "\n\n<边界>" + (r.yes.isEmpty ? "" : "\n要这样写：\n" + r.yes.map { "- " + $0 }.joined(separator: "\n"))
            + (r.no.isEmpty ? "" : "\n不要这样写：\n" + r.no.map { "- " + $0 }.joined(separator: "\n")) + "\n</边界>"
    }

    /// 只读的系统流程提示词
    public func systemFiles() -> [String] {
        let editable = Set(PromptCustom.toolFiles.map(\.file) + ["_rules.md"])
        return allFiles().filter { $0.hasPrefix("_") && !editable.contains($0) }
    }

    /// 某一项的默认提示词
    public func defaultText(_ id: String) -> String { text(id) }

    /// 某一项的当前提示词：改过就用改过的，否则就是默认的
    public func currentText(_ id: String) -> String { custom().edits[id]?.text ?? defaultText(id) }

    public func isEdited(_ id: String) -> Bool { custom().edits[id] != nil }

    /// 改过之后，App 更新了这一项的默认提示词
    public func defaultChanged(_ id: String) -> Bool {
        guard let e = custom().edits[id] else { return false }
        return e.base != PromptCustom.fingerprint(defaultText(id))
    }

    /// 保存这一项；和默认的一样就当作没改
    public func saveEdit(_ id: String, _ text: String) {
        var c = custom()
        let d = defaultText(id)
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == d.trimmingCharacters(in: .whitespacesAndNewlines) { c.edits[id] = nil }
        else { c.edits[id] = PromptEdit(text: text, base: PromptCustom.fingerprint(d), updated: Date().timeIntervalSince1970) }
        saveCustomFile(c)
    }

    /// 只恢复这一项
    public func resetEdit(_ id: String) {
        var c = custom()
        c.edits[id] = nil
        saveCustomFile(c)
    }

    /// 以前的"补充要求"（接在提示词后面的额外要求）不再单独存在：对所有步骤生效的那条并进阅读边界的"要这样写"，
    /// 每一项的补充接到这一项的当前提示词末尾。研究者写的内容一条不丢
    public func mergeAdds() {
        var c = custom()
        guard !c.adds.isEmpty else { return }
        let extra = c.adds.values.flatMap { PromptLibrary.lines($0) }
        c.adds = [:]
        saveCustomFile(c)
        addRuleLines(extra)
    }

    /// 把几条要求加进阅读边界的"要这样写"（已有的不重复）
    public func addRuleLines(_ lines: [String]) {
        let r = rules(), d = defaultRules()
        let extra = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && !r.yes.contains($0) }
        guard !extra.isEmpty else { return }
        var c = custom()
        c.rules = PromptRules(yes: r.yes + extra, no: r.no, baseYes: d.yes, baseNo: d.no)
        saveCustomFile(c)
    }

    /// 0.4.0 的补充要求：并进阅读边界
    public func migrateAdditions() {
        var c = custom()
        guard c.global != nil || c.modules != nil || c.sections != nil || c.purposes != nil || c.tools != nil else { return }
        let lines = PromptLibrary.lines(c.global ?? "")
        c.global = nil; c.modules = nil; c.sections = nil; c.purposes = nil; c.tools = nil
        saveCustomFile(c)
        addRuleLines(lines)
    }

    /// 更早的版本是整份覆盖自带的提示词文件。第一次运行新版本时移到 prompts/旧版改动/ 保存起来，不再生效
    @discardableResult
    public func retireOverrides() -> [String] {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(atPath: store.userPromptsDir.path)) ?? []).filter { $0.hasSuffix(".md") }
        guard !files.isEmpty else { return [] }
        let dest = store.userPromptsDir.appendingPathComponent("旧版改动")
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for f in files {
            let to = dest.appendingPathComponent(f)
            try? fm.removeItem(at: to)
            try? fm.moveItem(at: store.userPromptsDir.appendingPathComponent(f), to: to)
        }
        return files
    }
}
