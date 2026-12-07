import Foundation

/// App 自带资源（提示词、网页渲染文件）的位置。
/// 打包后在 .app/Contents/Resources；开发期（swift run）从可执行文件往上找仓库里的 Resources 目录。
public enum Resources {
    public static let root: URL = {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["PAPER_RESOURCES"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        if let r = Bundle.main.resourceURL, fm.fileExists(atPath: r.appendingPathComponent("prompts").path) {
            return r
        }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let c = dir.appendingPathComponent("Resources")
            if fm.fileExists(atPath: c.appendingPathComponent("prompts").path) { return c }
            dir = dir.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources")
    }()

    public static var prompts: URL { root.appendingPathComponent("prompts") }
    public static var web: URL { root.appendingPathComponent("web") }
}

/// 所有数据都在一个目录里：
///   library.json            论文索引
///   config.json             设置（不含 API Key）
///   prompts/                用户改过的提示词（覆盖自带的同名文件）
///   papers/<id>/            paper.pdf、text.json、analysis/<模块>.md+.json、chat.json、notes.md、reviews.md、figures/
public final class Store: @unchecked Sendable {
    public static var shared = Store()

    public let root: URL
    let lock = NSRecursiveLock()
    let fm = FileManager.default

    /// 资料库位置的优先级：显式传入 > 环境变量 PAPER_DATA_DIR > 用户在设置里选的位置 > 默认的 Application Support
    public static let libraryPathKey = "PaperLibraryPath"

