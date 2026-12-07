import AppKit
import PaperCore
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            if let u = state.update {
                Button { state.promptUpdate(u) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                        Text(state.updating.isEmpty ? "有新版本 \(u.version)，点这里更新" : state.updating).font(.caption.weight(.medium)).lineLimit(1)
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 10).padding(.vertical, 6).background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                }.buttonStyle(.plain).padding(.horizontal, 8).padding(.top, 8).disabled(!state.updating.isEmpty)
            }
            // 常用的工具放在最上面
            VStack(spacing: 2) {
                Button { state.discoverSource = "find"; state.sheet = .discover } label: {
                    Label("检索论文", systemImage: "sparkle.magnifyingglass").font(.callout.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 6).foregroundStyle(.white)
                        .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                }.buttonStyle(.plain).help("用一段话描述要找的论文，AI 拟检索式、联网搜索、补搜并筛选；窗口顶上还可以切到 arXiv 每日新论文和顶会论文").padding(.bottom, 2)
                tool("关系图谱", "point.3.connected.trianglepath.dotted", "论文、理论和方法之间的关系图，以及根据引用推荐接着读什么") { openWindow(id: "graph") }
                tool("资料库检索", "magnifyingglass", "在所有论文的标题、总结、笔记、批注和对话里检索（⇧⌘F）") { state.sheet = .search }
                tool("导入论文", "plus.circle", "链接、PDF、CSV、知网导出（⌘I）") { state.sheet = .importer }
            }.padding(.horizontal, 8).padding(.top, 8)
            Divider().padding(.top, 6)
            CollectionsList()
            Divider()
            HStack(spacing: 6) {
                TextField("筛选列表：标题或标签", text: $state.search).textFieldStyle(.roundedBorder)
                Button { state.locateCurrent() } label: { Image(systemName: "scope") }.buttonStyle(.borderless)
                    .disabled(state.currentID == nil).help("定位正在看的论文：展开它所在的文件夹，滚到它那一行")
                Menu {
                    Picker("状态", selection: $state.statusFilter) {
                        Text("全部状态").tag("")
                        Text("缺全文").tag("notext")
                        Text("未读").tag("ready")
                        Text("在读").tag("partial")
                        Text("已读完").tag("finished")
                        Text("星标").tag("starred")
                    }
                    Picker("标签", selection: $state.tagFilter) {
                        Text("全部标签").tag("")
                        ForEach(state.allTags, id: \.self) { Text($0).tag($0) }
                    }
                    Button("检查所有论文的来源和等级（联网核实）") { state.engine.identifyVenues(nil, force: true) }
                    Picker("重要程度", selection: $state.importanceFilter) {
                        Text("全部").tag(0)
                        ForEach([5, 4, 3, 2], id: \.self) { Text("\($0) 分及以上").tag($0) }
                    }
                    Picker("排序", selection: $state.sortKey) {
                        Text("导入时间（新→旧）").tag("newest")
                        Text("发表年份（新→旧）").tag("published")
                        Text("重要程度").tag("importance")
                        Text("导入时间（旧→新）").tag("added")
                        Text("标题").tag("title")
                        Text("评分").tag("score")
                        Text("最近打开").tag("recent")
                    }
                } label: {
                    Image(systemName: state.statusFilter.isEmpty && state.tagFilter.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }.menuStyle(.borderlessButton).fixedSize().help("筛选和排序")
            }.padding(.horizontal, 10).padding(.vertical, 8)

            ScrollViewReader { proxy in
            List(selection: $state.selection) {
                if state.outlineMode {
                    if !state.collectionFilter.isEmpty {
                        // 只看某个文件夹时：顶上是它的路径，点 × 回到全部
                        HStack(spacing: 6) {
                            Image(systemName: "folder").foregroundStyle(Color.accentColor)
                            Text(state.store.collectionPath(state.collectionFilter)).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.head)
                            Spacer()
                            Button { state.collectionFilter = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).foregroundStyle(.secondary).help("回到全部论文")
                        }.padding(.vertical, 2)
                    }
                    ForEach(outline) { it in
                        Group {
                            if let f = it.folder {
                                FolderRow(id: f.id, name: f.name, depth: it.depth, inTree: true, canExpand: state.count(in: f.id) > 0 || state.collections.contains { $0.parent == f.id })
                            } else if let r = it.row {
                                // 论文和所在文件夹的名字对齐；层级很深时最多缩进 3 层，留出宽度给标题
                                paperRow(r).padding(.leading, it.ancestors.isEmpty && state.collectionFilter.isEmpty ? 0 : CGFloat(min(it.depth, 3)) * 16 + 8)
                            }
                        }
                        .id(it.id)
                        .background(GeometryReader { g in Color.clear.preference(key: FolderTops.self, value: [it.id: g.frame(in: .global).minY]) })
                    }
                } else {
                    ForEach(state.visibleRows) { r in paperRow(r) }
                }
            }
            .onPreferenceChange(FolderTops.self) { tops = $0 }
            .background(GeometryReader { g in Color.clear.onAppear { listTop = g.frame(in: .global).minY }.onChange(of: g.frame(in: .global).minY) { _, y in listTop = y } })
            // 滚动时，正在看的这一段的上级文件夹固定在顶上，一眼知道这里属于哪个分类
            .overlay(alignment: .top) {
                let chain = stickyChain()
                if !chain.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(chain, id: \.col.id) { item in FolderRow(id: item.col.id, name: item.col.name, depth: item.depth, inTree: true, canExpand: true).padding(.horizontal, 10) }
                    }
                    .padding(.vertical, 2)
                    .background(.bar)
                    .overlay(alignment: .bottom) { Divider() }
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
                }
            }
            .onChange(of: state.locateToken) { _, _ in
                guard let pid = state.currentID else { return }
                DispatchQueue.main.async {
                    if let it = (state.outlineMode ? outline.map(\.id) : state.visibleRows.map(\.id)).first(where: { $0 == pid || $0.hasPrefix("p:\(pid):") }) {
                        withAnimation { proxy.scrollTo(it, anchor: .center) }
                    }
                }
            }
            .listStyle(.sidebar)
            }
            .onChange(of: state.selection) { _, sel in if sel.count == 1, let id = sel.first, id != state.currentID { state.open(id) } }
            .overlay {
                if state.rows.isEmpty {
                    Text("还没有论文\n把 PDF 拖进窗口，或者点上方的「导入论文」").multilineTextAlignment(.center).foregroundStyle(.secondary).font(.callout)
                }
            }

            Divider()
            if !state.fallbackLine.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "arrow.triangle.swap").foregroundStyle(.orange)
                    // 最多两行。不能用"高度随内容撑开"：系统按侧边栏最窄的宽度算窗口的最小高度，一句话会被折成几十行，
                    // 窗口的最小高度就超过了屏幕，底部被挤到屏幕外面，而且缩不回来
                    Text(state.fallbackLine).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button("Try Now") { state.engine.expireFallbacks() }.controlSize(.small).help("下一次调用先试主模型；额度还没恢复的话会再切回备用模型")
                }.padding(.horizontal, 10).padding(.top, 6).help(state.fallbackLine + "\n主模型的额度恢复后会自动切回，不需要手动操作")
            }
            HStack(spacing: 6) {
                Text(footer).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(state.syncLine.isEmpty ? footer : state.syncLine)
                if !state.syncLine.isEmpty { Image(systemName: state.syncLine.hasPrefix("同步出错") ? "exclamationmark.icloud" : "checkmark.icloud").foregroundStyle(state.syncLine.hasPrefix("同步出错") ? .orange : .secondary).help(state.syncLine) }
                Spacer()
                Button { state.sheet = .storage } label: { Image(systemName: "externaldrive") }.buttonStyle(.borderless).help("存储管理")
            }.padding(.horizontal, 10).padding(.vertical, 6)
        }
        // 系统按内容的最小宽度来算窗口的最小高度：给侧边栏一个正常的最小宽度，文字才不会按"几十像素宽"去折行、把窗口的最小高度撑得比屏幕还高
        .frame(minWidth: 230)
    }

    @ViewBuilder func paperRow(_ r: PaperRow) -> some View {
        RowView(row: r).tag(r.id).contextMenu { menu(for: r) }
            .simultaneousGesture(TapGesture(count: 2).onEnded { state.selection = [r.id]; state.open(r.id) })
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in state.dropPDFs(providers, on: r.id); return true }
            .onDrag {
                // 拖到文件夹里：选中了几篇就一起拖
                let ids = state.selection.contains(r.id) ? Array(state.selection) : [r.id]
                return NSItemProvider(object: ids.joined(separator: "\n") as NSString)
            }
    }

    var outline: [AppState.OutlineItem] { state.outlineItems }

    /// 树里每一行在屏幕上的位置、列表顶部的位置（吸顶用）
    @State private var tops: [String: CGFloat] = [:]
    @State private var listTop: CGFloat = 0

    /// 需要固定在顶上的上级文件夹：取被它们挡住之后第一个露出来的行，列出它已经滚出视野的上级（最多 3 层）
    func stickyChain() -> [(col: PaperCollection, depth: Int)] {
        guard state.outlineMode else { return [] }
        let items = outline
        guard let first = items.first, (tops[first.id] ?? listTop - 100) < listTop - 4 else { return [] }
        let cols = Dictionary(uniqueKeysWithValues: state.collections.map { ($0.id, $0) })
        let depthOf = Dictionary(items.compactMap { it in it.folder.map { ($0.id, it.depth) } }, uniquingKeysWith: { a, _ in a })
        let rowH: CGFloat = 26
        var chain: [String] = []
        for _ in 0..<2 {
            let line = listTop + CGFloat(chain.count) * rowH
            guard let top = items.first(where: { tops[$0.id].map { $0 + rowH / 2 > line } ?? false }) else { break }
            let root = state.collectionFilter
            chain = Array(top.ancestors.filter { $0 != root && (tops["f:" + $0].map { $0 < line + 1 } ?? true) }.suffix(3))
        }
        return chain.compactMap { id in cols[id].map { ($0, depthOf[id] ?? 0) } }
    }

    var footer: String {
        let sel = state.selection.count
        if sel > 1 { return "已选 \(sel) 篇" }
        return "\(state.rows.count) 篇 · 读完 \(state.rows.filter(\.finished).count)" + (state.storageLine.isEmpty ? "" : " · \(state.storageLine)")
    }

    func tool(_ title: String, _ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5).contentShape(Rectangle())
        }
        .buttonStyle(SidebarToolStyle()).help(help)
    }

    @ViewBuilder func menu(for r: PaperRow) -> some View {
        let ids = state.selection.contains(r.id) ? Array(state.selection) : [r.id]
        if ids.count > 1 { Button("在标签页中打开这 \(ids.count) 篇") { state.openMany(ids) } } else { Button("在新标签页中打开") { state.open(r.id) } }
        Button("重新推荐类别") { state.reorganize(ids) }
        Button("重新识别来源和等级") { state.engine.identifyVenues(ids, force: true) }
        Menu("重要程度") {
            ForEach((1...5).reversed(), id: \.self) { i in Button(String(repeating: "●", count: i) + String(repeating: "○", count: 5 - i) + "  \(i)") { state.setImportance(ids, i) } }
            Button("清除") { for id in ids { state.store.updateMeta(id) { $0.importance = nil }; state.refreshRow(id) } }
        }
        Button("打标签…（⌘T）") { state.openTags(ids) }
        Menu("移到文件夹") {
            ForEach(state.store.collectionOutline(), id: \.col.id) { item in
                let c = item.col
                let inside = ids.allSatisfy { id in state.rows.first { $0.id == id }?.meta.collections == [c.id] }
                Button((inside ? "✓ " : "　 ") + String(repeating: "　", count: item.depth) + c.name) { state.moveToCollection(ids, c.id) }
            }
            if !state.collections.isEmpty { Divider(); Button("移到未分类") { state.moveToCollection(ids, nil) } }
            Button("新建文件夹并移进去…") { if let n = askName("新建文件夹", "") { state.newCollection(n); if let c = state.collections.last { state.moveToCollection(ids, c.id) } } }
        }
        Divider()
        let many = ids.count > 1 ? "（\(ids.count) 篇）" : ""
        Button("获取全文\(many)") { state.engine.runBatch(ids.filter { !state.store.hasText($0) }, fetchOnly: true); state.syncBusy() }
        TranslationMenu(ids: ids)
        Divider()
        Button(r.meta.starred == true ? "取消星标" : "加星标") { ids.forEach(state.toggleStar) }
        Button("导出 Markdown\(many)") { state.export(ids) }
        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([state.store.paperDir(r.id)]) }
        Divider()
        Button("归档 PDF 到云端\(many)") { pdf(ids, "archive") }
        Button("释放本地 PDF\(many)") { pdf(ids, "release") }
        Button("取回 PDF\(many)") { pdf(ids, "restore") }
        Divider()
        Button("删除\(many)…", role: .destructive) { confirmDelete(ids) }
    }

    func pdf(_ ids: [String], _ op: String) {
        Task {
            var ok = 0, errs: [String] = []
            for id in ids {
                do {
                    switch op {
                    case "archive": if state.store.hasPDF(id) { try await state.engine.archivePDF(id); ok += 1 }
                    case "release": if state.store.hasPDF(id) { try state.engine.releasePDF(id); ok += 1 }
                    default: if !state.store.hasPDF(id) { try await state.engine.ensurePDF(id); ok += 1 }
                    }
                } catch { errs.append(error.localizedDescription) }
            }
            state.reloadRows()
            state.reloadDetail()
            await state.refreshStorage(enforce: false)
            let name = ["archive": "归档", "release": "释放", "restore": "取回"][op] ?? op
            state.show(errs.isEmpty ? "已\(name) \(ok) 个 PDF" : "\(name)了 \(ok) 个，\(errs.count) 个失败：\(errs[0])")
        }
    }

    func confirmDelete(_ ids: [String]) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = ids.count == 1 ? "删除这篇论文？" : "删除 \(ids.count) 篇论文？"
        a.informativeText = state.engine.archiveBackend() == nil
            ? "论文的 PDF、分析、笔记、批注和问答记录都会被删除，不能恢复。"
            : "本地和云端的副本会一起删除：PDF、分析、笔记、批注和问答记录，不能恢复。"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn { state.delete(ids) }
    }
}

