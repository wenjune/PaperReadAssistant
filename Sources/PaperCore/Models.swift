import Foundation

// MARK: - 论文

public struct PaperMeta: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var url: String = ""
    public var pdfURL: String = ""
    public var tags: [String] = []
    public var note: String = ""
    public var venue: String = ""
    public var score: String = ""
    public var extra: [String: String] = [:]
    public var added: Double = Date().timeIntervalSince1970
    /// 论文文件夹名（"标题 [id]"）。创建后保持不变，改标题不会移动文件夹。
    public var folder: String?
    public var folderSyncLocked: Bool?
    /// PDF 的状态：nil 或 local = 在本地；archived = 已归档到云端；released = 已释放，可按来源重新下载
    public var pdfState: String?
    public var pdfBytes: Int?
    /// PDF 的来源：http 链接表示可以重新下载；其他（手动上传等）表示本地是唯一副本
    public var pdfSource: String?
    /// 归档后的文件名
    public var archiveName: String?
    public var archiveTarget: String?
    /// 在 PDF 里做过高亮等修改：这时不能靠重新下载恢复，只能归档
    public var pdfEdited: Bool?
    public var lastOpened: Double?
    public var starred: Bool?
    /// 导入清单里给出的本地 PDF 路径（例如 Zotero 导出的附件路径）
    public var localFile: String?
    /// 论文信息最近一次修改的时间（多设备同步时新的为准）
    public var updated: Double?
    /// AI 整理给出的文件夹建议，和研究者忽略过的那个文件夹名
    public var suggest: FolderSuggestion?
    public var ignoredSuggest: String?
    /// 读这篇论文时用哪份研究画像（nil 用默认的，"none" 不用）
    public var profile: String?
    /// 来源和等级（见 Venue.swift）
    public var venueInfo: VenueInfo?
    /// 重要程度 1–5（0 或 nil 表示没标）
    public var importance: Int?
    /// 所在的文件夹（PaperCollection 的 id）
    public var collections: [String]?

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public struct Library: Codable {
    public var order: [String] = []
    public var papers: [String: PaperMeta] = [:]
    /// 文件夹（像 Zotero 的分类）。一篇论文可以同时放在几个文件夹里
    public var collections: [PaperCollection]?
    public var deletedCollections: [String: Double]?
    /// AI 整理建议的文件夹改名
    public var renames: [FolderRename]?
    public init() {}
}

/// 研究画像：研究者具体在研究什么。可以直接写，也可以让模型读一个文件夹来总结
public struct ResearchProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: String = "rp_" + UUID().uuidString.prefix(8).lowercased()
    public var name: String
    public var text: String = ""
    public var folder: String = ""
    public var updated: Double = 0
    public init(name: String, text: String = "", folder: String = "") { self.name = name; self.text = text; self.folder = folder }
}

extension AppConfig {
    /// 某篇论文实际使用的画像：论文单独选过就用选的，否则用默认的
    public func profile(for paper: String?) -> ResearchProfile? {
        if paper == "none" { return nil }
        return profiles.first { $0.id == paper } ?? profiles.first { $0.id == activeProfile }
    }
}

public struct PaperCollection: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// 上级文件夹（nil 是最上层）
    public var parent: String?
    public var updated: Double?
    public init(id: String = "c_" + UUID().uuidString.prefix(8).lowercased(), name: String, parent: String? = nil) { self.id = id; self.name = name; self.parent = parent; self.updated = Date().timeIntervalSince1970 }
}

/// PDF 上的批注。存在论文文件夹的 annotations.json 里，不写进 PDF 文件（PDF 保持原样，随时可以重新下载；批注随云端同步）
public struct PDFNote: Codable, Identifiable, Hashable, Sendable {
    public var id: String = UUID().uuidString
    /// highlight / underline / strike
    public var kind: String
    /// yellow / green / blue / pink / purple
    public var color: String = "yellow"
    public var page: Int
    /// 每一行的矩形（PDF 页面坐标）：[x, y, 宽, 高]
    public var rects: [[Double]]
    /// 被标注的原文
    public var text: String
    /// 自己写的批注内容
    public var note: String = ""
    /// AI 对这段的总结
    public var summary: String = ""
    /// 标在哪个版本上：nil 是原文，"tr" 是译文
    public var layer: String?
    public var sourceTime: Double?
    public var time: Double = Date().timeIntervalSince1970
    public init(kind: String, color: String = "yellow", page: Int, rects: [[Double]], text: String) {
        self.kind = kind; self.color = color; self.page = page; self.rects = rects; self.text = text
    }

    public func canLocate(in originalTime: Double?) -> Bool {
        guard layer != "tr", let originalTime else { return true }
        return sourceTime.map { $0 == originalTime } ?? (time >= originalTime)
    }
}

public struct Section: Codable, Hashable {
    public var title: String
    public var kind: String
    public var page: Int
    public var text: String
}