    public static var defaultRoot: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("PaperReader", isDirectory: true)
    }

    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let env = ProcessInfo.processInfo.environment["PAPER_DATA_DIR"], !env.isEmpty {
            self.root = URL(fileURLWithPath: env)
        } else if let custom = UserDefaults.standard.string(forKey: Store.libraryPathKey), !custom.isEmpty,
                  FileManager.default.fileExists(atPath: custom) {
            self.root = URL(fileURLWithPath: custom)
        } else {
            self.root = Store.defaultRoot
        }
        for d in [self.root, papersDir, userPromptsDir, exportsDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    public var papersDir: URL { root.appendingPathComponent("papers") }
    public var userPromptsDir: URL { root.appendingPathComponent("prompts") }
    public var exportsDir: URL { root.appendingPathComponent("exports") }
    var libraryURL: URL { root.appendingPathComponent("library.json") }
    var configURL: URL { root.appendingPathComponent("config.json") }

    /// 每篇论文一个文件夹，名字是"标题 [id]"，方便在访达里直接浏览
    public func paperDir(_ id: String) -> URL {
        papersDir.appendingPathComponent(library().papers[id]?.folder ?? id, isDirectory: true)
    }

    public static func folderName(title: String, id: String) -> String {
        guard !title.isEmpty, !title.hasPrefix("http") else { return id }
        var t = Rx(#"[/\\:*?"<>|\p{Cc}]"#).replace(title, " ")
        t = Rx(#"\s+"#).replace(t, " ").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return t.isEmpty ? id : "\(t.prefix(70).trimmingCharacters(in: .whitespaces)) [\(id)]"
    }

    /// 标题变了（例如从 PDF 里识别出了真正的标题）之后，把文件夹改成对应的名字
    public func syncFolderName(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        guard var m = lib.papers[id] else { return }
        let sync = readJSON(SyncState.self, from: root.appendingPathComponent(".sync/state.json"))
        if m.archiveName != nil || m.folderSyncLocked == true || sync?.cloud.contains(id) == true || sync?.files[id]?.isEmpty == false { return }
        let want = Store.folderName(title: m.title, id: id), old = m.folder ?? id
        guard want != old else { return }
        let from = papersDir.appendingPathComponent(old), to = papersDir.appendingPathComponent(want)
        guard !fm.fileExists(atPath: to.path) else { return }
        if fm.fileExists(atPath: from.path) {
            guard (try? fm.moveItem(at: from, to: to)) != nil else { return }
        } else {
            try? fm.createDirectory(at: to, withIntermediateDirectories: true)
        }
        m.folder = want
        lib.papers[id] = m
        saveLibrary(lib)
    }
    public func pdfURL(_ id: String) -> URL { paperDir(id).appendingPathComponent("paper.pdf") }

    // MARK: 基础读写

    func write(_ data: Data, to url: URL) {
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? enc.encode(value) { write(d, to: url) }
    }

    func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }

    // MARK: 论文索引

    private var cachedLibrary: Library?

    public func library() -> Library {
        lock.lock(); defer { lock.unlock() }
        if let c = cachedLibrary { return c }
        let lib = readJSON(Library.self, from: libraryURL) ?? Library()
        cachedLibrary = lib
        return lib
    }

    /// 资料库文件被外部替换后（例如从云端恢复），丢掉内存里的缓存
    public func reloadLibrary() {
        lock.lock(); cachedLibrary = nil; lock.unlock()
    }

    public func saveLibrary(_ lib: Library) {
        lock.lock(); defer { lock.unlock() }
        cachedLibrary = lib
        writeJSON(lib, to: libraryURL)
    }

    public func meta(_ id: String) -> PaperMeta? { library().papers[id] }

    /// 论文阅读改成对话之后：清掉以前生成的带读稿（速读、精读等）、思维导图和旧的快捷问题。对话、笔记、批注、关联、译文都不动
    @discardableResult
    public func cleanRetiredAnalyses() -> Int {
        var n = 0
        for pid in library().order {
            let dir = paperDir(pid)
            for name in ["analysis", "mindmap.md", "questions.json", "history/旧版带读"] {
                let u = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: u.path) { try? fm.removeItem(at: u); n += 1 }
            }
        }
        return n
    }

    // MARK: 文件夹

    public func collections() -> [PaperCollection] { library().collections ?? [] }

    @discardableResult
    public func addCollection(_ name: String, parent: String? = nil) -> PaperCollection {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        let c = PaperCollection(name: name, parent: parent)
        lib.collections = (lib.collections ?? []) + [c]
        saveLibrary(lib)
        return c
    }

    /// 文件夹的完整路径，例如"三维重建 / 建筑立面"
    public func collectionPath(_ id: String) -> String {
        let cols = collections()
        var names: [String] = [], cur: String? = id, guardN = 0
        while let c = cur, let col = cols.first(where: { $0.id == c }), guardN < 8 { names.insert(col.name, at: 0); cur = col.parent; guardN += 1 }
        return names.joined(separator: " / ")
    }

    /// 这个文件夹和它下面所有层级的子文件夹
    public func collectionTree(_ id: String) -> Set<String> {
        let cols = collections()
        var out: Set<String> = [id], grew = true
        while grew { grew = false; for c in cols where c.parent.map(out.contains) == true && !out.contains(c.id) { out.insert(c.id); grew = true } }
        return out
    }

    /// 按层级排好的文件夹（上级在前，子文件夹紧跟在后面），带深度
    public func collectionOutline() -> [(col: PaperCollection, depth: Int)] {
        let cols = collections()
        var out: [(PaperCollection, Int)] = []
        func walk(_ parent: String?, _ depth: Int) {
            for c in cols where c.parent == parent || (parent == nil && c.parent != nil && !cols.contains(where: { $0.id == c.parent })) {
                out.append((c, depth))
                if depth < 8 { walk(c.id, depth + 1) }
            }
        }
        walk(nil, 0)
        return out
    }

    /// 按路径找文件夹，没有的层级就新建（路径用" / "分开）
    @discardableResult
    public func collection(path: String) -> PaperCollection? {
        let names = path.components(separatedBy: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var parent: String?, last: PaperCollection?
        for n in names.prefix(4) {
            let c = collections().first { $0.name == n && $0.parent == parent } ?? addCollection(n, parent: parent)
            parent = c.id; last = c
        }
        return last
    }

    /// 把文件夹挪到另一个文件夹下面（nil 是挪到最上层）。不能挪到自己或自己的子文件夹里
    public func moveCollection(_ id: String, under parent: String?) {
        if let p = parent, collectionTree(id).contains(p) { return }
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        let now = Date().timeIntervalSince1970
        lib.collections = lib.collections?.map {
            var collection = $0
            if collection.id == id, collection.parent != parent { collection.parent = parent; collection.updated = now }
            return collection
        }
        saveLibrary(lib)
    }

    public func renameCollection(_ id: String, _ name: String) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        let now = Date().timeIntervalSince1970
        lib.collections = lib.collections?.map {
            var collection = $0
            if collection.id == id, collection.name != name { collection.name = name; collection.updated = now }
            return collection
        }
        saveLibrary(lib)
    }

    /// 删除文件夹不会删论文：里面的论文和子文件夹都归到它的上级（没有上级时论文变成未分类）
    public func deleteCollection(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        let parent = lib.collections?.first { $0.id == id }?.parent
        let now = Date().timeIntervalSince1970
        var deleted = lib.deletedCollections ?? [:]
        deleted[id] = now
        lib.deletedCollections = deleted
        lib.collections?.removeAll { $0.id == id }
        lib.collections = lib.collections?.map {
            var collection = $0
            if collection.parent == id { collection.parent = parent; collection.updated = now }
            return collection
        }
        for (pid, m) in lib.papers where m.collections?.contains(id) == true {
            var memberships = (m.collections ?? []).filter { $0 != id }
            if let parent, !memberships.contains(parent) { memberships.append(parent) }
            lib.papers[pid]?.collections = memberships
            lib.papers[pid]?.updated = now
        }
        saveLibrary(lib)
    }

    /// 把几篇论文放进或移出一个文件夹
    public func setCollection(_ ids: [String], _ cid: String, member: Bool) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        for pid in ids where lib.papers[pid] != nil {
            var c = lib.papers[pid]?.collections ?? []
            if member { if !c.contains(cid) { c.append(cid) } } else { c.removeAll { $0 == cid } }
            if lib.papers[pid]?.collections != c {
                lib.papers[pid]?.collections = c
                lib.papers[pid]?.updated = Date().timeIntervalSince1970
            }
        }
        saveLibrary(lib)
    }