/// 重要程度：五个小圆点。悬停时出现，点第几个就是几分，再点同一个清除
struct ImportanceDots: View {
    var level: Int
    var editable: Bool
    var size: CGFloat = 8
    var onSet: (Int) -> Void = { _ in }
    static func color(_ l: Int) -> Color { [Color.gray, .gray, .teal, .blue, .orange, .red][min(max(l, 0), 5)] }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(1...5, id: \.self) { i in
                Circle()
                    .fill(i <= level ? Self.color(level) : Color.secondary.opacity(editable ? 0.25 : 0))
                    .frame(width: size, height: size)
                    .contentShape(Rectangle().inset(by: -3))
                    .onTapGesture { if editable { onSet(i) } }
                    .help(editable ? "重要程度 \(i)" : "")
            }
        }
    }
}

struct RowView: View {
    @EnvironmentObject var state: AppState
    var row: PaperRow
    @State private var hover = false

    var color: Color {
        switch row.state {
        case "cloud": return .blue
        case "run": return .orange
        case "finished": return .purple
        case "done": return .green
        case "partial": return .yellow
        case "ready": return .blue
        default: return .gray.opacity(0.5)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.meta.title).font(.callout).lineLimit(2)
                Spacer(minLength: 0)
                // 有分数时一直显示；没有分数时悬停才出现，点一下就打分
                if hover || (row.meta.importance ?? 0) > 0 {
                    let ids = state.selection.contains(row.id) && state.selection.count > 1 ? Array(state.selection) : [row.id]
                    ImportanceDots(level: row.meta.importance ?? 0, editable: hover, size: 7) { state.setImportance(ids, $0) }
                }
            }
            if !row.summary.isEmpty { Text(row.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(row.busy && !row.activity.isEmpty ? row.activity : (PaperRow.stateText[row.state] ?? "")).font(.caption2).foregroundStyle(row.busy ? Color.orange : Color.secondary).lineLimit(1)
                if !row.meta.score.isEmpty { Text(row.meta.score).font(.caption2).foregroundStyle(.secondary) }
                if row.hasTranslated { Text("译").font(.system(size: 9, weight: .semibold)).padding(.horizontal, 3).foregroundStyle(.green).background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 3)).help("有译文 PDF") }
                if row.meta.starred == true { Image(systemName: "star.fill").font(.system(size: 8)).foregroundStyle(.yellow) }
                if row.hasText, row.pdfState == "archived" || row.pdfState == "released" { Image(systemName: "icloud").font(.system(size: 9)).foregroundStyle(.secondary).help("PDF 不在本地，需要时自动取回") }
                ForEach(row.meta.tags.prefix(2), id: \.self) { Text($0).font(.caption2).padding(.horizontal, 4).background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 3)) }
            }
            VenueLine(meta: row.meta)
            if let sg = row.meta.suggest {
                // AI 整理的建议：接受就移过去（没有这个文件夹就新建），忽略后不再建议
                HStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.system(size: 9)).foregroundStyle(.purple)
                    Text("建议放进「\(sg.folder)」" + (sg.isNew ? "（新建）" : "")).font(.caption2).foregroundStyle(.purple).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("接受") { state.acceptSuggestion([row.id]) }.controlSize(.mini)
                    Button { state.ignoreSuggestion(row.id) } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).controlSize(.mini).help("忽略这条建议")
                }.help(sg.reason)
            }
        }
        .padding(.vertical, 2)
        .onHover { hover = $0 }
        .help(row.summary.isEmpty ? row.meta.title : "\(row.meta.title)\n\n\(row.summary.prefix(200))")
    }
}

