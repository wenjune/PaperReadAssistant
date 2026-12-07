import AppKit
import Combine
import PaperCore
import SwiftUI
import WebKit
import UserNotifications

struct PaperRow: Identifiable, Equatable {
    var meta: PaperMeta
    var hasText = false
    /// 已经问过问题（在读）
    var reading = false
    var finished = false
    var busy = false
    var summary = ""
    var pdfState = "none"
    /// 只在云端，本地已经移除
    var inCloud = false
    /// 有译文 PDF
    var hasTranslated = false
    /// 正在做什么（例如"正在执行速读"）
    var activity = ""
    var id: String { meta.id }

    /// run / finished / notext / ready / partial / done
    var state: String {
        if busy { return "run" }
        if finished { return "finished" }
        if inCloud { return "cloud" }
        if !hasText { return "notext" }
        return reading ? "partial" : "ready"
    }

    static let stateText = ["cloud": "在云端", "run": "处理中", "finished": "读完", "notext": "缺全文", "ready": "未读", "partial": "在读"]
}

struct PaperDetail {
    var meta: PaperMeta
    var nPages = 0
    var nChars = 0
    var isPDF = false
    var hasText = false
    var source = ""
    var sourceTime: Double?
    var progress = Progress()
    var notes = ""
    /// 这篇论文的所有对话（阅读对话、笔记对话、关联对话）
    var threads: [ChatThread] = []
    /// 论文档案
    var digest = ""
    /// 这篇论文的阅读身份（见 PaperCore/Persona.swift）
    var persona = ""
    /// PDF 批注
    var notesList: [PDFNote] = []
    /// 翻译笔记
    var translations: [TransNote] = []
    /// 一段话总结（论文档案的一部分）
    var summary = ""
    var pdfState = "none"
    var usage = Usage()
}

enum SheetKind: String, Identifiable {
    case importer, search, storage, editMeta, discover, tags
    var id: String { rawValue }
}

@MainActor
final class AppState: ObservableObject {
    let store: Store
    let engine: Engine
    let secrets: SecretStore

    @Published var config: AppConfig { didSet { guard config != oldValue else { return }; store.saveConfig(config); engine.config = config } }
    @Published var rows: [PaperRow] = []
    @Published var selection = Set<String>()
    @Published var currentID: String?
    @Published var detail: PaperDetail?
    /// read（论文阅读）/ links（关联）/ notes（笔记）
    @Published var tab = "read"
    /// 正在看的阅读对话
    @Published var currentThread = ""
    @Published var showPDF = true
    @Published var citeTarget: CiteTarget?
    @Published var search = ""
    @Published var statusFilter = ""
    @Published var tagFilter = ""
    /// 左侧文件夹："" 全部论文，"_recent" 在读（最近打开过的几篇），"_none" 未分类，其余是文件夹 id
    @Published var collectionFilter = "" { didSet { filterTree = collectionFilter.isEmpty || collectionFilter.hasPrefix("_") ? [] : store.collectionTree(collectionFilter) } }
    /// 选中的文件夹和它的所有子文件夹（选中上级时，子文件夹里的论文也列出来）
    private(set) var filterTree: Set<String> = []
    /// 打开的论文标签页（像 Zotero 一样可以同时打开几篇，点标签切换）。只有当前这篇的 PDF 加载在内存里
    @Published var openTabs: [String] = UserDefaults.standard.stringArray(forKey: "openTabs") ?? [] { didSet { UserDefaults.standard.set(openTabs, forKey: "openTabs") } }
    /// 只看重要程度不低于这个分数的（0 表示不筛）
    @Published var importanceFilter = 0
    @Published var collections: [PaperCollection] = []
    /// AI 整理建议的文件夹改名
    @Published var renames: [FolderRename] = []
    /// 打标签窗口作用的论文
    var tagTargets: [String] = []
    /// 列表排序，默认按导入时间（新的在前），选择会记住
    @Published var sortKey = UserDefaults.standard.string(forKey: "sortKey") ?? "newest" { didSet { UserDefaults.standard.set(sortKey, forKey: "sortKey") } }
    @Published var sheet: SheetKind?
    @Published var toast: String?
    @Published var quote = ""
    /// 打开"找论文"窗口时先显示哪一页
    @Published var discoverSource = "find"
    /// 底部问答栏。问答只在这里进行，不会切走或改动上面的分析
    @Published var chatOpen = UserDefaults.standard.object(forKey: "chatOpen") as? Bool ?? true { didSet { UserDefaults.standard.set(chatOpen, forKey: "chatOpen") } }
    /// 各个对话框里还没发出去的文字（键是对话 id）
    @Published var drafts: [String: String] = [:]
    /// 正在回答的问题（键是对话 id），回答完成后清掉
    @Published var pending: [String: String] = [:]
    @Published var chatFocus = 0
    /// 已经发出、还没有回答完的问题（回答完才写进记录）
    @Published var pendingQuestion = ""
    @Published var regionMode = false
    @Published var storageLine = ""
    var pages: PaperPages?
    private var bag = Set<AnyCancellable>()
    private var noteTimer: Timer?
    private var unsavedNote: (paper: String, text: String)?
    private var toastTimer: Timer?
    private var memoryTimer: Timer?

    static let tabs = [("read", "论文阅读"), ("links", "知识关联"), ("notes", "阅读笔记")]