public struct TextInfo: Codable {
    public var nPages: Int
    public var nChars: Int
    public var source: String
    public var isPDF: Bool
    public var time: Double
    public var sections: [Section]
    public var revision: String? = nil
}

public struct Progress: Codable, Equatable {
    public var read: [String] = []
    public var finished: Bool = false
    public init() {}
}

public struct ChatMsg: Codable, Identifiable, Hashable {
    public var id: String = UUID().uuidString
    public var role: String
    public var content: String
    public var time: Double = Date().timeIntervalSince1970
    public var model: String?
    /// 相对论文目录的图片路径（框选提问时的截图）
    public var image: String?
    public var page: Int?
    /// 研究者消息的原始内容（重新回答时原样再问）：实际的要求、完整的引用、是否用了自定义的显示文字
    public var asked: String?
    public var quote: String?
    public var customDisplay: Bool?
    /// AI 提出的可选追问。只有发送后的消息才写成用户消息。
    public var suggestions: [String]?
    /// 笔记对话里 AI 给出的新笔记草稿，以及研究者怎么处理的（replace / append / discard）
    public var proposal: String?
    public var proposalState: String?
    /// 这条回答用了什么上下文（例如"全文（缓存命中 92%）"）
    public var contextNote: String?
    public var usage: Usage?

    public init(role: String, content: String, model: String? = nil, image: String? = nil, page: Int? = nil) {
        self.role = role
        self.content = content
        self.model = model
        self.image = image
        self.page = page
    }
}

public struct Usage: Codable, Hashable, Sendable {
    public var input: Int = 0
    public var output: Int = 0
    /// 输入里命中提示词缓存的部分（服务商报告了才有）
    public var cached: Int?
    public init(input: Int = 0, output: Int = 0, cached: Int? = nil) {
        self.input = input
        self.output = output
        self.cached = cached
    }
}

// MARK: - 配置

public struct Provider: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// openai（OpenAI 兼容）或 anthropic
    public var kind: String
    public var baseURL: String
    public var preset: String?

    public init(id: String = String(UUID().uuidString.prefix(8)).lowercased(), name: String, kind: String, baseURL: String, preset: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.preset = preset
    }

    public var isMiniMax: Bool {
        let h = (URL(string: baseURL)?.host ?? "").lowercased()
        return h.contains("minimax")
    }
}

public struct RoleConfig: Codable, Hashable, Sendable {
    public var provider: String = ""
    public var model: String = ""
    public var temperature: Double? = 0.3
    public var maxTokens: Int? = 16000
    /// 思考强度：空 = 不传，由服务商决定；low / medium / high / xhigh / max
    public var effort: String? = nil
    public init(provider: String = "", model: String = "", temperature: Double? = 0.3, maxTokens: Int? = 16000) {
        self.provider = provider
        self.model = model
        self.temperature = temperature
        self.maxTokens = maxTokens
    }
}

public struct ArchiveConfig: Codable, Equatable, Sendable {
    /// none = 不归档；folder = 一个文件夹（iCloud 云盘、同步盘、移动硬盘、NAS）；webdav = WebDAV 网盘
    public var kind: String = "none"
    public var path: String = ""
    public var url: String = ""
    public var user: String = ""
    public init() {}
}

public struct AppConfig: Codable, Equatable {
    public var providers: [Provider] = []
    /// strong / fast / chat / vision
    public var roles: [String: RoleConfig] = [
        "strong": RoleConfig(maxTokens: 64000),
        "fast": RoleConfig(maxTokens: 32000),
        "chat": RoleConfig(temperature: 0.5, maxTokens: 32000),
        "vision": RoleConfig(maxTokens: 32000),
    ]
    public var focus: String = ""
    public var maxChars: Int = 160_000
    public var concurrency: Int = 2
    public var autoFetch: Bool = true
    /// 配置格式的版本，用于升级旧配置
    public var configVersion: Int = 14
    /// 从服务商的模型列表接口取到的模型能力（键是 服务商 id|模型名）
    public var modelCaps: [String: ModelCaps] = [:]
    /// 订阅额度用尽时自动等待重置后继续
    public var waitForQuota: Bool = true
    public var notify: Bool = true
    /// PDF 归档位置
    public var archive: ArchiveConfig = ArchiveConfig()
    /// 本地缓存上限（MB），0 表示不限制。设置了云存储时指整个本地资料库，超出后把最久没打开的论文整篇移到云端；没有云存储时只管 PDF。
    public var pdfCapMB: Int = 1024
    /// 找论文时不用的来源（见 Finder.sources）；默认都用
    public var sourcesOff: [String] = []
    /// 阅读记忆：研究者读论文时较上层的偏好（一个文本框，研究者可以直接改）
    public var readingMemory: String = ""
    public var memoryUpdated: Double = 0
    /// 每天自动更新一次阅读记忆
    public var guideAuto: Bool = true
    /// 每次回答后让 AI 想几个追问
    public var followUps: Bool = true
    /// 左侧"在读"里显示最近打开过的几篇
    public var recentCount: Int = 10
    /// 旧版的阅读记忆，读取后迁移
    public var readingMemories: [String: ReadingMemory] = [:]
    public var readingGuide: String = ""
    /// 研究画像可以有多份（不同的方向或课题），每份有自己的名字；activeProfile 是默认用的那一份
    public var profiles: [ResearchProfile] = []
    public var activeProfile: String = ""
    /// 以下三项是只有一份画像时的旧字段，读取配置时会并入 profiles
    public var profileFolder: String = ""
    public var researchProfile: String = ""
    public var profileRole: String = "strong"
    public var profileEffort: String = ""
    public var profileUpdated: Double = 0
    /// 导入纯图片的 PDF 时自动加文字层
    public var autoTextLayer: Bool = true
    /// 自动检查更新；是否接收测试版
    public var checkUpdates: Bool = true
    public var betaUpdates: Bool = true
    /// 用户选择跳过的版本
    public var skippedVersion: String = ""
    /// 设置了云存储时，资料库的内容自动同步到云端
    public var cloudSync: Bool = true
    /// 起步问题：还没开始对话时显示，点一下放进输入框
    public var quickAsks: [String] = ["这篇论文要解决什么问题？用通俗的话讲讲", "核心思路是什么？为什么这样做能行", "它能做到什么，边界在哪里", "对我的研究有什么启发"]