struct SidebarToolStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.callout)
            .background(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.0001), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.primary)
    }
}

/// 弹出一个输入框，返回输入的名字
@MainActor func askName(_ title: String, _ initial: String) -> String? {
    let a = NSAlert()
    a.messageText = title
    let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    f.stringValue = initial
    a.accessoryView = f
    a.addButton(withTitle: "好")
    a.addButton(withTitle: "取消")
    a.window.initialFirstResponder = f
    guard a.runModal() == .alertFirstButtonReturn else { return nil }
    let s = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? nil : s
}

/// 左侧的文件夹（像 Zotero 的分类）：点击筛选，把论文拖进来归类，右键改名或删除
struct CollectionsList: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text("文件夹").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                let pending = state.rows.filter { $0.meta.suggest != nil }.map(\.id)
                if !pending.isEmpty { Button("全部接受 \(pending.count)") { state.acceptSuggestion(pending) }.controlSize(.mini).help("接受所有文件夹建议") }
                Button { state.organize() } label: { Image(systemName: "sparkles") }.buttonStyle(.borderless)
                    .help("AI 整理：按内容给每篇论文建议文件夹，由你决定是否接受")
                Button { if let n = askName("新建文件夹", "") { state.newCollection(n) } } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.borderless).help("新建文件夹")
            }.padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
            FolderRow(id: "", name: "全部论文", icon: "books.vertical")
            FolderRow(id: "_recent", name: "在读", icon: "book")
            FolderRow(id: "_none", name: "未分类", icon: "tray")
            ForEach(state.renames) { r in
                HStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.system(size: 9)).foregroundStyle(.purple)
                    Text("「\(r.from)」建议改名为「\(r.to)」").font(.caption2).foregroundStyle(.purple).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("接受") { state.acceptRename(r.id) }.controlSize(.mini)
                    Button { state.ignoreRename(r.id) } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).controlSize(.mini).help("忽略")
                }.padding(.horizontal, 12).help(r.reason)
            }
        }.padding(.bottom, 4)
    }
}

