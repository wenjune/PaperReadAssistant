import PDFKit
import Foundation
import PaperCore

// 开发期自测。运行：
//   swift run devtool                核心逻辑自测（不联网）
//   swift run devtool --sections F   打印某个 PDF 的章节切分结果
//   swift run devtool --icon         生成 App 图标

let args = Array(CommandLine.arguments.dropFirst())

if args.first == "--sections" {
    for f in args.dropFirst() { Checks.printSections(f) }
    exit(0)
}
if args.first == "--icon" {
    let ok = IconMaker.make()
    print(ok ? "图标已生成：Resources/AppIcon/AppIcon.icns" : "图标生成失败")
    exit(ok ? 0 : 1)
}
if args.first == "--demo", args.count > 1 {
    await Checks.demo(args[1])
    exit(0)
}
if args.first == "--find", args.count >= 2 {
    await Checks.liveFind(args[1])
    exit(0)
}
if args.first == "--caps" {
    await Checks.liveCaps(useKeys: args.count > 1 && args[1] == "--keys")
    exit(0)
}
if args.first == "--probe", args.count >= 2 {
    await Checks.liveProbe(args[1])
    exit(0)
}
if args.first == "--vision" {
    await Checks.liveVision()
    exit(0)
}
if args.first == "--sync" {
    await Checks.liveSync()
    exit(0)
}
if args.first == "--update-check" {
    await Checks.liveUpdate()
    exit(0)
}
if args.first == "--layout-demo", args.count > 2 {
    // 版式自检：不调用模型，用一段固定的中文填进每个正文段落，看译文排版的位置和遮盖效果
    if let d = PDFDocument(url: URL(fileURLWithPath: args[1])) {
        let pages = (0..<min(d.pageCount, 3)).map { i in PDFLayout.blocks(d.page(at: i)!).filter { PDFLayout.translatable($0.text) }.map { (rect: $0.rect, text: String(repeating: "这是一段用来检查版式的中文译文，", count: max(1, $0.text.count / 32)), size: $0.size) } }
        print(PDFLayout.render(d, pages: pages, to: URL(fileURLWithPath: args[2]), chinese: true))
    }
    exit(0)
}
if args.first == "--organize" {
    // 用真实配置对资料库（PAPER_DATA_DIR，建议指向副本）跑一次 AI 整理，打印模型的原始回复和得到的建议
    await Checks.liveOrganize(Array(args.dropFirst()))
    exit(0)
}
if args.first == "--links" {
    // 用真实配置整理一篇论文的关联并生成思维导图（PAPER_DATA_DIR 建议指向副本）
    await Checks.liveLinks(args.count > 1 ? args[1] : "")
    exit(0)
}
if args.first == "--guide" {
    // 用真实配置生成一次带读指引，打印给模型的材料和结果（不保存）
    await Checks.liveGuide()
    exit(0)
}
if args.first == "--fetch", args.count >= 2 {
    // 用真实配置试一次获取全文（PAPER_DATA_DIR 建议指向副本）
    await Checks.liveFetch(args[1])
    exit(0)
}
if args.first == "--quota" {
    await Checks.liveQuota()
    exit(0)
}
if args.first == "--ask" {
    await Checks.liveAsk(Array(args.dropFirst()))
    exit(0)
}
if args.first == "--live" {
    await Checks.live(args.count > 1 ? args[1] : "brief", paper: args.count > 2 ? args[2] : "")
    exit(0)
}
await Checks.runAll()
