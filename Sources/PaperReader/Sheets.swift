import AppKit
import PaperCore
import SwiftUI
import UniformTypeIdentifiers

struct SheetFrame<Content: View>: View {
    @EnvironmentObject var state: AppState
    var title: String
    var width: CGFloat = 640
    var height: CGFloat? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.title3.weight(.semibold))
                Spacer()
                Button("关闭") { state.sheet = nil }.keyboardShortcut(.cancelAction)
            }
            content
        }.padding(18)
        // 可以拖动边角缩放：给出最小尺寸和理想尺寸，不写死
        .frame(minWidth: min(width, 520), idealWidth: width, maxWidth: .infinity, minHeight: height.map { min($0, 360) }, idealHeight: height, maxHeight: .infinity)
    }
}

// MARK: - 导入

struct ImportSheet: View {
    @EnvironmentObject var state: AppState
    @State private var mode = "links"
    @State private var text = ""
    @State private var fetch = true
    @State private var run = false

    var body: some View {
        SheetFrame(title: "导入论文") {
            Picker("", selection: $mode) {
                Text("粘贴链接").tag("links")
                Text("CSV 清单").tag("csv")
                Text("知网 / 文献库导出").tag("cite")
                Text("PDF 文件").tag("pdf")
            }.pickerStyle(.segmented).labelsHidden()
            switch mode {
            case "links":
                Text("每行一个链接：arXiv、OpenReview 或 PDF 直链。链接后面可以跟标题。").font(.callout).foregroundStyle(.secondary)
                editor
            case "csv":
                Text("至少要有「标题」或「链接」一列。可识别的列：标题、链接、PDF、标签（分组、方向）、备注（TLDR、内容）、会议、分数。其他列会原样保留并作为背景信息交给模型。重复导入只更新信息，不会丢失已有分析。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("选择 CSV 文件…") { pick([.commaSeparatedText, .plainText, .tabSeparatedText]) { urls in if let u = urls.first, let s = try? String(contentsOf: u, encoding: .utf8) { text = s } } }
                    Text("或者直接粘贴内容").foregroundStyle(.secondary)
                }
                editor
            case "cite":
                Text("在知网勾选文献 →「导出与分析」→「导出文献」，选 EndNote、RefWorks 或 NoteExpress 格式，把内容粘贴到下面（GB/T 7714 参考文献格式也可以）。知网需要机构登录，全文请在浏览器里下载 PDF 后拖进窗口，会自动对上这里导入的题录；扫描版 PDF 会自动识别文字。不要下载 CAJ 格式。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                editor
            default:
                Text("选择一个或多个 PDF，每个文件新建一篇论文，标题从 PDF 里自动识别。也可以随时把 PDF 直接拖进主窗口。").font(.callout).foregroundStyle(.secondary)
                Button("选择 PDF 文件…") { pick([.pdf], many: true) { urls in urls.forEach { state.importFile($0) }; state.sheet = nil } }
            }
            if mode != "pdf" {
                Toggle("导入后在后台自动获取全文", isOn: $fetch)
                Toggle("导入后自动批量带读（会消耗较多 token，建议先试一两篇）", isOn: $run)
                HStack {
                    Spacer()
                    Button("导入") {
                        let rows = mode == "csv" ? CSVImport.parse(text) : mode == "cite" ? CitationImport.parse(text) : CSVImport.parseLinks(text)
                        state.importRows(rows, fetch: fetch && mode != "cite", run: run)
                        state.sheet = nil
                    }.keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    var editor: some View {
        TextEditor(text: $text).font(.system(size: 12, design: .monospaced)).frame(height: 170)
            .scrollContentBackground(.hidden).padding(6).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }

    func pick(_ types: [UTType], many: Bool = false, _ done: ([URL]) -> Void) {
        let p = NSOpenPanel()
        p.allowedContentTypes = types
        p.allowsMultipleSelection = many
        if p.runModal() == .OK { done(p.urls) }
    }
}

// MARK: - 对比

// MARK: - 全库搜索

struct SearchSheet: View {
    @EnvironmentObject var state: AppState
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var task: Task<Void, Never>?

    var body: some View {
        SheetFrame(title: "全库搜索", width: 720, height: 560) {
            TextField("搜索标题、标签、一段话总结、笔记、批注和对话", text: $query).textFieldStyle(.roundedBorder)
                .onChange(of: query) { _, q in
                    task?.cancel()
                    let store = state.store
                    task = Task {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        if Task.isCancelled { return }
                        let r = await Task.detached { LibrarySearch.search(q, store: store) }.value
                        if !Task.isCancelled { hits = r }
                    }
                }
            List(hits) { h in
                Button {
                    state.selection = [h.paperID]
                    state.open(h.paperID, tab: h.place == "notes" ? "notes" : h.place == "chat" ? (h.label == "笔记对话" ? "notes" : h.label == "关联对话" ? "links" : "read") : nil)
                    state.sheet = nil
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack { Text(h.title).font(.callout.weight(.medium)).lineLimit(1); Spacer(); Text(h.label).font(.caption).foregroundStyle(.secondary) }
                        Text(h.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if query.count >= 2, hits.isEmpty { Text("没有找到").foregroundStyle(.secondary) }
        }
    }
}

// MARK: - 存储管理

struct StorageSheet: View {
    @EnvironmentObject var state: AppState
    @State private var report = StorageReport()
    @State private var picked = Set<String>()
    @State private var working = ""
    @State private var order = [KeyPathComparator(\StorageReport.Item.pdfBytes, order: .reverse)]

    static let stateName = ["local": "本地", "archived": "云端（已归档）", "released": "已释放", "none": "无 PDF"]

    var body: some View {
        SheetFrame(title: "存储管理", width: 820, height: 600) {
            let cap = state.config.pdfCapMB
            Text("本地 PDF \(StorageReport.size(report.localPDF))（\(report.count("local")) 篇" + (cap > 0 ? "，上限 \(cap) MB" : "，不限") + "） · 云端 \(StorageReport.size(report.archivedPDF))（\(report.count("archived")) 篇） · 已释放 \(report.count("released")) 篇 · 分析、笔记和全文文字 \(StorageReport.size(report.other))")
                .font(.callout)
            Text("分析、笔记、问答和全文文字始终留在本地（很小）。PDF 可以归档到云端或释放，不影响带读、问答和引文核验；打开原文时自动取回。归档位置：\(state.engine.archiveBackend()?.summary ?? "未设置（在设置的「存储」里选择）")")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Table(report.items, selection: $picked, sortOrder: $order) {
                TableColumn("论文", value: \.title) { Text($0.title).lineLimit(1) }
                TableColumn("PDF 状态", value: \.state) { Text(Self.stateName[$0.state] ?? $0.state) }.width(110)
                TableColumn("PDF 大小", value: \.pdfBytes) { Text($0.pdfBytes > 0 ? StorageReport.size($0.pdfBytes) : "—") }.width(80)
                TableColumn("其他文件", value: \.otherBytes) { Text(StorageReport.size($0.otherBytes)) }.width(80)
                TableColumn("最近打开", value: \.lastOpened) { Text(Date(timeIntervalSince1970: $0.lastOpened).formatted(date: .abbreviated, time: .omitted)) }.width(100)
            }
            .onChange(of: order) { _, o in report.items.sort(using: o) }
            HStack {
                Button("归档选中的 PDF") { act("archive") }.disabled(picked.isEmpty || state.engine.archiveBackend() == nil)
                Button("释放选中的 PDF") { act("release") }.disabled(picked.isEmpty).help("删除本地 PDF，需要时按原始链接重新下载。手动导入或做过标注的 PDF 是唯一副本，不能释放，只能归档。")
                Button("取回选中的 PDF") { act("restore") }.disabled(picked.isEmpty)
                Spacer()
                if !working.isEmpty { ProgressView().controlSize(.small); Text(working).font(.caption).foregroundStyle(.secondary) }
                Button("在访达中显示资料库") { NSWorkspace.shared.open(state.store.root) }
            }
        }.task { await reload() }
    }

    func reload() async {
        var r = await state.engine.storageReport()
        r.items.sort(using: order)
        report = r
        await state.refreshStorage(enforce: false)
    }

    func act(_ op: String) {
        let ids = Array(picked)
        Task {
            var ok = 0, failed: [String] = []
            for (i, id) in ids.enumerated() {
                working = "\(i + 1)/\(ids.count)"
                do {
                    switch op {
                    case "archive": if state.store.hasPDF(id) { try await state.engine.archivePDF(id); ok += 1 }
                    case "release": if state.store.hasPDF(id) { try state.engine.releasePDF(id); ok += 1 }
                    default: if !state.store.hasPDF(id) { try await state.engine.ensurePDF(id); ok += 1 }
                    }
                } catch { failed.append(error.localizedDescription) }
            }
            working = ""
            state.reloadRows()
            state.reloadDetail()
            await reload()
            state.show(failed.isEmpty ? "完成：\(ok) 个" : "完成 \(ok) 个，\(failed.count) 个失败：\(failed[0])")
        }
    }
}

// MARK: - 编辑论文信息

struct EditMetaSheet: View {
    @EnvironmentObject var state: AppState
    @State private var m = PaperMeta(id: "", title: "")
    @State private var tags = ""

    var body: some View {
        SheetFrame(title: "编辑论文信息", width: 560) {
            Form {
                TextField("标题", text: $m.title)
                TextField("链接", text: $m.url, prompt: Text("OpenReview / arXiv / 网页"))
                TextField("PDF 链接", text: $m.pdfURL, prompt: Text("留空则根据链接自动推断"))
                TextField("标签", text: $tags, prompt: Text("用分号分隔"))
                TextField("评分", text: $m.score)
                TextField("备注", text: $m.note, axis: .vertical).lineLimit(2...4)
            }
            HStack {
                Spacer()
                Button("保存") {
                    let tagList = tags.split(whereSeparator: { ";；,，".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    let edited = m
                    state.store.updateMeta(m.id) { x in
                        x.title = edited.title; x.url = edited.url; x.score = edited.score; x.note = edited.note; x.tags = tagList
                        x.pdfURL = edited.pdfURL.isEmpty ? CSVImport.derivePDFURL(edited.url) : edited.pdfURL
                    }
                    if !state.engine.isBusy(m.id) { state.store.syncFolderName(m.id) }
                    state.paperChanged(m.id)
                    state.sheet = nil
                }.keyboardShortcut(.defaultAction)
            }
        }.onAppear { if let d = state.detail { m = d.meta; tags = d.meta.tags.joined(separator: "; ") } }
    }
}

// MARK: - 后台任务

struct JobsPopover: View {
    @EnvironmentObject var state: AppState
    static let kind = ["batch": "批量", "digest": "论文档案", "followup": "追问建议", "fetch": "获取全文", "chat": "回答", "find": "找论文", "persona": "阅读身份", "screen": "筛选", "openreview": "OpenReview", "restore": "取回 PDF"]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("后台任务").font(.headline)
                Spacer()
                Button("清除已结束的") { state.engine.clearFinishedRuns() }.controlSize(.small)
            }
            if state.engine.runs.isEmpty { Text("暂无任务").foregroundStyle(.secondary).padding(.vertical, 20).frame(maxWidth: .infinity) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(state.engine.runs.prefix(40)) { JobRow(run: $0) }
                }
            }
        }.padding(12).frame(minWidth: 360, idealWidth: 420, maxWidth: .infinity, minHeight: 260, idealHeight: 380, maxHeight: .infinity)
    }
}

struct JobRow: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var run: LiveRun

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Group {
                switch run.status {
                case .running, .queued: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                case .cancelled: Image(systemName: "minus.circle").foregroundStyle(.secondary)
                }
            }.frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text((JobsPopover.kind[run.kind] ?? run.kind) + " · " + run.title + (run.total > 0 ? "（\(run.done)/\(run.total)）" : "")).font(.callout).lineLimit(1)
                if let pid = run.paperID, let t = state.store.meta(pid)?.title { Text(t).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                if let until = run.waitingUntil { Text("等待订阅额度重置：\(until.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.orange) }
                if !run.error.isEmpty { Text(run.error).font(.caption).foregroundStyle(.red).lineLimit(4) }
            }
            Spacer()
            if run.isActive { Button("停止") { run.cancel() }.controlSize(.small) }
            else if let pid = run.paperID { Button("打开") { state.selection = [pid]; state.open(pid) }.controlSize(.small) }
        }
    }
}


// MARK: - 发现：arXiv 每日新论文、顶会顶刊

struct DiscoverSheet: View {
    /// 作者 · 来源 · 被引 · 全文情况（拆出来，免得一个表达式太长编译器推断不过来）
    static func metaLine(_ it: FeedItem, find: Bool) -> String {
        var parts = [it.authors]
        if it.venue != "arXiv" { parts.append(it.venue) }
        if let c = it.cited { parts.append("被引 \(c)") }
        if find { parts.append(it.pdfURL.isEmpty ? "没有开放获取的全文" : "可下载全文") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @EnvironmentObject var state: AppState
    @State private var source = "find"
    @AppStorage("findRequirement") private var requirement = ""
    @State private var plan: FindPlan?
    @State private var showPlan = true
    @AppStorage("findMode") private var findMode = "topic"
    @State private var showProcess = false
    @State private var findToken = 0
    @State private var showReport = true
    @State private var showKey = false
    @State private var oaKey = ""
    @State private var category = "cs.CV"
    @State private var days = 1
    @State private var venue = "CVPR"
    @State private var year = Calendar.current.component(.year, from: Date())
    @State private var keyword = ""
    @State private var filterText = ""
    @State private var minScore = 0
    @State private var items: [FeedItem] = []
    @State private var picked = Set<String>()
    @State private var loading = false
    @State private var message = ""
    @State private var run: LiveRun?

    var key: String { source == "find" ? "find" : source == "daily" ? "arxiv-\(category)-\(days)d" : "\(source)-\(venue)-\(year)-\(keyword)".replacingOccurrences(of: " ", with: "_") }
    var shown: [FeedItem] {
        Discover.filter(items, keywords: filterText).filter { minScore == 0 || ($0.score ?? -1) >= minScore }
            .sorted { ($0.score ?? -1, $0.date) > ($1.score ?? -1, $1.date) }
    }

    var body: some View {
        SheetFrame(title: "找论文", width: 940, height: 700) {
            HStack {
                Picker("", selection: $source) {
                    Text("按要求找论文").tag("find")
                    Text("arXiv 每日新论文").tag("daily")
                    Text("顶会顶刊（arXiv 开放获取）").tag("venue")
                    Text("CVF 官方录用列表").tag("cvf")
                }.labelsHidden().frame(width: 230)
                if source == "find" {
                    Spacer()
                    Button("OpenAlex Key…") { oaKey = state.secrets.key(for: "openalex"); showKey = true }.controlSize(.small)
                        .popover(isPresented: $showKey) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("不填也能用：没有 Key 时和同一网络的人共用每天约 100 次检索。在 openalex.org 注册可以拿到免费的 Key，每天约 1000 次。").font(.caption).frame(width: 300, alignment: .leading)
                                SecureField("OpenAlex Key（可选）", text: $oaKey).textFieldStyle(.roundedBorder)
                                Button("保存") { state.secrets.setKey(oaKey.trimmingCharacters(in: .whitespacesAndNewlines), for: "openalex"); showKey = false }
                            }.padding(12)
                        }
                } else if source == "daily" {
                    Picker("", selection: $category) { ForEach(Discover.categories, id: \.id) { Text("\($0.id) \($0.name)").tag($0.id) } }.labelsHidden().frame(width: 170)
                    Picker("", selection: $days) { Text("最新一天").tag(1); Text("最近 3 天").tag(3); Text("最近 7 天").tag(7) }.labelsHidden().frame(width: 110)
                } else {
                    Picker("", selection: $venue) { ForEach(source == "cvf" ? Discover.cvfConfs : Discover.venues, id: \.self) { Text($0).tag($0) } }.labelsHidden().frame(width: 150)
                    TextField("年份", value: $year, format: .number.grouping(.never)).frame(width: 64)
                    if source == "venue" { TextField("关键词（可选，英文）", text: $keyword).frame(width: 170) }
                }
                if source != "find" {
                    Button(loading ? "获取中…" : "获取") { load() }.disabled(loading).keyboardShortcut(.defaultAction)
                    Spacer()
                }
            }.textFieldStyle(.roundedBorder)
            if source == "find" { finder }
            Text(source == "find" ? "按关键词：大模型联网多轮检索，再逐篇筛选。按标题：直接查这一篇。结果只来自搜索，不凭记忆列出；中文文献会到知网和万方里找。"
                 : source == "daily" ? "按提交时间列出这个分类的新论文（带摘要）。数量多时先用关键词筛一遍，再让模型按你的研究方向打分和总结。"
                 : source == "venue" ? "检索 arXiv 上作者注明被该会议或期刊录用的论文：带摘要和开放获取的 PDF，但不是完整的录用名单。"
                 : "CVF 开放获取站上的完整录用名单（CVPR、ICCV、WACV），有 PDF 直链，没有摘要，模型只能根据标题筛选。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("本地关键词筛选：逗号分隔，命中任意一个即可", text: $filterText).textFieldStyle(.roundedBorder)
                Picker("", selection: $minScore) { Text("全部").tag(0); Text("相关度 ≥ 3").tag(3); Text("相关度 ≥ 4").tag(4) }.labelsHidden().frame(width: 120)
                Text("\(shown.count) / \(items.count) 篇").font(.caption).foregroundStyle(.secondary)
            }
            List(shown, selection: $picked) { it in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        if let s = it.score { Chip(text: "\(s)/5", color: s >= 4 ? .green : s == 3 ? .orange : .secondary) }
                        Text(it.title).font(.callout.weight(.medium)).lineLimit(2)
                        Spacer()
                        Text(it.date).font(.caption2).foregroundStyle(.secondary)
                    }
                    if let s = it.summary, !s.isEmpty { Text(s + (it.reason.map { "　〔\($0)〕" } ?? "")).font(.callout).foregroundStyle(.primary.opacity(0.85)) }
                    else if !it.abstract.isEmpty { Text(it.abstract).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    Text(Self.metaLine(it, find: source == "find"))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }.padding(.vertical, 2).tag(it.id)
            }
            HStack {
                if let run, run.isActive {
                    ProgressView(value: Double(run.done), total: Double(max(run.total, 1))).frame(width: 120)
                    Text(run.kind == "find" ? (run.log.last ?? "准备中…") : "AI 筛选中 \(run.done)/\(run.total)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Button("停止") { run.cancel() }
                } else if source == "find" {
                    EmptyView()
                } else {
                    Button("AI 筛选与总结（\(shown.count) 篇）") { screen() }.disabled(shown.isEmpty).help("用读论文的模型（低思考强度）按「我的研究方向」给每篇打相关度并写一句话总结，每 20 篇调用一次")
                }
                if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                Button("导出简报") { exportDigest() }.disabled(shown.isEmpty)
                Button("加入资料库（\(picked.count)）") { add(false) }.disabled(picked.isEmpty)
            }
        }
        .onAppear { source = state.discoverSource; items = state.engine.loadFeed(key); plan = state.engine.loadPlan(key) }
        .onChange(of: key) { _, k in items = state.engine.loadFeed(k); plan = state.engine.loadPlan(k); picked = [] }
    }

    /// 按要求找论文：输入要求，下面显示模型的理解、入选标准和每条检索式的命中数，都可以改了重来
    @ViewBuilder var finder: some View {
        let running = run?.isActive == true && run?.kind == "find"
        HStack(alignment: .top) {
            Picker("", selection: $findMode) { Text("按关键词").tag("topic"); Text("按标题").tag("title") }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("按关键词：输入关键词或一句话要求，大模型联网多轮检索并筛选。按标题：输入标题、链接、DOI 或 arXiv 编号，直接查这一篇")
            TextField(findMode == "title" ? "论文标题，或链接、DOI、arXiv 编号" : "关键词或一句话要求，例如：建筑立面 纹理重建；近三年用访谈研究平台劳动的论文", text: $requirement, axis: .vertical)
                .lineLimit(1...4).textFieldStyle(.roundedBorder)
            Button("找论文") { find(nil) }.keyboardShortcut(.defaultAction)
                .disabled(requirement.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
            if running { Button("停止") { stopFind() } }
            Button { showProcess.toggle() } label: { Image(systemName: "list.bullet.indent") }.help("显示或隐藏检索过程").disabled(plan == nil)
        }
        if showProcess, let p = plan {
            DisclosureGroup(isExpanded: $showPlan) {
                VStack(alignment: .leading, spacing: 5) {
                    if !p.criteria.isEmpty {
                        Text("入选标准：" + p.criteria.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "　")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(p.queries.enumerated()), id: \.element.id) { i, q in
                        HStack(spacing: 8) {
                            Text((q.round.map { "第\($0)轮 · " } ?? "") + (q.source == "arxiv" ? "arXiv" : q.source == "web" ? "网络" : q.source == "cites" ? "被引追踪" : q.source == "refs" ? "参考文献" : "OpenAlex")).font(.caption2).foregroundStyle(q.round != nil ? Color.accentColor : .secondary).frame(width: 110, alignment: .leading)
                            TextField("检索式", text: Binding(get: { q.q }, set: { v in if plan?.queries.indices.contains(i) == true { plan?.queries[i].q = v } }))
                                .font(.system(.caption, design: .monospaced)).textFieldStyle(.roundedBorder)
                            Text((q.sort == "cited" ? "按被引　" : q.sort == "recent" ? "按时间　" : "") + (q.yearFrom.map { "\($0) 年起　" } ?? "") + (q.error != nil ? "失败" : q.hits.map { "\($0) 篇" } ?? "…"))
                                .font(.caption2).foregroundStyle(q.error == nil ? Color.secondary : Color.red).frame(width: 150, alignment: .trailing).lineLimit(1).help(q.error ?? "")
                        }
                    }
                    HStack(spacing: 8) {
                        Button("按修改后的检索式重新检索") { find(plan) }.controlSize(.small).disabled(running)
                        if !p.cnki.isEmpty {
                            Text("知网专业检索式：").font(.caption2).foregroundStyle(.secondary)
                            Text(p.cnki).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                            Button("复制并打开知网") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(p.cnki, forType: .string)
                                if let u = URL(string: "https://kns.cnki.net/kns8s/AdvSearch") { NSWorkspace.shared.open(u) }
                                state.show("检索式已复制。在知网的「专业检索」里粘贴；勾选结果后导出题录，再用「导入」粘贴进来")
                            }.controlSize(.small)
                        }
                    }
                }.padding(.top, 4)
            } label: {
                Text("我的理解：" + p.understanding + (p.note.isEmpty ? "" : "　补搜：" + p.note)).font(.callout).lineLimit(2)
            }
            .padding(8).background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            if !p.report.isEmpty {
                DisclosureGroup(isExpanded: $showReport) {
                    ScrollView { MarkdownBlock(text: p.report).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 220)
                } label: { Label("检索报告：分主题梳理、建议先读、还缺什么", systemImage: "doc.text.magnifyingglass").font(.callout.weight(.medium)) }
                .padding(8).background(Color.green.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    /// 停止查找：之后迟到的结果一律不要
    func stopFind() {
        run?.cancel()
        findToken += 1
        state.syncBusy()
    }

    func find(_ given: FindPlan?) {
        let req = requirement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard req.count >= 2 else { return }
        // 正在找的先停掉，直接开始新的
        if let r = run, r.isActive { r.cancel() }
        findToken += 1
        let my = findToken
        message = ""
        picked = []
        if given == nil { plan = nil; items = [] }
        let k = key
        run = state.engine.find(req, mode: given == nil ? findMode : "auto", plan: given, onPlan: { if my == findToken { plan = $0; state.engine.savePlan(k, $0) } }, onItems: { got in
            guard my == findToken else { return }
            items = got
            state.engine.saveFeed(k, got)
        })
        state.syncBusy()
    }

    func load() {
        loading = true
        message = ""
        let session = state.engine.fetcher.session
        Task {
            do {
                let old = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
                var fresh: [FeedItem]
                switch source {
                case "daily": fresh = try await Discover.arxivDaily(category: category, days: days, session: session)
                case "venue": fresh = try await Discover.arxivVenue(venue: venue, year: year, keyword: keyword, session: session)
                default: fresh = try await Discover.cvf(conf: venue, year: year, session: session)
                }
                // 之前筛选过的结果保留
                for i in fresh.indices { if let o = old[fresh[i].id] { fresh[i].score = o.score; fresh[i].summary = o.summary; fresh[i].reason = o.reason } }
                items = fresh
                state.engine.saveFeed(key, fresh)
                message = fresh.isEmpty ? "没有找到论文" : "获取到 \(fresh.count) 篇"
            } catch { message = "获取失败：\(error.localizedDescription)" }
            loading = false
        }
    }

    func screen() {
        guard state.needModel() else { return }
        let target = shown.filter { $0.score == nil }
        guard !target.isEmpty else { message = "这些论文都已经筛选过了"; return }
        if target.count > 200 {
            let a = NSAlert()
            a.messageText = "要筛选 \(target.count) 篇"
            a.informativeText = "大约需要调用模型 \((target.count + 19) / 20) 次。可以先用关键词缩小范围。"
            a.addButton(withTitle: "继续"); a.addButton(withTitle: "取消")
            if a.runModal() != .alertFirstButtonReturn { return }
        }
        let k = key
        run = state.engine.screen(target) { scored in
            let map = Dictionary(uniqueKeysWithValues: scored.map { ($0.id, $0) })
            for i in items.indices { if let s = map[items[i].id] { items[i] = s } }
            state.engine.saveFeed(k, items)
        }
    }

    func add(_ read: Bool) {
        state.addFromDiscover(items.filter { picked.contains($0.id) }, read: read)
        picked = []
    }

    func exportDigest() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let name = "\(f.string(from: Date())) \(source == "daily" ? category : "\(venue) \(year)") 简报.md"
        let url = state.store.exportsDir.appendingPathComponent(name)
        try? Discover.digest(shown, title: name.replacingOccurrences(of: ".md", with: "")).write(to: url, atomically: true, encoding: .utf8)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}


/// 一小段 Markdown（检索报告用）：用系统的 Markdown 解析，保留粗体和列表的换行
struct MarkdownBlock: View {
    var text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("#") {
                    Text(t.trimmingCharacters(in: CharacterSet(charactersIn: "# "))).font(.callout.weight(.semibold)).padding(.top, 4)
                } else if !t.isEmpty {
                    Text((try? AttributedString(markdown: t)) ?? AttributedString(t)).font(.callout).textSelection(.enabled)
                }
            }
        }
    }
}