/// 左侧的一行：全部论文、在读、未分类和文件夹。最上层的文件夹和这三项图标对齐；文件夹用不同的图标表示收起、展开和空文件夹，不用小箭头
struct FolderRow: View {
    @EnvironmentObject var state: AppState
    var id: String
    var name: String
    var icon: String = "folder"
    var depth: Int = 0
    /// 是树里的文件夹（点一下展开或收起）；否则点一下切换列表范围
    var inTree = false
    var canExpand = false
    @State private var target: String?

    var expanded: Bool { state.expandedFolders.contains(id) }
    var symbol: String { !inTree ? icon : !canExpand ? "folder" : expanded ? "folder.fill.badge.minus" : "folder.fill.badge.plus" }

    var body: some View {
        let on = !inTree && state.collectionFilter == id
        let holdsCurrent = inTree && state.currentFolderTree.contains(id)
        return Button { if inTree { if canExpand { state.toggleFolder(id) } } else { state.collectionFilter = id } } label: {
            HStack(spacing: 6) {
                if depth > 0 { Spacer().frame(width: CGFloat(depth) * 16) }
                Image(systemName: symbol).symbolRenderingMode(.hierarchical).frame(width: 18).foregroundStyle(on ? Color.white : Color.accentColor)
                Text(name).lineLimit(1).fontWeight(holdsCurrent ? .semibold : .regular)
                if holdsCurrent { Circle().fill(Color.accentColor).frame(width: 5, height: 5).help("正在看的论文在这里") }
                Spacer()
                Text("\(state.count(in: id))").font(.caption2).foregroundStyle(on ? Color.white.opacity(0.8) : Color.secondary)
            }
            .font(.callout).padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(on ? Color.white : Color.primary)
            .background(on ? AnyShapeStyle(Color.accentColor) : target == id ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(Color.clear), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.horizontal, inTree ? 0 : 12)
        .help(inTree ? (canExpand ? (expanded ? "点一下收起" : "点一下展开") : "空文件夹") + "；右键可以只看这个文件夹" : name)
        .dropDestination(for: String.self) { items, _ in
            let ids = items.flatMap { $0.split(separator: "\n").map(String.init) }
            // 拖过来的是文件夹：放到这个文件夹下面（拖到"全部论文"是挪到最上层）
            if let f = ids.first, f.hasPrefix("folder:") {
                guard id != "_none", id != "_recent" else { return false }
                state.moveCollection(String(f.dropFirst(7)), under: id.isEmpty ? nil : id)
                return true
            }
            guard !ids.isEmpty, id != "", id != "_recent" else { return false }
            // 拖动就是移动：论文只留在拖到的这个文件夹里
            state.moveToCollection(ids, id == "_none" ? nil : id)
            return true
        } isTargeted: { target = $0 ? id : (target == id ? nil : target) }
        .modifier(FolderDrag(id: id))
        .contextMenu {
            if !id.isEmpty, !id.hasPrefix("_") {
                Button("只看这个文件夹") { state.collectionFilter = id }
                Divider()
                Button("新建子文件夹…") { if let n = askName("在「\(name)」下新建文件夹", "") { state.newCollection(n, under: id) } }
                Button("重命名…") { if let n = askName("重命名文件夹", name) { state.renameCollection(id, n) } }
                Menu("移到…") {
                    Button("最上层") { state.moveCollection(id, under: nil) }
                    let banned = state.store.collectionTree(id)
                    ForEach(state.store.collectionOutline().filter { !banned.contains($0.col.id) }, id: \.col.id) { item in
                        Button(String(repeating: "　", count: item.depth) + item.col.name) { state.moveCollection(id, under: item.col.id) }
                    }
                }
                Button("删除文件夹（论文和子文件夹归到上一级）", role: .destructive) { state.deleteCollection(id) }
            }
        }
    }
}

/// 右键菜单里的"译文"：翻译、换成别的译文、删除译文、清空翻译笔记，可以多选一起处理
struct TranslationMenu: View {
    @EnvironmentObject var state: AppState
    var ids: [String]

