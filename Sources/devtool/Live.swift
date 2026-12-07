import AppKit
import Foundation
import PaperCore

extension Checks {
    /// 用真实配置给一篇论文生成论文档案（用法：--live [论文 id 片段]）。PAPER_DATA_DIR 建议指向副本
    @MainActor
    static func live(_ mid: String, paper: String = "") async {
        let store = Store()
        let eng = Engine(store: store, secrets: FileSecrets())
        let key = mid == "brief" || mid == "digest" ? paper : mid
        guard let pid = store.library().order.first(where: { store.hasText($0) && (key.isEmpty || $0.contains(key)) }), let m = store.meta(pid) else { print("资料库里没有带全文的论文"); return }
        print("论文：\(m.title)　模型：\(eng.config.role("strong").model)")
        let t0 = Date()
        let run = eng.makeDigest(pid)
        await run.wait()
        print(String(format: "论文档案：%@，%.0f 秒", run.status == .done ? "完成" : "失败 " + run.error, Date().timeIntervalSince(t0)))
        print(store.digest(pid))
    }

    /// 用真实配置在一个新的阅读对话里连着问几个问题（用法：--ask [论文 id 片段] 问题1 问题2 …），再在笔记和关联的对话里各问一次。
    /// 会写入对话记录，PAPER_DATA_DIR 请指向副本
    @MainActor
    static func liveAsk(_ args: [String]) async {
        let store = Store()
        let eng = Engine(store: store, secrets: FileSecrets())
        var qs = args
        let key = qs.first.map { q in store.library().order.contains { $0.contains(q) } ? q : "" } ?? ""
        if !key.isEmpty { qs.removeFirst() }
        guard let pid = store.library().order.first(where: { store.hasText($0) && (key.isEmpty || $0.contains(key)) }), !qs.isEmpty else { print("用法：--ask [论文 id 片段] 问题…"); return }
        print("论文：\(store.meta(pid)?.title ?? "")")
        let t = eng.newThread(pid)
        func show(_ tid: String, _ q: String) async {
            let t0 = Date()
            let run = eng.ask(pid, thread: tid, message: q)
            await run.wait()
            guard run.status == .done, let a = store.threads(pid).first(where: { $0.id == tid })?.messages.last else { print("问：\(q)\n失败：\(run.error)"); return }
            let st = eng.pages(for: pid)?.stats(CiteParser.extract(a.content).cites)
            print(String(format: "问：%@\n答（%.0f 秒，%d 字，输入 %d / 命中缓存 %d token，引文 %d 条、核对到 %d，依据：%@）：\n%@\n", q, Date().timeIntervalSince(t0), a.content.count,
                         a.usage?.input ?? 0, a.usage?.cached ?? 0, st?.total ?? 0, (st?.exact ?? 0) + (st?.approx ?? 0), a.contextNote ?? "", a.content))
            if let p = a.proposal { print("—— 笔记草稿 ——\n\(p.prefix(1500))\n") }
            // 等追问建议和日志写完
            for _ in 0..<600 where eng.activeRun(pid, "followup:\(tid)") != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            print("追问建议：\(store.threads(pid).first { $0.id == tid }?.suggestions ?? [])\n")
        }
        for q in qs { await show(t.id, q) }
        print("—— 论文日志 ——\n" + store.paperLog(pid).suffix(6).map { "〔\($0.source)〕\($0.text)" }.joined(separator: "\n"))
        if ProcessInfo.processInfo.environment["LIVE_NOTES"] != nil {
            await show(eng.thread(pid, kind: "notes").id, "把这份笔记整理一下：按主题重新组织，合并重复的内容。")
        }
        if ProcessInfo.processInfo.environment["LIVE_LINKS"] != nil, let c = store.links(pid)?.concepts.first {
            let run = eng.explainInLinks(pid, kind: "concept", name: c.name)
            await run.wait()
            print("关联对话：解释「\(c.name)」→ \(run.status == .done ? "" : run.error)\n\(store.threads(pid).first { $0.id == "links" }?.messages.last?.content.prefix(800) ?? "")")
        }
    }

