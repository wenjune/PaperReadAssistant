import Foundation
import PaperCore
import PDFKit

extension Checks {
    static func provider(_ kind: String, minimax: Bool = false) -> Provider {
        Provider(id: kind == "anthropic" ? "pa" : "po", name: kind == "anthropic" ? "MockA" : "MockO", kind: kind,
                 baseURL: kind == "anthropic" ? "https://mock.test/anthropic" : "https://mock.test/v1")
    }

    static func llm() async {
        section("模型客户端（进程内模拟服务）")
        let client = LLMClient(session: MockLLM.session())
        client.backoffScale = 0
        let user = [LLMMessage(role: "system", text: "sys"), LLMMessage(role: "user", text: "<任务：测试>hi</任务>")]

        MockLLM.reset()
        var events = 0
        let counter = Counter()
        let r1 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "k1", model: "m", messages: user)) { _ in counter.inc() }
        events = counter.value
        check("OpenAI 兼容：流式文本", r1?.text.hasPrefix("## 模拟输出") == true && r1?.text.contains("<think>") == false, r1?.text ?? "nil")
        check("OpenAI 兼容：思考过程分离（reasoning_content 和 <think>）", r1?.thinking == "推理先读全文。", r1?.thinking ?? "")
        check("OpenAI 兼容：token 用量", r1?.usage == Usage(input: 1000, output: 200))
        check("流式回调多次触发", events > 5, "\(events)")
        check("鉴权头 Bearer", MockLLM.seen.last?.headers["Authorization"] == "Bearer k1")

        MockLLM.reset()
        let r2 = try? await client.stream(LLMRequest(provider: provider("anthropic"), apiKey: "k2", model: "m", messages: user, effort: "high"))
        check("Anthropic：流式文本与思考", r2?.text.hasPrefix("## 模拟输出") == true && r2?.thinking == "思考中先读全文。", "\(r2?.thinking ?? "")")
        check("Anthropic：用量", r2?.usage == Usage(input: 1000, output: 200))
        let s2 = MockLLM.seen.last
        check("Anthropic：路径 /v1/messages", s2?.path == "/anthropic/v1/messages", s2?.path ?? "")
        check("Anthropic 兼容服务：x-api-key 和 Bearer 都带", s2?.headers["x-api-key"] == "k2" && s2?.headers["Authorization"] == "Bearer k2")
        check("Anthropic：system 单独传、思考强度放 output_config", (s2?.body["system"] as? String) == "sys" && ((s2?.body["output_config"] as? [String: Any])?["effort"] as? String) == "high")

        MockLLM.reset()
        let r3 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "need-mct", messages: user))
        check("max_tokens 不被接受时自动改用 max_completion_tokens", r3 != nil && MockLLM.seen.count == 2 && MockLLM.seen.last?.body["max_completion_tokens"] != nil)
        MockLLM.reset()
        let r4 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "no-effort", messages: user, effort: "max"))
        check("思考强度不被接受时自动去掉", r4 != nil && MockLLM.seen.last?.body["reasoning_effort"] == nil)
        MockLLM.reset()
        let r5 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "rate-once", messages: user))
        check("429 限流后自动重试成功", r5 != nil && MockLLM.seen.count == 2)
        MockLLM.reset()
        var err = ""
        do { _ = try await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "fail500", messages: user)) } catch { err = error.localizedDescription }
        check("持续 500：重试 4 次后报错", MockLLM.seen.count == 5 && err.contains("500"), "\(MockLLM.seen.count) \(err)")
        let r6 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "cut-model", messages: user))
        check("识别输出被长度上限截断", r6?.cut == true)
        let r7 = try? await client.stream(LLMRequest(provider: provider("anthropic"), apiKey: "", model: "cut-model", messages: user))
        check("Anthropic 协议同样识别截断", r7?.cut == true)

        MockLLM.reset()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        _ = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "m", messages: [LLMMessage(role: "user", text: "看图", images: [png])]))
        let parts = (MockLLM.seen.last?.body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        check("OpenAI 图像输入格式", ((parts?.last?["image_url"] as? [String: Any])?["url"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        _ = try? await client.stream(LLMRequest(provider: provider("anthropic"), apiKey: "", model: "m", messages: [LLMMessage(role: "user", text: "看图", images: [png])]))
        let parts2 = (MockLLM.seen.last?.body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        check("Anthropic 图像输入格式", ((parts2?.first?["source"] as? [String: Any])?["media_type"] as? String) == "image/png")

        check("MiniMax 切换协议时地址自动换后缀",
              Presets.swapProtocol("https://api.minimax.cn/anthropic", to: "openai") == "https://api.minimax.cn/v1"
                  && Presets.swapProtocol("https://api.minimax.io/v1/", to: "anthropic") == "https://api.minimax.io/anthropic"
                  && Presets.swapProtocol("https://api.openai.com/v1", to: "anthropic") == "https://api.openai.com/v1")
        let q = try? PlanQuota.parse(Data(#"{"base_resp":{"status_code":0},"model_remains":[{"model_name":"MiniMax-M3.1-Flash","current_interval_remaining_percent":0,"current_weekly_remaining_percent":40,"end_time":4102444800000,"weekly_end_time":4102531200000},{"model_name":"video-01","current_interval_status":3,"current_weekly_status":3}]}"#.utf8))
        check("解析 MiniMax 订阅额度", q?.items.count == 2 && q?.items[1].notInPlan == true && q?.exhaustedUntil(model: "MiniMax-M3.1-Flash") == Date(timeIntervalSince1970: 4_102_444_800))
        let bad = try? PlanQuota.parse(Data(#"{"base_resp":{"status_code":2049,"status_msg":"invalid api key"}}"#.utf8))
        check("额度接口报错时不当成有效数据", bad == nil)
    }

    @MainActor
    static func engine() async {
        section("带读流程（真实 PDF + 模拟模型）")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paperreader-selftest-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(root: dir)
        let client = LLMClient(session: MockLLM.session())
        client.backoffScale = 0
        let eng = Engine(store: store, secrets: MemorySecrets(["po": "key-o", "mm": "sk-cp-test"]), client: client)
        eng.quotaWaitScale = 0.05
        var cfg = AppConfig()
        cfg.providers = [provider("openai"), provider("anthropic"), Provider(id: "mm", name: "MiniMax", kind: "anthropic", baseURL: "https://minimax.mock.test/anthropic")]
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        cfg.concurrency = 3
        eng.config = cfg

        guard let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) else {
            print("⚠️  跳过：没有 _tmp/fixtures/1706.03762.pdf"); return
        }
        var m = PaperMeta(id: "ax_1706.03762", title: "https://arxiv.org/abs/1706.03762")
        m.url = m.title
        store.upsert([m])
        let info = try? await eng.ingest(m.id, data: pdf, source: "测试")
        check("导入 PDF：页数与章节", info?.nPages == 15 && (info?.sections.count ?? 0) >= 8)
        check("标题是链接时用 PDF 里识别的标题替换", store.meta(m.id)?.title == "Attention Is All You Need", store.meta(m.id)?.title ?? "")

        // 以前生成的论文档案：有的话对话会带上
        store.writeString(m.id, "digest.md", "## 一段话总结\n只用注意力机制做序列转换。\n\n## 章节\n- P1–2 引言\n")
        check("论文档案里取一段话总结", Store.digestSummary("## 一段话总结\n做了 X。\n\n## 章节\n- P1") == "做了 X。")

        // 论文阅读：对话
        let t1 = eng.readThreads(m.id).first!
        MockLLM.reset()
        let a1 = eng.ask(m.id, thread: t1.id, message: "核心方法是什么？", quote: "self-attention")
        await a1.wait()
        let th1 = store.threads(m.id).first { $0.id == t1.id }
        check("提问：问答保存到这个对话，引用的文字显示在问题里", a1.status == .done && th1?.messages.count == 2 && th1?.messages[0].content.contains("> self-attention") == true, a1.error)
        check("默认标题换成第一个问题", th1?.title == "核心方法是什么？", th1?.title ?? "")
        check("回答记下用了什么上下文、用量", th1?.messages.last?.contextNote?.hasPrefix("全文") == true && th1?.messages.last?.usage?.input == 1000)
        let req1 = MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }
        let msgs1 = req1?.body["messages"] as? [[String: Any]] ?? []
        check("固定前缀：系统提示词（含读者信息和阅读边界）→ 论文信息和全文 → 本次任务和问题", msgs1.count >= 4 && (msgs1[0]["content"] as? String ?? "").contains("<阅读身份>") && (msgs1[0]["content"] as? String ?? "").contains("<边界>")
              && (msgs1[1]["content"] as? String ?? "").contains("<论文全文>") && (msgs1[1]["content"] as? String ?? "").contains("<论文档案>") && MockLLM.userText(req1).contains("<本次任务>"), "\(msgs1.count)")
        for _ in 0..<300 where eng.activeRun(m.id, "followup:\(t1.id)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        let th1b = store.threads(m.id).first { $0.id == t1.id }
        check("追问建议单独保存，不混在回答里；用户提问只认发送的消息", th1b?.suggestions == ["位置编码为什么用正弦？", "多头注意力有什么用？"] && th1b?.messages.last?.content.contains("位置编码为什么") == false && store.usage().last?.text == "核心方法是什么？")
        check("论文日志记下这一轮的要点", store.paperLog(m.id).last?.text == "问核心方法；答只用注意力")
        check("阅读对话顺带更新论文概览（只根据读过、问过的内容），列表和标题下面显示它", store.readString(m.id, "summary.txt") == "只用注意力机制做序列转换，研究者关心核心方法。"
              && MockLLM.userText(MockLLM.seen.first { MockLLM.userText($0).contains("<这一轮>") }).contains("<现有概览>"))
        check("追问和日志用杂活模型（没配时是论文阅读模型）", MockLLM.seen.contains { MockLLM.userText($0).contains("<这一轮>") })

        // 第二个对话：和第一个的开头完全一样（可以命中缓存），能看到论文日志
        let t2 = eng.newThread(m.id)
        MockLLM.reset()
        await eng.ask(m.id, thread: t2.id, message: "实验怎么做的？").wait()
        let req2 = MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }
        let msgs2 = req2?.body["messages"] as? [[String: Any]] ?? []
        check("同一篇论文的两个对话，开头（系统提示词、论文材料）完全一样", msgs2.count >= 3 && (msgs2[0]["content"] as? String) == (msgs1[0]["content"] as? String) && (msgs2[1]["content"] as? String) == (msgs1[1]["content"] as? String))
        check("新对话看得到论文日志，但不带别的对话的记录", MockLLM.userText(req2).contains("<论文日志>") && MockLLM.userText(req2).contains("问核心方法") && !msgs2.contains { ($0["content"] as? String ?? "").contains("> self-attention") })
        check("两个对话各自独立", store.threads(m.id).filter { $0.kind == "read" }.count == 2 && store.threads(m.id).first { $0.id == t2.id }?.messages.count == 2)

        // 重新回答
        let lastID = store.threads(m.id).first { $0.id == t2.id }!.messages.last!.id
        eng.reanswer(m.id, t2.id, lastID)
        await eng.activeRun(m.id, "ask:\(t2.id)")?.wait()
        check("重新回答：同一个问题再问一次，替换原来的一问一答", store.threads(m.id).first { $0.id == t2.id }?.messages.count == 2 && store.threads(m.id).first { $0.id == t2.id }?.messages.last?.id != lastID)

        // 图表提问
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "no-vision")
        eng.config = cfg
        var region: Data?
        if let doc = PDFDocument(url: store.pdfURL(m.id)), let page = doc.page(at: 2) {
            let box = page.bounds(for: .cropBox)
            region = PDFText.regionPNG(page, rect: CGRect(x: box.minX + 100, y: box.midY, width: 300, height: 200))
        }
        check("框选区域渲染成 PNG", region?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) && (region?.count ?? 0) > 2000, "\(region?.count ?? 0)")
        MockLLM.reset()
        let c2 = eng.ask(m.id, thread: t1.id, message: "", image: region, page: 3)
        await c2.wait()
        let fig = store.threads(m.id).first { $0.id == t1.id }?.messages ?? []
        check("图表提问：截图存档并附在问题上", c2.status == .done && fig.count == 4 && fig[2].image?.hasPrefix("figures/") == true && fig[2].page == 3, c2.error)
        check("模型不支持图像时退回纯文字", c2.log.contains { $0.contains("不接受图像") })
        check("图表提问带上了该页文字", MockLLM.userText(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }).contains("<第 3 页的文字>"))
        // 重新回答：图表提问带上原来的截图，长引用用完整的原文
        for _ in 0..<300 where eng.activeRun(m.id, "followup:\(t1.id)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        let figAnswer = store.threads(m.id).first { $0.id == t1.id }!.messages.last!.id
        MockLLM.reset()
        eng.reanswer(m.id, t1.id, figAnswer)
        await eng.activeRun(m.id, "ask:\(t1.id)")?.wait()
        let refig = store.threads(m.id).first { $0.id == t1.id }!.messages
        check("重新回答图表提问：带上原来的截图和那一页", refig.count == 4 && refig[2].image?.hasPrefix("figures/") == true && refig[2].page == 3
              && MockLLM.userText(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }).contains("<第 3 页的文字>"))
        for _ in 0..<300 where eng.activeRun(m.id, "followup:\(t1.id)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        let longQuote = String(repeating: "很长的引用。", count: 120) + "结尾标记"
        await eng.ask(m.id, thread: t1.id, message: "这段讲什么", quote: longQuote).wait()
        for _ in 0..<300 where eng.activeRun(m.id, "followup:\(t1.id)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        MockLLM.reset()
        eng.reanswer(m.id, t1.id, store.threads(m.id).first { $0.id == t1.id }!.messages.last!.id)
        await eng.activeRun(m.id, "ask:\(t1.id)")?.wait()
        check("重新回答长引用：用完整的引用，不是记录里截断的那段", MockLLM.userText(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }).contains("结尾标记"))
        eng.updateThread(m.id, t1.id) { $0.messages.removeLast(2) }
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg

        // 长对话：较早的部分压缩成摘要
        for _ in 0..<300 where eng.activeRun(m.id, "followup:\(t1.id)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        eng.updateThread(m.id, t1.id) { t in
            for i in 0..<10 { t.messages.append(ChatMsg(role: "user", content: "旧问题\(i)")); t.messages.append(ChatMsg(role: "assistant", content: "旧回答\(i)")) }
        }
        MockLLM.reset()
        await eng.ask(m.id, thread: t1.id, message: "继续").wait()
        for _ in 0..<300 where eng.activeRun(m.id, "followup:\(t1.id)") != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        let long1 = store.threads(m.id).first { $0.id == t1.id }!
        check("对话太长时把较早的部分压缩成摘要，最近 8 条保留原文", long1.summary?.contains("核心方法") == true && long1.summarized == long1.messages.count - 8, "\(long1.summarized ?? -1) \(long1.messages.count)")
        MockLLM.reset()
        await eng.ask(m.id, thread: t1.id, message: "再问一个").wait()
        let reqLong = MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }
        let longMsgs = (reqLong?.body["messages"] as? [[String: Any]] ?? []).map { $0["content"] as? String ?? "" }
        check("之后提问带摘要和最近几条，不再带被压缩的原文", longMsgs.contains { $0.contains("<这个对话较早部分的摘要>") } && !longMsgs.contains("旧问题0") && longMsgs.contains("旧问题9"))

        // 笔记对话：整理结果先给草稿，研究者决定替换、加入或放弃
        store.writeString(m.id, "notes.md", "位置编码很关键\n为什么用正弦")
        let nt = eng.thread(m.id, kind: "notes")
        MockLLM.reset()
        await eng.ask(m.id, thread: nt.id, message: "整理一下笔记", display: "一键整理笔记").wait()
        let nm = store.threads(m.id).first { $0.id == "notes" }!.messages
        check("笔记对话：带上当前笔记，整理结果是草稿，笔记本身没变", MockLLM.userText(MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }).contains("<当前笔记>") && nm.last?.proposal?.contains("## 方法") == true
              && nm.last?.content.contains("<新笔记>") == false && nm.first?.content == "一键整理笔记" && store.readString(m.id, "notes.md") == "位置编码很关键\n为什么用正弦")
        eng.resolveProposal(m.id, "notes", nm.last!.id, "replace")
        check("替换笔记：换成草稿，旧笔记留作备份，可以撤销", store.readString(m.id, "notes.md").hasPrefix("## 方法") && store.threads(m.id).first { $0.id == "notes" }?.messages.last?.proposalState == "replace")
        eng.undoNotesReplace(m.id)
        check("撤销替换", store.readString(m.id, "notes.md") == "位置编码很关键\n为什么用正弦")
        eng.appendToNotes(m.id, "一条回答")
        check("加入笔记：接在笔记后面，原来的还在", store.readString(m.id, "notes.md").hasPrefix("位置编码很关键") && store.readString(m.id, "notes.md").contains("一条回答") && store.usage().last?.kind == "saved")

        // 按需取页
        let rp = eng.relevantPages(m.id, query: "positional encoding sinusoid")
        check("按问题找最相关的几页", !rp.isEmpty && rp.count <= 4, "\(rp)")

        // 支持缓存的模型：记下来，之后笔记、关联的对话也带全文
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "cache-model")
        eng.config = cfg
        MockLLM.reset()
        await eng.ask(m.id, thread: t2.id, message: "缓存测试").wait()
        check("缓存命中：记下这个模型支持缓存，回答注明命中比例", store.threads(m.id).first { $0.id == t2.id }?.messages.last?.contextNote?.contains("缓存命中 90%") == true)
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg
        MockLLM.reset()
        let lt = eng.thread(m.id, kind: "links")
        await eng.ask(m.id, thread: lt.id, message: "解释一下 positional encoding").wait()
        let lreq = MockLLM.seen.first { MockLLM.userText($0).contains("研究者的消息") }
        check("没确认支持缓存的模型：关联对话只带论文档案和相关的几页", !((lreq?.body["messages"] as? [[String: Any]])?[1]["content"] as? String ?? "").contains("<论文全文>") && MockLLM.userText(lreq).contains("<论文原文（相关的几页）>")
              && store.threads(m.id).first { $0.id == "links" }?.messages.last?.contextNote?.hasPrefix("论文档案") == true)
        // Anthropic 协议加缓存标记
        cfg.roles["strong"] = RoleConfig(provider: "pa", model: "mock-strong")
        eng.config = cfg
        MockLLM.reset()
        await eng.ask(m.id, thread: t2.id, message: "Anthropic 测试").wait()
        let areq = MockLLM.seen.first { ($0.body["messages"] as? [[String: Any]])?.count ?? 0 > 2 }
        let sysBlock = (areq?.body["system"] as? [[String: Any]])?.first
        let paperBlock = ((areq?.body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.last
        check("Anthropic 协议：系统提示词和论文材料加 cache_control", sysBlock?["cache_control"] != nil && paperBlock?["cache_control"] != nil)
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg

        // 备用模型
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "fail500")
        cfg.roles["backup"] = RoleConfig(provider: "pa", model: "mock-fast")
        eng.config = cfg
        let b = eng.ask(m.id, thread: t2.id, message: "备用模型测试")
        await b.wait()
        check("主模型失败后自动切到备用模型", b.status == .done && store.threads(m.id).first { $0.id == t2.id }?.messages.last?.model == "mock-fast", b.error)

        // 额度用尽 → 切到备用模型，记住恢复时间；恢复前直接用备用模型；到点后切回
        func lastModel() -> String { store.threads(m.id).first { $0.id == t2.id }?.messages.last?.model ?? "" }
        cfg.roles["strong"] = RoleConfig(provider: "mm", model: "quota-hard")
        cfg.roles["backup"] = RoleConfig(provider: "pa", model: "mock-fast")
        eng.config = cfg
        MockLLM.reset()
        MockLLM.hardQuota = true
        let tq = Date()
        let f1 = eng.ask(m.id, thread: t2.id, message: "额度测试")
        await f1.wait()
        let fb = eng.fallbacks["mm|quota-hard"]
        check("额度用尽：切到备用模型，按额度接口给的时间记下何时切回", f1.status == .done && lastModel() == "mock-fast" && fb?.backup == "mock-fast"
              && (fb?.until.timeIntervalSinceNow ?? 0) > 3000 && f1.log.contains { $0.contains("切到备用模型") } && Date().timeIntervalSince(tq) < 15, "\(f1.error) \(f1.log)")
        MockLLM.reset()
        await eng.ask(m.id, thread: t2.id, message: "额度测试 2").wait()
        check("恢复之前不再试主模型，直接用备用模型", !MockLLM.seen.contains { $0.body["model"] as? String == "quota-hard" } && lastModel() == "mock-fast")
        MockLLM.hardQuota = false
        eng.expireFallbacks()
        MockLLM.reset()
        let f3 = eng.ask(m.id, thread: t2.id, message: "额度测试 3")
        await f3.wait()
        check("到恢复时间后自动切回主模型", eng.fallbacks.isEmpty && lastModel() == "quota-hard" && f3.log.contains { $0.contains("切回主模型") }, "\(f3.log)")

        // MiniMax 订阅额度用尽 → 等重置后继续
        cfg.roles["strong"] = RoleConfig(provider: "mm", model: "quota-model")
        cfg.roles["backup"] = nil
        eng.config = cfg
        MockLLM.reset()
        MockLLM.quotaExhausted = true
        let t0 = Date()
        let qr = eng.ask(m.id, thread: t2.id, message: "订阅额度测试")
        await qr.wait()
        check("MiniMax 额度用尽：查询额度、等待重置、自动继续", qr.status == .done && qr.log.contains { $0.contains("额度已用尽") } && MockLLM.seen.contains { $0.path.hasSuffix("/token_plan/remains") }, "\(qr.error) \(qr.log)")
        check("额度接口用订阅 Key 鉴权", MockLLM.seen.first { $0.path.hasSuffix("/token_plan/remains") }?.headers["Authorization"] == "Bearer sk-cp-test")
        check("额度用尽时不盲目重试", Date().timeIntervalSince(t0) < 20)
        MockLLM.quotaExhausted = false

        // 导出、搜索
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg
        var m2 = PaperMeta(id: "p_second", title: "Second Paper")
        m2.tags = ["测试"]
        store.upsert([m2])
        _ = try? await eng.ingest(m2.id, data: pdf, source: "测试")
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        check("导入时不通读全文生成概览", store.digest(m2.id).isEmpty && store.readString(m2.id, "summary.txt").isEmpty)
        let md = eng.exportMarkdown(m.id)
        check("导出 Markdown 含笔记和各个对话", md.contains("# 我的笔记") && md.contains("核心方法是什么") && md.hasPrefix("# Attention Is All You Need"))
        store.writeString(m.id, "notes.md", "这里记一下：位置编码很关键")
        let hits = LibrarySearch.search("位置编码", store: store)
        check("全库搜索命中笔记", hits.contains { $0.place == "notes" && $0.paperID == m.id })
        check("全库搜索命中对话和标签", LibrarySearch.search("核心方法", store: store).contains { $0.place == "chat" } && LibrarySearch.search("测试", store: store).contains { $0.place == "title" })

        // 旧版的问答记录变成"对话 1"
        let oldDir = store.paperDir(m2.id)
        try? JSONEncoder().encode([ChatMsg(role: "user", content: "旧问题"), ChatMsg(role: "assistant", content: "旧回答")]).write(to: oldDir.appendingPathComponent("chat.json"))
        try? FileManager.default.removeItem(at: oldDir.appendingPathComponent("threads.json"))
        check("旧版问答记录迁移成第一个对话", store.threads(m2.id).first?.title == "对话 1" && store.threads(m2.id).first?.messages.count == 2 && !FileManager.default.fileExists(atPath: oldDir.appendingPathComponent("chat.json").path))

        // 取消
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "fail500")
        eng.config = cfg
        client.backoffScale = 1
        let cr = eng.ask(m2.id, thread: eng.readThreads(m2.id).first!.id, message: "会被取消")
        try? await Task.sleep(nanoseconds: 300_000_000)
        cr.cancel()
        await cr.wait()
        check("任务可以取消", cr.status == .cancelled, "\(cr.status) \(cr.error)")
        for _ in 0..<200 where eng.activeCount > 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        check("任务结束后不再占用活动计数", eng.activeCount == 0 && !eng.isBusy(m2.id))
    }

    static func formats() {
        section("OpenReview 整理、迁移、提示词")
        let notes: [String: Any] = ["notes": [
            ["id": "F1", "forum": "F1", "cdate": 1_000_000, "invitations": ["V/-/Submission"], "signatures": ["V/Submission1/Authors"],
             "content": ["title": ["value": "My Paper"], "venue": ["value": "ICLR 2027 Conference Submission"]]],
            ["id": "R1", "replyto": "F1", "cdate": 2_000_000, "tmdate": 9_000_000, "invitations": ["V/Submission1/-/Official_Review"], "signatures": ["V/Submission1/Reviewer_AbCd"],
             "content": ["rating": ["value": 3], "confidence": ["value": 4], "critical_weaknesses": ["value": "Baselines are weak."], "paper_summary": ["value": "It does X."]]],
            ["id": "R2", "replyto": "F1", "cdate": 2_100_000, "invitations": ["V/Submission1/-/Official_Review"], "signatures": ["V/Submission1/Reviewer_XyZw"],
             "content": ["rating": ["value": "4: Clear accept"], "confidence": ["value": 3]]],
            ["id": "C1", "replyto": "R1", "cdate": 3_000_000, "invitations": ["V/Submission1/-/Official_Comment"], "signatures": ["V/Submission1/Authors"],
             "content": ["comment": ["value": "We added new baselines."]]],
            ["id": "C2", "replyto": "C1", "cdate": 4_000_000, "invitations": ["V/Submission1/-/Official_Comment"], "signatures": ["V/Submission1/Reviewer_AbCd"],
             "content": ["comment": ["value": "Thanks, raising my score."]]],
        ]]
        let r = OpenReviewFormat.format(notesJSON: try! JSONSerialization.data(withJSONObject: notes), forumID: "F1")
        check("OpenReview：标题、评分、审稿数", r?.title == "My Paper" && r?.scores == "3/4" && r?.reviewCount == 2, "\(r?.scores ?? "")")

        // 迁移网页版数据
        let fm = FileManager.default
        let web = fm.temporaryDirectory.appendingPathComponent("paperreader-web-\(UUID().uuidString.prefix(6))")
        let dst = fm.temporaryDirectory.appendingPathComponent("paperreader-mig-\(UUID().uuidString.prefix(6))")
        defer { try? fm.removeItem(at: web); try? fm.removeItem(at: dst) }
        try? fm.createDirectory(at: web.appendingPathComponent("papers/ax_1/analysis"), withIntermediateDirectories: true)
        try? #"{"order":["ax_1"],"papers":{"ax_1":{"id":"ax_1","title":"Old Paper","url":"https://arxiv.org/abs/1","pdf_url":"https://arxiv.org/pdf/1","tags":["a","b"],"extra":{"k":"v"},"added":123}}}"#.write(to: web.appendingPathComponent("papers.json"), atomically: true, encoding: .utf8)
        try? "# 旧分析【P3】".write(to: web.appendingPathComponent("papers/ax_1/analysis/method.md"), atomically: true, encoding: .utf8)
        try? #"{"model":"old-model","provider":"X","usage":{"input":10,"output":5},"chars_in":99,"time":1700000000}"#.write(to: web.appendingPathComponent("papers/ax_1/analysis/method.json"), atomically: true, encoding: .utf8)
        try? #"[{"role":"user","content":"q","ts":1},{"role":"assistant","content":"a","ts":2,"model":"old-model"}]"#.write(to: web.appendingPathComponent("papers/ax_1/chat.json"), atomically: true, encoding: .utf8)
        try? "旧笔记".write(to: web.appendingPathComponent("papers/ax_1/notes.md"), atomically: true, encoding: .utf8)
        try? #"{"read":["method"],"finished":true}"#.write(to: web.appendingPathComponent("papers/ax_1/progress.json"), atomically: true, encoding: .utf8)
        try? #"{"providers":[{"id":"p1","name":"DS","type":"openai","base_url":"https://api.deepseek.com/v1","api_key":"sk-old"}],"roles":{"strong":{"provider":"p1","model":"deepseek-chat"}},"focus":"旧方向"}"#.write(to: web.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let s2 = Store(root: dst)
        let sec = MemorySecrets()
        let rep = Migration.importWebData(from: web, store: s2, secrets: sec)
        check("迁移：论文、服务商数量（旧分析不再导入）", rep.papers == 1 && rep.providers == 1, "\(rep)")
        check("迁移：元数据", s2.meta("ax_1")?.tags == ["a", "b"] && s2.meta("ax_1")?.pdfURL == "https://arxiv.org/pdf/1" && s2.meta("ax_1")?.extra["k"] == "v")
        check("迁移：问答、笔记、进度", s2.chat("ax_1").count == 2 && s2.readString("ax_1", "notes.md") == "旧笔记" && s2.progress("ax_1").finished)
        check("迁移：服务商配置和 Key", s2.loadConfig().providers.first?.baseURL == "https://api.deepseek.com/v1" && s2.loadConfig().roles["strong"]?.model == "deepseek-chat" && sec.key(for: "p1") == "sk-old" && s2.loadConfig().focus == "旧方向")
        let again = Migration.importWebData(from: web, store: s2, secrets: sec)
        check("重复迁移不会重复导入", again.providers == 0 && s2.library().order.count == 1)

        // 提示词覆盖
        let pl = PromptLibrary(store: s2)
        check("自带提示词可读", pl.text("_system.md").contains("准确性") && !pl.text("_ask.md").isEmpty && pl.text("_digest.md").isEmpty)
        let name = "_ask.md"
        // 旧版本整份覆盖的提示词：移到"旧版改动"保存，不再生效
        try? fm.createDirectory(at: s2.userPromptsDir, withIntermediateDirectories: true)
        try? "旧改动".write(to: s2.userPromptsDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        let moved = pl.retireOverrides()
        check("旧版整份覆盖的提示词移到旧版改动，不再挡住自带的新版本", moved == [name] && pl.text(name) != "旧改动" && fm.fileExists(atPath: s2.userPromptsDir.appendingPathComponent("旧版改动/\(name)").path))

        // 配置向后兼容
        let old = Data(#"{"providers":[],"focus":"x","roles":{"strong":{"provider":"a","model":"b"}}}"#.utf8)
        let cfg = lenientDecode(old, default: AppConfig())
        check("旧版配置缺字段时仍能读取", cfg.focus == "x" && cfg.roles["strong"]?.model == "b" && cfg.maxChars == 160_000 && cfg.followUps)
    }

    @MainActor
    static func storage() async {
        section("文件管理：归档、释放、取回")
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("paperreader-store-\(UUID().uuidString.prefix(8))")
        let arch = fm.temporaryDirectory.appendingPathComponent("paperreader-arch-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: dir); try? fm.removeItem(at: arch) }
        let store = Store(root: dir)
        let eng = Engine(store: store, secrets: MemorySecrets([Engine.webdavSecret: "pw"]), client: LLMClient(session: MockLLM.session()),
                         fetcher: Fetcher(session: MockLLM.session()))
        eng.archiveSession = MockLLM.session()
        guard let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) else { print("⚠️  跳过：没有测试 PDF"); return }
        var a = PaperMeta(id: "ax_1706.03762", title: "https://arxiv.org/abs/1706.03762"), b = PaperMeta(id: "p_manual", title: "Manual: Upload / Test?")
        a.url = a.title
        store.upsert([a, b])
        _ = try? await eng.ingest(a.id, data: pdf, source: "https://arxiv.org/pdf/1706.03762")
        _ = try? await eng.ingest(b.id, data: pdf, source: "手动导入：x.pdf")
        check("文件夹按标题命名", store.paperDir(a.id).lastPathComponent == "Attention Is All You Need [ax_1706.03762]" && store.paperDir(b.id).lastPathComponent == "Manual Upload Test [p_manual]", "\(store.paperDir(a.id).lastPathComponent) | \(store.paperDir(b.id).lastPathComponent)")
        check("arXiv 来源记录带版本号的链接", store.meta(a.id)?.pdfSource == "https://arxiv.org/pdf/1706.03762v7", store.meta(a.id)?.pdfSource ?? "")
        check("记录 PDF 大小和状态", store.meta(a.id)?.pdfBytes == pdf.count && eng.pdfState(a.id) == "local")

        var err = ""
        do { try eng.releasePDF(b.id) } catch { err = error.localizedDescription }
        check("手动导入的唯一副本不允许直接释放", store.hasPDF(b.id) && err.contains("唯一"))
        try? eng.releasePDF(a.id)
        check("释放可重新下载的 PDF", !store.hasPDF(a.id) && eng.pdfState(a.id) == "released")
        let pages = eng.pages(for: a.id)
        check("PDF 不在本地时引文核验照常可用", pages?.check(Citation(page: 2, label: "", quote: "The Transformer allows for significantly more parallelization")).status == .exact)
        check("PDF 不在本地时全文仍可用于带读", store.textInfo(a.id)?.nPages == 15)

        MockLLM.reset()
        MockLLM.files["/pdf/1706.03762v7"] = pdf
        try? await eng.ensurePDF(a.id)
        check("按原始链接重新下载并恢复", store.hasPDF(a.id) && eng.pdfState(a.id) == "local" && MockLLM.seen.last?.path == "/pdf/1706.03762v7", "\(MockLLM.seen.map(\.path))")

        var cfg = eng.config
        cfg.archive.kind = "folder"
        cfg.archive.path = arch.path
        eng.config = cfg
        try? await eng.archivePDF(b.id)
        let name = "Manual Upload Test [p_manual].pdf"
        check("归档到文件夹：本地删除、归档位置有文件", !store.hasPDF(b.id) && eng.pdfState(b.id) == "archived" && fm.fileExists(atPath: arch.appendingPathComponent(name).path))
        try? await eng.ensurePDF(b.id)
        check("从归档文件夹取回", store.hasPDF(b.id) && (try? Data(contentsOf: store.pdfURL(b.id)))?.count == pdf.count)

        cfg.archive.kind = "webdav"
        cfg.archive.url = "https://dav.mock.test/papers"
        cfg.archive.user = "me"
        eng.config = cfg
        MockLLM.reset()
        try? await eng.archivePDF(b.id)
        let put = MockLLM.seen.first { $0.method == "PUT" }
        check("归档到 WebDAV：上传成功后才删除本地", !store.hasPDF(b.id) && MockLLM.files["/papers/\(name)"]?.count == pdf.count, "\(MockLLM.seen.map { $0.method + " " + $0.path })")
        check("WebDAV 用 Basic 鉴权", put?.headers["Authorization"] == "Basic " + Data("me:pw".utf8).base64EncodedString())
        try? await eng.ensurePDF(b.id)
        check("从 WebDAV 取回", store.hasPDF(b.id) && (try? Data(contentsOf: store.pdfURL(b.id)))?.count == pdf.count)
        MockLLM.failPut = true
        err = ""
        do { try await eng.archivePDF(b.id) } catch { err = error.localizedDescription }
        check("上传失败时保留本地副本", store.hasPDF(b.id) && !err.isEmpty, err)
        MockLLM.failPut = false

        // 超过上限：自动处理最久没打开的
        cfg.archive.kind = "none"
        cfg.pdfCapMB = 3
        eng.config = cfg
        store.updateMeta(a.id) { $0.lastOpened = 100 }
        store.updateMeta(b.id) { $0.lastOpened = 200 }
        let r1 = await eng.enforceCap()
        check("没有归档位置：只自动释放 arXiv 来源的，手动导入的保留", r1.released == 1 && !store.hasPDF(a.id) && store.hasPDF(b.id), "\(r1)")
        try? await eng.ensurePDF(a.id)
        cfg.archive.kind = "folder"
        cfg.pdfCapMB = 1
        eng.config = cfg
        let r2 = await eng.enforceCap(keep: [a.id])
        check("有归档位置：超限的自动归档，正在看的那篇不动", r2.archived == 1 && store.hasPDF(a.id) && !store.hasPDF(b.id), "\(r2)")
        let rep = await eng.storageReport()
        check("空间统计", rep.items.count == 2 && rep.count("local") == 1 && rep.count("archived") == 1 && rep.localPDF == pdf.count && rep.other > 50_000, "\(rep.items.map { "\($0.state) \($0.pdfBytes) \($0.otherBytes)" })")

        let moved = fm.temporaryDirectory.appendingPathComponent("paperreader-moved-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: moved) }
        try? Engine.copyLibrary(from: dir, to: moved)
        let s2 = Store(root: moved)
        check("资料库整体搬到新位置后可用", s2.library().order.count == 2 && s2.hasPDF(a.id) && s2.textInfo(b.id) != nil)
    }

}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func inc() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

extension Checks {
    /// 生成一份演示资料库（真实 PDF + 模拟模型的输出），用来检查界面
    @MainActor
    static func demo(_ path: String) async {
        let dir = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: dir)
        let store = Store(root: dir)
        let client = LLMClient(session: MockLLM.session())
        let eng = Engine(store: store, secrets: MemorySecrets(), client: client)
        var cfg = AppConfig()
        cfg.providers = [provider("openai")]
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg
        store.saveConfig(cfg)
        var a = PaperMeta(id: "ax_1706.03762", title: "Attention Is All You Need")
        a.url = "https://arxiv.org/abs/1706.03762"; a.tags = ["Transformer", "经典"]; a.score = "3/3/4"; a.starred = true
        var b = PaperMeta(id: "or_iC2Y5WF0yT", title: "Vibe Building")
        b.url = "https://openreview.net/forum?id=iC2Y5WF0yT"; b.tags = ["建筑", "Agent"]
        var c = PaperMeta(id: "ax_2308.04079", title: "3D Gaussian Splatting for Real-Time Radiance Field Rendering")
        c.tags = ["3D重建"]
        store.upsert([a, b, c])
        if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) {
            _ = try? await eng.ingest(a.id, data: pdf, source: "https://arxiv.org/pdf/1706.03762")
            store.writeString(a.id, "digest.md", "## 一段话总结\n只用注意力机制做序列转换：训练更快、翻译更好，长序列的计算量是主要代价。\n\n## 章节\n- P1–2 引言\n")
            store.writeString(a.id, "summary.txt", "只用注意力机制做序列转换：训练更快、翻译更好，长序列的计算量是主要代价。")
        }
        if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("2308.04079.pdf")) {
            _ = try? await eng.ingest(c.id, data: pdf, source: "https://arxiv.org/pdf/2308.04079")
            try? eng.releasePDF(c.id)
        }
        let sample = """
        ## 整体框架

        数据流：`输入序列 → Embedding + 位置编码 → N 层编码器 → N 层解码器 → Softmax`【P3·图1 "The Transformer - model architecture"】。

        ## 模块逐个拆解

        ### Scaled Dot-Product Attention
        - **做什么**：对 query 和所有 key 做点积，除以 `√d_k` 后经 softmax 得到权重【P4 "We call our particular attention Scaled Dot-Product Attention"】
        - **为什么这么设计**：点积注意力可以用高度优化的矩阵乘法实现【P4 "dot-product attention is much faster and more space-efficient in practice"】
          - 嵌套要点：缩放是为了避免 softmax 进入梯度极小的区域
        - **审稿人判断**：作者声称完全不需要循环结构【P2 "relying entirely on an attention mechanism to draw global dependencies"】，但这句是模型编的【P5 "our model strictly dominates every recurrent architecture ever proposed"】。

        ## 设计选择与替代方案

        | 设计选择 | 作者方案 | 可能的替代 | 是否有对比实验 |
        |---|---|---|---|
        | 位置编码 | 正弦函数 | 可学习的位置嵌入 | 有【P9·表3】 |
        | 注意力头数 | 8 | 1、4、16、32 | 有，**单头明显变差** |
        | 层数 | 6 | 2、4、8 | 有 |

        ## 方法层面的疑点

        1. 自注意力的复杂度是 `O(n²·d)`，长序列的代价文中只做了理论讨论
        2. 没有分析不同位置编码外推到更长序列的效果

        > 一段话复述：Transformer 用多头自注意力替代循环和卷积，让任意两个位置之间的路径长度变为常数，因而更容易并行，也更容易学到长距离依赖。

        ```python
        attn = softmax(Q @ K.T / sqrt(d_k)) @ V
        ```
        """
        var t = ChatThread(id: "t_1", kind: "read", title: "核心方法")
        var q = ChatMsg(role: "user", content: "核心方法是什么？用通俗的话讲讲")
        q.time = 1
        var ans = ChatMsg(role: "assistant", content: sample, model: "mock-strong")
        ans.contextNote = "全文（缓存命中 88%）"
        t.messages = [q, ans]
        t.suggestions = ["位置编码为什么用正弦函数？", "多头注意力到底多了什么？"]
        store.saveThreads(a.id, [t, ChatThread(id: "t_2", kind: "read", title: "实验设计")])
        store.writeString(a.id, "notes.md", "位置编码这块值得细看。")
        UserDefaults.standard.set("read", forKey: "tab:ax_1706.03762")
        print("演示资料库：\(dir.path)")
    }
}