    var body: some View {
        let fm = FileManager.default
        let withTr = ids.filter { fm.fileExists(atPath: state.store.translatedPDFURL($0).path) }
        let withNotes = ids.filter { !state.store.translations($0).isEmpty }
        let canTranslate = ids.filter { state.store.hasPDF($0) && !withTr.contains($0) }
        Menu("译文") {
            if !canTranslate.isEmpty {
                Button("翻译全文" + (canTranslate.count > 1 ? "（\(canTranslate.count) 篇）" : "")) {
                    guard state.needModel() else { return }
                    canTranslate.forEach { state.engine.translatePDF($0) }; state.syncBusy()
                }
            }
            if ids.count == 1, !withTr.isEmpty { Button("重新翻译全文") { if state.needModel() { state.engine.translatePDF(ids[0]); state.syncBusy() } } }
            if ids.count == 1, state.store.hasPDF(ids[0]) {
                Button(withTr.isEmpty ? "选择译文 PDF…" : "换成另一份译文 PDF…") { pickTranslation(ids[0]) }
            }
            if !withTr.isEmpty || !withNotes.isEmpty { Divider() }
            if !withTr.isEmpty {
                Button("删除译文 PDF" + (withTr.count > 1 ? "（\(withTr.count) 篇）" : "") + "…", role: .destructive) { confirm(withTr, notes: false) }
            }
            if !withNotes.isEmpty {
                Button("清空翻译笔记" + (withNotes.count > 1 ? "（\(withNotes.count) 篇）" : "") + "…", role: .destructive) { confirm(withNotes, notes: true) }
            }
        }
        .disabled(canTranslate.isEmpty && withTr.isEmpty && withNotes.isEmpty && !(ids.count == 1 && state.store.hasPDF(ids[0])))
    }

