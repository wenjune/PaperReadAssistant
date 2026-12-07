import AppKit
import PaperCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var state: AppState

    @State private var tab = ProcessInfo.processInfo.environment["PAPER_SETTINGS_TAB"] ?? "model"

    var body: some View {
        TabView(selection: $tab) {
            ModelSettings().tabItem { Label("模型", systemImage: "cpu") }.tag("model")
            ReadingSettings().tabItem { Label("阅读", systemImage: "book") }.tag("reading")
            PersonalSettings().tabItem { Label("个性化", systemImage: "person.crop.circle") }.tag("personal")
            PromptSettings().tabItem { Label("提示词", systemImage: "text.quote") }.tag("prompts")
            StorageSettings().tabItem { Label("存储", systemImage: "externaldrive") }.tag("storage")
            GeneralSettings().tabItem { Label("通用", systemImage: "gearshape") }.tag("general")
        }
        .frame(minWidth: 680, idealWidth: 760, maxWidth: .infinity, minHeight: 480, idealHeight: 620, maxHeight: .infinity)
    }
}

// MARK: - 模型

struct ModelSettings: View {
    @EnvironmentObject var state: AppState
    @State private var preset = Presets.all[0].id
    @State private var models: [String: [String]] = [:]
    @State private var keys: [String: String] = [:]
    @State private var keysLoaded = false
    @State private var status: [String: String] = [:]
    @State private var quickKey = ""
    @State private var quickPreset = Presets.all[0].id
    @State private var quickStatus = ""
    @State private var quickBusy = false
    @State private var advanced = false

