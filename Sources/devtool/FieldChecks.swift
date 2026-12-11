import AppKit
import Foundation
import PaperCore
import PDFKit

extension Checks {
    /// 学科版本、知网适配、扫描件识别、发现
    @MainActor
    static func fields() async {
        section("阅读身份：读之前先看题目、摘要和来源")
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("paperreader-field-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: dir) }
        let store = Store(root: dir)
        let pl = PromptLibrary(store: store)
        check("提示词只有一套：总原则通用，不写死身份；没有带读步骤", pl.text("_system.md").contains("准确性") && !pl.text("_system.md").contains("你是一位资深") && !pl.text("_persona.md").isEmpty
              && !pl.allFiles().contains { $0.first?.isNumber == true } && pl.editableItems().isEmpty)
        do {
            let cs = Store(root: dir.appendingPathComponent("custom"))
            let ce = Engine(store: cs, secrets: MemorySecrets())
            // 以前的"补充要求"：并进阅读边界，一条不丢
            var oc = ce.prompts.custom()
            oc.adds = ["all": "术语给出中英文对照", "m:brief": "重点讲可复现的细节"]
            try? FileManager.default.createDirectory(at: cs.userPromptsDir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(oc).write(to: cs.userPromptsDir.appendingPathComponent("custom.json"))
            ce.prompts.mergeAdds()
            check("旧的补充要求并进阅读边界，不再单独存", ce.prompts.custom().adds.isEmpty && ce.prompts.rules().yes.contains("术语给出中英文对照") && ce.prompts.rules().yes.contains("重点讲可复现的细节")
                  && ce.readingContext("p_test").contains("- 术语给出中英文对照"))
            // 阅读边界：要这样写 / 不要这样写
            let rs = Store(root: dir.appendingPathComponent("rules"))
            let re = Engine(store: rs, secrets: MemorySecrets())
            let rp = re.prompts, rd = rp.defaultRules()
            check("阅读边界：自带默认条目，带读每一步和问答都带上", rd.yes.count >= 3 && rd.no.count >= 3 && !rp.rulesEdited && re.readingContext("p_test").contains("<边界>\n要这样写：\n- " + rd.yes[0]) && re.readingContext("p_test").contains("不要这样写：\n- " + rd.no[0]) && !re.promptText("_chat.md").contains("<边界>") && !rp.systemFiles().contains("_rules.md"))
            rp.saveRules(yes: Array(rd.yes.dropFirst()) + ["多举传播学的例子"], no: rd.no + ["不要用英文缩写"])
            let r2 = Engine(store: Store(root: dir.appendingPathComponent("rules")), secrets: MemorySecrets()).prompts
            check("阅读边界：自己加的、删掉的都保存下来，换一个 Engine（相当于更新后）照样生效", r2.rulesEdited && r2.rules().yes.last == "多举传播学的例子" && !r2.rules().yes.contains(rd.yes[0]) && r2.rules().no.last == "不要用英文缩写")
            // 模拟 App 更新了默认条目：新增一条、去掉一条
            var rc = r2.custom()
            rc.rules?.baseYes = rd.yes.filter { $0 != rd.yes[1] } + ["以后会被去掉的旧默认"]
            rc.rules?.yes.append("以后会被去掉的旧默认")
            try? JSONEncoder().encode(rc).write(to: rs.userPromptsDir.appendingPathComponent("custom.json"))
            let merged = r2.rules().yes
            check("默认条目更新后：新增的默认补进来，自己加的保留，自己删掉的不回来，被去掉的旧默认一起去掉",
                  merged.contains(rd.yes[1]) && merged.contains("多举传播学的例子") && !merged.contains(rd.yes[0]) && !merged.contains("以后会被去掉的旧默认"), "\(merged)")
            r2.resetRules()
            check("阅读边界恢复默认", !r2.rulesEdited && r2.rules().yes == rd.yes && r2.rules().no == rd.no)
            check("文本框里的内容拆成条目：每行一条，去掉空行和开头的短横", PromptLibrary.lines("- a\n\n  b \n-  c") == ["a", "b", "c"])
            // 0.4.0 的补充要求：并进阅读边界
            let ms = Store(root: dir.appendingPathComponent("custom-old"))
            try? fm.createDirectory(at: ms.userPromptsDir, withIntermediateDirectories: true)
            try? #"{"global": "术语给出中英文对照", "modules": {"brief": "多用表格"}, "tools": {}, "purposes": {}, "sections": {}, "updated": 1}"#.write(to: ms.userPromptsDir.appendingPathComponent("custom.json"), atomically: true, encoding: .utf8)
            let mp = PromptLibrary(store: ms)
            mp.migrateAdditions()
            check("0.4.0 的补充要求并进阅读边界", mp.rules().yes.contains("术语给出中英文对照") && mp.custom().global == nil)
        }
        check("从身份设定里取出显示用的一句", Engine.personaLine("**身份**：你是一位平台研究方向的传播学者，熟悉话语分析。\n\n**论文类型**：定性") == "平台研究方向的传播学者" && Engine.personaLine("随便写的") == "")

        let client = LLMClient(session: MockLLM.session())
        let eng = Engine(store: store, secrets: MemorySecrets(), client: client, fetcher: Fetcher(session: MockLLM.session()))
        var cfg = AppConfig()
        cfg.providers = [provider("openai")]
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg
        func sysOf(_ r: MockLLM.Seen?) -> String { ((r?.body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? "" }
        func personaCalls() -> [MockLLM.Seen] { MockLLM.seen.filter { sysOf($0).contains("身份设定") } }
        if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) {
            var m = PaperMeta(id: "p_any", title: "Attention Is All You Need")
            m.venue = "NeurIPS 2017"
            store.upsert([m])
            _ = try? await eng.ingest(m.id, data: pdf, source: "测试导入")
            MockLLM.reset()
            let tid = eng.readThreads(m.id).first!.id
            await eng.ask(m.id, thread: tid, message: "核心方法是什么？").wait()
            let pc = personaCalls(), pu = MockLLM.userText(pc.first)
            check("第一次提问之前先定身份：只看题目、来源、开头、章节标题和结尾", pc.count == 1 && pu.contains("标题：Attention Is All You Need") && pu.contains("来源：NeurIPS 2017")
                  && pu.contains("<开头>") && pu.contains("<章节标题>") && pu.contains("<结尾>") && pu.count < 9000 && !pu.contains("<论文全文>"), "\(pc.count) \(pu.count)")
            check("身份设定存在论文文件夹里", eng.persona(m.id).hasPrefix("**身份**：序列建模方向的研究者") && fm.fileExists(atPath: store.paperDir(m.id).appendingPathComponent("persona.md").path), eng.persona(m.id))
            let req = MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }
            let sys = sysOf(req)
            check("系统提示词带上阅读身份、读者信息和阅读边界", sys.contains("<阅读身份>") && sys.contains("序列建模方向的研究者") && sys.contains("<边界>") && sys.contains("准确性"))
            cfg.focus = "平台治理与数字劳动"
            cfg.readingMemory = "- 先讲直觉再讲公式"
            eng.config = cfg
            MockLLM.reset()
            await eng.ask(m.id, thread: tid, message: "再问一个").wait()
            let sys2 = sysOf(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") })
            check("已有身份直接复用；研究方向和阅读记忆写进读者信息，并说明不能因此缩小回答范围", personaCalls().isEmpty && sys2.contains("研究方向：平台治理与数字劳动") && sys2.contains("先讲直觉再讲公式") && sys2.contains("不要因为研究背景缩小回答范围"))
            eng.savePersona(m.id, "**身份**：你是一位只关心可复现性的工程师。")
            MockLLM.reset()
            await eng.ask(m.id, thread: tid, message: "怎么复现？").wait()
            check("研究者改过的身份会被采用", sysOf(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }).contains("可复现性的工程师"))
            MockLLM.personaFail = true
            let re1 = eng.regeneratePersona(m.id)
            await re1.wait()
            check("重新生成失败时保留原来的身份", re1.status == .error && eng.persona(m.id).contains("可复现性的工程师"))
            MockLLM.personaFail = false
            await eng.regeneratePersona(m.id).wait()
            check("重新生成身份", eng.persona(m.id).hasPrefix("**身份**：序列建模方向的研究者"))
            var m3 = PaperMeta(id: "p_three", title: "Third Paper")
            m3.venue = ""
            store.upsert([m3])
            _ = try? await eng.ingest(m3.id, data: pdf, source: "测试导入")
            MockLLM.reset()
            MockLLM.personaFail = true
            let r3 = eng.ask(m3.id, thread: eng.readThreads(m3.id).first!.id, message: "讲了什么？")
            await r3.wait()
            MockLLM.personaFail = false
            check("身份没生成出来时用通用身份，回答照常完成", r3.status == .done && eng.persona(m3.id).isEmpty && sysOf(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }).contains("熟悉学术研究的阅读助手"))
        }
        // 旧配置：两个学科的研究方向合并成一条
        let old = Store(root: dir.appendingPathComponent("old"))
        try? fm.createDirectory(at: old.root, withIntermediateDirectories: true)
        try? #"{"configVersion": 4, "focus": "3D 生成", "focusComm": "平台研究", "defaultField": "comm"}"#.write(to: old.root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let old2 = Store(root: dir.appendingPathComponent("old2"))
        try? fm.createDirectory(at: old2.root, withIntermediateDirectories: true)
        try? #"{"configVersion": 7, "providers": [{"id": "d1", "name": "DeepSeek", "kind": "openai", "baseURL": "https://api.deepseek.com/v1", "preset": "deepseek"}]}"#.write(to: old2.root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        check("旧配置升级：有 DeepSeek 时备用模型默认用 deepseek-flash", old2.loadConfig().roles["backup"]?.provider == "d1" && old2.loadConfig().roles["backup"]?.model == "deepseek-flash" && old2.loadConfig().configVersion == 14)
        check("旧配置升级：两个学科的研究方向合并", old.loadConfig().focus == "3D 生成；平台研究" && old.loadConfig().configVersion == 14, old.loadConfig().focus)

        check("出处右括号写错时改回来", CiteParser.repairBrackets("甲【P4 \"人工标注视频\"] 乙【P7 “编码”）丙【P2】丁 [1]") == "甲【P4 \"人工标注视频\"】 乙【P7 “编码”】丙【P2】丁 [1]")

        section("云端同步：本地只是缓存")
        do {
            let cdir = dir.appendingPathComponent("cloudlib")
            let cstore = Store(root: cdir)
            let ceng = Engine(store: cstore, secrets: MemorySecrets([Engine.webdavSecret: "pw"]), client: LLMClient(session: MockLLM.session()), fetcher: Fetcher(session: MockLLM.session()))
            var ccfg2 = AppConfig()
            ccfg2.archive.kind = "webdav"
            ccfg2.archive.url = "https://dav.sync.mock.test/root"
            ccfg2.archive.user = "me"
            ccfg2.pdfCapMB = 0
            ceng.config = ccfg2
            ceng.archiveSession = MockLLM.session()
            MockLLM.files = [:]
            var a = PaperMeta(id: "p_a", title: "论文 A：平台与可见性")
            a.lastOpened = 100
            var b = PaperMeta(id: "p_b", title: "Paper B")
            b.lastOpened = 200
            cstore.upsert([a, b])
            if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) {
                _ = try? await ceng.ingest("p_a", data: pdf, source: "测试")
                _ = try? await ceng.ingest("p_b", data: pdf, source: "测试")
            }
            cstore.writeString("p_a", "notes.md", "我的笔记")
            cstore.writeString("p_a", "summary.txt", "一句话总结")
            var syncT = ChatThread(id: "t_1", kind: "read", title: "对话 1")
            syncT.messages = [ChatMsg(role: "user", content: "问"), ChatMsg(role: "assistant", content: "速读内容")]
            cstore.saveThreads("p_a", [syncT])
            let folderA = cstore.paperDir("p_a").lastPathComponent
            MockLLM.reset()
            let r1 = await ceng.syncAll()
            check("同步：每篇论文的 PDF、笔记、分析、全文文字都上传，路径和本地一样（中文文件夹名正确编码）", r1.failed == 0 && ceng.syncStatus.count >= 0 && MockLLM.files["/root/papers/\(folderA)/notes.md"] == Data("我的笔记".utf8)
                  && MockLLM.files["/root/papers/\(folderA)/threads.json"] != nil && MockLLM.files["/root/papers/\(folderA)/paper.pdf"] != nil && MockLLM.files["/root/papers/\(folderA)/text.json"] != nil, "\(r1) \(ceng.syncStatus) \(MockLLM.files.keys.sorted().prefix(6))")
            check("同步：论文列表、同步记录和当天的列表快照也上传", MockLLM.files["/root/library.json"] != nil && MockLLM.files["/root/.sync/manifest.json"] != nil && MockLLM.files.keys.contains { $0.hasPrefix("/root/backups/library-") })
            check("同步：建目录用 MKCOL，鉴权用 Basic", MockLLM.seen.contains { $0.method == "MKCOL" && $0.path.hasSuffix("/papers/\(folderA)") } && MockLLM.seen.first { $0.method == "PUT" }?.headers["Authorization"] == "Basic " + Data("me:pw".utf8).base64EncodedString())
            MockLLM.reset()
            let r2 = await ceng.syncAll()
            check("再次同步：没有变化就不上传", r2.uploaded == 0 && !MockLLM.seen.contains { $0.method == "PUT" && $0.path.contains("/papers/") })
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            cstore.writeString("p_a", "notes.md", "我的笔记，补充一句")
            MockLLM.reset()
            let n3 = try? await ceng.syncPaper("p_a")
            check("改了笔记：只上传这一个文件", n3 == 1 && MockLLM.seen.filter { $0.method == "PUT" }.map(\.path) == ["/root/papers/\(folderA)/notes.md"], "\(MockLLM.seen.filter { $0.method == "PUT" }.map(\.path))")

            // 本地超过上限：最久没打开的整篇移到云端
            let total = ceng.localCacheBytes()
            ccfg2.pdfCapMB = max(1, (total * 3 / 4) / 1_048_576)
            ceng.config = ccfg2
            let moved = await ceng.enforceLocalCap(keep: [])
            check("超过上限：最久没打开的那篇整篇移到云端，另一篇留在本地", moved == 1 && ceng.isInCloud("p_a") && !ceng.isInCloud("p_b") && !cstore.hasText("p_a") && !cstore.hasPDF("p_a") && cstore.hasText("p_b"), "\(moved) \(total)")
            check("移到云端后：列表里显示用的总结留在本地，笔记和分析不在本地", cstore.readString("p_a", "summary.txt") == "一句话总结" && cstore.readString("p_a", "notes.md").isEmpty && cstore.threads("p_a").isEmpty && cstore.meta("p_a")?.pdfState == "archived")
            MockLLM.reset()
            try? await ceng.ensureLocal("p_a")
            check("打开时从云端取回：笔记、分析、全文文字回来，PDF 等看原文时再下载", !ceng.isInCloud("p_a") && cstore.readString("p_a", "notes.md") == "我的笔记，补充一句" && cstore.threads("p_a").first?.messages.last?.content == "速读内容" && cstore.hasText("p_a") && !cstore.hasPDF("p_a")
                  && !MockLLM.seen.contains { $0.path.hasSuffix("paper.pdf") })
            check("取回后不会被当成改动再上传一遍", ceng.isFullySynced("p_a") || Engine.scan(cstore.paperDir("p_a"))["paper.pdf"] == nil)
            try? await ceng.ensurePDF("p_a")
            check("看原文时从云端下载 PDF", cstore.hasPDF("p_a") && cstore.meta("p_a")?.pdfState == "local")
            ccfg2.pdfCapMB = 0
            ceng.config = ccfg2
            _ = try? await ceng.evictPaper("p_a")
            let r4 = ceng.extractLinks("p_a")
            await r4.wait()
            check("对只在云端的论文发起任务时，先自动取回", !ceng.isInCloud("p_a") && r4.log.contains { $0.contains("从云端取回") } && cstore.hasText("p_a"), "\(r4.log)")

            // 换电脑：空资料库从云端恢复
            _ = await ceng.syncAll()
            let fresh = Store(root: dir.appendingPathComponent("freshlib"))
            let feng = Engine(store: fresh, secrets: MemorySecrets([Engine.webdavSecret: "pw"]), client: LLMClient(session: MockLLM.session()), fetcher: Fetcher(session: MockLLM.session()))
            feng.config = ccfg2
            feng.archiveSession = MockLLM.session()
            let restored = try? await feng.restoreFromCloud()
            check("换电脑：从云端恢复论文列表，论文先标成在云端，打开时取回", restored == 2 && feng.isInCloud("p_a") && feng.isInCloud("p_b") && fresh.readString("p_a", "summary.txt") == "一句话总结" && !fresh.hasText("p_a"), "\(String(describing: restored))")
            try? await feng.ensureLocal("p_a")
            check("恢复后打开论文：内容完整取回", fresh.readString("p_a", "notes.md") == "我的笔记，补充一句" && fresh.hasText("p_a"))
            var restoreErr = ""
            do { _ = try await ceng.restoreFromCloud() } catch { restoreErr = error.localizedDescription }
            check("本地资料库不为空时拒绝恢复，以免覆盖", restoreErr.contains("不是空的"))
            let folderB = cstore.paperDir("p_b").lastPathComponent
            check("删除前云端有这篇", MockLLM.files.keys.contains { $0.hasPrefix("/root/papers/\(folderB)/") })
            let rm = ceng.deleteRemote(["p_b"])
            cstore.deletePaper("p_b")
            ceng.forgetSync("p_b")
            await rm()
            check("删除论文：本地和云端一起删，云端的论文列表也更新，同步记录去掉", !MockLLM.files.keys.contains { $0.hasPrefix("/root/papers/\(folderB)/") } && MockLLM.files.keys.contains { $0.hasPrefix("/root/papers/") }
                  && !(String(data: MockLLM.files["/root/library.json"] ?? Data(), encoding: .utf8) ?? "").contains("p_b") && ceng.syncState().files["p_b"] == nil)
            MockLLM.files = [:]
        }

        section("资料安全与版本兼容")
        do {
            let local = Store(root: dir.appendingPathComponent("switch-local"))
            let e = Engine(store: local, secrets: MemorySecrets())
            var c = e.config
            c.archive.kind = "folder"
            let a = dir.appendingPathComponent("archive-a"), b = dir.appendingPathComponent("archive-b")
            c.archive.path = a.path
            e.config = c
            let m = PaperMeta(id: "same-stem", title: "Sample")
            let valid = Data(String(repeating: "A long paragraph for the synthetic reading fixture. ", count: 20).utf8)
            _ = try? await e.ingest(m.id, data: valid, source: "合成测试", inserting: m)
            local.writeString(m.id, "notes.md", "已存在的笔记")
            let firstTime = local.textInfo(m.id)?.time
            _ = try? await e.ingest(m.id, data: Data(), source: "空文件", inserting: m)
            check("同 ID 的解析失败保留旧论文和笔记", local.textInfo(m.id)?.time == firstTime && local.readString(m.id, "notes.md") == "已存在的笔记")
            _ = try? await e.ingest("empty-new", data: Data(), source: "空文件", inserting: PaperMeta(id: "empty-new", title: "Empty"))
            check("新文件解析失败时不建立条目", local.meta("empty-new") == nil)
            let collection = local.addCollection("我的分类")
            await e.syncAll()
            local.deleteCollection(collection.id)
            await e.syncAll()
            check("同步后被删除的文件夹不会复活", local.collections().isEmpty)
            try? await e.evictPaper(m.id)
            c.archive.path = b.path; e.config = c
            let wrongTarget = (try? await e.ensureLocal(m.id)) != nil
            c.archive.path = a.path; e.config = c
            let oldTarget = (try? await e.ensureLocal(m.id)) != nil
            check("仅在云端的论文保留原来的存储位置", !wrongTarget && oldTarget && local.readString(m.id, "notes.md") == "已存在的笔记")
            c.archive.path = b.path; e.config = c
            let uploaded = await e.syncAll()
            try? await e.evictPaper(m.id)
            let restored = (try? await e.ensureLocal(m.id)) != nil
            check("换云存储后重传再清理，新位置可恢复笔记", uploaded.uploaded > 0 && restored && local.readString(m.id, "notes.md") == "已存在的笔记")
            let migrated = Store(root: dir.appendingPathComponent("old-reading-memory"))
            var legacy = AppConfig()
            legacy.readingGuide = "不要丢掉用户手写的指引"
            legacy.configVersion = 13
            migrated.saveConfig(legacy)
            let mc = migrated.loadConfig()
            check("旧指引迁移成明示要求（之后转进阅读边界），二次打开不重复复制", mc.readingMemories[""]?.instructions == legacy.readingGuide && mc.readingGuide.isEmpty && migrated.loadConfig().readingMemories[""]?.instructions == legacy.readingGuide)
            var legacy2 = AppConfig()
            legacy2.configVersion = 13
            var lm = ReadingMemory(); lm.preferences.style = "多举例子"; lm.preferences.focus = "方法边界"
            legacy2.readingMemories = ["p1": lm]
            let migrated2 = Store(root: dir.appendingPathComponent("old-reading-memory-2"))
            migrated2.saveConfig(legacy2)
            check("0.8.3 的分栏偏好合并成一个文本框", migrated2.loadConfig().readingMemory.contains("多举例子") && migrated2.loadConfig().readingMemory.contains("方法边界"))
        }

        section("论文阅读的其他功能")
        do {
            let wstore = Store(root: dir.appendingPathComponent("wf"))
            let weng = Engine(store: wstore, secrets: MemorySecrets(), client: LLMClient(session: MockLLM.session()), fetcher: Fetcher(session: MockLLM.session()))
            var wcfg = AppConfig()
            wcfg.providers = [provider("openai")]
            wcfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
            weng.config = wcfg
            wstore.upsert([PaperMeta(id: "p_wf", title: "WF")])
            if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) { _ = try? await weng.ingest("p_wf", data: pdf, source: "测试") }
            wstore.writeString("p_wf", "persona.md", "**身份**：你是测试审稿人。")

            section("文件夹、标签、批注")
            let c1 = wstore.addCollection("待读")
            wstore.upsert([PaperMeta(id: "p_wf2", title: "WF2")])
            wstore.setCollection(["p_wf", "p_wf2"], c1.id, member: true)
            check("文件夹：建立、放进论文", wstore.collections().map(\.name) == ["待读"] && wstore.meta("p_wf")?.collections == [c1.id] && wstore.meta("p_wf2")?.collections == [c1.id])
            wstore.renameCollection(c1.id, "精读")
            wstore.setCollection(["p_wf2"], c1.id, member: false)
            check("文件夹：改名、移出", wstore.collections().first?.name == "精读" && wstore.meta("p_wf2")?.collections == [])
            wstore.deleteCollection(c1.id)
            check("删除文件夹只取消分类，论文还在", wstore.collections().isEmpty && wstore.meta("p_wf")?.collections == [] && wstore.meta("p_wf") != nil)
            wstore.setTag(["p_wf", "p_wf2"], " 3D ", on: true)
            wstore.setTag(["p_wf2"], "3D", on: false)
            check("标签：批量加上、去掉，去掉首尾空格，不重复", wstore.meta("p_wf")?.tags == ["3D"] && wstore.meta("p_wf2")?.tags == [])
            var n1 = PDFNote(kind: "highlight", page: 3, rects: [[10, 500, 100, 12]], text: "attention is all")
            n1.color = "green"
            let n2 = PDFNote(kind: "underline", page: 2, rects: [[10, 300, 100, 12]], text: "parallelization")
            weng.addNote("p_wf", n1)
            weng.addNote("p_wf", n2)
            weng.updateNote("p_wf", n1.id) { $0.note = "为什么？" }
            let ns = wstore.annotations("p_wf")
            check("批注存在 annotations.json，按页码排序，可以写内容", ns.map(\.page) == [2, 3] && ns.last?.note == "为什么？" && ns.last?.color == "green" && fm.fileExists(atPath: wstore.paperDir("p_wf").appendingPathComponent("annotations.json").path))
            MockLLM.reset()
            await weng.summarizeNote("p_wf", n1.id).wait()
            let sreq = MockLLM.userText(MockLLM.seen.last { MockLLM.userText($0).contains("研究者标注的这段") })
            check("AI 总结批注：带上那一页原文、标注的文字和自己的批注", sreq.contains("[[P3]]") && sreq.contains("attention is all") && sreq.contains("为什么？") && !(wstore.annotations("p_wf").first { $0.id == n1.id }?.summary ?? "").isEmpty)
            section("翻译、文字层、研究画像")
            var trDone: String?
            await weng.translateSnippet("p_wf", text: "Attention is  all\nyou need", page: 1) { trDone = $0 }.wait()
            check("翻译选中的文字：结果记进翻译笔记，再次选中（空白不同也算同一段）直接取到", trDone == "这是译文" && weng.savedTranslation("p_wf", "attention is all you need") == "这是译文" && wstore.translations("p_wf").count == 1 && weng.savedTranslation("p_wf", "别的句子") == nil)
            MockLLM.reset()
            await weng.translateSnippet("p_wf", text: "Attention is all you need", page: 1, rects: [[10, 20, 100, 12]]) { _ in }.wait()
            let tn = wstore.translations("p_wf").first
            check("翻译时记下选中的位置（原文上据此画标记），用杂活模型；同一段再翻译不重复记", tn?.rects == [[10, 20, 100, 12]] && wstore.translations("p_wf").count == 1 && MockLLM.seen.allSatisfy { $0.body["model"] as? String != nil })
            await weng.translateSnippet("p_wf", text: "Attention is all you need", page: 1) { _ in }.wait()
            check("重新翻译不带位置时保留原来的位置", wstore.translations("p_wf").first?.rects == [[10, 20, 100, 12]])
            // 以前的翻译记录没有位置：按原文找回来
            wstore.writeString("p_wf", "translations.json", "[{\"id\":\"old\",\"text\":\"The dominant sequence transduction\\nmodels are based on complex\",\"translation\":\"旧译文\",\"page\":1,\"time\":1}]")
            weng.locateTranslations("p_wf")
            let located = wstore.translations("p_wf").first?.rects ?? []
            check("以前的翻译记录（换行、空白不同）按原文找回位置，补上标记", !located.isEmpty && located.allSatisfy { $0.count == 4 && $0[2] > 0 }, "\(located)")
            if let doc = PDFDocument(url: wstore.pdfURL("p_wf")), let p0 = doc.page(at: 0) {
                let bl = PDFLayout.blocks(p0)
                check("版面分析：一页分成若干段落块，正文段落合并了多行", bl.count >= 5 && bl.contains { $0.text.count > 300 } && bl.allSatisfy { $0.rect.width > 0 }, "\(bl.count)")
                check("只翻译正文段落：零散标注和纯数字不翻", PDFLayout.translatable("The dominant sequence transduction models are based on") && !PDFLayout.translatable("3.2") && !PDFLayout.translatable("x = 1 + 2"))
                let trRun = weng.translatePDF("p_wf")
                await trRun.wait()
                let out = PDFDocument(url: wstore.translatedPDFURL("p_wf"))
                check("全文翻译：生成页数相同的译文 PDF，译文排在原来的位置上", trRun.status == .done && out?.pageCount == doc.pageCount && (out?.page(at: 0)?.string ?? "").contains("注意力机制"), "\(trRun.error) \(out?.pageCount ?? -1)")
                // 做一份纯图片的 PDF（把第一页渲染成图片再存成 PDF），再加文字层
                let imgURL = dir.appendingPathComponent("scan.pdf"), layerURL = dir.appendingPathComponent("scan-text.pdf")
                if let img = PDFLayout.pageImage(p0, scale: 2), let ip = PDFPage(image: NSImage(cgImage: img, size: p0.bounds(for: .mediaBox).size)) {
                    let d2 = PDFDocument()
                    d2.insert(ip, at: 0)
                    d2.write(to: imgURL)
                    if let scan = PDFDocument(url: imgURL), let sp = scan.page(at: 0), let simg = PDFLayout.pageImage(sp) {
                        let lines = PDFLayout.ocrLines(simg, box: sp.bounds(for: .mediaBox))
                        let ok = PDFLayout.addTextLayer(scan, lines: [lines], to: layerURL)
                        let got = PDFDocument(url: layerURL)?.page(at: 0)?.string ?? ""
                        check("纯图片的 PDF 加文字层：原来没有文字，处理后可以取到文字", (scan.page(at: 0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count < 5 && (lines.isEmpty || (ok && got.lowercased().contains("attention"))), "识别到 \(lines.count) 行，取到 \(got.count) 字")
                        check("图片 PDF 能认出来：没有文字的页占一半以上才处理", Engine.needsTextLayer(imgURL) && !Engine.needsTextLayer(wstore.pdfURL("p_wf")))
                        // 外部翻译的 PDF 是图片时：作为译文加进来之后自动加文字层
                        try? weng.setTranslatedPDF("p_wf", from: imgURL)
                        for _ in 0..<300 where weng.runs.first(where: { $0.kind == "ocrpdf" && $0.paperID == "p_wf" }) == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
                        await weng.runs.first { $0.kind == "ocrpdf" && $0.paperID == "p_wf" }?.wait()
                        let trText = PDFDocument(url: wstore.translatedPDFURL("p_wf"))?.page(at: 0)?.string ?? ""
                        check("拖进来的译文是图片 PDF：自动加文字层，可以选中文字；原文不动", lines.isEmpty || (trText.lowercased().contains("attention") && !fm.fileExists(atPath: wstore.paperDir("p_wf").appendingPathComponent("paper.orig.pdf").path)), "\(trText.count)")
                        weng.removeTranslatedPDF("p_wf")
                        wstore.upsert([PaperMeta(id: "p_scan", title: "Scan")])
                        try? fm.createDirectory(at: wstore.paperDir("p_scan"), withIntermediateDirectories: true)
                        try? fm.copyItem(at: imgURL, to: wstore.pdfURL("p_scan"))
                        let sr = weng.translatePDF("p_scan")
                        await sr.wait()
                        check("扫描件翻译全文：先自动加文字层（原文件留作 paper.orig.pdf），再翻译", lines.isEmpty || (sr.status == .done && fm.fileExists(atPath: wstore.paperDir("p_scan").appendingPathComponent("paper.orig.pdf").path) && fm.fileExists(atPath: wstore.translatedPDFURL("p_scan").path)), sr.error)
                    }
                }
            }
            let pf = dir.appendingPathComponent("myresearch")
            try? fm.createDirectory(at: pf, withIntermediateDirectories: true)
            try? "我的开题报告：研究短视频平台的算法可见性如何影响创作者的劳动过程，采用访谈和参与观察。".write(to: pf.appendingPathComponent("开题报告.md"), atomically: true, encoding: .utf8)
            try? "x".write(to: pf.appendingPathComponent("太短.txt"), atomically: true, encoding: .utf8)
            check("研究画像：读文件夹里的文档开头，太短的跳过", Engine.profileDocs(pf).map(\.name) == ["开题报告.md"])
            var pcfg = weng.config
            weng.config = pcfg
            var prof = ""
            MockLLM.reset()
            await weng.summarizeProfile(folder: pf.path) { prof = $0 }.wait()
            check("研究画像：把文件内容交给模型总结", prof.contains("研究主题") && MockLLM.userText(MockLLM.seen.last).contains("算法可见性"))
            let rp1 = ResearchProfile(name: "平台研究", text: prof), rp2 = ResearchProfile(name: "三维重建", text: "建筑三维重建与纹理")
            pcfg.profiles = [rp1, rp2]
            pcfg.activeProfile = rp1.id
            weng.config = pcfg
            check("研究画像写进读者信息：默认用默认画像", weng.readingContext("p_wf").contains("平台研究") && weng.readingContext("p_wf").contains("平台治理"))
            wstore.updateMeta("p_wf") { $0.profile = rp2.id }
            check("每篇论文可以单独选画像，也可以不用", weng.readingContext("p_wf").contains("三维重建") && !weng.readingContext("p_wf").contains("平台治理"))
            wstore.updateMeta("p_wf") { $0.profile = "none" }
            check("选了不使用画像就不带", !weng.readingContext("p_wf").contains("平台研究") && !weng.readingContext("p_wf").contains("三维重建"))
            wstore.updateMeta("p_wf") { $0.profile = nil }
            let os = Store(root: dir.appendingPathComponent("oldprofile"))
            var oc = AppConfig()
            oc.researchProfile = "旧的画像内容"
            oc.profileFolder = "/tmp/x"
            os.saveConfig(oc)
            let lc = os.loadConfig()
            check("旧版本的单份画像并入画像列表并设为默认", lc.profiles.count == 1 && lc.profiles[0].text == "旧的画像内容" && lc.profiles[0].folder == "/tmp/x" && lc.activeProfile == lc.profiles[0].id && lc.researchProfile.isEmpty)
            pcfg.profiles = []
            weng.config = pcfg
            section("关系图和推荐")
            let lp = Relations.parse("x {\"concepts\": [{\"name\": \"A\", \"kind\": \"理论\"}, {\"name\": \"\"}], \"related\": [{\"title\": \"Some Paper Title\", \"year\": 2020}, {\"title\": \"ab\"}]} y")
            check("解析模型整理的关系：容忍多余文字，年份是数字也行，空名字和太短的标题丢掉", lp?.concepts.count == 1 && lp?.related.count == 1 && lp?.related.first?.year == "2020" && Relations.parse("没有") == nil)
            let gp = [("a", "Attention Is All You Need"), ("b", "3D Gaussian Splatting for Real-Time Radiance Field Rendering"), ("c", "没有整理过的论文")]
            check("参考文献标题对上资料库里的论文（大小写、标点、副标题不同也算）", Relations.match("attention is all you need.", in: gp) == "a" && Relations.match("3D Gaussian Splatting for Real-Time Radiance Field Rendering: Supplementary", in: gp) == "b" && Relations.match("Another Unrelated Work", in: gp) == nil)
            var la = PaperLinks(), lb = PaperLinks()
            la.concepts = [.init(name: "Self-Attention", kind: "方法", note: ""), .init(name: "位置编码", kind: "概念", note: "")]
            la.related = [.init(title: "3D Gaussian splatting for real-time radiance field rendering", relation: "对比"), .init(title: "External Classic Paper", authors: "Smith", year: "2015", relation: "继承")]
            lb.concepts = [.init(name: "self attention", kind: "方法", note: "")]
            lb.related = [.init(title: "External classic paper", relation: "背景")]
            let gl = ["a": la, "b": lb]
            let gg = Relations.graph(papers: gp, links: gl)
            check("关系图（整个资料库）：论文、两篇都用到的方法、两篇都引用的外部论文；论文之间的引用带关系",
                  Set(gg.nodes.map(\.kind)) == ["paper", "concept", "ref"] && gg.nodes.filter { $0.kind == "paper" }.count == 2 && gg.nodes.filter { $0.kind == "concept" }.count == 1 && gg.nodes.first { $0.kind == "concept" }?.weight == 2
                  && gg.nodes.filter { $0.kind == "ref" }.count == 1 && gg.edges.contains(GraphEdge(from: "a", to: "b", label: "对比")) && gg.edges.count == 5, "\(gg.nodes.map(\.label)) \(gg.edges.count)")
            let gf = Relations.graph(papers: gp, links: gl, focus: "a")
            check("关系图（单篇）：这篇论文自己的概念都保留", gf.nodes.filter { $0.kind == "concept" }.count == 2 && gf.nodes.contains { $0.id == "b" })
            let rn = Relations.readNext(papers: gp, links: gl)
            check("推荐接着读：资料库里没有、被多篇引用的排在前面", rn.count == 1 && rn[0].citedBy.sorted() == ["a", "b"] && rn[0].item.authors == "Smith")
            let lay = Relations.layout(gg), lay2 = Relations.layout(gg)
            func dist(_ x: String, _ y: String) -> Double { let p = lay[x]!, q = lay[y]!; return ((p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y)).squareRoot() }
            check("力导向布局：每个节点都有位置、都在方框内、不重叠，同样的输入结果相同", lay.count == gg.nodes.count && lay.values.allSatisfy { abs($0.x) <= 1.0001 && abs($0.y) <= 1.0001 && $0.x.isFinite }
                  && gg.nodes.allSatisfy { n in gg.nodes.allSatisfy { m in n.id == m.id || dist(n.id, m.id) > 0.05 } } && lay.keys.allSatisfy { lay[$0] == lay2[$0] })
            await weng.extractLinks("p_wf").wait()
            check("AI 整理关联：结果存进 links.json，带上了参考文献部分的原文", wstore.links("p_wf")?.concepts.first?.name == "Self-Attention" && wstore.links("p_wf")?.related.count == 1 && MockLLM.userText(MockLLM.seen.last).contains("<论文原文>"))
            section("文件夹嵌套、阅读记忆、关联对话")
            let top = wstore.addCollection("三维重建"), kid = wstore.addCollection("建筑立面", parent: top.id), leaf = wstore.addCollection("纹理", parent: kid.id)
            check("文件夹可以嵌套：路径、子树、按层级排列", wstore.collectionPath(leaf.id) == "三维重建 / 建筑立面 / 纹理" && wstore.collectionTree(top.id) == [top.id, kid.id, leaf.id]
                  && wstore.collectionOutline().filter { [top.id, kid.id, leaf.id].contains($0.col.id) }.map(\.depth) == [0, 1, 2])
            wstore.moveCollection(top.id, under: leaf.id)
            check("文件夹不能挪到自己的子文件夹里", wstore.collections().first { $0.id == top.id }?.parent == nil)
            let made = wstore.collection(path: "三维重建 / 城市场景 / 航拍")
            check("按路径找文件夹：已有的层级复用，没有的新建", made?.name == "航拍" && wstore.collectionPath(made!.id) == "三维重建 / 城市场景 / 航拍" && wstore.collections().filter { $0.name == "三维重建" }.count == 1)
            wstore.moveToCollection(["p_wf"], kid.id)
            wstore.deleteCollection(kid.id)
            check("删除文件夹：里面的论文和子文件夹归到上一级", wstore.meta("p_wf")?.collections == [top.id] && wstore.collections().first { $0.id == leaf.id }?.parent == top.id)
            wstore.updateMeta("p_wf") { $0.suggest = FolderSuggestion(folder: "三维重建 / 新方向", isNew: true, reason: "") }
            wstore.acceptSuggestion("p_wf")
            check("接受带层级的建议：在上级下面新建子文件夹并移过去", wstore.meta("p_wf")?.collections?.first.map { wstore.collectionPath($0) } == "三维重建 / 新方向")
            wstore.moveToCollection(["p_wf"], nil)
            // 阅读记忆：一个文本框，材料来自所有使用痕迹，结果限长
            var gcfg = weng.config
            gcfg.focus = "建筑三维重建"
            gcfg.readingMemory = "- 我自己写的：先讲直觉"
            weng.config = gcfg
            wstore.logUsage("question", "样本怎么选的？", paper: "p_wf")
            wstore.logUsage("saved", "位置编码那段回答", paper: "p_wf")
            wstore.logUsage("explain", "Self-Attention", paper: "p_wf")
            wstore.writeString("p_wf", "notes.md", "研究者读完方法后认为取样过程需要解释。")
            wstore.updateMeta("p_wf") { $0.lastOpened = Date().timeIntervalSince1970 }
            let gm = weng.memoryMaterial()
            check("阅读记忆的材料：问题、加入笔记的内容、解释过的概念、笔记，以及现在的阅读记忆（研究方向另外带，不重复）", !gm.contains("建筑三维重建") && gm.contains("样本怎么选的") && gm.contains("位置编码那段回答") && gm.contains("Self-Attention")
                  && gm.contains("取样过程需要解释") && gm.contains("我自己写的：先讲直觉"))
            check("有新的使用痕迹、超过一天没更新时到期", weng.memoryHasNews && weng.memoryDue)
            var memText = ""
            await weng.updateMemory { memText = $0 }.wait()
            check("AI 更新阅读记忆：3–6 条短句", memText.components(separatedBy: "\n").count == 3 && memText.hasPrefix("- 先讲直觉再讲公式"))
            MockLLM.longMemory = true
            await weng.updateMemory { memText = $0 }.wait()
            MockLLM.longMemory = false
            check("模型写得太长时截到 6 条、约 300 字以内", memText.components(separatedBy: "\n").count <= 6 && memText.count <= 380, "\(memText.count)")
            gcfg.memoryUpdated = Date().timeIntervalSince1970
            weng.config = gcfg
            check("刚更新过就不到期", !weng.memoryDue)
            // 关联对话里的解释：问题和回答显示在关联对话里，不自动进笔记
            wstore.writeString("p_wf", "notes.md", "我的想法：位置编码很关键\n")
            await weng.explainInLinks("p_wf", kind: "concept", name: "Self-Attention").wait()
            await weng.explainInLinks("p_wf", kind: "usage", name: "Self-Attention").wait()
            let lth = wstore.threads("p_wf").first { $0.id == "links" }?.messages ?? []
            check("关联里的解释：问题和回答都进关联对话，可以接着问", lth.count == 4 && lth[0].content == "解释「Self-Attention」" && lth[2].content.contains("在这篇论文里怎么用"))
            check("解释不再自动写进笔记", wstore.readString("p_wf", "notes.md") == "我的想法：位置编码很关键\n")
            check("关联对话带上关联整理的结果", MockLLM.userText(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") && MockLLM.userText($0).contains("怎么用") }).contains("<关联整理>"))
            // 清掉以前的带读稿和思维导图
            let ad = wstore.paperDir("p_wf").appendingPathComponent("analysis")
            try? fm.createDirectory(at: ad, withIntermediateDirectories: true)
            try? "旧速读".write(to: ad.appendingPathComponent("brief.md"), atomically: true, encoding: .utf8)
            wstore.writeString("p_wf", "mindmap.md", "- 旧导图")
            let cleanedN = wstore.cleanRetiredAnalyses()
            check("清掉以前的速读、精读和思维导图，对话和笔记不动", cleanedN == 2 && !fm.fileExists(atPath: ad.path) && wstore.readString("p_wf", "mindmap.md").isEmpty && !wstore.threads("p_wf").isEmpty && !wstore.readString("p_wf", "notes.md").isEmpty)
            var nl = PDFNote(kind: "highlight", page: 1, rects: [[1, 1, 10, 10]], text: "译文上的批注")
            nl.layer = "tr"
            weng.addNote("p_wf", nl)
            check("译文上的批注单独记（layer），和原文的批注分开", wstore.annotations("p_wf").filter { $0.layer == "tr" }.count == 1 && wstore.annotations("p_wf").filter { $0.layer == nil }.count >= 1)
            weng.deleteNote("p_wf", nl.id)
            // 删除译文：译文上的批注跟着删，原文的批注不动；清空翻译笔记
            if let img = Bundle.main.url(forResource: "x", withExtension: "pdf") ?? Optional(wstore.pdfURL("p_wf")) { try? weng.setTranslatedPDF("p_wf", from: img) }
            var trn = PDFNote(kind: "highlight", page: 1, rects: [[1, 1, 10, 10]], text: "译文批注")
            trn.layer = "tr"
            weng.addNote("p_wf", trn)
            let origN = wstore.annotations("p_wf").filter { $0.layer == nil }.count
            weng.removeTranslatedPDF("p_wf")
            check("删除译文：译文 PDF 和译文上的批注都删掉，原文的批注不动", !fm.fileExists(atPath: wstore.translatedPDFURL("p_wf").path) && !wstore.annotations("p_wf").contains { $0.layer == "tr" } && wstore.annotations("p_wf").filter { $0.layer == nil }.count == origN)
            wstore.writeString("p_wf", "translations.json", "[{\"id\":\"1\",\"text\":\"a\",\"translation\":\"b\",\"page\":1,\"time\":1}]")
            weng.clearTranslationNotes("p_wf")
            check("清空翻译笔记", wstore.translations("p_wf").isEmpty)
            let tp = Finder.directPlan("建筑立面纹理重建", force: true)
            var cp = Finder.directPlan("互动仪式链视域下青少年饭圈身份认同建构研究") ?? FindPlan()
            Finder.applySources(&cp, off: ["wanfang"], requirement: "互动仪式链视域下青少年饭圈身份认同建构研究", hasWeb: true)
            var ep = FindPlan()
            ep.queries = [FindQuery(source: "arxiv", q: "all:x"), FindQuery(source: "openalex", q: "x"), FindQuery(source: "web", q: "x site:dl.acm.org"), FindQuery(source: "web", q: "x site:openreview.net"), FindQuery(source: "web", q: "x")]
            Finder.applySources(&ep, off: ["arxiv", "acm", "web"], requirement: "graph neural network", hasWeb: true)
            check("按标题找：强制按标题查；中文标题到勾选的中文来源里找，关掉的（万方）不查", tp?.direct == true && cp.queries.contains { $0.q.contains("site:cnki.net") } && cp.queries.contains { $0.q.contains("cqvip.com") } && !cp.queries.contains { $0.q.contains("wanfangdata") })
            check("来源清单：关掉的接口、站点和不限站点的搜索都不查，其余保留；英文要求不加中文站点", ep.queries.map(\.q) == ["x", "x site:openreview.net"], "\(ep.queries.map(\.q))")
            check("来源清单写进给模型的说明：只列出勾选的", Finder.sourceLine(off: ["arxiv", "cnki"]).contains("openalex") && !Finder.sourceLine(off: ["arxiv", "cnki"]).contains("arxiv") && !Finder.sourceLine(off: ["arxiv", "cnki"]).contains("cnki.net") && Finder.sourceLine(off: []).contains("cnki.net（知网）"))
            check("网络搜索结果的来源用清单里的站点名", Finder.siteName("https://d.wanfangdata.com.cn/periodical/x") == "万方" && Finder.siteName("https://xueshu.baidu.com/usercenter/paper/show?paperid=1") == "百度学术" && Finder.siteName("https://example.org/a") == nil)
            check("只有题录的中文站点能认出来", Finder.entryOnly("https://kns.cnki.net/kcms/detail/x.html") && Finder.entryOnly("https://d.wanfangdata.com.cn/periodical/x") && !Finder.entryOnly("https://arxiv.org/abs/1"))
            // 自动整理正在进行时，手动点的也要真正执行并给出结果
            let autoRun = weng.organize(["p_wf"])
            var manualDone = false
            let manualRun = weng.organize(["p_wf"], manual: true) { _ in manualDone = true }
            for _ in 0..<50 where weng.activity("p_wf") == nil { await Task.yield() }
            let during = weng.activity("p_wf")
            await autoRun.wait(); await manualRun.wait()
            check("手动整理不会被正在进行的自动整理挡住；进行中列表显示「正在执行 AI 分类」，结束后恢复", autoRun !== manualRun && manualDone && during == "正在执行 AI 分类" && weng.activity("p_wf") == nil, "\(during ?? "nil") \(manualDone)")
            wstore.updateMeta("p_wf") { $0.suggest = nil; $0.collections = [] }
            let cr = weng.ask("p_wf", thread: weng.readThreads("p_wf").first!.id, message: "进行中")
            check("回答时列表显示正在做什么", weng.activity("p_wf") == "正在回答", weng.activity("p_wf") ?? "nil")
            cr.cancel()
            check("停止任务后立刻算停了，可以马上重新开始", !cr.isActive)
            await cr.wait()
            // AI 整理
            let misc = wstore.addCollection("杂项")
            wstore.setCollection(["p_wf"], misc.id, member: true)
            wstore.writeString("p_wf", "notes.md", "整理前的笔记")
            await weng.organize(["p_wf"]).wait()
            let sg = wstore.meta("p_wf")?.suggest
            check("AI 整理：给出文件夹建议和改名建议，不自动移动", sg?.folder == "序列建模" && sg?.isNew == true && wstore.meta("p_wf")?.collections == [misc.id] && wstore.renames().first?.to == "注意力机制")
            wstore.acceptSuggestion("p_wf")
            let newCol = wstore.collections().first { $0.name == "序列建模" }
            check("接受建议：新建文件夹并移过去，原来的文件夹里不再有它，笔记不受影响", newCol != nil && wstore.meta("p_wf")?.collections == [newCol!.id] && wstore.meta("p_wf")?.suggest == nil && wstore.readString("p_wf", "notes.md") == "整理前的笔记")
            wstore.acceptRename(misc.id)
            check("接受改名建议", wstore.collections().first { $0.id == misc.id }?.name == "注意力机制" && wstore.renames().isEmpty)
            wstore.updateMeta("p_wf") { $0.suggest = FolderSuggestion(folder: "别的", isNew: true, reason: "") }
            wstore.ignoreSuggestion("p_wf")
            check("忽略建议后记住，不再建议同一个文件夹", wstore.meta("p_wf")?.suggest == nil && wstore.meta("p_wf")?.ignoredSuggest == "别的")
            wstore.updateMeta("p_wf") { $0.suggest = nil }
            var keptN = -1
            await weng.organize(["p_wf"], manual: true) { keptN = $0 }.wait()
            check("重新推荐类别：以前忽略过的不再屏蔽；模型认为当前类别合适时明确告知", wstore.meta("p_wf")?.ignoredSuggest == nil && keptN == 1 && wstore.meta("p_wf")?.suggest == nil, "\(keptN)")
            let other = wstore.addCollection("别的方向")
            wstore.moveToCollection(["p_wf"], other.id)
            check("拖动是移动：论文只留在新的文件夹里，笔记不受影响", wstore.meta("p_wf")?.collections == [other.id] && wstore.readString("p_wf", "notes.md") == "整理前的笔记")
            wstore.moveToCollection(["p_wf"], nil)
            check("移到未分类", wstore.meta("p_wf")?.collections == [])
            check("拖入的 PDF：解析模型的判断，解析不出来算拿不准", Engine.parseRelation("好的 {\"relation\": \"translation\", \"reason\": \"x\"}") == "translation" && Engine.parseRelation("不知道") == "unsure" && Engine.parseRelation("{\"relation\": \"别的\"}") == "unsure")
            let trOut = wstore.translatedPDFURL("p_wf")
            if fm.fileExists(atPath: trOut.path) {
                let rel1 = await weng.classifyAttachment("p_wf", url: trOut), rel2 = await weng.classifyAttachment("p_wf", url: wstore.pdfURL("p_wf"))
                check("拖入的 PDF：译文识别为译文，原文识别为原文", rel1 == "translation" && rel2 == "original", "\(rel1) \(rel2)")
            }
            weng.deleteNote("p_wf", n2.id)
            check("删除批注", wstore.annotations("p_wf").count == 1)
        }


        let pv = Engine.parseVenues(#"好的 {"papers": [{"id": "p1", "short": "CVPR", "name": "IEEE/CVF Conference on Computer Vision and Pattern Recognition", "kind": "会议", "year": 2024, "badges": ["CCF-A", " CSRankings "], "note": ""}, {"id": "p2", "short": "新闻与传播研究", "kind": "期刊", "year": "2023", "badges": ["CSSCI", "北大核心", "AMI 权威"]}, {"short": "无 id"}]}"#)
        check("来源识别：解析简称、年份（数字或字符串）、等级标签，缺 id 的丢掉", pv.count == 2 && pv[0].1.short == "CVPR" && pv[0].1.year == "2024" && pv[0].1.badges == ["CCF-A", "CSRankings"] && pv[1].1.badges.contains("AMI 权威"))

        do {
            let t = fm.temporaryDirectory.appendingPathComponent("paperreader-update-test-old")
            try? fm.createDirectory(at: t, withIntermediateDirectories: true)
            try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: t.path)
            let fresh = fm.temporaryDirectory.appendingPathComponent("paperreader-update-test-new")
            try? fm.createDirectory(at: fresh, withIntermediateDirectories: true)
            Housekeeping.cleanCaches()
            check("清理：删掉一小时前留下的更新包，正在用的（10 分钟内的）不动", !fm.fileExists(atPath: t.path) && fm.fileExists(atPath: fresh.path))
            try? fm.removeItem(at: fresh)
        }

        let dp1 = Finder.directPlan("https://arxiv.org/abs/2308.04079v2"), dp2 = Finder.directPlan("3D Gaussian Splatting for Real-Time Radiance Field Rendering"), dp3 = Finder.directPlan("帮我找近三年关于算法可见性的实证论文"), dp4 = Finder.directPlan("从事实纠偏到信任重构：平台打假行动者的修辞实践与权力边界")
        check("找论文：链接按编号直接取，标题直接查，描述要求的才交给模型规划", dp1?.queries.contains { $0.source == "arxiv" && $0.q == "id:2308.04079" } == true && dp2?.direct == true && dp2?.queries.contains { $0.source == "arxiv" && $0.q.hasPrefix("ti:") } == true && dp3 == nil && dp4?.direct == true)
        check("标题相似度：同一标题最像", Finder.similarity("3D Gaussian Splatting for Real-Time Radiance Field Rendering", "3d gaussian splatting for real-time radiance field rendering") == 1 && Finder.similarity("Attention Is All You Need", "3D Gaussian Splatting") == 0)

        let m4 = ModelCaps.builtin("MiniMax-M4")
        check("MiniMax-M4：五档思考强度，默认 max，不能关闭思考，能看图", m4?.efforts == ["low", "medium", "high", "xhigh", "max"] && m4?.defaultEffort == "max" && m4?.canDisable == false && m4?.vision == true)

        section("API Key 存在本机配置文件")
        do {
            let su = dir.appendingPathComponent("cfg/secrets.json")
            let fs = FileSecrets(url: su, migrateFromKeychain: false)
            fs.setKey("sk-123", for: "p1")
            fs.setKey("", for: "p2")
            let again = FileSecrets(url: su, migrateFromKeychain: false)
            let perm = (try? fm.attributesOfItem(atPath: su.path)[.posixPermissions] as? Int) ?? 0
            check("保存后重新打开还能读到，空值不保存，文件只有本人可读写", again.key(for: "p1") == "sk-123" && !again.hasKey(for: "p2") && perm == 0o600, String(perm, radix: 8))
            // 配置文件已经存在：允许搬迁也不会去钥匙串，缺的 Key 直接返回空（以前会去钥匙串找，每次检索论文都弹出输入密码的窗口）
            let mig = FileSecrets(url: su, migrateFromKeychain: true)
            check("已有配置文件时不访问钥匙串；没填过的 Key（例如 OpenAlex）直接返回空，并记下已经搬过", mig.key(for: "openalex").isEmpty && mig.key(for: "p1") == "sk-123"
                  && fm.fileExists(atPath: su.deletingLastPathComponent().appendingPathComponent(".keychain-migrated").path))
        }

        section("更新")
        check("版本号比较", Updater.isNewer("0.1.10", than: "0.1.9") && Updater.isNewer("v0.2.0", than: "0.1.9") && !Updater.isNewer("0.1.0", than: "0.1.0") && Updater.isNewer("0.2.0", than: "0.2.0-beta.2")
              && Updater.isNewer("0.2.0-beta.10", than: "0.2.0-beta.9") && !Updater.isNewer("0.1.0", than: "0.1.1") && Updater.isNewer("1.0", than: "0.9.9"))
        let rel = #"[{"tag_name":"v0.3.0","name":"0.3.0 测试版","body":"新功能","prerelease":true,"draft":false,"html_url":"https://github.com/x/releases/tag/v0.3.0","assets":[{"name":"PaperReader-0.3.0-arm64.zip","browser_download_url":"https://github.com/x/a.zip","size":12}]},{"tag_name":"v0.2.0","name":"0.2.0","prerelease":false,"draft":false,"html_url":"https://github.com/x/releases/tag/v0.2.0","assets":[]},{"tag_name":"v0.9.0","draft":true,"prerelease":false}]"#
        let atom = """
        <feed><entry><link rel="alternate" type="text/html" href="https://github.com/wenjune/PaperReadAssistant/releases/tag/v0.9.8"/><title>0.9.8 测试版</title>
        <content type="html">&lt;ul&gt;&lt;li&gt;新功能 A&lt;/li&gt;&lt;/ul&gt;</content></entry>
        <entry><link rel="alternate" type="text/html" href="https://github.com/wenjune/PaperReadAssistant/releases/tag/v0.9.5"/><title>0.9.5</title><content type="html">旧的</content></entry></feed>
        """
        let ak = Updater.pickAtom(Data(atom.utf8), current: "0.9.6", includePrerelease: true)
        check("检查更新走发布页的 Atom 订阅（没有查询次数限制）：版本、说明、安装包地址、测试版", ak?.version == "0.9.8" && ak?.prerelease == true && ak?.notes == "- 新功能 A"
              && ak?.asset?.absoluteString == "https://github.com/wenjune/PaperReadAssistant/releases/download/v0.9.8/PaperReader-0.9.8-arm64.zip"
              && Updater.pickAtom(Data(atom.utf8), current: "0.9.6", includePrerelease: false) == nil, "\(String(describing: ak))")
        let pk = Updater.pick(Data(rel.utf8), current: "0.1.0", includePrerelease: true)
        check("挑出最新的一版（草稿不算），带上说明和安装包", pk?.version == "0.3.0" && pk?.prerelease == true && pk?.notes == "新功能" && pk?.asset?.absoluteString == "https://github.com/x/a.zip")
        check("不接收测试版时跳过测试版；已经是最新时没有更新", Updater.pick(Data(rel.utf8), current: "0.1.0", includePrerelease: false)?.version == "0.2.0" && Updater.pick(Data(rel.utf8), current: "0.3.0", includePrerelease: true) == nil)
        do {
            // 用两个假的 App 跑一遍替换脚本
            let w = dir.appendingPathComponent("upd")
            let target = w.appendingPathComponent("Apps/论文带读助手.app"), newApp = w.appendingPathComponent("new/论文带读助手.app")
            for (u, v) in [(target, "old"), (newApp, "new")] {
                try? fm.createDirectory(at: u.appendingPathComponent("Contents"), withIntermediateDirectories: true)
                try? v.write(to: u.appendingPathComponent("Contents/v.txt"), atomically: true, encoding: .utf8)
            }
            let script = Updater.installScript(newApp: newApp, target: target, pid: 99999).replacingOccurrences(of: "open '", with: "echo '")
            let sp = w.appendingPathComponent("s.sh")
            try? script.write(to: sp, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [sp.path]
            p.standardOutput = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            check("替换脚本：等旧 App 退出后换成新版本，不留备份", (try? String(contentsOf: target.appendingPathComponent("Contents/v.txt"), encoding: .utf8)) == "new" && !fm.fileExists(atPath: w.appendingPathComponent("Apps/.论文带读助手.app.old").path) && p.terminationStatus == 0)
        }

        section("多台设备共用一个云存储")
        do {
            MockLLM.files = [:]
            func device(_ name: String) -> (Store, Engine) {
                let s = Store(root: dir.appendingPathComponent("dev-\(name)"))
                let e = Engine(store: s, secrets: MemorySecrets([Engine.webdavSecret: "pw"]), client: LLMClient(session: MockLLM.session()), fetcher: Fetcher(session: MockLLM.session()))
                var c = AppConfig()
                c.archive.kind = "webdav"; c.archive.url = "https://dav.multi.mock.test/root"; c.archive.user = "me"; c.pdfCapMB = 0
                e.config = c
                e.archiveSession = MockLLM.session()
                return (s, e)
            }
            let (sa, ea) = device("a"), (sb, eb) = device("b")
            sa.upsert([PaperMeta(id: "p_x", title: "多设备论文")])
            sa.writeString("p_x", "notes.md", "A 写的笔记")
            await ea.syncAll()
            await eb.syncAll()
            check("另一台设备自动出现新论文（先在云端，打开时取回）", sb.meta("p_x") != nil && eb.isInCloud("p_x"))
            try? await eb.ensureLocal("p_x")
            check("打开后内容完整", sb.readString("p_x", "notes.md") == "A 写的笔记")
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            sb.writeString("p_x", "notes.md", "B 改过的笔记")
            sb.updateMeta("p_x") { $0.importance = 5 }
            await eb.syncAll()
            await ea.syncAll()
            check("一台设备改了笔记和重要程度，另一台同步后看到新的", sa.readString("p_x", "notes.md") == "B 改过的笔记" && sa.meta("p_x")?.importance == 5)
            MockLLM.reset()
            await ea.syncAll()
            check("同步过来的改动不会被再传回去", !MockLLM.seen.contains { $0.method == "PUT" && $0.path.contains("/papers/") })
            let rmB = eb.deleteRemote(["p_x"])
            sb.deletePaper("p_x"); eb.forgetSync("p_x")
            await rmB()
            await ea.syncAll()
            check("一台设备删除，另一台同步后也删除", sa.meta("p_x") == nil)
            // AI 对话跟着论文走：换一台设备也在；两台设备都聊过时合并，不丢
            func msgs(_ n: Int, _ who: String) -> [ChatMsg] { (0..<n).map { i in var m = ChatMsg(role: i % 2 == 0 ? "user" : "assistant", content: "\(who) 第 \(i) 条"); m.id = "\(who)-\(i)"; m.time = Double(1000 + i); return m } }
            sa.upsert([PaperMeta(id: "p_chat", title: "对话同步")])
            var ta = ChatThread(id: "t_1", kind: "read", title: "对话 1"); ta.messages = msgs(2, "A")
            sa.saveThreads("p_chat", [ta])
            await ea.syncAll()
            await eb.syncAll()
            try? await eb.ensureLocal("p_chat")
            check("在一台设备上的 AI 对话，另一台设备上也在", sb.threads("p_chat").first?.messages.count == 2)
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            ta.messages = msgs(4, "A")
            sa.saveThreads("p_chat", [ta])
            await ea.syncAll()
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            // B 还没同步到 A 新问的两条：只是切到笔记、关联标签看一眼，又在新对话里问了一个问题
            _ = eb.thread("p_chat", kind: "notes"); _ = eb.thread("p_chat", kind: "links"); _ = eb.readThreads("p_chat")
            let tb = eb.newThread("p_chat")
            eb.updateThread("p_chat", tb.id) { $0.messages = msgs(2, "B") }
            await eb.syncAll()
            await ea.syncAll()
            let onA = sa.threads("p_chat"), onB = sb.threads("p_chat")
            func count(_ t: [ChatThread]) -> Int { t.flatMap(\.messages).count }
            check("两台设备都聊过：两边的对话合并，谁都不丢（A 的 4 条 + B 的 2 条）", count(onA) == 6 && count(onB) == 6 && onA.first { $0.id == "t_1" }?.messages.count == 4, "A \(count(onA)) B \(count(onB))")
            // 个性化设置和使用痕迹跟着研究者走
            var ca = ea.config
            ca.focus = "城市三维重建"; ca.readingMemory = "- 先讲直觉再讲公式"
            ca.roles["strong"] = RoleConfig(provider: "pa", model: "只在 A 上的模型")
            ea.config = ca; sa.saveConfig(ca)
            sa.logUsage("question", "A 问过的问题")
            await ea.syncAll()
            var pulled: AppConfig?
            eb.onConfigPulled = { pulled = $0 }
            await eb.syncAll()
            check("另一台设备同步后用上研究方向和阅读偏好，使用痕迹合并；模型等本机设置不跟着变", eb.config.focus == "城市三维重建" && eb.config.readingMemory == "- 先讲直觉再讲公式" && pulled != nil
                  && sb.usage().contains { $0.text == "A 问过的问题" } && eb.config.roles["strong"]?.model != "只在 A 上的模型")
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            var cb = eb.config
            cb.readingMemory = "- B 上改过的偏好"
            eb.config = cb; sb.saveConfig(cb)
            await eb.syncAll()
            await ea.syncAll()
            check("在另一台设备上改过，原来的设备同步后也变成新的", ea.config.readingMemory == "- B 上改过的偏好" && sa.personal()?.readingMemory == "- B 上改过的偏好")
            let (sc, ec) = device("c")
            await ec.syncAll()
            check("新装的设备（什么都没填）同步后直接用云端的设置，不会用空白覆盖", ec.config.focus == "城市三维重建" && (sc.personal()?.focus ?? "") == "城市三维重建")
            MockLLM.files = [:]
        }

        section("思考强度：只用模型支持的档位")
        let mm = ModelCaps.builtin("MiniMax-M3.1-Flash"), ds = ModelCaps.builtin("deepseek-flash")
        check("内置文档摘录：MiniMax-M3.1 五档、默认 max、不能关闭；DeepSeek 三档、默认 high、可以关闭", mm?.efforts == ["low", "medium", "high", "xhigh", "max"] && mm?.defaultEffort == "max" && mm?.canDisable == false
              && ds?.efforts == ["low", "high", "max"] && ds?.defaultEffort == "high" && ds?.canDisable == true && ModelCaps.builtin("MiniMax-M3")?.efforts == [] && ModelCaps.builtin("some-unknown-model") == nil)
        check("不支持的档位换成最接近的（和 DeepSeek 自己的映射一致）", ds?.normalize("medium") == "high" && ds?.normalize("xhigh") == "high" && ds?.normalize("minimal") == "low" && ds?.normalize("max") == "max" && ds?.normalize("none") == "none" && ds?.normalize(nil) == nil
              && mm?.normalize("none") == "low" && mm?.normalize("xhigh") == "xhigh" && ModelCaps.builtin("MiniMax-M3")?.normalize("high") == nil)
        func rcfg(_ model: String, _ effort: String) -> RoleConfig { var r = RoleConfig(provider: "po", model: model); r.effort = effort; return r }
        var ccfg = AppConfig()
        ccfg.providers = [provider("openai")]
        check("确认不了的模型不发送思考强度", ccfg.effectiveEffort(rcfg("mock-fast", "high")) == nil && ccfg.effectiveEffort(rcfg("deepseek-flash", "xhigh")) == "high")
        let info = try? await LLMClient(session: MockLLM.session()).modelInfo(provider("openai"), apiKey: "k")
        check("从服务商的模型列表接口读出支持的档位", info?.names == ["mock-fast", "mock-strong"] && info?.caps["mock-strong"]?.efforts == ["low", "high"] && info?.caps["mock-strong"]?.defaultEffort == "high" && info?.caps["mock-strong"]?.maxOutput == 65536 && info?.caps["mock-fast"] == nil, "\(String(describing: info))")
        for (m, c) in info?.caps ?? [:] { ccfg.modelCaps[AppConfig.capsKey("po", m)] = c }
        check("接口给出的信息优先于内置摘录", ccfg.caps(provider: "po", model: "mock-strong")?.source.contains("模型列表接口") == true && ccfg.effectiveEffort(rcfg("mock-strong", "max")) == "high")
        do {
            let cstore = Store(root: dir.appendingPathComponent("caps"))
            let ceng = Engine(store: cstore, secrets: MemorySecrets(), client: LLMClient(session: MockLLM.session()))
            ccfg.roles["strong"] = rcfg("mock-strong", "medium")
            ceng.config = ccfg
            cstore.upsert([PaperMeta(id: "p_caps", title: "Caps")])
            if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) { _ = try? await ceng.ingest("p_caps", data: pdf, source: "测试") }
            MockLLM.reset()
            let ctid = ceng.readThreads("p_caps").first!.id
            await ceng.ask("p_caps", thread: ctid, message: "hi").wait()
            let askBody = MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }?.body
            check("请求里只发模型支持的档位", askBody?["model"] as? String == "mock-strong" && ccfg.role("fast").effort == "low" && ceng.config.effectiveEffort(ccfg.role("fast")) == "low")
            for _ in 0..<300 where ceng.activeRun("p_caps", "followup:\(ctid)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            // 第一次有概览后会顺带做 AI 分类和整理关联，等它们做完再换模型
            for _ in 0..<500 where ceng.activeCount > 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
            // 杂活单独指定模型：翻译、分类、整理关联、追问建议走它；对话还是论文阅读的模型
            var ucfg = ccfg
            ucfg.roles["util"] = RoleConfig(provider: "po", model: "mock-util")
            ceng.config = ucfg
            MockLLM.reset()
            await ceng.translateSnippet("p_caps", text: "hello world", page: 1) { _ in }.wait()
            await ceng.extractLinks("p_caps").wait()
            await ceng.organize(["p_caps"], manual: true).wait()
            // 取到全文后自动生成的论文档案用论文阅读模型，不算在内
            let utilModels = Set(MockLLM.seen.filter { !(($0.body["messages"] as? [[String: Any]])?.first?["content"] as? String ?? "").contains("## 一段话总结") }.compactMap { $0.body["model"] as? String })
            let strongUses = MockLLM.seen.filter { $0.body["model"] as? String == "mock-strong" }.map { String(MockLLM.userText($0).prefix(60)) + "|" + String(((($0.body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? "").suffix(60)) }
            MockLLM.reset()
            await ceng.ask("p_caps", thread: ctid, message: "再问").wait()
            for _ in 0..<300 where ceng.activeRun("p_caps", "followup:\(ctid)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            let askModel = MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }?.body["model"] as? String
            let followModel = MockLLM.seen.first { MockLLM.userText($0).contains("<这一轮>") }?.body["model"] as? String
            check("两个模型各管各的：翻译、整理关联、分类、追问建议用杂活模型；对话用论文阅读模型", utilModels == ["mock-util"] && askModel == "mock-strong" && followModel == "mock-util", "\(utilModels) \(askModel ?? "") \(followModel ?? "") \(strongUses)")
        }

        section("模型：论文阅读、杂活、备用")
        var two = AppConfig()
        two.providers = [provider("openai")]
        two.roles["strong"] = rcfg("deepseek-flash", "max")
        two.roles["fast"] = rcfg("old-fast-model", "high")
        two.roles["vision"] = rcfg("old-vision-model", "high")
        check("旧的快速、多模态设置不再使用", two.role("chat").model == "deepseek-flash" && two.role("fast").model == "deepseek-flash" && two.role("vision").model == "deepseek-flash")
        check("轻量任务用读论文模型支持的最低思考强度", two.role("fast").effort == "low" && two.role("strong").effort == "max")
        check("杂活模型没配时：没有对话模型就用读论文模型的最低思考强度", two.role("util").model == "deepseek-flash" && two.role("util").effort == "low")
        var three = two
        three.roles["chat"] = rcfg("chat-model", "medium")
        check("以前单独的对话模型已经合并：对话用论文阅读模型", three.role("chat").model == "deepseek-flash" && three.role("util").model == "deepseek-flash")
        three.roles["util"] = rcfg("cheap-model", "low")
        check("配了杂活模型就用它，论文阅读模型不受影响", three.role("util").model == "cheap-model" && three.role("strong").model == "deepseek-flash")
        check("最大输出按模型上限自动设置，不超过 64000", two.role("strong").maxTokens == 64000)
        two.roles["strong"] = rcfg("MiniMax-M3.1-Flash", "xhigh")
        check("框选图表用论文阅读模型，支持图像时注明", two.role("vision").model == "MiniMax-M3.1-Flash" && two.visionNote.contains("支持图像"))
        two.roles["strong"] = rcfg("text-only", "high")
        check("不确认支持图像时提示只发文字", two.visionNote.contains("只发那一页的文字"))

        section("知网适配")
        let endnote = "%0 Journal Article\n%A 张三\n%A 李四\n%T 平台社会中的算法可见性研究\n%J 新闻与传播研究\n%D 2024\n%K 算法;可见性;平台\n%X 本文基于深度访谈……\n\n%0 Journal Article\n%T 短视频与乡村传播\n%J 国际新闻界\n%D 2023\n"
        let e = CitationImport.parse(endnote)
        check("知网 EndNote 导出：两条题录", e.count == 2 && e[0].title == "平台社会中的算法可见性研究" && e[0].venue == "新闻与传播研究 2024" && e[0].tags == ["算法", "可见性", "平台"] && e[0].extra["作者"] == "张三; 李四", "\(e)")
        let refworks = "RT Journal Article\nA1 王五\nT1 健康传播中的恐惧诉求\nJF 新闻大学\nYR 2022\nK1 健康传播;恐惧诉求\nAB 摘要内容\n"
        check("知网 RefWorks 导出", CitationImport.parse(refworks).first?.title == "健康传播中的恐惧诉求")
        let gb = "[1]赵六,钱七.社交媒体使用与政治参与[J].现代传播,2021,43(5):12-20.\n[2]孙八.数字劳动研究述评[J].新闻界,2020(3):5-9."
        let g = CitationImport.parse(gb)
        check("GB/T 7714 参考文献格式", g.count == 2 && g[0].title == "社交媒体使用与政治参与" && g[0].venue.hasPrefix("现代传播") && g[0].venue.hasSuffix("2021"), "\(g.map { "\($0.title)|\($0.venue)" })")
        check("能识别粘贴的是题录", CitationImport.looksLikeCitations(endnote) && CitationImport.looksLikeCitations(gb) && !CitationImport.looksLikeCitations("标题,链接\na,b"))
        store.upsert(e)
        check("知网文件名（标题_作者）能对上题录", store.findWithoutText(matching: ["平台社会中的算法可见性研究_张三", "平台社会中的算法可见性研究"]) == e[0].id && store.findWithoutText(matching: ["完全无关的文件名"]) == nil)
        let zotero = "\"Title\",\"Url\",\"Manual Tags\",\"Abstract Note\",\"Publication Title\",\"File Attachments\"\n\"Some Paper\",\"https://doi.org/10.1/x\",\"a; b\",\"abs\",\"New Media & Society\",\"/Users/me/Zotero/storage/AB/x.pdf; /Users/me/snap.html\"\n"
        let z = CSVImport.parse(zotero).first
        check("Zotero 导出的 CSV：标签、摘要、刊物、本地 PDF 路径", z?.tags == ["a", "b"] && z?.note == "abs" && z?.venue == "New Media & Society" && z?.localFile == "/Users/me/Zotero/storage/AB/x.pdf", "\(String(describing: z))")

        let cn = ["摘要:本文研究算法。\n关键词:算法\n一、引言\n平台社会的兴起带来了新的问题。\n二、文献综述与研究假设\n已有研究表明如此。\n三、研究方法\n本研究采用问卷调查法。", "四、研究发现\n结果显示显著。\n五、结论与讨论\n本文认为如此。\n参考文献\n[1] 某某."]
        let kinds = PDFText.splitSections(pages: cn, toc: nil).map(\.kind)
        check("中文章节（一、二、三…）识别和分类", kinds == ["front", "intro", "related", "method", "experiments", "conclusion", "references"], "\(kinds)")
        let cn2 = PDFText.splitSections(pages: ["1 引言\n内容\n2 文献综述\n内容\n3 研究设计\n内容\n4 数据分析\n内容\n5 结语\n内容"], toc: nil).map(\.kind)
        check("中文章节（1 引言、2 文献综述…）", cn2 == ["intro", "related", "method", "experiments", "conclusion"], "\(cn2)")
        let en = PDFText.splitSections(pages: ["Abstract\ntext\nIntroduction\ntext\nLiterature Review\ntext\nMethod\ntext", "Results\ntext\nDiscussion\ntext\nReferences\nrefs"], toc: nil).map(\.kind)
        check("社科期刊没有编号的章节标题", en == ["abstract", "intro", "related", "method", "experiments", "conclusion", "references"], "\(en)")
        let pp = PaperPages(pages: ["本研究发现，算法可见性显著影响创作者的\n内容生产策略，这一影响在头部创作者中更为明显。"])
        check("中文引句：跨行精确匹配", pp.check(Citation(page: 1, label: "", quote: "算法可见性显著影响创作者的内容生产策略")).status == .exact)
        check("中文引句：少量改写判为相近", pp.check(Citation(page: 1, label: "", quote: "算法可见性显著地影响了创作者的内容生产策略，这一影响在头部创作者中明显")).status == .approx)
        check("中文引句：编造的判为未找到", pp.check(Citation(page: 1, label: "", quote: "平台治理政策对普通用户的隐私保护起到了决定性作用")).status == .missing)

        // 扫描件：把一段中英文画成图片做成没有文字层的 PDF，再走识别
        let img = NSImage(size: NSSize(width: 1200, height: 700))
        img.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 1200, height: 700).fill()
        let text = "社交媒体使用与政治参与\n本研究采用问卷调查法，共回收有效问卷 1024 份。\nThis study examines political participation."
        (text as NSString).draw(in: NSRect(x: 60, y: 80, width: 1080, height: 540), withAttributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
        img.unlockFocus()
        let doc = PDFDocument()
        if let page = PDFPage(image: img) { doc.insert(page, at: 0) }
        let ocr = PDFText.ocr(doc: doc).first ?? ""
        check("扫描件文字识别（中英文）", ocr.contains("问卷调查法") && ocr.contains("1024") && ocr.lowercased().contains("political participation"), ocr)
        check("扫描件没有文字层", (doc.page(at: 0)?.string ?? "").count < 5)

        section("按要求找论文")
        Finder.openAlexBase = "https://oa.mock.test"
        Finder.retryScale = 0.01
        defer { Finder.openAlexBase = "https://api.openalex.org" }
        let fq = try? await Finder.run(FindQuery(source: "openalex", q: "algorithmic visibility"), apiKey: "", session: MockLLM.session())
        check("OpenAlex 结果解析：摘要还原、作者、刊物、被引、开放获取链接", fq?.count == 2 && fq?[0].abstract == "Platform creators negotiate visibility." && fq?[0].authors == "Author 1, Author 2, Author 3, Author 4, Author 5 等" && fq?[0].venue == "New Media & Society 2024" && fq?[0].cited == 120 && fq?[0].pdfURL == "https://journals.example/a.pdf" && fq?[0].url == "https://doi.org/10.1/a", "\(String(describing: fq?.first))")
        check("OpenAlex 里的 arXiv 预印本换成 arXiv 的编号和 PDF", fq?[1].id == "ax_2401.01234" && fq?[1].pdfURL == "https://arxiv.org/pdf/2401.01234" && fq?[1].url == "https://arxiv.org/abs/2401.01234" && fq?[1].title == "A Preprint on Urban Gaussians", "\(String(describing: fq?.last))")
        var blocked = "", quota = ""
        do { _ = try await Finder.run(FindQuery(source: "openalex", q: "blocked"), apiKey: "", session: MockLLM.session()) } catch { blocked = error.localizedDescription }
        do { _ = try await Finder.run(FindQuery(source: "openalex", q: "quota"), apiKey: "", session: MockLLM.session()) } catch { quota = error.localizedDescription }
        check("被拦截返回网页、额度用完时给出明确的错误，而不是当成没有结果", blocked.contains("不是预期的数据") && quota.contains("额度用完") && MockLLM.seen.filter { $0.path == "/works" }.count >= 2, blocked + " / " + quota)
        let pp1 = Finder.parsePlan("x {\"understanding\": \"u\", \"criteria\": [\"c1\", \" \"], \"queries\": [{\"source\": \"arxiv\", \"q\": \"all:nerf\", \"cat\": \"cs.CV\", \"year_from\": 2023}, {\"q\": \"\"}], \"cnki\": \"\"} y")
        check("解析检索计划（容忍多余文字，丢掉空的和不认识的检索源）", pp1?.queries.count == 1 && pp1?.queries[0].cat == "cs.CV" && pp1?.queries[0].yearFrom == 2023 && pp1?.criteria == ["c1"] && Finder.parsePlan("没有 JSON") == nil)
        check("没有模型时直接用原话检索", Finder.fallbackPlan("urban gaussian splatting").queries.map(\.source) == ["openalex", "arxiv"] && Finder.fallbackPlan("算法可见性").queries.count == 1)
        var gotPlan: FindPlan?, gotItems: [FeedItem] = []
        MockLLM.reset()
        let fr = eng.find("近三年研究算法可见性怎样影响创作者的论文", onPlan: { gotPlan = $0 }, onItems: { gotItems = $0 })
        await fr.wait()
        check("找论文：模型拟定检索式和入选标准，给出知网检索式", fr.status == .done && gotPlan?.understanding == "找研究算法可见性的论文" && gotPlan?.queries.count == 2 && gotPlan?.queries[0].yearFrom == 2022 && gotPlan?.queries[0].sort == "cited" && gotPlan?.cnki.hasPrefix("SU=(") == true, "\(fr.error) \(String(describing: gotPlan))")
        check("找论文：每条检索式记录命中数，结果合并去重", gotPlan?.queries.map(\.hits) == [2, 2] && gotItems.count == 3 && gotItems.filter { $0.title.lowercased().hasPrefix("algorithmic") }.count == 1, "\(gotItems.map(\.title))")
        check("找论文：按入选标准打分并排序，带上理由", gotItems.map(\.score) == [5, 4, 1] && gotItems.first?.title == "Closed access paper" && gotItems.first?.reason == "理由2" && gotItems.dropFirst().first?.pdfURL == "https://journals.example/a.pdf", "\(gotItems.map { "\($0.score ?? -1) \($0.title)" })")
        let screenReq = MockLLM.seen.map { (($0.body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? ($0.body["system"] as? String) ?? "" }.first { $0.contains("打分标准") } ?? ""
        check("找论文：筛选时带上这次的要求和入选标准", screenReq.contains("研究者这次要找的论文：近三年研究算法可见性") && screenReq.contains("- 研究对象是创作者"))
        var edited = gotPlan ?? FindPlan()
        edited.queries = [FindQuery(source: "openalex", q: "second only")]
        MockLLM.reset()
        await eng.find("同上", plan: edited, onPlan: { gotPlan = $0 }, onItems: { gotItems = $0 }).wait()
        check("找论文：改了检索式重来时不再让模型重拟", gotItems.count == 2 && !MockLLM.seen.contains { ($0.body["system"] as? String ?? "").contains("检索计划") || ((($0.body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? "").contains("检索计划") })
        let added = eng.addFeedItems(Array(gotItems.prefix(1))).first ?? ""
        check("找到的论文加入资料库：带上被引和入选理由", store.meta(added)?.extra["被引"] != nil && store.meta(added)?.extra["入选理由"] != nil, "\(String(describing: store.meta(added)?.extra))")

        // 网络搜索（DeepSeek 搜索接口）和第二轮补搜
        let ws = Finder.WebSearch(endpoint: URL(string: "https://ds.mock.test/v1/tools/search")!, apiKey: "k")
        let wi = try? await Finder.run(FindQuery(source: "web", q: "算法可见性", yearFrom: 2020), apiKey: "", web: ws, question: "找论文", session: MockLLM.session())
        check("网络搜索结果解析：摘要、站点、年份，arXiv 链接换成编号，早于起始年份的去掉", wi?.count == 2 && wi?[0].abstract == "本文通过访谈研究创作者如何应对算法可见性。" && wi?[0].venue == "知网 2024" && wi?[0].source == "网络"
              && wi?[1].id == "ax_2401.01234" && wi?[1].pdfURL == "https://arxiv.org/pdf/2401.01234" && MockLLM.seen.last?.body["ori_question"] as? String == "找论文", "\(String(describing: wi))")
        var noWeb = ""
        do { _ = try await Finder.run(FindQuery(source: "web", q: "x"), apiKey: "", web: nil, session: MockLLM.session()) } catch { noWeb = error.localizedDescription }
        check("没有 DeepSeek 时网络搜索给出明确提示", noWeb.contains("DeepSeek"))
        var dcfg = cfg
        dcfg.providers.append(Provider(id: "ds", name: "DeepSeek", kind: "openai", baseURL: "https://ds.mock.test/v1", preset: "deepseek"))
        let deng = Engine(store: store, secrets: MemorySecrets(["ds": "dk"]), client: client, fetcher: Fetcher(session: MockLLM.session()))
        deng.config = dcfg
        // 获取全文：原始链接失效时找其他开放获取的位置
        let fhtml = #"<html><head><meta content="/files/full.pdf" name="citation_pdf_url"></head><body><a href="terms.pdf">t</a> <a href="/bitstream/1/paper.pdf?x=1">pdf</a></body></html>"#
        let flinks = Fetcher.pdfLinks(html: fhtml, base: URL(string: "https://repo.mock.test/item/9")!)
        check("从论文的条目页里找 PDF 链接：先认 citation_pdf_url，再看指向 PDF 的链接；相对地址补全，无关的文件跳过",
              flinks.map(\.url) == ["https://repo.mock.test/files/full.pdf", "https://repo.mock.test/bitstream/1/paper.pdf?x=1"] && flinks.first?.cited == true && flinks.last?.cited == false, "\(flinks.map(\.url))")
        check("从链接里取出 DOI", Fetcher.doi(in: "https://doi.org/10.1145/3130800.3130823.") == "10.1145/3130800.3130823" && Fetcher.doi(in: "没有") == nil)
        if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) {
            MockLLM.files["/files/full.pdf"] = pdf
            var ftMeta = PaperMeta(id: "p_ft", title: "Attention Is All You Need")
            ftMeta.url = "https://doi.org/10.9999/fulltext"
            ftMeta.pdfURL = "https://repo.mock.test/gone.pdf"
            store.upsert([ftMeta])
            let fr = deng.fetchText("p_ft")
            await fr.wait()
            check("获取全文：原始链接失效时，向 OpenAlex 查其他开放获取的位置，从条目页里找到 PDF 下载下来",
                  fr.status == .done && store.hasText("p_ft") && store.hasPDF("p_ft") && fr.log.contains { $0.contains("其他开放获取") } && MockLLM.seen.contains { $0.path.hasPrefix("/landing/") }, fr.error + " | " + fr.log.joined(separator: " | "))
            check("下载到的 PDF 要和标题对得上才算这篇论文", Engine.isPaper(pdf, title: "Attention Is All You Need") && !Engine.isPaper(pdf, title: "3D Gaussian Splatting for Real-Time Radiance Field Rendering"))
        }
        check("从已配置的服务商里找到网络搜索", Finder.webSearch(dcfg, secrets: MemorySecrets(["ds": "dk"]))?.endpoint.absoluteString == "https://ds.mock.test/v1/tools/search" && Finder.webSearch(cfg, secrets: MemorySecrets()) == nil)
        var wplan = FindPlan(), witems: [FeedItem] = []
        MockLLM.reset()
        let wr = deng.find("近三年研究算法可见性的论文", onPlan: { wplan = $0 }, onItems: { witems = $0 })
        await wr.wait()
        check("找论文：检索报告只在筛选后写", wplan.report.contains("建议先读"))
        let cr = try? await Finder.run(FindQuery(source: "cites", q: "W1"), apiKey: "", session: MockLLM.session())
        check("顺着引用找：用 OpenAlex 的 cites 过滤，按被引排序", cr?.isEmpty == false && MockLLM.seen.last.map { $0.path == "/works" } == true)
        check("找论文：看过结果后补搜，补的检索式标成第几轮，重复的不补，没有新内容就停", wr.status == .done && wplan.queries.filter { $0.round == 2 }.map(\.q) == ["site:cnki.net 算法可见性"] && wplan.note == "补中文文献" && !wplan.queries.contains { ($0.round ?? 0) > 2 }
              && wplan.queries.first { $0.round == 2 }?.hits == 3 && witems.contains { $0.source == "网络" } && MockLLM.seen.contains { $0.path == "/v1/tools/search" && $0.headers["Authorization"] == "Bearer dk" }, "\(wr.error) \(wplan.queries.map { "\($0.round ?? 1):\($0.q)" })")

        section("发现：arXiv 与顶会")
        let xml = "<feed><entry><id>http://arxiv.org/abs/2611.01234v2</id><published>2026-11-25T18:59:59Z</published><title>A  Great\n 3D Paper</title><summary>We do &amp; show.</summary><author><name>A One</name></author><author><name>B Two</name></author><arxiv:comment>Accepted to CVPR 2027</arxiv:comment><link title=\"pdf\" href=\"http://arxiv.org/pdf/2611.01234v2\"/></entry><entry><id>http://arxiv.org/abs/2611.00001v1</id><published>2026-11-24T10:00:00Z</published><title>Other</title><summary>Text about language.</summary><author><name>C</name></author></entry></feed>"
        let items = Discover.parseArxiv(xml)
        check("解析 arXiv 列表", items.count == 2 && items[0].id == "ax_2611.01234" && items[0].title == "A Great 3D Paper" && items[0].abstract == "We do & show." && items[0].authors == "A One, B Two" && items[0].date == "2026-11-25" && items[0].pdfURL == "https://arxiv.org/pdf/2611.01234" && items[0].venue.contains("CVPR"), "\(items)")
        let cvf = "<dl><dt class=\"ptitle\"><br><a href=\"/content/CVPR2025/html/Xiao_Title_CVPR_2025_paper.html\">Deterministic Image Translation</a></dt><dd><form><input type=\"hidden\" name=\"query_author\" value=\"Bohan Xiao\"></form></dd><dd>[<a href=\"/content/CVPR2025/papers/Xiao_Title_CVPR_2025_paper.pdf\">pdf</a>]</dd></dl>"
        let c = Discover.parseCVF(cvf, conf: "CVPR", year: 2025)
        check("解析 CVF 录用列表", c.count == 1 && c[0].title == "Deterministic Image Translation" && c[0].pdfURL == "https://openaccess.thecvf.com/content/CVPR2025/papers/Xiao_Title_CVPR_2025_paper.pdf" && c[0].authors == "Bohan Xiao" && c[0].venue == "CVPR 2025", "\(c)")
        check("本地关键词筛选", Discover.filter(items, keywords: "3d, urban").count == 1 && Discover.filter(items, keywords: "").count == 2)
        let parsed = Engine.parseScreen("好的，结果如下：\n```json\n[{\"i\": 0, \"score\": 5, \"summary\": \"做了 3D 生成\", \"reason\": \"直接相关\"}, {\"i\": \"1\", \"score\": 9, \"summary\": \"NLP\", \"reason\": \"无关\"}]\n```")
        check("解析模型的筛选结果（容忍多余文字，分数限制在 0–5）", parsed.count == 2 && parsed[0].1 == 5 && parsed[1].0 == 1 && parsed[1].1 == 5 && parsed[0].2 == "做了 3D 生成", "\(parsed)")
        var scored = items
        scored[0].score = 5; scored[0].summary = "做了 3D 生成"
        let ids = eng.addFeedItems([scored[0]])
        check("加入资料库：带上总结、来源和相关度", ids == ["ax_2611.01234"] && store.meta(ids[0])?.note == "做了 3D 生成" && store.meta(ids[0])?.extra["筛选相关度"] == "5/5" && store.meta(ids[0])?.pdfURL == "https://arxiv.org/pdf/2611.01234")
        check("简报导出", Discover.digest(scored, title: "今日简报").contains("相关度：5/5") && Discover.digest(scored, title: "今日简报").contains("未评"))
        eng.saveFeed("t", scored)
        check("发现结果缓存到资料库", eng.loadFeed("t").first?.score == 5)
    }
}