    func pickTranslation(_ pid: String) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.pdf]
        p.message = "选择这篇论文的译文 PDF（例如外部翻译软件导出的）"
        guard p.runModal() == .OK, let url = p.url else { return }
        do { try state.engine.setTranslatedPDF(pid, from: url); state.refreshRow(pid); state.show("已设为译文") } catch { state.show("没有设置成功：\(error.localizedDescription)") }
    }

    func confirm(_ list: [String], notes: Bool) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = notes ? "清空\(list.count > 1 ? "这 \(list.count) 篇" : "这篇")论文的翻译笔记？" : "删除\(list.count > 1 ? "这 \(list.count) 篇" : "这篇")论文的译文 PDF？"
        a.informativeText = notes ? "选中文字翻译时记下的译文会被删除。原文、批注和笔记不受影响。" : "译文上的批注会一起删除。原文、原文上的批注、分析和笔记都不受影响；之后可以重新翻译或拖入新的译文。"
        a.addButton(withTitle: notes ? "清空" : "删除")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        for id in list { if notes { state.engine.clearTranslationNotes(id) } else { state.engine.removeTranslatedPDF(id) }; state.refreshRow(id) }
        if state.currentID.map(list.contains) == true { state.reloadDetail() }
    }
}

struct FolderTops: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) { value.merge(nextValue()) { $1 } }
}