    static let roles: [(String, String, String)] = [
        ("strong", "论文阅读", "论文阅读、笔记、关联里的对话，图表讲解，论文档案，阅读记忆。把最好的模型放在这里"),
        ("util", "杂活", "翻译、找论文和筛选、AI 分类、识别来源、整理关联、找全文、追问建议、压缩长对话等。选一个又快又便宜的；不填就用论文阅读模型的最低思考强度"),
        ("backup", "备用", "上面的模型额度用尽或被限流时自动切过来，额度恢复后自动切回。不填则不启用"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("快速配置").font(.headline)
                Text("粘贴 API Key 就行：会自动识别服务商、选好模型、确认它支持的思考强度和图像输入，并测试连接。").font(.caption).foregroundStyle(.secondary)
                HStack {
                    SecureField("API Key", text: $quickKey).textFieldStyle(.roundedBorder)
                        .onChange(of: quickKey) { _, k in if let id = Presets.detect(key: k) { quickPreset = id } }
                    Picker("", selection: $quickPreset) { ForEach(Presets.all.filter { !$0.baseURL.isEmpty }) { Text($0.name).tag($0.id) } }.labelsHidden().frame(width: 220)
                    Button(quickBusy ? "连接中…" : "连接") {
                        quickBusy = true
                        Task { quickStatus = await state.quickSetup(key: quickKey, presetID: quickPreset); quickBusy = false; if quickStatus.hasPrefix("连接成功") { quickKey = ""; keysLoaded = false; loadKeys() } }
                    }.disabled(quickBusy || (quickKey.isEmpty && quickPreset != "ollama")).keyboardShortcut(.defaultAction)
                }
                if !quickStatus.isEmpty { Text(quickStatus).font(.callout).foregroundStyle(quickStatus.hasPrefix("连接成功") ? .green : .red) }

                Divider().padding(.vertical, 4)
                Text("模型").font(.headline)
                Text("论文阅读用最好的模型；杂活可以配一个更快、更便宜的。备用模型在额度用尽时自动顶上。最大输出按模型的上限自动设置。").font(.caption).foregroundStyle(.secondary)
                ForEach(Self.roles, id: \.0) { id, name, hint in roleRow(id, name, hint) }
                if !state.config.visionNote.isEmpty { Text(state.config.visionNote).font(.caption).foregroundStyle(.secondary) }

                DisclosureGroup("服务商与 Key（\(state.config.providers.count)）", isExpanded: $advanced) {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach($state.config.providers) { $p in providerCard($p) }
                        HStack {
                            Picker("", selection: $preset) { ForEach(Presets.all) { Text($0.name).tag($0.id) } }.labelsHidden().frame(width: 260)
                            Button("添加服务商") { add() }
                        }
                    }.padding(.top, 8)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
        .onAppear(perform: loadKeys)
    }

    func loadKeys() {
        guard !keysLoaded else { return }
        keysLoaded = true
        for p in state.config.providers { keys[p.id] = state.secrets.key(for: p.id) }
    }

    func add() {
        guard let ps = Presets.preset(preset) else { return }
        let p = Provider(name: ps.name, kind: ps.kind, baseURL: ps.baseURL, preset: ps.id)
        state.config.providers.append(p)
        if !ps.models.isEmpty { models[p.id] = ps.models }
        if (state.config.roles["strong"]?.provider ?? "").isEmpty {
            state.config.roles["strong"]?.provider = p.id
            if let m = ps.models.first { state.config.roles["strong"]?.model = m }
        }
    }

    func providerCard(_ p: Binding<Provider>) -> some View {
        let id = p.wrappedValue.id
        let ps = Presets.preset(p.wrappedValue.preset)
        return GroupBox {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    TextField("名称", text: p.name).frame(width: 200)
                    Picker("", selection: Binding(get: { p.wrappedValue.kind }, set: { k in
                        p.wrappedValue.baseURL = Presets.swapProtocol(p.wrappedValue.baseURL, to: k)
                        p.wrappedValue.kind = k
                    })) {
                        Text("OpenAI 兼容").tag("openai")
                        Text("Anthropic 兼容").tag("anthropic")
                    }.labelsHidden().frame(width: 150)
                    Spacer()
                    Button("获取模型列表") { Task { await fetchModels(p.wrappedValue) } }
                    Button("删除", role: .destructive) { remove(id) }
                }
                TextField("接口地址", text: p.baseURL, prompt: Text("https://…/v1"))
                SecureField("API Key", text: Binding(get: { keys[id] ?? "" }, set: { keys[id] = $0; state.secrets.setKey($0, for: id) }), prompt: Text("本地模型可以留空"))
                if let h = ps?.hint, !h.isEmpty { Text(h).font(.caption).foregroundStyle(.secondary) }
                if p.wrappedValue.isMiniMax {
                    HStack {
                        Button("查询订阅额度") { Task { let q = await state.engine.refreshQuota(id); status[id] = q?.summary ?? "查询失败：请检查 Key 和地址" } }
                        if FileManager.default.fileExists(atPath: Self.quotaToolConfig.path), (keys[id] ?? "").isEmpty {
                            Button("从 MiniMaxQuota 导入 Key") { importQuotaKey(id) }
                        }
                    }
                }
                if let s = status[id] { Text(s).font(.caption).foregroundStyle(s.contains("失败") ? .red : .green) }
            }.textFieldStyle(.roundedBorder).padding(4)
        }
    }

    static var quotaToolConfig: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MiniMaxQuota/config.json")
    }

    /// 你的另一个小工具 MiniMaxQuota 里已经存了订阅 Key，点按钮时才读取
    func importQuotaKey(_ id: String) {
        guard let d = try? Data(contentsOf: Self.quotaToolConfig), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let k = j["apiKey"] as? String, !k.isEmpty else { status[id] = "导入失败：MiniMaxQuota 里没有 Key"; return }
        keys[id] = k
        state.secrets.setKey(k, for: id)
        status[id] = "已导入 Key"
    }

    func remove(_ id: String) {
        state.config.providers.removeAll { $0.id == id }
        for k in state.config.roles.keys where state.config.roles[k]?.provider == id { state.config.roles[k]?.provider = "" }
        state.secrets.setKey("", for: id)
    }

    func fetchModels(_ p: Provider) async {
        do {
            let info = try await state.engine.client.modelInfo(p, apiKey: keys[p.id] ?? "")
            let list = info.names
            state.storeCaps(p.id, info.caps)
            models[p.id] = list
            status[p.id] = "获取到 \(list.count) 个模型，可以在下面的模型输入框里选择"
        } catch { status[p.id] = "获取失败：\(error.localizedDescription)" }
    }

    func roleRow(_ id: String, _ name: String, _ hint: String) -> some View {
        let rc = Binding<RoleConfig>(get: { state.config.roles[id] ?? RoleConfig(maxTokens: 8000) }, set: { state.config.roles[id] = $0 })
        let known = models[rc.wrappedValue.provider] ?? Presets.preset(state.config.provider(rc.wrappedValue.provider)?.preset)?.models ?? []
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(name).font(.headline)
                    Text(hint).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    CapsBadges(rc: rc.wrappedValue)
                }
                HStack(spacing: 8) {
                    Picker("", selection: rc.provider) {
                        Text(id == "strong" ? "选择服务商" : id == "backup" ? "不启用" : "同论文阅读").tag("")
                        ForEach(state.config.providers) { Text($0.name).tag($0.id) }
                    }.labelsHidden().frame(minWidth: 130, maxWidth: 190)
                    HStack(spacing: 2) {
                        TextField("模型名称", text: rc.model).textFieldStyle(.roundedBorder)
                        if !known.isEmpty {
                            Menu("") { ForEach(known, id: \.self) { m in Button(m) { rc.wrappedValue.model = m } } }.menuStyle(.borderlessButton).frame(width: 18)
                        }
                    }.frame(minWidth: 150)
                    Text("思考").font(.caption).foregroundStyle(.secondary)
                    EffortPicker(rc: rc)
                    Button("测试") { Task { await test(id) } }
                }
                if let st = status["role:\(id)"] { Text(st).font(.caption).foregroundStyle(st.hasPrefix("连接成功") ? .green : st.hasPrefix("测试中") ? .secondary : .red).lineLimit(2) }
            }.padding(4)
        }
    }

    func test(_ id: String) async {
        let rc = state.config.role(id)
        guard let p = state.config.provider(rc.provider), !rc.model.isEmpty else { status["role:\(id)"] = "请先选择服务商并填写模型名称"; return }
        status["role:\(id)"] = "测试中…"
        let t0 = Date()
        do {
            var req = LLMRequest(provider: p, apiKey: keys[p.id] ?? state.secrets.key(for: p.id), model: rc.model,
                                 messages: [LLMMessage(role: "user", text: "请只回复：连接成功")], temperature: nil, maxTokens: 1024, effort: state.config.effectiveEffort(rc))
            req.maxRetries = 0
            let r = try await state.engine.client.stream(req)
            status["role:\(id)"] = String(format: "连接成功（%.1f 秒）：%@", Date().timeIntervalSince(t0), String((r.text.isEmpty ? r.thinking : r.text).prefix(30)))
        } catch { status["role:\(id)"] = "失败：\(error.localizedDescription)" }
    }
}

// MARK: - 带读