    /// 查询真实配置里 MiniMax 订阅的剩余额度
    @MainActor
    static func liveQuota() async {
        let store = Store()
        let cfg = store.loadConfig(), secrets = FileSecrets()
        let f = DateFormatter()
        f.dateFormat = "M 月 d 日 HH:mm"
        for p in cfg.providers where p.isMiniMax {
            do {
                let q = try await PlanQuota.fetch(provider: p, apiKey: secrets.key(for: p.id), session: .shared)
                for it in q.items where !it.notInPlan {
                    print("\(p.name) · \(it.model)：本窗口剩 \(Int(it.intervalPercent))%（\(f.string(from: it.intervalEnd)) 重置），本周剩 \(Int(it.weeklyPercent))%（\(f.string(from: it.weeklyEnd)) 重置）")
                }
                if let b = q.balance { print("\(p.name)：余额 \(b)") }
            } catch { print("\(p.name)：查询失败 \(error.localizedDescription)") }
        }
    }

    /// 用真实配置和真实的检索接口按要求找论文（用法：--find 要求）。不改动资料库
    @MainActor
    static func liveOrganize(_ ids: [String]) async {
        let store = Store()
        let eng = Engine(store: store, secrets: FileSecrets())
        let lib = store.library()
        let targets = ids.isEmpty ? lib.order.filter { (lib.papers[$0]?.collections ?? []).isEmpty } : ids
        print("文件夹：\(store.collections().map(\.name).joined(separator: "、"))\n整理：\(targets.map { lib.papers[$0]?.title.prefix(40) ?? "?" })")
        var kept = -1
        let t0 = Date()
        let run = eng.organize(targets, manual: true) { kept = $0 }
        await run.wait()
        print(String(format: "状态：%@　耗时 %.0f 秒　日志：%@", run.status == .done ? "完成" : "失败 " + run.error, Date().timeIntervalSince(t0), run.log.joined(separator: " | ")))
        print("—— 模型的原始回复 ——\n\(eng.lastOrganizeReply)\n——")
        print("没有给出新建议的篇数：\(kept)")
        for id in targets { print("\(store.meta(id)?.title.prefix(50) ?? "") → \(store.meta(id)?.suggest.map { "\($0.folder)\($0.isNew ? "（新建）" : "")：\($0.reason)" } ?? "（没有建议）")") }
        print("改名建议：\(store.renames().map { "\($0.from) → \($0.to)" })")
    }

    @MainActor static func liveLinks(_ paper: String) async {
        let store = Store()
        let eng = Engine(store: store, secrets: FileSecrets())
        guard let pid = store.library().order.first(where: { store.hasText($0) && (paper.isEmpty || $0.contains(paper)) }) else { print("没有带全文的论文"); return }
        print("论文：\(store.meta(pid)?.title ?? "")")
        let r1 = eng.extractLinks(pid)
        await r1.wait()
        print("整理关联：\(r1.status == .done ? "完成" : "失败 " + r1.error)")
        for c in store.links(pid)?.concepts ?? [] { print("  [\(c.kind)] \(c.name)：\(c.note)") }
        for r in store.links(pid)?.related ?? [] { print("  〔\(r.relation)〕\(r.title.prefix(70)) — \(r.authors) \(r.year)：\(r.why)") }
    }

    @MainActor static func liveGuide() async {
        let eng = Engine(store: Store(), secrets: FileSecrets())
        print("—— 给模型的材料 ——\n\(eng.memoryMaterial())\n——")
        var out = ""
        let r = eng.updateMemory { out = $0 }
        await r.wait()
        print(r.status == .done ? "—— 阅读记忆（\(out.count) 字）——\n\(out)" : "失败：\(r.error)")
    }

    @MainActor static func liveFetch(_ pid: String) async {
        let store = Store()
        let eng = Engine(store: store, secrets: FileSecrets())
        guard let m = store.meta(pid) else { print("没有这篇论文"); return }
        print("论文：\(m.title)\n链接：\(m.url)　PDF：\(m.pdfURL)")
        let t0 = Date()
        let run = eng.fetchText(pid)
        await run.wait()
        print(String(format: "状态：%@　耗时 %.0f 秒", run.status == .done ? "完成" : "失败 " + run.error, Date().timeIntervalSince(t0)))
        for l in run.log { print("  · \(l)") }
        print("有全文：\(store.hasText(pid))　有 PDF：\(store.hasPDF(pid))")
    }