    init(store: Store = .shared, secrets: SecretStore = FileSecrets()) {
        // 更新后第一次启动：先备份设置、论文列表和 API Key，再做任何配置升级
        if ProcessInfo.processInfo.environment["PAPER_SNAPSHOT"] == nil { Housekeeping.backupOnVersionChange(store: store, current: Updater.currentVersion) }
        // 旧版本整份覆盖的提示词移到 prompts/旧版改动/（不再生效），改为补充要求
        PromptLibrary(store: store).retireOverrides()
        PromptLibrary(store: store).migrateAdditions()
        PromptLibrary(store: store).mergeAdds()
        // 论文概览改成根据阅读对话总结：自动通读生成、但还没读过（没有提问）的论文，去掉概览（每个资料库一次）
        let overviewMark = store.root.appendingPathComponent(".overview-from-reading")
        if !FileManager.default.fileExists(atPath: overviewMark.path) {
            for pid in store.library().order {
                let sum = store.readString(pid, "summary.txt").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sum.isEmpty, sum.prefix(30) == Store.digestSummary(store.digest(pid)).prefix(30), !store.threads(pid).contains(where: { $0.kind == "read" && !$0.messages.isEmpty }) else { continue }
                try? FileManager.default.removeItem(at: store.paperDir(pid).appendingPathComponent("summary.txt"))
            }
            try? Data().write(to: overviewMark)
        }
        // 论文阅读改成对话：清掉以前生成的速读、精读和思维导图（每个资料库一次）
        let cleaned = store.root.appendingPathComponent(".cleaned-reading-v14")
        if !FileManager.default.fileExists(atPath: cleaned.path) { store.cleanRetiredAnalyses(); try? Data().write(to: cleaned) }
        self.store = store
        self.secrets = secrets
        engine = Engine(store: store, secrets: secrets)
        config = engine.config
        // 0.8.3 阅读记忆里研究者明确写的要求：转进阅读边界
        if !config.readingMemories.isEmpty {
            let lines = config.readingMemories.values.flatMap { PromptLibrary.lines($0.instructions) }
            if !lines.isEmpty { engine.prompts.addRuleLines(lines) }
            config.readingMemories = [:]
        }
        // 阅读记忆每天自动更新一次：启动一会儿后检查，之后每小时检查
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.checkMemory() }
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in Task { @MainActor in self?.checkMemory() } }
        watchMemory()
        Task { await refreshCaps() }
        startUpdateChecks()
        URLCache.shared = URLCache(memoryCapacity: 8 << 20, diskCapacity: 0)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) { Housekeeping.cleanCaches() }
        WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeOfflineWebApplicationCache],
                                                modifiedSince: .distantPast) {}
        // 启动后给还没有来源信息的论文识别来源和等级
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.config.isConfigured, ProcessInfo.processInfo.environment["PAPER_SNAPSHOT"] == nil else { return }
            self.engine.identifyVenues()
        }
        // 标签页里只留还在资料库里的论文
        let lib = store.library()
        if openTabs.contains(where: { lib.papers[$0] == nil }) { openTabs = openTabs.filter { lib.papers[$0] != nil } }
        // 每 5 分钟同步一次，并检查本地缓存是否超过上限
        // 回到 App 时也同步一次（多台设备共用一个云存储时，能尽快看到另一台的改动），最多一分钟一次
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, Date().timeIntervalSince(self.lastActiveSync) > 60 else { return }
                self.lastActiveSync = Date()
                await self.refreshStorage(enforce: true)
                self.reloadRows()
            }
        }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in Task { @MainActor in await self?.refreshStorage(enforce: true) } }
        engine.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.syncBusy(); self?.updateFallbackLine(); if self?.syncLine != self?.engine.syncStatus { self?.syncLine = self?.engine.syncStatus ?? "" } }
        }.store(in: &bag)
        engine.onPaperChanged = { [weak self] pid in self?.paperChanged(pid) }
        engine.onConfigPulled = { [weak self] cfg in
            guard let self, self.config != cfg else { return }
            self.config = cfg
            self.show("已同步另一台设备上的研究方向、画像和阅读偏好")
        }
        engine.onRunFinished = { [weak self] run in self?.runFinished(run) }
        reloadRows()
        if let last = UserDefaults.standard.string(forKey: "lastPaper"), rows.contains(where: { $0.id == last }) {
            selection = [last]
            open(last)
        }
        Task { await self.refreshStorage(enforce: true) }
    }

    // MARK: 列表

    func row(for m: PaperMeta, cloud: Set<String>? = nil) -> PaperRow {
        var r = PaperRow(meta: m)
        r.inCloud = (cloud ?? engine.syncState().cloud).contains(m.id)
        r.hasText = store.hasText(m.id)
        r.reading = store.threads(m.id).contains { $0.kind == "read" && !$0.messages.isEmpty }
        r.finished = store.progress(m.id).finished
        r.activity = engine.activity(m.id) ?? ""
        r.busy = engine.isBusy(m.id) || !r.activity.isEmpty
        r.summary = store.readString(m.id, "summary.txt")
        r.pdfState = engine.pdfState(m.id)
        r.hasTranslated = FileManager.default.fileExists(atPath: store.translatedPDFURL(m.id).path)
        return r
    }

    func reloadRows() {
        let lib = store.library()
        collections = store.collections()
        renames = store.renames()
        let cloud = engine.syncState().cloud
        rows = lib.order.compactMap { lib.papers[$0] }.map { row(for: $0, cloud: cloud) }
    }

    func refreshRow(_ pid: String) {
        guard let m = store.meta(pid) else { rows.removeAll { $0.id == pid }; return }
        let r = row(for: m)
        if let i = rows.firstIndex(where: { $0.id == pid }) { if rows[i] != r { rows[i] = r } } else { rows.append(r) }
    }

    func syncBusy() {
        for i in rows.indices {
            let act = engine.activity(rows[i].id) ?? ""
            let b = engine.isBusy(rows[i].id) || !act.isEmpty
            if rows[i].busy != b { rows[i].busy = b }
            if rows[i].activity != act { rows[i].activity = act }
        }
        NSApp.dockTile.badgeLabel = engine.activeCount > 0 ? "\(engine.activeCount)" : nil
    }

    var allTags: [String] { Array(Set(rows.flatMap(\.meta.tags))).sorted() }

    var visibleRows: [PaperRow] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let recent = collectionFilter == "_recent" ? recentIDs : []
        var out = rows.filter { r in
            if collectionFilter == "_recent", !recent.contains(r.id) { return false }
            if !statusFilter.isEmpty, r.state != statusFilter, !(statusFilter == "partial" && r.state == "run"),
               !(statusFilter == "starred" && r.meta.starred == true) { return false }
            if !tagFilter.isEmpty, !r.meta.tags.contains(tagFilter) { return false }
            if importanceFilter > 0, (r.meta.importance ?? 0) < importanceFilter { return false }
            if collectionFilter == "_none", !(r.meta.collections ?? []).isEmpty { return false }
            if !collectionFilter.isEmpty, !collectionFilter.hasPrefix("_"), (r.meta.collections ?? []).allSatisfy({ !filterTree.contains($0) }) { return false }
            return q.isEmpty || r.meta.title.lowercased().contains(q) || r.meta.tags.joined(separator: " ").lowercased().contains(q)
        }
        sortRows(&out)
        // 在读：始终按最近打开的先后排
        if collectionFilter == "_recent" { out.sort { ($0.meta.lastOpened ?? 0) > ($1.meta.lastOpened ?? 0) } }
        return out
    }

    func sortRows(_ out: inout [PaperRow]) {
        switch sortKey {
        case "newest": out.sort { $0.meta.added > $1.meta.added }
        case "published": out.sort { ($0.meta.venueInfo?.year ?? $0.meta.extra["year"] ?? "") > ($1.meta.venueInfo?.year ?? $1.meta.extra["year"] ?? "") }
        case "title": out.sort { $0.meta.title.localizedCompare($1.meta.title) == .orderedAscending }
        case "score": out.sort { $0.meta.score > $1.meta.score }
        case "importance": out.sort { ($0.meta.importance ?? 0) > ($1.meta.importance ?? 0) }
        case "recent": out.sort { ($0.meta.lastOpened ?? 0) > ($1.meta.lastOpened ?? 0) }
        default: break
        }
    }

    // MARK: 文件夹和论文合在一棵树里

    struct OutlineItem: Identifiable {
        var id: String
        var folder: PaperCollection?
        var row: PaperRow?
        var depth: Int
        /// 从上到下的上级文件夹 id
        var ancestors: [String]
    }

    /// 展开的文件夹（记住）。默认都收起，论文多的时候列表不会太长
    @Published var expandedFolders: Set<String> = Set((UserDefaults.standard.string(forKey: "expandedFolders") ?? "").split(separator: ",").map(String.init)) {
        didSet { UserDefaults.standard.set(expandedFolders.sorted().joined(separator: ","), forKey: "expandedFolders") }
    }

    func toggleFolder(_ id: String) {
        if expandedFolders.contains(id) { expandedFolders.remove(id) } else { expandedFolders.insert(id) }
    }

    /// 没有搜索和筛选、看的是全部论文或某个文件夹时，列表显示成一棵树：文件夹下面是子文件夹和里面的论文
    var outlineMode: Bool {
        !collectionFilter.hasPrefix("_") && search.trimmingCharacters(in: .whitespaces).isEmpty && statusFilter.isEmpty && tagFilter.isEmpty && importanceFilter == 0
    }

    var outlineItems: [OutlineItem] {
        var kids: [String: [PaperCollection]] = [:]
        for it in store.collectionOutline() { kids[it.col.parent ?? "", default: []].append(it.col) }
        var byFolder: [String: [PaperRow]] = [:]
        for r in rows {
            let cs = r.meta.collections ?? []
            if cs.isEmpty { byFolder["", default: []].append(r) } else { for c in cs { byFolder[c, default: []].append(r) } }
        }
        var out: [OutlineItem] = []
        func build(_ parent: String, _ depth: Int, _ anc: [String]) {
            for f in kids[parent] ?? [] {
                out.append(OutlineItem(id: "f:" + f.id, folder: f, depth: depth, ancestors: anc))
                if expandedFolders.contains(f.id) { build(f.id, depth + 1, anc + [f.id]) }
            }
            var papers = byFolder[parent] ?? []
            sortRows(&papers)
            for r in papers { out.append(OutlineItem(id: "p:\(r.id):\(parent)", row: r, depth: depth, ancestors: anc)) }
        }
        let root = collectionFilter
        build(root, 0, root.isEmpty ? [] : [root])
        return out
    }

    /// 当前论文所在的文件夹（含上级），左侧树里给这些文件夹做标记
    var currentFolderTree: Set<String> {
        guard let pid = currentID, let cs = store.meta(pid)?.collections else { return [] }
        let all = Dictionary(uniqueKeysWithValues: collections.map { ($0.id, $0) })
        var out = Set<String>()
        for c in cs { var p: String? = c; while let id = p, out.insert(id).inserted { p = all[id]?.parent } }
        return out
    }

    /// 定位当前论文：展开它所在的文件夹，滚到它那一行
    @Published var locateToken = 0
    func locateCurrent() {
        guard let pid = currentID else { return }
        let tree = currentFolderTree
        if !outlineMode || (!collectionFilter.isEmpty && !tree.contains(collectionFilter)) {
            search = ""; statusFilter = ""; tagFilter = ""; importanceFilter = 0; collectionFilter = ""
        }
        expandedFolders.formUnion(tree)
        selection = [pid]
        locateToken += 1
    }

    /// 最近打开过的几篇（数量在设置 → 阅读里改，默认 10）
    var recentIDs: Set<String> {
        Set(rows.filter { ($0.meta.lastOpened ?? 0) > 0 }.sorted { ($0.meta.lastOpened ?? 0) > ($1.meta.lastOpened ?? 0) }.prefix(max(1, config.recentCount)).map(\.id))
    }

    // MARK: 当前论文

    func open(_ pid: String, tab: String? = nil) {
        guard store.meta(pid) != nil else { return }
        if engine.isInCloud(pid) { engine.fetchFromCloud(pid) }
        engine.autoTextLayer(pid)
        if !openTabs.contains(pid) {
            var t = openTabs
            if let cur = currentID, let i = t.firstIndex(of: cur) { t.insert(pid, at: i + 1) } else { t.append(pid) }
            // 最多 12 个，超出时关掉最早打开的
            while t.count > 12, let old = t.first(where: { $0 != pid }) { t.removeAll { $0 == old } }
            openTabs = t
        }
        if currentID != pid {
            flushNotes()
            currentID = pid
            pages = nil
            quote = ""
            regionMode = false
            citeTarget = nil
            UserDefaults.standard.set(pid, forKey: "lastPaper")
            engine.touch(pid)
            let threads = engine.readThreads(pid)
            let saved = UserDefaults.standard.string(forKey: "thread:\(pid)")
            // 默认回到上次看的对话；没有记录时用最近有内容的那个
            currentThread = threads.contains { $0.id == saved } ? saved! : (threads.last { !$0.messages.isEmpty } ?? threads.last)?.id ?? ""
        }
        reloadDetail()
        let saved = UserDefaults.standard.string(forKey: "tab:\(pid)")
        self.tab = tab ?? (AppState.tabs.contains { $0.0 == saved } ? saved! : "read")
        // 以前的翻译记录补上原文上的标记
        if store.hasPDF(pid) { DispatchQueue.main.async { [weak self] in self?.engine.locateTranslations(pid) } }
        if showPDF, !store.hasPDF(pid) { ensurePDFForViewing() }
    }

    func reloadDetail() {
        guard let pid = currentID, let meta = store.meta(pid) else { detail = nil; return }
        var d = PaperDetail(meta: meta)
        if let t = store.textInfo(pid) {
            d.hasText = true
            d.nPages = t.nPages
            d.nChars = t.nChars
            d.isPDF = t.isPDF
            d.source = t.source
            d.sourceTime = t.time
        }
        d.progress = store.progress(pid)
        d.notes = store.readString(pid, "notes.md")
        d.threads = store.threads(pid)
        d.digest = store.digest(pid)
        d.persona = engine.persona(pid)
        d.notesList = store.annotations(pid)
        d.translations = store.translations(pid)
        d.summary = store.readString(pid, "summary.txt").trimmingCharacters(in: .whitespacesAndNewlines)
        d.pdfState = engine.pdfState(pid)
        d.usage = d.threads.flatMap(\.messages).compactMap(\.usage).reduce(Usage()) { Usage(input: $0.input + $1.input, output: $0.output + $1.output) }
        if detail?.sourceTime != d.sourceTime { pages = nil; citeTarget = nil }
        detail = d
        if !d.threads.contains(where: { $0.id == currentThread && $0.kind == "read" }) { currentThread = d.threads.last { $0.kind == "read" }?.id ?? "" }
        if pages == nil, d.hasText { pages = engine.pages(for: pid) }
    }

    func paperChanged(_ pid: String) {
        refreshRow(pid)
        if pid == currentID {
            reloadDetail()
        }
        engine.scheduleSync(pid)
    }

    func runFinished(_ run: LiveRun) {
        syncBusy()
        if run.kind == "chat", let tid = run.moduleID {
            // 没答出来的问题放回输入框，不用重新打一遍
            if run.status != .done, (drafts[tid] ?? "").isEmpty, let q = pending[tid] { drafts[tid] = q.components(separatedBy: "\n\n").last ?? q }
            pending[tid] = nil
        }
        if run.status == .error, run.kind != "followup" { show(run.title + "失败：" + run.error) }
        if run.kind == "batch", run.status != .cancelled {
            notify(run.status == .done ? "\(run.title)完成" : "\(run.title)没有全部完成", run.error)
        }
        if ["batch", "fetch"].contains(run.kind) {
            Task { await refreshStorage(enforce: true) }
            if config.isConfigured { engine.identifyVenues(); engine.organize(onlyNew: true) }   // 新导入的自动识别来源、建议文件夹
        }
        // 有了论文档案：模型对内容有了把握，看一下现在的类别是否合适，并整理这篇论文的关联
        if run.kind == "digest", run.status == .done, let pid = run.paperID, config.isConfigured {
            engine.organize([pid])
            if store.links(pid) == nil { engine.extractLinks(pid) }
        }
    }

    /// 阅读记忆：到了每天更新的时候就让 AI 更新一次
    func checkMemory() {
        guard ProcessInfo.processInfo.environment["PAPER_SNAPSHOT"] == nil, engine.memoryDue else { return }
        updateMemory(manual: false)
    }

    func setTab(_ t: String) {
        tab = t
        if let pid = currentID { UserDefaults.standard.set(t, forKey: "tab:\(pid)") }
    }

    var allTabs: [String] { AppState.tabs.map(\.0) }

    func stepTab(_ delta: Int) {
        guard let i = allTabs.firstIndex(of: tab) else { return }
        setTab(allTabs[min(allTabs.count - 1, max(0, i + delta))])
    }

    func stepPaper(_ delta: Int, unfinishedOnly: Bool = false) {
        let list = visibleRows
        guard !list.isEmpty else { return }
        var i = list.firstIndex { $0.id == currentID } ?? -1
        for _ in list.indices {
            i = (i + delta + list.count) % list.count
            if !unfinishedOnly || !list[i].finished { selection = [list[i].id]; open(list[i].id); return }
        }
    }

    // MARK: 提示

    func show(_ s: String) {
        toast = s
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in Task { @MainActor in self?.toast = nil } }
    }

    func notify(_ title: String, _ body: String) {
        guard config.notify, !NSApp.isActive, Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let c = UNMutableNotificationContent()
            c.title = title
            c.body = body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
    }

    func needModel() -> Bool {
        if config.isConfigured { return true }
        show("请先在设置里配置读论文的模型（粘贴 API Key 即可）")
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        return false
    }

    // MARK: 操作

    func fetchText() {
        guard let pid = currentID else { return }
        engine.fetchText(pid)
        syncBusy()
    }

    func importFile(_ url: URL, into pid: String? = nil) {
        guard let data = try? Data(contentsOf: url) else { show("读不了这个文件"); return }
        let name = url.deletingPathExtension().lastPathComponent
        let stem = name.split(separator: "_").first.map(String.init) ?? name
        let existing = pid ?? store.findWithoutText(matching: [name, stem])
        let new = existing == nil ? PaperMeta(id: CSVImport.paperID(title: name, url: ""), title: url.lastPathComponent) : nil
        guard let id = existing ?? new?.id else { return }
        Task {
            do {
                let info = try await engine.ingest(id, data: data, source: "手动导入：\(url.lastPathComponent)", inserting: new)
                show("全文就绪：\(info.nPages) 页，识别到 \(info.sections.count) 个章节")
                refreshRow(id)
                if pid == nil { selection = [id]; open(id) }
                await refreshStorage(enforce: true)
            } catch {
                show(error.localizedDescription)
            }
        }
    }

    func importRows(_ metas: [PaperMeta], fetch: Bool, run: Bool) {
        guard !metas.isEmpty else { show("没有解析到论文"); return }
        let r = store.upsert(metas)
        reloadRows()
        show("导入完成：新增 \(r.added) 篇，更新 \(r.updated) 篇")
        if currentID == nil, let first = r.ids.first { selection = [first]; open(first) }
        // 清单里带了本地 PDF 路径（例如 Zotero 导出）的，直接读入
        for m in metas { if let f = m.localFile, !store.hasText(m.id), FileManager.default.fileExists(atPath: f) { importFile(URL(fileURLWithPath: f), into: m.id) } }
        if fetch || run {
            let need = r.ids.filter { !store.hasText($0) }
            if !need.isEmpty { engine.runBatch(need) }
        }
        // 粘贴的 arXiv 链接没有标题，后台查一下
        for m in metas where m.title.hasPrefix("http") {
            guard let g = Rx(#"arxiv\.org/(?:abs|pdf|html)/(\d{4}\.\d{4,5})"#).groups(m.url), let aid = g[1] else { continue }
            Task {
                if let t = await engine.fetcher.arxivTitle(id: aid), store.meta(m.id)?.title.hasPrefix("http") == true {
                    store.updateMeta(m.id) { $0.title = t }
                    if !engine.isBusy(m.id) { store.syncFolderName(m.id) }
                    paperChanged(m.id)
                }
            }
        }
        syncBusy()
    }

    func delete(_ ids: [String]) {
        let ids = ids.filter { !engine.isBusy($0) }
        flushNotes()
        let remote = engine.deleteRemote(ids)
        for id in ids { store.deletePaper(id); engine.forgetSync(id) }
        Task { await remote() }
        openTabs.removeAll { ids.contains($0) }
        if let c = currentID, ids.contains(c) { currentID = nil; detail = nil }
        selection.subtract(ids)
        reloadRows()
    }

    /// 标记读完 / 取消
    func setFinished(_ on: Bool) {
        guard let pid = currentID, var p = detail?.progress else { return }
        p.finished = on
        store.saveProgress(pid, p)
        detail?.progress = p
        refreshRow(pid)
    }

    func toggleStar(_ pid: String) {
        store.updateMeta(pid) { $0.starred = $0.starred == true ? nil : true }
        paperChanged(pid)
    }

    func saveNotes(_ text: String) {
        guard let pid = currentID else { return }
        detail?.notes = text
        unsavedNote = (pid, text)
        noteTimer?.invalidate()
        noteTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.flushNotes() }
        }
    }

    func flushNotes() {
        noteTimer?.invalidate()
        noteTimer = nil
        guard let pending = unsavedNote else { return }
        unsavedNote = nil
        store.writeString(pending.paper, "notes.md", pending.text)
        engine.scheduleSync(pending.paper)
    }

    func excerpt(_ text: String, page: Int? = nil) {
        guard let pid = currentID else { return }
        flushNotes()
        var notes = store.readString(pid, "notes.md")
        if !notes.isEmpty, !notes.hasSuffix("\n") { notes += "\n" }
        notes += "\n> " + text.replacingOccurrences(of: "\n", with: "\n> ") + (page.map { "【P\($0)】" } ?? "") + "\n"
        store.writeString(pid, "notes.md", notes)
        detail?.notes = notes
        show("已摘录到笔记")
    }

    /// 针对一段选中的文字提问：把它作为引用放进当前对话框，等研究者输入问题
    func ask(_ text: String) {
        quote = text
        if tab != "read", tab != "notes", tab != "links" { setTab("read") }
        chatFocus += 1
    }

    /// 选中一段文字，直接让 AI 解释（进当前标签的对话）
    func explainSelection(_ text: String) {
        quote = text
        if !send("用通俗的话解释这段内容：它在说什么、为什么这么说。") { chatFocus += 1 }
    }

    /// 当前标签对应的对话 id
    var activeThreadID: String? {
        guard let pid = currentID else { return nil }
        switch tab {
        case "notes": return engine.thread(pid, kind: "notes").id
        case "links": return engine.thread(pid, kind: "links").id
        default: return currentThread.isEmpty ? engine.readThreads(pid).last?.id : currentThread
        }
    }

    /// 在某个对话里发消息（不指定时用当前标签的对话）
    @discardableResult
    func send(_ message: String, thread: String? = nil, display: String? = nil) -> Bool {
        guard let pid = currentID, needModel() else { return false }
        guard detail?.hasText == true else { show("请先获取全文"); return false }
        guard let tid = thread ?? activeThreadID else { return false }
        guard engine.activeRun(pid, "ask:\(tid)") == nil else { show("上一条还在回答"); return false }
        engine.ask(pid, thread: tid, message: message, display: display, quote: quote)
        pending[tid] = display ?? (quote.isEmpty ? message : "> " + quote.prefix(200).replacingOccurrences(of: "\n", with: " ") + "\n\n" + (message.isEmpty ? "请解释这段内容。" : message))
        quote = ""
        syncBusy()
        return true
    }

    /// 框选图表提问：进当前的阅读对话
    func askRegion(image: Data, page: Int, question: String) {
        guard let pid = currentID, needModel() else { return }
        if tab != "read" { setTab("read") }
        guard let tid = activeThreadID else { return }
        engine.ask(pid, thread: tid, message: question, image: image, page: page)
        pending[tid] = question.isEmpty ? "请讲解第 \(page) 页框选的这块区域。" : question
        syncBusy()
    }

    /// 对一条回答的操作：加入笔记、复制、重新回答、处理笔记草稿
    func messageAction(_ action: String, thread tid: String, message mid: String) {
        guard let pid = currentID, let t = detail?.threads.first(where: { $0.id == tid }), let i = t.messages.firstIndex(where: { $0.id == mid }) else { return }
        let m = t.messages[i]
        switch action {
        case "note":
            flushNotes()
            let q = i > 0 && t.messages[i - 1].role == "user" ? t.messages[i - 1].content.replacingOccurrences(of: "\n", with: " ") : ""
            engine.appendToNotes(pid, (q.isEmpty ? "" : "**问：**\(q.prefix(300))\n\n") + m.answerBody)
            show("已加入笔记")
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(m.answerBody, forType: .string)
            show("已复制")
        case "again":
            guard needModel() else { return }
            engine.reanswer(pid, tid, mid)
            syncBusy()
        case "replace", "append", "discard":
            flushNotes()
            engine.resolveProposal(pid, tid, mid, action)
            show(action == "replace" ? "笔记已替换，可以在笔记上方撤销" : action == "append" ? "已加入笔记" : "已放弃这份草稿")
        default: break
        }
    }

    func newThread() {
        guard let pid = currentID else { return }
        let t = engine.newThread(pid)
        selectThread(t.id)
    }

    func selectThread(_ tid: String) {
        currentThread = tid
        if let pid = currentID { UserDefaults.standard.set(tid, forKey: "thread:\(pid)") }
        reloadDetail()
    }

    func deleteThread(_ tid: String) {
        guard let pid = currentID, let t = detail?.threads.first(where: { $0.id == tid }) else { return }
        if !t.messages.isEmpty {
            let a = NSAlert()
            a.messageText = "删除对话「\(t.title)」？"
            a.informativeText = "共 \(t.messages.count / 2) 轮问答，删除后不能恢复。已经加入笔记的内容不受影响。"
            a.addButton(withTitle: "删除"); a.addButton(withTitle: "取消")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        engine.deleteThread(pid, tid)
        if currentThread == tid { currentThread = engine.readThreads(pid).last?.id ?? "" }
        reloadDetail()
    }

    func clearThread(_ tid: String) {
        guard let pid = currentID else { return }
        let a = NSAlert()
        a.messageText = "清空这个对话的记录？"
        a.informativeText = "清空后不能恢复。笔记本身和已经加入笔记的内容不受影响。"
        a.addButton(withTitle: "清空"); a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        engine.clearThread(pid, tid)
    }

    /// 一次打开几篇：都放进标签页，显示第一篇
    func openMany(_ ids: [String]) {
        for id in ids.reversed() where !openTabs.contains(id) { openTabs.append(id) }
        if let first = ids.first { selection = [first]; open(first) }
    }

    func closeTab(_ pid: String) {
        guard let i = openTabs.firstIndex(of: pid) else { return }
        openTabs.remove(at: i)
        if currentID == pid {
            if let next = openTabs[safe: min(i, openTabs.count - 1)] { selection = [next]; open(next) } else { currentID = nil; detail = nil; selection = [] }
        }
    }

    /// 让模型读这份画像指定的文件夹，把总结填进画像内容
    func summarizeProfile(_ id: String) {
        guard needModel(), let p = config.profiles.first(where: { $0.id == id }) else { return }
        engine.summarizeProfile(folder: p.folder) { [weak self] t in
            guard let self, let i = self.config.profiles.firstIndex(where: { $0.id == id }) else { return }
            self.config.profiles[i].text = t
            self.config.profiles[i].updated = Date().timeIntervalSince1970
            self.show("研究画像「\(self.config.profiles[i].name)」已更新")
        }
    }

    /// 给这篇论文选一份研究画像（nil 用默认的，"none" 不用）
    func setProfile(_ pid: String, _ id: String?) {
        store.updateMeta(pid) { $0.profile = id }
        refreshRow(pid)
        reloadDetail()
    }

    // MARK: 阅读记忆

    func updateMemory(manual: Bool) {
        if manual { guard needModel() else { return } } else { guard config.isConfigured else { return } }
        guard !engine.runs.contains(where: { $0.kind == "guide" && $0.isActive }) else { return }
        engine.updateMemory { [weak self] text in
            guard let self else { return }
            self.config.readingMemory = text
            self.config.memoryUpdated = Date().timeIntervalSince1970
            if manual { self.show("阅读记忆已更新") }
        }
        if !manual { config.memoryUpdated = max(config.memoryUpdated, Date().timeIntervalSince1970 - 86400 + 3600) }   // 自动更新失败时一小时后再试
    }

    // MARK: 关联

    /// 把推荐的相关论文加进资料库，并自动去找全文
    func addRelated(_ r: PaperLinks.Related) {
        let id = engine.addRelated(r)
        reloadRows()
        show("已加入资料库，正在找全文：\(r.title.prefix(40))")
        if !store.hasText(id) { engine.runBatch([id], fetchOnly: true) }
        syncBusy()
    }

    /// 在某篇论文的"关联"对话里让 AI 解释：切到那篇论文的关联标签，问题和回答显示在对话框里
    func explainInLinks(_ pid: String, kind: String, name: String, related: PaperLinks.Related?) {
        guard needModel() else { return }
        guard store.hasText(pid) else { show("这篇论文还没有全文"); return }
        if currentID != pid { openFromAnywhere(pid) } else { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.makeKeyAndOrderFront(nil) }
        setTab("links")
        let tid = engine.thread(pid, kind: "links").id
        guard engine.activeRun(pid, "ask:\(tid)") == nil else { show("上一条还在回答"); return }
        engine.explainInLinks(pid, kind: kind, name: name, related: related)
        pending[tid] = kind == "usage" ? "「\(name)」在这篇论文里怎么用？" : kind == "paper" ? "介绍一下《\(name)》" : "解释「\(name)」"
        syncBusy()
    }

    /// 从关系图窗口打开论文：回到主窗口
    func openFromAnywhere(_ pid: String) {
        selection = [pid]
        open(pid)
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.makeKeyAndOrderFront(nil)
    }

    // MARK: AI 整理

    func organize() {
        guard needModel() else { return }
        let all = collectionFilter == "_recent" ? Array(recentIDs) : collectionFilter == "_none" ? rows.filter { ($0.meta.collections ?? []).isEmpty }.map(\.id) : rows.map(\.id)
        guard !all.isEmpty else { show("没有可以整理的论文"); return }
        let ids = all.filter { !engine.organizing.contains($0) }
        guard !ids.isEmpty else { show("这些论文正在分类中，请稍候"); return }
        show("正在给 \(ids.count) 篇论文分类…")
        // 当成主动要求：每篇都重新判断，结束后说明结果
        engine.organize(ids, manual: true) { [weak self] kept in
            self?.reloadRows()
            guard let self else { return }
            if ids.count == 1, kept == 1 { self.show(self.engine.organizeNotes[ids[0]] ?? "没有新的建议") }
            else { self.show(kept == ids.count ? "整理完成：没有新的建议" : "整理完成：\(ids.count - kept) 篇有新的建议，显示在论文下面" + (kept > 0 ? "；\(kept) 篇没有新建议" : "")) }
        }
        syncBusy()
    }

    /// 右键"重新推荐类别"：重新判断一次，当前类别合适时也给出明确的结果
    func reorganize(_ ids: [String]) {
        guard needModel() else { return }
        let ids = ids.filter { !engine.organizing.contains($0) }
        guard !ids.isEmpty else { show("正在分类中，请稍候"); return }
        show("正在重新推荐类别…")
        defer { syncBusy() }
        engine.organize(ids, manual: true) { [weak self] kept in
            self?.reloadRows()
            guard let self else { return }
            if kept == ids.count { self.show(ids.count == 1 ? (self.engine.organizeNotes[ids[0]] ?? "当前类别合适，不需要调整") : "这 \(ids.count) 篇都没有新的建议") }
            else { self.show("新的建议显示在论文下面") }
        }
    }

    /// 移到一个文件夹（一篇论文只属于一个文件夹；nil 是未分类）
    func moveToCollection(_ ids: [String], _ cid: String?) {
        store.moveToCollection(ids, cid)
        reloadRows()
        if let c = currentID, ids.contains(c) { reloadDetail() }
    }

    func acceptSuggestion(_ ids: [String]) {
        ids.forEach { store.acceptSuggestion($0) }
        reloadRows()
        if let c = currentID, ids.contains(c) { reloadDetail() }
    }

    func ignoreSuggestion(_ pid: String) { store.ignoreSuggestion(pid); refreshRow(pid) }

    func acceptRename(_ id: String) { store.acceptRename(id); reloadRows() }

    func ignoreRename(_ id: String) { store.setRenames(store.renames().filter { $0.id != id }); reloadRows() }

    // MARK: 把 PDF 拖到一个条目上

    func dropPDFs(_ providers: [NSItemProvider], on pid: String) {
        final class Box: @unchecked Sendable { var urls: [URL] = [] }
        let box = Box(), group = DispatchGroup()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { u, _ in DispatchQueue.main.async { if let u { box.urls.append(u) }; group.leave() } }
        }
        group.notify(queue: .main) { self.attachPDFs(box.urls.filter { $0.pathExtension.lowercased() == "pdf" }, to: pid) }
    }

    /// 模型判断拖进来的 PDF 是这个条目的原文、译文还是别的论文；判断不了时，拖到哪条就算哪条的（已有原文就当译文）
    func attachPDFs(_ urls: [URL], to pid: String) {
        guard !urls.isEmpty, let title = store.meta(pid)?.title else { return }
        Task { @MainActor in
            for u in urls {
                let hasOrig = store.hasPDF(pid)
                show("正在识别 \(u.lastPathComponent)…")
                var rel = await engine.classifyAttachment(pid, url: u)
                if rel == "unsure" { rel = hasOrig ? "translation" : "original" }
                if rel == "other" {
                    let a = NSAlert()
                    a.messageText = "这份 PDF 看起来是另一篇论文"
                    a.informativeText = "「\(u.lastPathComponent)」和「\(title)」对不上。"
                    a.addButton(withTitle: "作为新论文导入")
                    a.addButton(withTitle: "仍然放到这一篇")
                    a.addButton(withTitle: "取消")
                    let r = a.runModal()
                    if r == .alertFirstButtonReturn { importFile(u); continue }
                    if r != .alertSecondButtonReturn { continue }
                    rel = hasOrig ? "translation" : "original"
                }
                if rel == "original", hasOrig {
                    let a = NSAlert()
                    a.messageText = "替换这篇论文的原文 PDF？"
                    a.informativeText = "「\(u.lastPathComponent)」看起来是同一篇论文的另一个版本。替换后会重新提取文字；笔记、批注和已有的分析都保留。"
                    a.addButton(withTitle: "替换原文")
                    a.addButton(withTitle: "作为译文")
                    a.addButton(withTitle: "取消")
                    let r = a.runModal()
                    if r == .alertSecondButtonReturn { rel = "translation" } else if r != .alertFirstButtonReturn { continue }
                }
                if rel == "translation" {
                    if FileManager.default.fileExists(atPath: store.translatedPDFURL(pid).path) {
                        let a = NSAlert()
                        a.messageText = "替换已有的译文？"
                        a.informativeText = "这篇论文已经有一份译文，用「\(u.lastPathComponent)」替换它？"
                        a.addButton(withTitle: "替换")
                        a.addButton(withTitle: "取消")
                        if a.runModal() != .alertFirstButtonReturn { continue }
                    }
                    do { try engine.setTranslatedPDF(pid, from: u); show("已作为译文添加，原文工具栏可以切换「原文 | 译文」") } catch { show("添加失败：\(error.localizedDescription)") }
                } else {
                    importFile(u, into: pid)
                    show("已作为原文添加")
                }
            }
            reloadRows()
        }
    }

    // MARK: 文件夹和标签

    func newCollection(_ name: String, adding ids: [String] = []) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        let c = store.addCollection(n)
        if !ids.isEmpty { store.setCollection(ids, c.id, member: true) }
        reloadRows()
    }

    func renameCollection(_ id: String, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        store.renameCollection(id, n)
        reloadRows()
    }

    func deleteCollection(_ id: String) {
        store.deleteCollection(id)
        if collectionFilter == id { collectionFilter = "" }
        reloadRows()
    }

    func setCollection(_ ids: [String], _ cid: String, member: Bool) {
        store.setCollection(ids, cid, member: member)
        ids.forEach { refreshRow($0) }
        if let c = currentID, ids.contains(c) { reloadDetail() }
    }

    /// 设重要程度：再点一次同样的分数就清除
    func setImportance(_ ids: [String], _ level: Int) {
        for id in ids {
            let cur = store.meta(id)?.importance ?? 0
            store.updateMeta(id) { $0.importance = (ids.count == 1 && cur == level) ? nil : level }
            refreshRow(id)
        }
        if let c = currentID, ids.contains(c) { reloadDetail() }
    }

    func setTag(_ ids: [String], _ tag: String, on: Bool) {
        store.setTag(ids, tag, on: on)
        ids.forEach { refreshRow($0) }
        if let c = currentID, ids.contains(c) { reloadDetail() }
    }

    /// 打开打标签窗口：作用于选中的论文（没有选中时用当前这篇）
    func openTags(_ ids: [String]? = nil) {
        let t = ids ?? (selection.isEmpty ? [currentID].compactMap { $0 } : Array(selection))
        guard !t.isEmpty else { return }
        tagTargets = t
        sheet = .tags
    }

    func count(in cid: String) -> Int {
        if cid == "" { return rows.count }
        if cid == "_none" { return rows.filter { ($0.meta.collections ?? []).isEmpty }.count }
        if cid == "_recent" { return recentIDs.count }
        let tree = store.collectionTree(cid)
        return rows.filter { ($0.meta.collections ?? []).contains(where: tree.contains) }.count
    }

    func newCollection(_ name: String, under parent: String?) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        store.addCollection(n, parent: parent)
        reloadRows()
    }

    func moveCollection(_ id: String, under parent: String?) {
        store.moveCollection(id, under: parent)
        filterTree = collectionFilter.isEmpty || collectionFilter.hasPrefix("_") ? [] : store.collectionTree(collectionFilter)
        reloadRows()
    }

    // MARK: 阅读身份

    func savePersona(_ text: String) {
        guard let pid = currentID else { return }
        engine.savePersona(pid, text)
        show("身份设定已保存。之后生成的分析和问答按新的身份来，已有的内容不变")
    }

    func regeneratePersona() {
        guard let pid = currentID, needModel() else { return }
        guard detail?.hasText == true else { show("请先获取全文"); return }
        engine.regeneratePersona(pid)
        syncBusy()
    }

    /// 有模型额度用尽、暂用备用模型时，在侧边栏底部提示
    @Published var fallbackLine = ""
    /// 云端同步的状态，显示在侧边栏底部
    @Published var syncLine = ""
    private var syncTimer: Timer?
    private var lastActiveSync = Date.distantPast

    func updateFallbackLine() {
        let line = engine.fallbacks.values.sorted { $0.until < $1.until }.map { "\($0.primary) 额度用尽，暂用 \($0.backup)，\(Engine.hm($0.until)) 后自动切回" }.joined(separator: "；")
        if line != fallbackLine { fallbackLine = line }
    }

    // MARK: 更新

    /// 发现的新版本；侧边栏顶部会提示
    @Published var update: Updater.Release?
    @Published var updating = ""
    private var updateTimer: Timer?

    func startUpdateChecks() {
        guard ProcessInfo.processInfo.environment["PAPER_SNAPSHOT"] == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in Task { await self?.checkForUpdates(manual: false) } }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in Task { @MainActor in await self?.checkForUpdates(manual: false) } }
    }

    func checkForUpdates(manual: Bool) async {
        guard manual || config.checkUpdates else { return }
        do {
            let r = try await Updater.check(includePrerelease: config.betaUpdates)
            if let r, manual || r.version != config.skippedVersion {
                update = r
                if manual { promptUpdate(r) }
            } else if manual {
                alert("已经是最新版本", "当前版本 \(Updater.currentVersion)。")
            }
        } catch {
            if manual { alert("检查更新失败", error.localizedDescription) }
        }
    }

    func promptUpdate(_ r: Updater.Release) {
        let a = NSAlert()
        a.messageText = "有新版本：\(r.name)" + (r.prerelease ? "（测试版）" : "")
        let notes = r.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        a.informativeText = "当前版本 \(Updater.currentVersion)，新版本 \(r.version)。" + (notes.isEmpty ? "" : "\n\n" + String(notes.prefix(900))) + "\n\n更新会下载新版本、替换当前的 App 并重新打开，资料库和设置不受影响。"
        a.addButton(withTitle: "立即更新")
        a.addButton(withTitle: "稍后")
        a.addButton(withTitle: "跳过这个版本")
        switch a.runModal() {
        case .alertFirstButtonReturn: Task { await installUpdate(r) }
        case .alertThirdButtonReturn: config.skippedVersion = r.version; update = nil
        default: break
        }
    }

    func installUpdate(_ r: Updater.Release) async {
        let target = Bundle.main.bundleURL
        // 从下载目录直接打开的 App 会被系统放在只读的临时位置运行（App Translocation），没法原地替换
        guard !target.path.contains("/AppTranslocation/"), FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
            alert("没法自动更新", "当前的 App 所在位置不能写入。请先把「论文带读助手」拖到「应用程序」文件夹再打开，或者到发布页手动下载新版本。")
            NSWorkspace.shared.open(r.page)
            return
        }
        updating = "正在下载 \(r.version)…"
        do {
            let app = try await Updater.download(r)
            let script = FileManager.default.temporaryDirectory.appendingPathComponent("paperreader-install-\(r.version).sh")
            try Updater.installScript(newApp: app, target: target, pid: ProcessInfo.processInfo.processIdentifier).write(to: script, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [script.path]
            try p.run()
            updating = "正在安装，App 会自动重新打开…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        } catch {
            updating = ""
            alert("更新失败", error.localizedDescription + "\n\n可以到发布页手动下载。")
            NSWorkspace.shared.open(r.page)
        }
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    // MARK: 模型能力

    /// 记下从服务商接口取到的模型能力，并把各用途的思考强度换成模型确实支持的档位
    func storeCaps(_ provider: String, _ caps: [String: ModelCaps]) {
        var cfg = config
        for (m, c) in caps { cfg.modelCaps[AppConfig.capsKey(provider, m)] = c }
        normalizeEfforts(&cfg)
        if cfg != config { config = cfg }
    }

    func normalizeEfforts(_ cfg: inout AppConfig) {
        for (k, r) in cfg.roles {
            guard let e = r.effort, let c = cfg.caps(provider: r.provider, model: r.model) else { continue }
            let n = c.normalize(e)
            if n != e { cfg.roles[k]?.effort = n }
        }
    }

    /// 启动时向用到的服务商查一次模型能力（取不到时用内置的文档摘录）
    func refreshCaps() async {
        let used = Set(config.roles.values.map(\.provider).filter { !$0.isEmpty })
        for p in config.providers where used.contains(p.id) {
            if let info = try? await engine.client.modelInfo(p, apiKey: secrets.key(for: p.id)), !info.caps.isEmpty { storeCaps(p.id, info.caps) }
        }
        var cfg = config
        normalizeEfforts(&cfg)
        if cfg != config { config = cfg }
    }

    // MARK: 快速配置模型

    /// 只需要一个 API Key：识别服务商、取模型列表、选好读论文的模型和思考强度、测试连接
    func quickSetup(key: String, presetID: String) async -> String {
        guard let ps = Presets.preset(presetID), !ps.baseURL.isEmpty else { return "失败：这个服务商需要先填接口地址，请在下面手动添加" }
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        var p = config.providers.first { $0.baseURL == ps.baseURL } ?? Provider(name: ps.name, kind: ps.kind, baseURL: ps.baseURL, preset: ps.id)
        p.name = ps.name; p.kind = ps.kind; p.preset = ps.id
        secrets.setKey(k, for: p.id)
        var models = ps.models
        let info = try? await engine.client.modelInfo(p, apiKey: k)
        if models.isEmpty { models = info?.names ?? [] }
        let pick = Presets.pick(models)
        guard !pick.strong.isEmpty else { return "失败：没有取到模型列表，请检查 Key 是否正确" }
        var req = LLMRequest(provider: p, apiKey: k, model: pick.fast, messages: [LLMMessage(role: "user", text: "请只回复：连接成功")], temperature: nil, maxTokens: 2048,
                             effort: p.isMiniMax ? "low" : nil)
        req.maxRetries = 0
        do { _ = try await engine.client.stream(req) } catch { return "失败：\(error.localizedDescription)" }
        var cfg = config
        // 同一个地址只留一个服务商
        cfg.providers.removeAll { $0.baseURL == ps.baseURL && $0.id != p.id }
        if let i = cfg.providers.firstIndex(where: { $0.id == p.id }) { cfg.providers[i] = p } else { cfg.providers.append(p) }
        var strong = RoleConfig(provider: p.id, model: pick.strong, maxTokens: 64000)
        for (m, c) in info?.caps ?? [:] { cfg.modelCaps[AppConfig.capsKey(p.id, m)] = c }
        strong.effort = cfg.caps(provider: p.id, model: pick.strong)?.normalize("high")
        cfg.roles["strong"] = strong
        // 对话默认跟读论文用同一个模型
        cfg.roles["chat"] = RoleConfig()
        config = cfg
        let caps = cfg.caps(provider: p.id, model: pick.strong)
        return "连接成功。读论文和对话都用 \(pick.strong)（思考强度 \(strong.effort ?? "默认")，" + (caps?.vision == true ? "支持图像" : caps?.vision == false ? "只支持文字" : "图像支持未知") + "），可以在下面调整"
    }

    // MARK: 内存

    /// 长时间开着也不能越用越多：系统提示内存紧张时，或者 App 在后台超过 10 分钟时，放掉可以重建的东西
    /// （PDF 文档、页面文字缓存、已结束任务的记录）。回到前台后按需重新加载。
    @Published var pdfSuspended = false
    private var memorySource: DispatchSourceMemoryPressure?
    private var idleTimer: Timer?

    func watchMemory() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in self?.trimMemory(suspendPDF: true) }
        src.resume()
        memorySource = src
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.idleTimer?.invalidate()
                self?.idleTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: false) { [weak self] _ in Task { @MainActor in self?.trimMemory(suspendPDF: true) } }
            }
        }
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.idleTimer?.invalidate(); self?.pdfSuspended = false }
        }
    }

    func trimMemory(suspendPDF: Bool) {
        engine.clearFinishedRuns()
        engine.dropCaches(keep: currentID)
        URLCache.shared.removeAllCachedResponses()
        if suspendPDF, showPDF, !NSApp.isActive || memorySource?.data.contains(.critical) == true { pdfSuspended = true }
    }

    // MARK: 发现

    func addFromDiscover(_ items: [FeedItem], read: Bool) {
        let ids = engine.addFeedItems(items)
        reloadRows()
        show("已加入 \(ids.count) 篇")
        do {
            // 加进来就自动取全文；只有题录的中文文献（知网、万方等）不去试，留给研究者自己下载后拖进来
            let fetchable = ids.filter { !store.hasText($0) && !Finder.entryOnly(store.meta($0)?.url ?? "") }
            if !fetchable.isEmpty { engine.runBatch(fetchable) }
            if fetchable.count < ids.count, config.isConfigured { engine.identifyVenues(); engine.organize(onlyNew: true) }
        }
        syncBusy()
    }

    // MARK: 原文

    func togglePDF() {
        showPDF.toggle()
        if showPDF { ensurePDFForViewing() }
    }

    func ensurePDFForViewing() {
        guard let pid = currentID, detail?.isPDF == true, !store.hasPDF(pid) else { return }
        engine.restorePDF(pid)
        syncBusy()
    }

    func jump(_ t: CiteTarget) {
        guard detail?.hasText == true else { return }
        if !showPDF { showPDF = true }
        ensurePDFForViewing()
        citeTarget = t
    }

    // MARK: 存储

    func refreshStorage(enforce: Bool) async {
        if engine.cloudEnabled {
            // 设置了云存储：先同步，再按上限把最久没打开的整篇移到云端
            if enforce {
                await engine.syncAll()
                reloadRows()
                if await engine.enforceLocalCap(keep: Set([currentID].compactMap { $0 })) > 0 { reloadRows() }
            }
            let st = engine.syncState()
            storageLine = "本地 \(StorageReport.size(engine.localCacheBytes()))" + (st.cloud.isEmpty ? "" : " · 仅云端 \(st.cloud.count) 篇")
            return
        }
        if enforce {
            let r = await engine.enforceCap(keep: Set([currentID].compactMap { $0 }))
            if r.archived + r.released > 0 {
                show("本地 PDF 超过上限：已归档 \(r.archived) 个、释放 \(r.released) 个最久没打开的")
                reloadRows()
            }
        }
        let rep = await engine.storageReport()
        storageLine = "本地 PDF \(StorageReport.size(rep.localPDF))" + (rep.count("archived") + rep.count("released") > 0 ? " · 云端 \(rep.count("archived") + rep.count("released")) 篇" : "")
    }

    func export(_ ids: [String]) {
        let r = engine.exportAll(ids)
        show("已导出 \(r.count) 篇")
        NSWorkspace.shared.activateFileViewerSelecting([r.dir])
    }
}