struct ReadingSettings: View {
    @EnvironmentObject var state: AppState
    @State private var asks = ""

    var body: some View {
        Form {
            Section("论文阅读") {
                Toggle("每次回答后让 AI 想几个可以接着问的问题", isOn: $state.config.followUps)
                Text("追问建议显示在最新一条回答下面，点一下放进输入框，可以改了再发。用杂活的模型，每次回答多一次便宜的调用。").font(.caption).foregroundStyle(.secondary)
                Toggle("导入纯图片的 PDF（扫描件）时自动加文字层", isOn: $state.config.autoTextLayer)
                Stepper("左侧「在读」显示最近打开过的 \(state.config.recentCount) 篇", value: $state.config.recentCount, in: 1...50)
            }
            Section("开场问题（每行一项）") {
                TextEditor(text: $asks).frame(height: 90).font(.system(size: 12))
                    .onChange(of: asks) { _, t in state.config.quickAsks = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
                Text("新对话还没有内容时显示，点一下放进输入框。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { asks = state.config.quickAsks.joined(separator: "\n") }
    }
}

// MARK: - 提示词

struct PromptSettings: View {
    @EnvironmentObject var state: AppState
    // 界面自检时可以用环境变量指定选中哪一项、是否展开修改区
    @State private var sel = ProcessInfo.processInfo.environment["PAPER_PROMPT_SEL"] ?? "guide"
    /// 每一项正在编辑、还没保存的内容（切换到别的项不会丢）
    @State private var drafts: [String: String] = [:]
    /// 阅读边界正在编辑、还没保存的内容
    @State private var ruleYes: String?
    @State private var ruleNo: String?
    /// 阅读记忆正在编辑、还没保存的内容
    @State private var memoryDraft: String?
    /// 看默认提示词（只读）还是当前提示词（可改）
    @State private var showDefault = false
    @State private var version = 0

    var pl: PromptLibrary { state.engine.prompts }
    var items: [PromptItem] { _ = version; return pl.editableItems() }
    /// 系统提示词的排列顺序：先是阅读相关的，再是检索、整理、翻译
    static let order = ["_system.md", "_persona.md", "_ask.md", "_ask_notes.md", "_ask_links.md", "_digest.md", "_figure.md", "_followup.md", "_compact.md", "_guide.md", "_annot.md",
                        "_find_plan.md", "_find_more.md", "_find_report.md", "_screen.md", "_venue.md", "_links.md", "_organize.md", "_fulltext.md", "_attach.md", "_profile.md",
                        "_translate.md", "_translate_page.md", "_translate_terms.md"]
    static let names = ["_system.md": "总原则", "_persona.md": "阅读身份", "_ask.md": "论文阅读对话", "_ask_notes.md": "阅读笔记对话", "_ask_links.md": "知识关联对话",
                        "_digest.md": "论文概要与档案", "_figure.md": "图表讲解", "_followup.md": "追问建议与论文日志", "_compact.md": "对话压缩", "_guide.md": "阅读偏好更新", "_annot.md": "批注总结",
                        "_find_plan.md": "论文检索：检索式拟定", "_find_more.md": "论文检索：补充检索", "_find_report.md": "论文检索：检索报告", "_screen.md": "相关度评分", "_venue.md": "来源与等级识别",
                        "_links.md": "知识关联提取", "_organize.md": "文献分类", "_fulltext.md": "全文获取", "_attach.md": "PDF 识别", "_profile.md": "研究画像总结",
                        "_translate.md": "选段翻译", "_translate_page.md": "全文翻译", "_translate_terms.md": "术语表翻译"]

    var body: some View {
        SplitBox(vertical: false, key: "prompts", fraction: 0.28, minFirst: 180, minSecond: 480) {
            List(selection: Binding(get: { sel }, set: { if let v = $0, v != sel, confirmLeave() { sel = v } })) {
                Section("阅读记忆") {
                    HStack(spacing: 4) {
                        Text("阅读偏好").lineLimit(1)
                        Spacer()
                        if memoryDirty { Circle().fill(Color.accentColor).frame(width: 6, height: 6).help("有没保存的修改") }
                        else if state.config.readingMemory.isEmpty { Text("空").font(.caption2).foregroundStyle(.secondary) }
                    }.tag("guide")
                }
                Section("阅读边界") {
                    HStack(spacing: 4) {
                        Text("写作规范").lineLimit(1)
                        Spacer()
                        if rulesDirty { Circle().fill(Color.accentColor).frame(width: 6, height: 6).help("有没保存的修改") }
                        if pl.rulesEdited { Text("已修改").font(.caption2).foregroundStyle(.orange) }
                    }.tag("rules")
                }
                Section("系统提示词（只读）") {
                    ForEach(pl.systemFiles().sorted { (Self.order.firstIndex(of: $0) ?? 99, $0) < (Self.order.firstIndex(of: $1) ?? 99, $1) }, id: \.self) { f in Text(Self.names[f] ?? f).lineLimit(1).foregroundStyle(.secondary).tag("sys:" + f) }
                }
            }
        } second: {
            detail.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .id(version)
        // 关掉设置窗口或切到别的设置页时：有没保存的修改也问一下
        .onDisappear { if memoryDirty || rulesDirty { _ = confirmLeave(allowCancel: false) } }
    }

    var memoryDirty: Bool { memoryDraft.map { $0 != state.config.readingMemory } ?? false }

    func saveMemory() {
        if let d = memoryDraft { state.config.readingMemory = d.trimmingCharacters(in: .whitespacesAndNewlines) }
        memoryDraft = nil
    }

    func saveRulesNow() {
        pl.saveRules(yes: PromptLibrary.lines(ruleYes ?? ""), no: PromptLibrary.lines(ruleNo ?? ""))
        ruleYes = nil; ruleNo = nil; version += 1
    }

    /// 离开当前这一项前：有没保存的修改就问是否保存。返回 false 表示留在这里
    func confirmLeave(allowCancel: Bool = true) -> Bool {
        let name = sel == "guide" ? "阅读记忆" : sel == "rules" ? "阅读边界" : ""
        let dirty = sel == "guide" ? memoryDirty : sel == "rules" ? rulesDirty : false
        guard dirty else { return true }
        let a = NSAlert()
        a.messageText = "保存对「\(name)」的修改？"
        a.informativeText = "不保存的话，这次的修改会丢掉。"
        a.addButton(withTitle: "保存")
        a.addButton(withTitle: "不保存")
        if allowCancel { a.addButton(withTitle: "取消") }
        switch a.runModal() {
        case .alertFirstButtonReturn: if sel == "guide" { saveMemory() } else { saveRulesNow() }; return true
        case .alertSecondButtonReturn: if sel == "guide" { memoryDraft = nil } else { ruleYes = nil; ruleNo = nil }; return true
        default: return false
        }
    }

    func current(_ id: String) -> Binding<String> {
        Binding(get: { drafts[id] ?? pl.currentText(id) }, set: { v in drafts[id] = v == pl.currentText(id) ? nil : v })
    }

    func dirty(_ id: String) -> Bool { drafts[id] != nil }

    var rulesDirty: Bool {
        guard let y = ruleYes, let n = ruleNo else { return false }
        let r = pl.rules()
        return PromptLibrary.lines(y) != r.yes || PromptLibrary.lines(n) != r.no
    }

    /// 阅读边界：两个文本框，每行一条
    var rulesDetail: some View {
        let r = pl.rules()
        return VStack(alignment: .leading, spacing: 10) {
            Text("阅读边界").font(.headline)
            Text("告诉 AI 回答时要怎么写、不要怎么写，对论文阅读、笔记、关联的对话都生效。点「保存」后生效，下一次提问就按新的来。每行一条，可以改、删默认的，也可以加自己的；你写的内容更新 App 后会保留，以后新增的默认条目会补在后面。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("要这样写").font(.callout.weight(.semibold))
            TextEditor(text: Binding(get: { ruleYes ?? r.yes.joined(separator: "\n") }, set: { ruleYes = $0; if ruleNo == nil { ruleNo = r.no.joined(separator: "\n") } }))
                .font(.system(size: 13)).frame(minHeight: 120, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.green.opacity(0.35)))
            Text("不要这样写").font(.callout.weight(.semibold))
            TextEditor(text: Binding(get: { ruleNo ?? r.no.joined(separator: "\n") }, set: { ruleNo = $0; if ruleYes == nil { ruleYes = r.yes.joined(separator: "\n") } }))
                .font(.system(size: 13)).frame(minHeight: 120, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.red.opacity(0.3)))
            Divider()
            HStack {
                Button("恢复默认…") {
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "放弃对阅读边界的修改，恢复默认条目？"
                    a.informativeText = "你自己加的和改过的条目都会丢掉，恢复后不能撤销。其他提示词不受影响。"
                    a.addButton(withTitle: "恢复默认")
                    a.addButton(withTitle: "取消")
                    guard a.runModal() == .alertFirstButtonReturn else { return }
                    pl.resetRules(); ruleYes = nil; ruleNo = nil; version += 1
                }.disabled(!pl.rulesEdited && !rulesDirty)
                if rulesDirty { Button("撤销未保存的修改") { ruleYes = nil; ruleNo = nil } }
                Spacer()
                Button("保存") { saveRulesNow() }.disabled(!rulesDirty).keyboardShortcut("s")
            }
        }
    }

    /// 阅读记忆：一个文本框，AI 每天更新一次，研究者可以直接改
    var guideDetail: some View {
        let run = state.engine.runs.first { $0.kind == "guide" && $0.isActive }
        return VStack(alignment: .leading, spacing: 10) {
            Text("阅读记忆").font(.headline)
            Text("AI 根据你的使用痕迹（提问、加入笔记的内容、笔记、批注、解释过的概念）总结你读论文时的偏好，每次回答都会参考。只记较上层的习惯，不超过 6 条。你可以直接改，点「保存」后生效；AI 更新时会保留你写的内容。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: Binding(get: { memoryDraft ?? state.config.readingMemory }, set: { memoryDraft = $0 })).font(.system(size: 13)).frame(minHeight: 160, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor.opacity(memoryDirty ? 0.6 : 0.3)))
                .overlay(alignment: .topLeading) {
                    if (memoryDraft ?? state.config.readingMemory).isEmpty { Text("还没有内容。用一段时间后 AI 会自动总结，也可以点下面的「立即更新」，或者自己写。").font(.callout).foregroundStyle(.tertiary).padding(8).allowsHitTesting(false) }
                }
            Toggle("每日自动更新", isOn: $state.config.guideAuto)
            Divider()
            HStack {
                Button("立即更新") { if confirmLeave() { state.updateMemory(manual: true) } }.disabled(run != nil).help("让 AI 现在根据使用痕迹更新一次")
                if run != nil { ProgressView().controlSize(.small) }
                if !(memoryDraft ?? state.config.readingMemory).isEmpty { Button("清空") { memoryDraft = "" } }
                if memoryDirty { Button("撤销未保存的修改") { memoryDraft = nil } }
                Spacer()
                if state.config.memoryUpdated > 0 { Text("上次更新：" + Date(timeIntervalSince1970: state.config.memoryUpdated).formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                Button("保存") { saveMemory() }.disabled(!memoryDirty).keyboardShortcut("s")
            }
        }
    }

    @ViewBuilder var detail: some View {
        if sel == "guide" {
            guideDetail
        } else if sel == "rules" {
            rulesDetail
        } else if sel.hasPrefix("sys:") {
            let f = String(sel.dropFirst(4))
            VStack(alignment: .leading, spacing: 8) {
                Text(Self.names[f] ?? f).font(.headline)
                Text("系统流程提示词决定工作流程和输出格式，只读，会随 App 更新自动改进。").font(.caption).foregroundStyle(.secondary)
                promptBox(pl.raw(f)).frame(maxHeight: .infinity)
            }
        } else if let it = items.first(where: { $0.id == sel }) {
            // 一个编辑框占满剩下的空间，只有它自己滚动；操作按钮固定在底部
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(it.name).font(.headline)
                    Text(pl.isEdited(it.id) ? "已修改" : "默认").font(.caption).foregroundStyle(pl.isEdited(it.id) ? .orange : .secondary)
                    Spacer()
                    Picker("", selection: $showDefault) { Text("当前（可改）").tag(false); Text("默认（只读）").tag(true) }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                        .help("默认提示词随 App 更新自动改进；你改过的项会一直用你改的版本")
                }
                Text(it.hint).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if pl.defaultChanged(it.id) {
                    Label("这一项有新的默认提示词。你改过这一项，所以仍在用你改的版本；可以切到「默认」对照，决定是否恢复默认。", systemImage: "sparkles")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if showDefault {
                    promptBox(pl.defaultText(it.id)).frame(maxHeight: .infinity)
                } else {
                    TextEditor(text: current(it.id)).font(.system(size: 13, design: .monospaced))
                        .scrollContentBackground(.hidden).padding(4)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(drafts[it.id] == nil ? 0.2 : 0.6)))
                        .frame(maxHeight: .infinity)
                }
                if it.id.hasPrefix("m:") { Text("每个 ## 标题是一节。想加自己的要求，直接写进提示词里即可；对所有步骤都生效的要求写在「阅读边界」。").font(.caption2).foregroundStyle(.tertiary) }
                Divider()
                HStack {
                    Button("恢复默认…") { confirmReset(it) }.disabled(!pl.isEdited(it.id) && drafts[it.id] == nil).help("只恢复这一项")
                    if dirty(it.id) { Button("撤销未保存的修改") { drafts[it.id] = nil } }
                    Spacer()
                    Button("保存") { save(it.id) }.disabled(!dirty(it.id)).keyboardShortcut("s")
                }
            }
        }
    }

    func promptBox(_ text: String) -> some View {
        ScrollView { Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(6) }
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    func save(_ id: String) {
        if let t = drafts[id] { pl.saveEdit(id, t); drafts[id] = nil }
        version += 1
    }

    /// 只恢复这一项，先确认，防止误点
    func confirmReset(_ it: PromptItem) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "放弃对「\(it.name)」的修改，恢复默认提示词？"
        a.informativeText = "只影响这一项，其他项都不变。恢复后不能撤销。"
        a.addButton(withTitle: "恢复默认")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        pl.resetEdit(it.id)
        drafts[it.id] = nil
        version += 1
    }
}

// MARK: - 存储

struct StorageSettings: View {
    @EnvironmentObject var state: AppState
    @State private var davPassword = ""
    @State private var footprint: [Housekeeping.Item] = []

    func loadFootprint() async {
        let root = state.store.root
        footprint = await Task.detached(priority: .utility) { Housekeeping.report(appBundle: Bundle.main.bundleURL, libraryRoot: root) }.value
    }

    func deleteOldLibrary(_ path: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "删除旧位置的资料库副本？"
        a.informativeText = "\(path)\n\n这是资料库搬到现在的位置之前留下的副本，App 已经不再使用它。删除后不能恢复，请确认现在的资料库里内容齐全。"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.removeItem(atPath: path)
        Task { await loadFootprint() }
    }
    @State private var message = ""

    var body: some View {
        Form {
            Section("云存储") {
                Picker("存到", selection: $state.config.archive.kind) {
                    Text("不使用云存储").tag("none")
                    Text("文件夹（iCloud 云盘、同步盘、移动硬盘、NAS）").tag("folder")
                    Text("WebDAV 网盘（坚果云、Nextcloud、群晖等）").tag("webdav")
                }
                if state.config.archive.kind == "folder" {
                    HStack {
                        Text(state.config.archive.path.isEmpty ? "还没有选择" : state.config.archive.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Spacer()
                        Button("选择文件夹…") { if let u = pickFolder() { state.config.archive.path = u.path } }
                    }
                    Text("选在 iCloud 云盘里时，文件上传完成后会让系统清掉本地副本，只在云端保留。").font(.caption).foregroundStyle(.secondary)
                }
                if state.config.archive.kind == "webdav" {
                    TextField("地址", text: $state.config.archive.url, prompt: Text("https://dav.example.com/dav/papers"))
                    TextField("账号", text: $state.config.archive.user)
                    SecureField("密码或应用密码", text: $davPassword).onChange(of: davPassword) { _, p in state.secrets.setKey(p, for: Engine.webdavSecret) }
                    Button("测试连接") { Task { await testDAV() } }
                }
                if state.config.archive.kind != "none" {
                    Toggle("自动同步：论文、分析、笔记、问答都上传到云端", isOn: $state.config.cloudSync)
                    Text("内容有变化几秒后自动上传，每 15 分钟再检查一遍；云端每天另存一份论文列表的快照。本地只是缓存，换电脑时可以从云端恢复。只在一台电脑上使用，多台电脑同时改同一篇时以最后上传的为准。").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("立即同步") { Task { message = "同步中…"; let r = await state.engine.syncAll(); message = r.failed == 0 ? "已同步，上传了 \(r.uploaded) 个文件" : state.engine.syncStatus; await state.refreshStorage(enforce: false) } }
                            .disabled(!state.config.cloudSync)
                        Button("从云端恢复资料库…") { Task { do { let n = try await state.engine.restoreFromCloud(); state.reloadRows(); message = "已恢复 \(n) 篇论文的列表，打开时会从云端取回内容" } catch { message = "恢复失败：\(error.localizedDescription)" } } }
                            .help("换电脑或重装后使用：本地资料库为空时，从云端取回论文列表；论文内容打开时再下载")
                        Spacer()
                        if !state.syncLine.isEmpty { Text(state.syncLine).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            Section("本地缓存") {
                TextField("本地上限（MB，0 表示不限）", value: $state.config.pdfCapMB, format: .number.grouping(.never))
                Text(state.config.archive.kind != "none" && state.config.cloudSync
                     ? "本地资料库超过上限时，从最久没打开的论文开始，把已经上传完的整篇从本地移除（列表里仍然显示），打开时自动从云端取回，PDF 等到看原文时才下载。默认 1024 MB。"
                     : "没有使用云存储时只管理 PDF：超过上限时只释放来自 arXiv 的 PDF（随时可以重新下载）。手动导入的、做过标注的、来自其他网站的 PDF 不会被自动删除。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("打开存储管理…") { state.sheet = .storage }
            }
            Section("本地资料库位置") {
                Text(state.store.root.path).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                Text("本地缓存和基础设置（config.json）都放在这里。每篇论文一个文件夹（标题 [编号]），里面是 paper.pdf、notes.md、analysis/各模块.md、chat.json 等普通文件。API Key 和云存储密码存在本机的 ~/Library/Application Support/com.wenjune.paperreader/secrets.json（只有你的账户能读），不在这个文件夹，也不会同步到云端。").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("在访达中显示") { NSWorkspace.shared.open(state.store.root) }
                    Button("移到别的位置…") { moveLibrary() }
                    if state.store.root != Store.defaultRoot { Button("改回默认位置（不移动文件）") { UserDefaults.standard.removeObject(forKey: Store.libraryPathKey); message = "重新打开 App 后生效" } }
                }
            }
            Section("系统盘占用") {
                ForEach(footprint) { it in
                    HStack {
                        Text(it.name)
                        Spacer()
                        Text(StorageReport.size(it.bytes)).foregroundStyle(.secondary).monospacedDigit()
                        if it.name.hasPrefix("旧位置") {
                            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: it.path)]) }.controlSize(.small)
                        }
                    }.help(it.path)
                }
                HStack {
                    Text("论文、分析和 PDF 都在上面的资料库位置，不占系统盘。「清理缓存」只清网络缓存和临时文件，不会动资料库和设置；每次更新后第一次启动会先把设置、论文列表和 API Key 各备份一份（资料库的 .backups 文件夹）。").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("清理缓存") { Housekeeping.cleanCaches(tempAge: 0); Task { await loadFootprint() } }.controlSize(.small)
                }
            }
            Section("从网页版迁移") {
                Text("把之前网页版（论文带读助手文件夹里的 data 目录）的论文、分析、笔记、问答和模型配置搬过来。").font(.caption).foregroundStyle(.secondary)
                Button("选择网页版的 data 文件夹…") { migrate() }
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .onAppear { davPassword = state.config.archive.kind == "webdav" ? state.secrets.key(for: Engine.webdavSecret) : "" }
        .task { await loadFootprint() }
    }

    func pickFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        return p.runModal() == .OK ? p.url : nil
    }

    func testDAV() async {
        guard let b = state.engine.archiveBackend() as? WebDAVArchive else { message = "请先填写地址"; return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("paperreader-test.txt")
        try? "test".write(to: tmp, atomically: true, encoding: .utf8)
        do {
            try await b.put(tmp, name: ".paperreader-test.txt")
            try await b.delete(".paperreader-test.txt")
            message = "WebDAV 连接正常，可以读写"
        } catch { message = "WebDAV 测试失败：\(error.localizedDescription)" }
    }

    func moveLibrary() {
        guard state.engine.activeCount == 0 else { message = "有任务在进行，结束后再移动"; return }
        guard let dir = pickFolder() else { return }
        let dest = dir.appendingPathComponent("PaperReader 资料库")
        do {
            try Engine.copyLibrary(from: state.store.root, to: dest)
            UserDefaults.standard.set(dest.path, forKey: Store.libraryPathKey)
            message = "已复制到 \(dest.path)。重新打开 App 后使用新位置；确认无误后可以手动删除旧文件夹。"
        } catch { message = "移动失败：\(error.localizedDescription)" }
    }

    func migrate() {
        guard let dir = pickFolder() else { return }
        let rep = Migration.importWebData(from: dir, store: state.store, secrets: state.secrets)
        state.config = state.store.loadConfig()
        state.reloadRows()
        Task {
            for pid in rep.needsText {
                if let d = try? Data(contentsOf: state.store.pdfURL(pid)) { _ = try? await state.engine.ingest(pid, data: d, source: state.store.meta(pid)?.pdfURL ?? "迁移") }
            }
            state.reloadRows()
            message = "迁移完成：\(rep.papers) 篇论文，\(rep.analyses) 份分析，\(rep.providers) 个服务商"
        }
    }
}


/// 思考强度：只列出这个模型确认支持的档位
struct EffortPicker: View {
    @EnvironmentObject var state: AppState
    @Binding var rc: RoleConfig

    var body: some View {
        let caps = state.config.caps(provider: rc.provider, model: rc.model)
        let options = (caps?.canDisable == true ? [ModelCaps.off] : []) + (caps?.efforts ?? [])
        Picker("", selection: Binding(get: { caps?.normalize(rc.effort) ?? "" }, set: { rc.effort = $0.isEmpty ? nil : $0 })) {
            Text(caps?.defaultEffort.map { "默认（\($0)）" } ?? "默认").tag("")
            ForEach(options, id: \.self) { Text(caps?.label($0) ?? $0).tag($0) }
        }
        .labelsHidden().frame(width: 110)
        .disabled(options.isEmpty)
        .help(help(caps))
    }

    func help(_ caps: ModelCaps?) -> String {
        guard !rc.model.isEmpty else { return "先选择模型" }
        guard let caps else { return "无法确认 \(rc.model) 支持哪些思考强度，所以不发送这个参数，由服务商按默认处理。点服务商卡片上的「获取模型列表」可以再查一次" }
        if caps.efforts.isEmpty { return "\(rc.model) 不接受思考强度参数（来源：\(caps.source)）" }
        return "\(rc.model) 支持：" + ((caps.canDisable ? [ModelCaps.off] : []) + caps.efforts).map { caps.label($0) }.joined(separator: "、") + (caps.defaultEffort.map { "；不指定时为 \($0)" } ?? "") + "（来源：\(caps.source)）。档位越高想得越久、越慢，也越占输出额度"
    }
}


/// 模型的能力：能不能看图、思考强度的依据
struct CapsBadges: View {
    @EnvironmentObject var state: AppState
    var rc: RoleConfig

    var body: some View {
        let caps = state.config.caps(provider: rc.provider, model: rc.model)
        HStack(spacing: 4) {
            if rc.model.isEmpty {
                Text("—").foregroundStyle(.tertiary)
            } else if let caps {
                badge(caps.vision == true ? "图像 ✓" : caps.vision == false ? "仅文字" : "图像 ?", caps.vision == true ? .green : .secondary)
                badge(caps.efforts.isEmpty ? "无思考强度" : "\(caps.efforts.count + (caps.canDisable ? 1 : 0)) 档思考", .secondary)
            } else {
                badge("能力未知", .orange)
            }
        }
        .fixedSize()
        .help(caps.map { "来源：\($0.source)" + ($0.maxOutput.map { "；最大输出 \($0)" } ?? "") } ?? "没有找到这个模型的能力信息：不发送思考强度；框选图表时如果模型不接受图像，会自动改为只发文字")
    }

    func badge(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2).padding(.horizontal, 5).padding(.vertical, 2).background(c.opacity(0.12), in: Capsule()).foregroundStyle(c)
    }
}


/// 研究画像：可以建多份、各自命名；内容直接写，或者让模型读一个文件夹来写
struct ProfilesSection: View {
    @EnvironmentObject var state: AppState
    @State private var sel = ""

    var index: Int? { state.config.profiles.firstIndex { $0.id == sel } }

    var body: some View {
        Section("研究画像") {
            Text("告诉模型你具体在研究什么。读论文时，「对你有什么用」和「启发」会按画像来写。可以建多份（比如不同的课题），在论文标题下面的「画像」里随时切换。").font(.callout)
            HStack {
                if !state.config.profiles.isEmpty {
                    Picker("", selection: $sel) {
                        ForEach(state.config.profiles) { p in Text((p.name.isEmpty ? "未命名" : p.name) + (p.id == state.config.activeProfile ? "（默认）" : "")).tag(p.id) }
                    }.labelsHidden().frame(maxWidth: 280)
                }
                Button { add() } label: { Label("新建画像", systemImage: "plus") }
                if index != nil { Button(role: .destructive) { remove() } label: { Image(systemName: "trash") }.help("删除这份画像") }
                Spacer()
            }
            if let i = index, state.config.profiles.indices.contains(i) {
                TextField("名称", text: $state.config.profiles[i].name, prompt: Text("例如：建筑三维重建"))
                VStack(alignment: .leading, spacing: 4) {
                    Text("画像内容")
                    Text("直接写或粘贴几句：研究对象、正在做的问题、常用的方法和数据。不想自己写，可以展开下面让模型读你的资料来写。").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $state.config.profiles[i].text).font(.system(size: 12)).frame(minHeight: 120)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
                }
                Toggle("设为默认画像（没有单独选过画像的论文都用它）", isOn: Binding(get: { state.config.activeProfile == sel }, set: { state.config.activeProfile = $0 ? sel : "" }))
                DisclosureGroup("让模型读一个文件夹来写（可选）") {
                    HStack {
                        Text(state.config.profiles[i].folder.isEmpty ? "还没有选择文件夹" : state.config.profiles[i].folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Spacer()
                        Button("选择文件夹…") {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true
                            p.canChooseFiles = false
                            if p.runModal() == .OK, let u = p.url, let k = index { state.config.profiles[k].folder = u.path }
                        }
                    }
                    Picker("用哪个模型", selection: $state.config.profileRole) { Text("读论文的模型").tag("strong"); Text("杂活的模型").tag("util"); Text("备用模型").tag("backup") }
                    Picker("思考强度", selection: $state.config.profileEffort) {
                        Text("跟随模型的设置").tag("")
                        ForEach(["low", "medium", "high", "xhigh", "max"], id: \.self) { Text($0).tag($0) }
                    }
                    HStack {
                        let run = state.engine.runs.first { $0.kind == "profile" && $0.isActive }
                        Button("读取文件夹并总结") { state.summarizeProfile(sel) }.disabled(state.config.profiles[i].folder.isEmpty || run != nil)
                        if let run { ProgressView().controlSize(.small); Text(run.log.last ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer()
                        if state.config.profiles[i].updated > 0 { Text("上次总结：" + Date(timeIntervalSince1970: state.config.profiles[i].updated).formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                    }
                    Text("文件夹里放你的论文、开题报告、基金申请或笔记。只读最近修改的 40 个文件的开头（PDF、Markdown、txt、tex），这部分内容会发给所选的模型。总结结果会替换上面框里的内容，之后可以再改。").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("还没有画像。点「新建画像」，写几句你的研究内容就可以用。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { if index == nil { sel = state.config.profiles.first { $0.id == state.config.activeProfile }?.id ?? state.config.profiles.first?.id ?? "" } }
    }

    func add() {
        let p = ResearchProfile(name: "画像 \(state.config.profiles.count + 1)")
        state.config.profiles.append(p)
        if state.config.activeProfile.isEmpty { state.config.activeProfile = p.id }
        sel = p.id
    }

    func remove() {
        state.config.profiles.removeAll { $0.id == sel }
        if state.config.activeProfile == sel { state.config.activeProfile = state.config.profiles.first?.id ?? "" }
        sel = state.config.profiles.first?.id ?? ""
    }
}


/// 个性化：研究画像、研究方向和阅读偏好
struct PersonalSettings: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Form {
            ProfilesSection()
            Section("研究方向") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("我的研究方向")
                    Text("一两句话写大方向即可，可以写多个，对所有论文都生效；具体的课题写在上面的研究画像里。研究方向和画像只用来调整讲解深浅、必要时联系你的研究，不会限制回答的范围。").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $state.config.focus).font(.system(size: 12)).frame(height: 56)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
                }
                TextField("每次送入的全文字符上限", value: $state.config.maxChars, format: .number.grouping(.never))
                Text("超出时按章节截取。1M 上下文的模型（如 MiniMax-M3.1）可以设到 400000；32k 上下文的模型建议 50000。").font(.caption).foregroundStyle(.secondary)
                Stepper("同时进行的模型调用：\(state.config.concurrency)", value: $state.config.concurrency, in: 1...8)
                Toggle("MiniMax 订阅额度用尽时，等到重置后自动继续", isOn: $state.config.waitForQuota)
                Toggle("导入后自动获取全文", isOn: $state.config.autoFetch)
                Toggle("后台任务完成时发通知", isOn: $state.config.notify)
            }
        }
        .formStyle(.grouped)
    }
}

/// 来源清单的一行勾选
struct SourceToggles: View {
    @EnvironmentObject var state: AppState
    var items: [Finder.Source]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(items) { s in
                Toggle(isOn: Binding(get: { !state.config.sourcesOff.contains(s.id) }, set: { on in
                    if on { state.config.sourcesOff.removeAll { $0 == s.id } } else if !state.config.sourcesOff.contains(s.id) { state.config.sourcesOff.append(s.id) }
                })) { Text(s.name) }.toggleStyle(.checkbox).help(s.hint.isEmpty ? s.site : s.hint)
            }
        }
    }
}

/// 通用：检索来源、更新
struct GeneralSettings: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Form {
            Section("论文检索来源") {
                Text("勾选检索论文时使用的来源。关掉的来源不会去查，也不会让模型为它拟检索式，省时间和额度。").font(.caption).foregroundStyle(.secondary)
                Text("通用").font(.caption.weight(.semibold))
                SourceToggles(items: Finder.sources.filter { ["openalex", "arxiv", "web"].contains($0.id) })
                Text("英文站点").font(.caption.weight(.semibold))
                SourceToggles(items: Finder.sources.filter { !$0.chinese && !$0.site.isEmpty })
                Text("中文站点").font(.caption.weight(.semibold))
                SourceToggles(items: Finder.sources.filter { $0.chinese })
                Text("站点类来源靠网络搜索（需要 DeepSeek 的 Key）。中文站点通常只能拿到题录（标题、链接、摘要片段），全文要你登录后自己下载，再拖到那篇论文上。").font(.caption).foregroundStyle(.secondary)
            }
            Section("更新") {
                Toggle("自动检查更新（启动时和每 6 小时）", isOn: $state.config.checkUpdates)
                Toggle("接收测试版", isOn: $state.config.betaUpdates)
                HStack {
                    Text("当前版本 \(Updater.currentVersion)").foregroundStyle(.secondary)
                    Spacer()
                    Button("检查更新…") { Task { await state.checkForUpdates(manual: true) } }
                    Button("发布页") { NSWorkspace.shared.open(Updater.releasesPage) }
                }
            }
        }
        .formStyle(.grouped)
    }
}