    @MainActor static func liveFind(_ requirement: String) async {
        let store = Store()
        let eng = Engine(store: store, secrets: FileSecrets())
        var plan = FindPlan(), items: [FeedItem] = []
        let t0 = Date()
        let run = eng.find(requirement, onPlan: { plan = $0 }, onItems: { items = $0 })
        await run.wait()
        print(String(format: "状态：%@　耗时 %.0f 秒　%@", run.status == .done ? "完成" : "失败 " + run.error, Date().timeIntervalSince(t0), run.log.joined(separator: " | ")))
        print("理解：\(plan.understanding)\n入选标准：\(plan.criteria.joined(separator: "；"))")
        for q in plan.queries { print("  \(q.round.map { "第\($0)轮 " } ?? "")[\(q.source)] \(q.q)\(q.cat.map { " cat:" + $0 } ?? "")\(q.yearFrom.map { " \($0)起" } ?? "") \(q.sort ?? "") → \(q.error ?? "\(q.hits ?? 0) 篇")") }
        if !plan.cnki.isEmpty { print("知网：\(plan.cnki)") }
        if !plan.report.isEmpty { print("—— 检索报告 ——\n\(plan.report)\n——") }
        print("共 \(items.count) 篇；≥4 分 \(items.filter { ($0.score ?? 0) >= 4 }.count) 篇，3 分 \(items.filter { $0.score == 3 }.count) 篇，有全文链接 \(items.filter { !$0.pdfURL.isEmpty }.count) 篇")
        for it in items.prefix(12) {
            print("\(it.score.map { "\($0)" } ?? "-") | \(it.title.prefix(78)) | \(it.venue.prefix(34)) | 被引 \(it.cited.map { "\($0)" } ?? "-") | \(it.pdfURL.isEmpty ? "无全文" : "有全文")\n    \(it.summary ?? "")〔\(it.reason ?? "")〕")
        }
    }

    /// 按真实配置列出各用途的模型支持哪些思考强度、实际会发出什么（--keys 时向服务商的模型列表接口确认，会读钥匙串）
    @MainActor
    static func liveCaps(useKeys: Bool) async {
        let store = Store()
        var cfg = store.loadConfig()
        if useKeys {
            let secrets = FileSecrets(), client = LLMClient()
            for p in cfg.providers {
                do {
                    let info = try await client.modelInfo(p, apiKey: secrets.key(for: p.id))
                    print("\(p.name)：模型列表 \(info.names.joined(separator: ", "))；接口给出能力的模型：\(info.caps.keys.sorted().joined(separator: ", "))")
                    for (m, c) in info.caps { cfg.modelCaps[AppConfig.capsKey(p.id, m)] = c; print("  \(m)：\(c.efforts) 默认 \(c.defaultEffort ?? "-") 图像 \(c.vision.map { "\($0)" } ?? "-") 最大输出 \(c.maxOutput ?? 0)") }
                } catch { print("\(p.name)：模型列表获取失败 \(error.localizedDescription)") }
            }
        }
        for k in ["strong", "fast", "chat", "vision", "backup"] {
            let r = cfg.role(k)
            guard !r.model.isEmpty else { print("\(k)：未配置"); continue }
            let c = cfg.caps(provider: r.provider, model: r.model)
            print("\(["strong": "读论文", "fast": "轻量任务", "chat": "对话", "vision": "框选图表", "backup": "备用"][k] ?? k)：\(cfg.provider(r.provider)?.name ?? "?") / \(r.model)　图像 \(cfg.caps(provider: r.provider, model: r.model)?.vision.map { $0 ? "✓" : "✗" } ?? "?")　设置的 \(r.effort ?? "默认") → 实际发送 \(cfg.effectiveEffort(r) ?? "不发送")　可选：\(c.map { (($0.canDisable ? ["none"] : []) + $0.efforts).joined(separator: "、") + "（默认 \($0.defaultEffort ?? "-")，来源 \($0.source)）" } ?? "无法确认")")
        }
    }

    /// 用真实的 Key 对某个用途的模型逐档发一个极短的请求，看服务端接受哪些思考强度（会消耗少量额度）
    @MainActor
    static func liveProbe(_ role: String) async {
        let cfg = Store().loadConfig()
        let r = cfg.role(role)
        guard let p = cfg.provider(r.provider) else { print("没有配置 \(role)"); return }
        let key = FileSecrets().key(for: p.id), client = LLMClient()
        for e in ["none", "low", "medium", "high", "xhigh", "max"] {
            var req = LLMRequest(provider: p, apiKey: key, model: r.model, messages: [LLMMessage(role: "user", text: "1+1=? 只回答数字")], temperature: nil, maxTokens: 2048, effort: e)
            req.maxRetries = 0
            req.autoAdjust = false
            let t0 = Date()
            do {
                let res = try await client.stream(req)
                print(String(format: "%@ / %@ effort=%@：接受，%.1f 秒，思考 %d 字，回答 %@", p.name, r.model, e, Date().timeIntervalSince(t0), res.thinking.count, String(res.text.prefix(10))))
            } catch { print("\(p.name) / \(r.model) effort=\(e)：拒绝 \(error.localizedDescription.prefix(120))") }
        }
    }