    /// 给几篇论文加上或去掉一个标签
    public func setTag(_ ids: [String], _ tag: String, on: Bool) {
        let t = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        for pid in ids where lib.papers[pid] != nil {
            var tags = lib.papers[pid]?.tags ?? []
            if on { if !tags.contains(t) { tags.append(t) } } else { tags.removeAll { $0 == t } }
            if lib.papers[pid]?.tags != tags {
                lib.papers[pid]?.tags = tags
                lib.papers[pid]?.updated = Date().timeIntervalSince1970
            }
        }
        saveLibrary(lib)
    }

    // MARK: 批注

    public func annotations(_ id: String) -> [PDFNote] {
        readJSON([PDFNote].self, from: paperDir(id).appendingPathComponent("annotations.json")) ?? []
    }

    public func saveAnnotations(_ id: String, _ notes: [PDFNote]) {
        // 按页码排序，同一页里从上到下（PDF 坐标的 y 越大越靠上）
        let sorted = notes.sorted { $0.page != $1.page ? $0.page < $1.page : ($0.rects.first?[1] ?? 0) > ($1.rects.first?[1] ?? 0) }
        writeJSON(sorted, to: paperDir(id).appendingPathComponent("annotations.json"))
    }

    public func updateMeta(_ id: String, _ change: (inout PaperMeta) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        guard var m = lib.papers[id] else { return }
        let before = m
        change(&m)
        // 只有内容变了才更新时间（PDF 状态、最近打开这类本机状态不算）
        var a = before, b = m
        a.pdfState = nil; b.pdfState = nil; a.archiveName = nil; b.archiveName = nil; a.archiveTarget = nil; b.archiveTarget = nil; a.lastOpened = nil; b.lastOpened = nil; a.updated = nil; b.updated = nil; a.localFile = nil; b.localFile = nil; a.pdfEdited = nil; b.pdfEdited = nil
        if a != b { m.updated = Date().timeIntervalSince1970 }
        lib.papers[id] = m
        saveLibrary(lib)
    }

    /// 新增或合并：同一篇再次导入只更新非空字段，不动已有分析
    @discardableResult
    public func upsert(_ rows: [PaperMeta]) -> (added: Int, updated: Int, ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        var added = 0, updated = 0, ids: [String] = []
        for r in rows {
            ids.append(r.id)
            if var old = lib.papers[r.id] {
                let before = old
                if !r.title.isEmpty, !r.title.hasPrefix("http") { old.title = r.title }
                if !r.url.isEmpty { old.url = r.url }
                if !r.pdfURL.isEmpty { old.pdfURL = r.pdfURL }
                if !r.tags.isEmpty { old.tags = r.tags }
                if !r.note.isEmpty { old.note = r.note }
                if !r.venue.isEmpty { old.venue = r.venue }
                if !r.score.isEmpty { old.score = r.score }
                if let f = r.localFile { old.localFile = f }
                for (k, v) in r.extra { old.extra[k] = v }
                if old != before { old.updated = Date().timeIntervalSince1970 }
                lib.papers[r.id] = old
                updated += 1
            } else {
                var n = r
                if n.folder == nil { n.folder = Store.folderName(title: n.title, id: n.id) }
                lib.papers[r.id] = n
                lib.order.append(r.id)
                added += 1
            }
        }
        saveLibrary(lib)
        for id in ids { try? fm.createDirectory(at: paperDir(id), withIntermediateDirectories: true) }
        return (added, updated, ids)
    }