/// 文件夹可以拖到另一个文件夹上，变成它的子文件夹
struct FolderDrag: ViewModifier {
    var id: String
    func body(content: Content) -> some View {
        if id.isEmpty || id.hasPrefix("_") { content } else { content.draggable("folder:" + id) }
    }
}

/// 快速打标签：输入回车就加上；下面列出已有标签，点一下给选中的论文加上或去掉
struct TagsSheet: View {
    @EnvironmentObject var state: AppState
    @State private var input = ""
    @FocusState private var focused: Bool

    var ids: [String] { state.tagTargets }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ids.count == 1 ? "打标签：\(state.rows.first { $0.id == ids[0] }?.meta.title.prefix(40) ?? "")" : "给 \(ids.count) 篇论文打标签").font(.headline).lineLimit(1)
            TextField("输入标签，回车添加（可以用逗号一次加几个）", text: $input).textFieldStyle(.roundedBorder).focused($focused)
                .onSubmit {
                    for t in input.split(whereSeparator: { ",，;；".contains($0) }) { state.setTag(ids, String(t), on: true) }
                    input = ""
                }
            let all = state.allTags.filter { input.isEmpty || $0.localizedCaseInsensitiveContains(input) }
            if all.isEmpty {
                Text("还没有标签").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    FlowTags(tags: all) { t in
                        let n = ids.filter { id in state.rows.first { $0.id == id }?.meta.tags.contains(t) == true }.count
                        Button { state.setTag(ids, t, on: n < ids.count) } label: {
                            Text((n == ids.count ? "✓ " : n > 0 ? "– " : "") + t).font(.callout).padding(.horizontal, 8).padding(.vertical, 3)
                                .background(n == ids.count ? AnyShapeStyle(Color.accentColor.opacity(0.85)) : AnyShapeStyle(Color.primary.opacity(0.07)), in: Capsule())
                                .foregroundStyle(n == ids.count ? Color.white : Color.primary)
                        }.buttonStyle(.plain)
                    }
                }.frame(maxHeight: 220)
            }
            HStack { Text("点标签可以加上或去掉；✓ 表示都有，– 表示部分有").font(.caption).foregroundStyle(.secondary); Spacer(); Button("完成") { state.sheet = nil }.keyboardShortcut(.defaultAction) }
        }
        .padding(18).frame(minWidth: 400, idealWidth: 460, maxWidth: .infinity)
        .onAppear { focused = true }
    }
}