    /// 用真实的 Key 给读论文和对话的模型各发一张写着数字的小图，看它们能不能读图
    @MainActor
    static func liveVision() async {
        let cfg = Store().loadConfig()
        let img = NSImage(size: NSSize(width: 240, height: 120))
        img.lockFocus()
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 240, height: 120).fill()
        ("4817" as NSString).draw(at: NSPoint(x: 40, y: 30), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 56), .foregroundColor: NSColor.black])
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        let secrets = FileSecrets(), client = LLMClient()
        var seen = Set<String>()
        for k in ["strong", "chat"] {
            let r = cfg.role(k)
            guard let p = cfg.provider(r.provider), seen.insert(p.id + r.model).inserted else { continue }
            var req = LLMRequest(provider: p, apiKey: secrets.key(for: p.id), model: r.model, messages: [LLMMessage(role: "user", text: "图里写的数字是多少？只回答数字", images: [png])], temperature: nil, maxTokens: 4096, effort: cfg.caps(provider: p.id, model: r.model)?.efforts.first)
            req.maxRetries = 0
            req.autoAdjust = false
            do {
                let res = try await client.stream(req)
                print("\(p.name) / \(r.model)：接受图像，回答 \(res.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))（正确答案 4817）")
            } catch { print("\(p.name) / \(r.model)：拒绝图像 \(error.localizedDescription.prefix(160))") }
        }
    }

    /// 用真实配置把资料库同步到云存储，再下载几个文件回来逐字节比对（不删除本地任何文件）
    @MainActor
    static func liveSync() async {
        let store = Store()
        let eng = Engine(store: store, secrets: FileSecrets())
        print("资料库：\(store.root.path)\n云存储：\(eng.archiveBackend()?.summary ?? "未设置")　自动同步：\(eng.config.cloudSync)　本地上限：\(eng.config.pdfCapMB) MB")
        let t0 = Date()
        let r = await eng.syncAll()
        print(String(format: "同步：上传 %d 个文件，失败 %d，耗时 %.0f 秒。%@", r.uploaded, r.failed, Date().timeIntervalSince(t0), eng.syncStatus))
        guard let b = eng.archiveBackend() else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pr-sync-check")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        var checks: [(String, URL)] = [("library.json", store.root.appendingPathComponent("library.json"))]
        for pid in store.library().order.prefix(2) {
            for rel in ["text.json", "notes.md", "analysis/brief.md"] where FileManager.default.fileExists(atPath: store.paperDir(pid).appendingPathComponent(rel).path) {
                checks.append(("papers/\(store.paperDir(pid).lastPathComponent)/\(rel)", store.paperDir(pid).appendingPathComponent(rel)))
            }
        }
        for (remote, local) in checks {
            let dest = tmp.appendingPathComponent(UUID().uuidString)
            do {
                try await b.get(remote, to: dest)
                print((try? Data(contentsOf: dest)) == (try? Data(contentsOf: local)) ? "一致：\(remote)" : "不一致：\(remote)")
            } catch { print("下载失败：\(remote) \(error.localizedDescription)") }
        }
        print("云端根目录：\((try? await b.list("")) ?? [])")
        print("本地缓存：\(StorageReport.size(eng.localCacheBytes()))")
    }

    /// 按真实的 GitHub Releases 走一遍检查和下载（devtool 自己没有版本号，相当于 0 版），不安装
    @MainActor
    static func liveUpdate() async {
        do {
            guard let r = try await Updater.check(includePrerelease: true) else { print("没有发现新版本"); return }
            print("发现 \(r.name)（\(r.version)，测试版 \(r.prerelease)），安装包 \(r.asset?.absoluteString ?? "无") \(r.assetSize) 字节")
            let app = try await Updater.download(r)
            print("下载并核对通过：\(app.path)")
        } catch { print("失败：\(error.localizedDescription)") }
    }
}