    public init() {}

    /// 研究者配置的模型：论文阅读（roles["strong"]，最好的模型：对话、论文档案、阅读记忆）、杂活（roles["util"]，翻译、找论文、分类、关联、追问建议等，
    /// 不填就用论文阅读模型的最低思考强度），外加备用。其余用途由它们推出来：
    /// - chat：和论文阅读是同一个模型（以前单独的"对话"模型已经合并）
    /// - fast：论文阅读模型取它支持的最低思考强度
    /// - vision：框选图表讲解，论文阅读模型支持图像时用它，否则只发文字
    public func role(_ name: String) -> RoleConfig {
        let reading = withAutoOutput(roles["strong"] ?? RoleConfig())
        let set = { (r: RoleConfig?) -> RoleConfig? in r.flatMap { !$0.provider.isEmpty && !$0.model.isEmpty ? self.withAutoOutput($0) : nil } }
        let chat = reading
        switch name {
        case "chat": return chat
        case "fast":
            var r = reading
            if let low = caps(provider: r.provider, model: r.model)?.efforts.first { r.effort = low }
            return r
        case "vision":
            return reading
        case "util":
            // 杂活：单独配了就用它，没配时用论文阅读模型的最低思考强度
            if let u = set(roles["util"]) { return u }
            return role("fast")
        case "backup": return set(roles["backup"]) ?? reading
        default: return reading
        }
    }

    /// 最大输出不用研究者填：取模型允许的上限，但不超过 64000（思考过程也占这个额度）
    func withAutoOutput(_ r: RoleConfig) -> RoleConfig {
        var r = r
        let cap = caps(provider: r.provider, model: r.model)?.maxOutput ?? 64000
        r.maxTokens = min(cap, 64000)
        return r
    }

    /// 框选图表讲解时用哪个模型、能不能看图
    public var visionNote: String {
        let v = role("vision")
        guard !v.model.isEmpty else { return "" }
        return caps(provider: v.provider, model: v.model)?.vision == true ? "框选图表讲解用 \(v.model)（支持图像）" : "论文阅读模型没有确认支持图像，框选图表时只发那一页的文字"
    }

    public func provider(_ id: String) -> Provider? { providers.first { $0.id == id } }
    public var isConfigured: Bool {
        let s = roles["strong"] ?? RoleConfig()
        return !s.model.isEmpty && provider(s.provider) != nil
    }
}

// MARK: - 工具

/// 宽松解码：先把默认值编码成字典，再用磁盘上的字段覆盖，这样新增的顶层字段不会让旧配置解码失败。
/// 嵌套结构里后续新增的字段必须是 Optional。
public func lenientDecode<T: Codable>(_ data: Data, default def: T) -> T {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let defData = try? JSONEncoder().encode(def),
          var base = try? JSONSerialization.jsonObject(with: defData) as? [String: Any]
    else { return def }
    for (k, v) in obj { base[k] = v }
    guard let merged = try? JSONSerialization.data(withJSONObject: base),
          let out = try? JSONDecoder().decode(T.self, from: merged)
    else { return (try? JSONDecoder().decode(T.self, from: data)) ?? def }
    return out
}

public struct Rx {
    let re: NSRegularExpression
    public init(_ pattern: String, _ options: NSRegularExpression.Options = []) {
        // 模式都是代码里的常量，写错应当在开发期直接暴露
        re = try! NSRegularExpression(pattern: pattern, options: options)
    }

    public func test(_ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// 第一个匹配的各捕获组（下标 0 是整体）
    public func groups(_ s: String) -> [String?]? {
        guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } }
    }

    public func all(_ s: String) -> [NSTextCheckingResult] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s))
    }

    public func replace(_ s: String, _ template: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
}