/// 自动换行排列的标签
struct FlowTags<Content: View>: View {
    var tags: [String]
    @ViewBuilder var content: (String) -> Content
    var body: some View {
        FlowLayout(spacing: 6) { ForEach(tags, id: \.self) { content($0) } }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > w, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
        return CGSize(width: w, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}


/// 来源一行：简称和年份，后面是等级和收录的小标签；悬停看全称和说明
struct VenueLine: View {
    var meta: PaperMeta

    static func color(_ b: String) -> Color {
        let u = b.uppercased()
        if u.contains("CCF-A") || u.contains("Q1") || u.contains("1区") || u.contains("顶级") || u.contains("A*") || u.contains("TOP") || u.hasPrefix("UTD") || u.contains("FT50") { return .red }
        if u.contains("CCF-B") || u.contains("Q2") || u.contains("2区") || u == "CSSCI" || u.contains("权威") || u.contains("CSRANKINGS") { return .orange }
        if u.contains("CCF-C") || u.contains("Q3") || u.contains("3区") || u.contains("扩") || u.contains("核心") { return .blue }
        if u.contains("预印本") { return .gray }
        return .teal
    }

    var body: some View {
        if let v = meta.venueInfo, !v.short.isEmpty {
            // 两行：第一行是发表或公开的来源和年份，完整显示；第二行是等级标签，放不下就换行，不会挡住来源
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: v.kind.contains("会议") ? "person.3" : v.kind.contains("预印") ? "doc.badge.clock" : "books.vertical").font(.system(size: 8)).foregroundStyle(.secondary)
                    Text(v.short + (v.year.isEmpty ? "" : " " + v.year)).font(.caption2.weight(.medium)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if !v.badges.isEmpty {
                    FlowLayout(spacing: 3) {
                        ForEach(v.badges.prefix(6), id: \.self) { b in
                            Text(b).font(.system(size: 9, weight: .semibold)).lineLimit(1).fixedSize().padding(.horizontal, 4).padding(.vertical, 1)
                                .foregroundStyle(Self.color(b)).background(Self.color(b).opacity(0.13), in: RoundedRectangle(cornerRadius: 3))
                        }
                    }
                }
            }
            .help([v.name, v.kind, v.badges.joined(separator: " · "), v.note, v.checked.isEmpty ? "" : "\(v.checked) \(v.online ? "联网核实" : "模型识别，未联网核实")"].filter { !$0.isEmpty }.joined(separator: "\n"))
        } else if !meta.venue.isEmpty {
            Text(meta.venue).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
        }
    }
}
