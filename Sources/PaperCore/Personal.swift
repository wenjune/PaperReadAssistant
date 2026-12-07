import Foundation

/// 跟着研究者走的个性化设置：研究方向、研究画像、阅读偏好（阅读记忆）、开场问题等。
/// 存在资料库根目录的 personal.json，随云端同步；模型、API Key、存储位置这类本机设置仍留在 config.json。
/// 使用痕迹 usage.json（阅读偏好的依据）也随云端同步，两台设备的记录合并。
public struct PersonalSettings: Codable, Equatable, Sendable {
    public var focus = ""
    public var profiles: [ResearchProfile] = []
    public var activeProfile = ""
    public var readingMemory = ""
    public var memoryUpdated: Double = 0
    public var guideAuto = true
    public var followUps = true
    public var quickAsks: [String] = []
    public var recentCount = 10
    /// 最后修改的时间：两台设备都改过时，新的为准
    public var updated: Double = 0

    public init() {}

    /// 还什么都没填（新装的设备）
    public var isBlank: Bool { focus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && profiles.isEmpty && readingMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// 内容是否相同（不比较修改时间）
    func sameContent(_ o: PersonalSettings) -> Bool {
        var a = self, b = o
        a.updated = 0; b.updated = 0
        return a == b
    }
}

extension AppConfig {
    public var personal: PersonalSettings {
        var p = PersonalSettings()
        p.focus = focus; p.profiles = profiles; p.activeProfile = activeProfile
        p.readingMemory = readingMemory; p.memoryUpdated = memoryUpdated; p.guideAuto = guideAuto
        p.followUps = followUps; p.quickAsks = quickAsks; p.recentCount = recentCount
        return p
    }

    public mutating func apply(_ p: PersonalSettings) {
        focus = p.focus; profiles = p.profiles; activeProfile = p.activeProfile
        readingMemory = p.readingMemory; memoryUpdated = p.memoryUpdated; guideAuto = p.guideAuto
        followUps = p.followUps; if !p.quickAsks.isEmpty { quickAsks = p.quickAsks }; recentCount = p.recentCount
    }
}

extension Store {
    public var personalURL: URL { root.appendingPathComponent("personal.json") }

    public func personal() -> PersonalSettings? { readJSON(PersonalSettings.self, from: personalURL) }

    /// 设置有变化时写进 personal.json，并记下修改时间
    func savePersonal(from cfg: AppConfig) {
        var p = cfg.personal
        let old = personal()
        if let old, old.sameContent(p) { return }
        // 第一次从旧的 config.json 生成时记成很早的时间：别的设备上真正改过的设置优先
        p.updated = old == nil ? (p.isBlank ? 0 : 1) : Date().timeIntervalSince1970
        writeJSON(p, to: personalURL)
    }

    /// 合并别的设备的使用痕迹（按时间和内容去重，只留最近 300 条）
    func mergeUsage(_ other: [UsageEvent]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let mine = usage()
        var seen = Set(mine.map { "\($0.time)|\($0.text)" })
        let extra = other.filter { seen.insert("\($0.time)|\($0.text)").inserted }
        guard !extra.isEmpty else { return false }
        writeJSON(Array((mine + extra).sorted { $0.time < $1.time }.suffix(300)), to: usageURL)
        return true
    }
}

extension Engine {
    /// 从云端拉下来的个性化设置比本机新时采用，并通知界面
    func adoptPersonal(_ remote: PersonalSettings, force: Bool = false) {
        let local = store.personal()
        guard force || remote.updated > (local?.updated ?? 0) || ((local?.isBlank ?? true) && !remote.isBlank) else { return }
        store.writeJSON(remote, to: store.personalURL)
        var cfg = config
        cfg.apply(remote)
        guard cfg != config else { return }
        config = cfg
        onConfigPulled?(cfg)
    }
}