    public func deletePaper(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        let dir = paperDir(id)
        var lib = library()
        lib.papers[id] = nil
        lib.order.removeAll { $0 == id }
        saveLibrary(lib)
        try? fm.removeItem(at: dir)
    }

    // MARK: 单篇论文的文件

    public func readString(_ id: String, _ name: String) -> String {
        (try? String(contentsOf: paperDir(id).appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    public func writeString(_ id: String, _ name: String, _ text: String) {
        write(Data(text.utf8), to: paperDir(id).appendingPathComponent(name))
    }

    public func textInfo(_ id: String) -> TextInfo? {
        readJSON(TextInfo.self, from: paperDir(id).appendingPathComponent("text.json"))
    }

    /// 每页的原始文字。引文核验和高亮定位用它，这样 PDF 不在本地时也能核验。
    public func pageStrings(_ id: String) -> [String]? {
        readJSON([String].self, from: paperDir(id).appendingPathComponent("pages.json"))
    }

    public func savePageStrings(_ id: String, _ pages: [String]) {
        if let d = try? JSONEncoder().encode(pages) { write(d, to: paperDir(id).appendingPathComponent("pages.json")) }
    }

    public func hasPDF(_ id: String) -> Bool { fm.fileExists(atPath: pdfURL(id).path) }

    public func hasText(_ id: String) -> Bool {
        fm.fileExists(atPath: paperDir(id).appendingPathComponent("text.json").path)
    }

    public func saveTextInfo(_ id: String, _ info: TextInfo) {
        writeJSON(info, to: paperDir(id).appendingPathComponent("text.json"))
    }

    public func progress(_ id: String) -> Progress {
        readJSON(Progress.self, from: paperDir(id).appendingPathComponent("progress.json")) ?? Progress()
    }

    public func saveProgress(_ id: String, _ p: Progress) {
        writeJSON(p, to: paperDir(id).appendingPathComponent("progress.json"))
    }

    // MARK: 设置

    public func loadConfig() -> AppConfig {
        guard let d = try? Data(contentsOf: configURL) else { return AppConfig() }
        var cfg = lenientDecode(d, default: AppConfig())
        // 旧配置升级：换成精简后的阅读模式；输出上限调大（思考过程也占输出额度，太小会被截断）；过高的思考强度降下来
        let hadVersion = ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["configVersion"] != nil
        if !hadVersion {
            for (k, def) in AppConfig().roles {
                guard var r = cfg.roles[k] else { continue }
                r.maxTokens = max(r.maxTokens ?? 0, def.maxTokens ?? 32000)
                if ["xhigh", "max"].contains(r.effort ?? "") { r.effort = "medium" }
                cfg.roles[k] = r
            }
            cfg.configVersion = 2
        }
        if cfg.configVersion < 3 {
            // 速读用低思考强度：没有单独指定快速模型时，沿用主力模型但把思考强度降到最低档
            if let s = cfg.roles["strong"], !s.model.isEmpty, (cfg.roles["fast"]?.model ?? "").isEmpty, cfg.provider(s.provider)?.isMiniMax == true {
                var f = s
                f.effort = "low"
                f.maxTokens = 32000
                cfg.roles["fast"] = f
            }
            cfg.configVersion = 3
        }
        if cfg.configVersion < 5 {
            // 不再分学科版本：两个学科的研究方向合并成一条。以前按学科改过的提示词不再使用
            let raw = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            if let comm = (raw?["focusComm"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !comm.isEmpty, !cfg.focus.contains(comm) {
                cfg.focus = [cfg.focus.trimmingCharacters(in: .whitespacesAndNewlines), comm].filter { !$0.isEmpty }.joined(separator: "；")
            }
        }
        if cfg.configVersion < 4 { cfg.configVersion = 4 }
        if cfg.configVersion < 8 {
            // 备用模型默认用 DeepSeek：额度用尽时自动切过去，恢复后切回
            if (cfg.roles["backup"]?.model ?? "").isEmpty, let ds = cfg.providers.first(where: { $0.preset == "deepseek" || (URL(string: $0.baseURL)?.host ?? "").hasSuffix("deepseek.com") }) {
                var b = RoleConfig(provider: ds.id, model: "deepseek-flash", maxTokens: 64000)
                b.effort = "high"
                cfg.roles["backup"] = b
            }
        }
        if cfg.configVersion < 7 {
            // 只保留读论文和对话两个模型：以前单独设的快速模型、多模态模型不再使用；旧的目的"学方法、复现""为我的研究所用"并入"学习论文"
        }
        if cfg.configVersion < 6 {
            // 模块精简为速读、方法、证据、评审意见（和对照真实审稿）
            cfg.configVersion = 6
        }
        if cfg.configVersion < 13 {
            // 带读只留速读和精读
            cfg.configVersion = 13
        }
        if cfg.configVersion < 12 {
            // 带读改为：速读 · 思想与方法 · 启发；审稿评价单独放在真实审稿之后
            cfg.configVersion = 12
        }
        if cfg.configVersion < 11 {
            // 四步改为：速读 · 核心思想 · 方法与论证 · 评价与启发（证据审查并入方法与论证）
            cfg.configVersion = max(cfg.configVersion, 11)
        }
        if cfg.configVersion < 10 {
            // 本地缓存上限默认 1 GB（以前默认 2 GB，只管 PDF）
            if cfg.pdfCapMB == 2048 { cfg.pdfCapMB = 1024 }
        }
        if cfg.configVersion < 9 {
            // 不再按模块指定模型：速读用轻量档，其余用读论文的模型
            cfg.configVersion = max(cfg.configVersion, 10)
            saveConfig(cfg)
        }
        for (k, v) in AppConfig().roles where cfg.roles[k] == nil { cfg.roles[k] = v }
        cfg.concurrency = min(max(cfg.concurrency, 1), 8)
        cfg.maxChars = max(cfg.maxChars, 20_000)
        // 旧版本只有一份研究画像：并入画像列表
        if cfg.profiles.isEmpty, !cfg.researchProfile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !cfg.profileFolder.isEmpty {
            var p = ResearchProfile(name: "我的研究", text: cfg.researchProfile, folder: cfg.profileFolder)
            p.updated = cfg.profileUpdated
            cfg.profiles = [p]
            cfg.activeProfile = p.id
            cfg.researchProfile = ""
            cfg.profileFolder = ""
        }
        if cfg.configVersion < 14 {
            // 论文阅读改成对话；阅读记忆合并成一个文本框（0.8.3 按画像分开的四栏偏好并进来，"明示要求"由 AppState 转进阅读边界）
            if cfg.readingMemory.isEmpty {
                let prefs = cfg.readingMemories.values.map(\.preferences.text).filter { !$0.isEmpty }
                cfg.readingMemory = Engine.tidyMemory(prefs.joined(separator: "\n"))
            }
            let legacy = cfg.readingGuide.trimmingCharacters(in: .whitespacesAndNewlines)
            if !legacy.isEmpty {
                var m = cfg.readingMemories[""] ?? ReadingMemory()
                m.instructions = [m.instructions, legacy].filter { !$0.isEmpty }.joined(separator: "\n")
                cfg.readingMemories[""] = m
                cfg.readingGuide = ""
            }
            cfg.configVersion = 14
            saveConfig(cfg)
        }
        // 个性化设置以 personal.json 为准（它随云端同步）；还没有时用 config.json 里的生成一份
        if let p = personal(), !(p.isBlank && !cfg.personal.isBlank) { cfg.apply(p) } else { savePersonal(from: cfg) }
        return cfg
    }

    public func saveConfig(_ cfg: AppConfig) {
        writeJSON(cfg, to: configURL)
        savePersonal(from: cfg)
    }

}

// MARK: - 提示词

/// 提示词 = App 自带的 Resources/prompts/*.md，用户在 App 里改过的存到数据目录 prompts/ 下，同名覆盖。
public struct PromptLibrary {
    public let store: Store
    public init(store: Store = .shared) { self.store = store }

    /// 查找顺序：用户改过的 → 自带的
    func url(_ name: String) -> (url: URL, customized: Bool) {
        // 自带的提示词不再被整份覆盖（定制见 PromptCustom.swift）
        (Resources.prompts.appendingPathComponent(name), false)
    }

    public func raw(_ name: String) -> String {
        (try? String(contentsOf: url(name).url, encoding: .utf8)) ?? ""
    }

    public func isCustomized(_ name: String) -> Bool { url(name).customized }

    public func save(_ name: String, _ text: String) {
        let u = store.userPromptsDir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: u, atomically: true, encoding: .utf8)
    }

    public func reset(_ name: String) {
        try? FileManager.default.removeItem(at: store.userPromptsDir.appendingPathComponent(name))
    }

    /// 不带文件头的提示词正文（_system.md 这类辅助文件）
    public func text(_ name: String) -> String {
        raw(name).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func allFiles() -> [String] {
        let fm = FileManager.default
        var names: [String] = []
        names += (try? fm.contentsOfDirectory(atPath: Resources.prompts.path)) ?? []
        return Array(Set(names)).filter { $0.hasSuffix(".md") }.sorted()
    }
}
