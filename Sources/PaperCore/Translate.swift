import AppKit
import CoreText
import Foundation
import PDFKit
import Vision

/// 选中文字的翻译记录（翻译笔记）：存在论文文件夹的 translations.json，再次选中同一段时直接显示
public struct TransNote: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID().uuidString
    public var text: String
    public var translation: String
    public var page: Int
    public var time = Date().timeIntervalSince1970
    /// 选中时每一行的位置（PDF 页面坐标 [x, y, 宽, 高]），原文上据此画出标记，点标记再看译文
    public var rects: [[Double]]?
    /// 标在哪个版本上：nil 是原文，"tr" 是译文 PDF
    public var layer: String?
    public init(text: String, translation: String, page: Int, rects: [[Double]]? = nil, layer: String? = nil) {
        self.text = text; self.translation = translation; self.page = page; self.rects = rects; self.layer = layer
    }
}

struct UncheckedBox<T>: @unchecked Sendable { let v: T; init(_ v: T) { self.v = v } }

extension Store {
    public func translations(_ id: String) -> [TransNote] { readJSON([TransNote].self, from: paperDir(id).appendingPathComponent("translations.json")) ?? [] }
    func saveTranslations(_ id: String, _ t: [TransNote]) { writeJSON(t, to: paperDir(id).appendingPathComponent("translations.json")) }
    /// 全文翻译生成的 PDF
    public func translatedPDFURL(_ id: String) -> URL { paperDir(id).appendingPathComponent("paper.translated.pdf") }
}

// MARK: - 版面：把一页的文字分成段落块、把译文画回原来的位置、给扫描件加文字层

public enum PDFLayout {
    public struct Block: Sendable { public var rect: CGRect; public var text: String; public var size: CGFloat }
    public typealias Placed = (rect: CGRect, text: String, size: CGFloat)

    static func isCJK(_ c: Character?) -> Bool { c?.unicodeScalars.first.map { $0.value >= 0x2E80 && $0.value <= 0x9FFF || $0.value >= 0xFF00 && $0.value <= 0xFFEF } ?? false }

    /// 按行取出文字，把同一栏里紧挨着、字号相近的行合成一段
    public static func blocks(_ page: PDFPage) -> [Block] {
        guard let sel = page.selection(for: page.bounds(for: .mediaBox)) else { return [] }
        var out: [Block] = []
        var last = CGRect.zero
        for l in sel.selectionsByLine() {
            let t = (l.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let r = l.bounds(for: page)
            guard !t.isEmpty, r.height > 2, r.width > 2 else { continue }
            if var b = out.last, join(b, last, r) {
                if b.text.hasSuffix("-"), !isCJK(t.first) { b.text.removeLast(); b.text += t }
                else { b.text += (isCJK(b.text.last) || isCJK(t.first) ? "" : " ") + t }
                b.rect = b.rect.union(r)
                out[out.count - 1] = b
            } else { out.append(Block(rect: r, text: t, size: r.height)) }
            last = r
        }
        return out
    }

    static func join(_ b: Block, _ last: CGRect, _ r: CGRect) -> Bool {
        let h = last.height
        guard r.height > h * 0.72, r.height < h * 1.4 else { return false }              // 字号相近
        let gap = last.minY - r.maxY
        guard gap > -h * 0.6, gap < h * 0.9 else { return false }                         // 紧挨着的下一行
        guard r.minX < b.rect.maxX, r.maxX > b.rect.minX, abs(r.minX - b.rect.minX) < h * 2.5 else { return false }   // 同一栏
        if last.maxX < b.rect.maxX - h * 2, b.rect.width > h * 8 { return false }         // 上一行没写满：段落结束
        return true
    }

    /// 值得翻译的段落：有足够多的文字（零散的图中标注、页码、纯公式不翻）
    public static func translatable(_ s: String) -> Bool {
        let letters = s.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        return letters >= 15 && Double(letters) / Double(max(s.unicodeScalars.count, 1)) >= 0.55
    }

    /// 模型返回的 [{"i": 段落编号, "t": "译文"}]，容忍多余文字
    public static func parseTranslations(_ text: String) -> [Int: String]? {
        guard let a = text.firstIndex(of: "["), let b = text.lastIndex(of: "]"), a < b,
              let arr = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [[String: Any]] else { return nil }
        var out: [Int: String] = [:]
        for o in arr { if let i = o["i"] as? Int, let t = o["t"] as? String { out[i] = t.trimmingCharacters(in: .whitespacesAndNewlines) } }
        return out
    }

    /// 页面背景色取样：盖住原文时用和纸面一样的颜色（扫描件的纸面通常不是纯白）
    static func background(_ page: PDFPage) -> (CGRect) -> CGColor {
        let box = page.bounds(for: .mediaBox)
        let white = CGColor(gray: 1, alpha: 1)
        guard box.width > 0, let tiff = page.thumbnail(of: CGSize(width: 240, height: 240 * box.height / box.width), for: .mediaBox).tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return { _ in white } }
        return { r in
            let x = Int((r.minX - 3 - box.minX) / box.width * CGFloat(rep.pixelsWide)), y = Int((1 - (r.midY - box.minY) / box.height) * CGFloat(rep.pixelsHigh))
            guard x >= 0, y >= 0, x < rep.pixelsWide, y < rep.pixelsHigh, let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.brightnessComponent > 0.75 else { return white }
            // 接近白色的一律按纯白处理，免得盖上去的色块和纸面有细微色差
            return c.brightnessComponent > 0.93 && c.saturationComponent < 0.06 ? white : c.cgColor
        }
    }

    static func eachPage(_ doc: PDFDocument, to url: URL, _ overlay: (Int, PDFPage, CGContext) -> Void) -> Bool {
        guard let ctx = CGContext(url as CFURL, mediaBox: nil, nil) else { return false }
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let b = page.bounds(for: .mediaBox)
            var box = CGRect(origin: .zero, size: page.rotation % 180 == 0 ? b.size : CGSize(width: b.height, height: b.width))
            ctx.beginPage(mediaBox: &box)
            ctx.saveGState()
            // 变换到页面自己的坐标系（处理旋转和页面原点），原页面作底，再在同一坐标系里叠加
            page.transform(ctx, for: .mediaBox)
            if let ref = page.pageRef { ctx.drawPDFPage(ref) } else { ctx.restoreGState(); ctx.saveGState(); page.draw(with: .mediaBox, to: ctx) }
            overlay(i, page, ctx)
            ctx.restoreGState()
            ctx.endPage()
        }
        ctx.closePDF()
        return true
    }

    static func isHeading(_ b: Placed) -> Bool { b.text.count < 40 && b.rect.height < b.size * 2.4 && !"。.；;，,：:".contains(b.text.last ?? " ") }

    static func font(_ chinese: Bool, _ s: CGFloat, heading: Bool) -> NSFont {
        let name = chinese ? (heading ? "PingFangSC-Semibold" : "STSongti-SC-Regular") : (heading ? "TimesNewRomanPS-BoldMT" : "TimesNewRomanPSMT")
        return NSFont(name: name, size: s) ?? (heading ? .boldSystemFont(ofSize: s) : .systemFont(ofSize: s))
    }

    static func setter(_ text: String, _ font: NSFont, spacing: CGFloat) -> CTFramesetter {
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = spacing
        ps.alignment = .justified
        return CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: ps, .foregroundColor: NSColor.black]))
    }

    static func height(_ fs: CTFramesetter, _ width: CGFloat) -> CGFloat {
        CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRange(), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil).height
    }

    /// 这段译文在原来的框里放得下的最大字号（不超过 cap）
    static func fit(_ b: Placed, chinese: Bool, cap: CGFloat) -> CGFloat {
        var s = max(cap, 5)
        while s > 5 {
            if height(setter(b.text, font(chinese, s, heading: isHeading(b)), spacing: s * 0.2), b.rect.width) <= b.rect.height + 1.5 { return s }
            s -= 0.25
        }
        return 5
    }

    /// 生成译文 PDF。原页面作底，插图、公式、表格的位置不变；正文段落用纸面的颜色盖住后重新排版：
    /// 全文正文统一字号（取各段放得下的字号里偏小的一档），标题用粗体，段落比原文短时把行距拉开占满原来的位置，不留大块空白
    public static func render(_ doc: PDFDocument, pages: [[Placed]], to url: URL, chinese: Bool) -> Bool {
        let fits = pages.flatMap { $0 }.filter { $0.text.count >= 60 && !isHeading($0) }.map { fit($0, chinese: chinese, cap: min($0.size * 0.92, 13)) }.sorted()
        let uniform = fits.isEmpty ? 9 : fits[fits.count / 5]
        return eachPage(doc, to: url) { i, page, ctx in
            guard i < pages.count else { return }
            let bg = background(page)
            for b in pages[i] where !b.text.isEmpty {
                ctx.setFillColor(bg(b.rect))
                ctx.fill(b.rect.insetBy(dx: -1.5, dy: -1))
                drawText(b, uniform: uniform, chinese: chinese, ctx: ctx)
            }
        }
    }

    static func drawText(_ b: Placed, uniform: CGFloat, chinese: Bool, ctx: CGContext) {
        let head = isHeading(b), rect = b.rect
        let s = fit(b, chinese: chinese, cap: head ? min(b.size * 0.9, 22) : min(uniform, b.size * 0.92))
        let f = font(chinese, s, heading: head)
        var spacing = s * 0.2
        var fs = setter(b.text, f, spacing: spacing)
        var h = height(fs, rect.width)
        if !head, h < rect.height - 2 {
            // 译文比原文短：把行距拉开一些，占满原来的位置
            let probe = CTFramesetterCreateFrame(fs, CFRange(), CGPath(rect: CGRect(x: 0, y: 0, width: rect.width, height: 20000), transform: nil), nil)
            let n = CFArrayGetCount(CTFrameGetLines(probe))
            if n > 1 {
                spacing = min(spacing + (rect.height - h) / CGFloat(n - 1), s * 0.9)
                fs = setter(b.text, f, spacing: spacing)
                h = height(fs, rect.width)
            }
        }
        // 放不下时往下多占一点，不截断
        let boxH = max(rect.height, h) + 2
        ctx.textMatrix = .identity
        CTFrameDraw(CTFramesetterCreateFrame(fs, CFRange(), CGPath(rect: CGRect(x: rect.minX, y: rect.maxY - boxH, width: rect.width + 0.5, height: boxH), transform: nil), nil), ctx)
    }

    /// 把一页渲染成图片（文字识别用）
    public static func pageImage(_ page: PDFPage, scale: CGFloat = 2.5) -> CGImage? {
        let b = page.bounds(for: .mediaBox)
        return page.thumbnail(of: CGSize(width: b.width * scale, height: b.height * scale), for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// 识别一页图片里的文字，返回每一行在页面坐标里的位置
    public static func ocrLines(_ image: CGImage, box: CGRect) -> [(CGRect, String)] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        req.usesLanguageCorrection = true
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
        return (req.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first?.string, !t.isEmpty else { return nil }
            let b = o.boundingBox
            return (CGRect(x: box.minX + b.minX * box.width, y: box.minY + b.minY * box.height, width: b.width * box.width, height: b.height * box.height), t)
        }
    }

    /// 给纯图片的 PDF 加一层看不见的文字：页面看起来和原来完全一样，但可以选中、搜索、标注和翻译
    public static func addTextLayer(_ doc: PDFDocument, lines: [[(CGRect, String)]], to url: URL) -> Bool {
        eachPage(doc, to: url) { i, _, ctx in
            guard i < lines.count else { return }
            ctx.setTextDrawingMode(.invisible)
            for (r, t) in lines[i] where r.width > 1 && r.height > 1 {
                let font = NSFont(name: "PingFangSC-Regular", size: r.height * 0.8) ?? .systemFont(ofSize: r.height * 0.8)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: t, attributes: [.font: font]))
                let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                guard w > 0 else { continue }
                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.translateBy(x: r.minX, y: r.minY + r.height * 0.2)
                ctx.scaleBy(x: r.width / w, y: 1)      // 拉伸到和图片里那一行一样宽，选中时范围才对得上
                ctx.textPosition = .zero
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }
        }
    }
}

// MARK: - 翻译选中的文字、翻译全文、给扫描件加文字层

extension Engine {
    public nonisolated static func transKey(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "-\n", with: "").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// 以前翻译过这段就直接返回
    public func savedTranslation(_ pid: String, _ text: String) -> String? {
        let k = Engine.transKey(text)
        return k.isEmpty ? nil : store.translations(pid).last { Engine.transKey($0.text) == k }?.translation
    }

    /// 中英互译选中的文字，结果记进翻译笔记
    @discardableResult
    public func translateSnippet(_ pid: String, text: String, page: Int, rects: [[Double]]? = nil, layer: String? = nil, onDone: @escaping @MainActor (String?) -> Void) -> LiveRun {
        start(kind: "translate", pid: pid, title: "翻译选中的文字", key: "\(pid):tr:\(Engine.transKey(text).hashValue)") { [unowned self] run in
            do {
                let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_translate.md")), LLMMessage(role: "user", text: String(text.prefix(6000)))])
                let t = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { throw LLMError.empty }
                let k = Engine.transKey(text)
                let old = self.store.translations(pid).last { Engine.transKey($0.text) == k }
                var all = self.store.translations(pid).filter { Engine.transKey($0.text) != k }
                all.append(TransNote(text: text, translation: t, page: page, rects: rects ?? old?.rects, layer: rects == nil ? old?.layer : layer))
                self.store.saveTranslations(pid, all)
                self.onPaperChanged?(pid)
                onDone(t)
            } catch { onDone(nil); throw error }
        }
    }

    /// 以前的翻译记录没有记下位置：按原文在那一页里找回来，补上原文上的标记
    public func locateTranslations(_ pid: String) {
        var all = store.translations(pid)
        guard all.contains(where: { $0.rects == nil }) else { return }
        var docs: [String: PDFDocument] = [:]
        func doc(_ layer: String?) -> PDFDocument? {
            let key = layer ?? ""
            if let d = docs[key] { return d }
            let url = layer == "tr" ? store.translatedPDFURL(pid) : store.pdfURL(pid)
            guard store.fm.fileExists(atPath: url.path), let d = PDFDocument(url: url) else { return nil }
            docs[key] = d
            return d
        }
        var changed = false
        for i in all.indices where all[i].rects == nil {
            guard let d = doc(all[i].layer), let page = d.page(at: all[i].page - 1) else { continue }
            if let r = Engine.findRects(all[i].text, on: page) { all[i].rects = r; changed = true }
        }
        guard changed else { return }
        store.saveTranslations(pid, all)
        onPaperChanged?(pid)
    }

    /// 在一页里找一段文字（忽略空白、换行和大小写的差别），返回每一行的位置
    public nonisolated static func findRects(_ text: String, on page: PDFPage) -> [[Double]]? {
        guard let ps = page.string, !ps.isEmpty else { return nil }
        // 页面文字去掉空白后逐字记下在原文里的位置（UTF-16），方便把找到的范围换算回去
        var norm: [Character] = [], offs: [Int] = []
        var off = 0
        for ch in ps {
            if !ch.isWhitespace && ch != "-" { norm.append(Character(ch.lowercased())); offs.append(off) }
            off += ch.utf16.count
        }
        let target = text.filter { !$0.isWhitespace && $0 != "-" }.lowercased()
        guard target.count >= 4 else { return nil }
        let hay = String(norm)
        // 先找整段；找不到就找开头的一截定位起点，长度按原文估计
        var start: Int?, end: Int?
        if let r = hay.range(of: target) {
            start = hay.distance(from: hay.startIndex, to: r.lowerBound); end = start! + target.count - 1
        } else if let r = hay.range(of: String(target.prefix(40))) {
            start = hay.distance(from: hay.startIndex, to: r.lowerBound); end = min(norm.count - 1, start! + target.count - 1)
        }
        guard let s = start, let e = end, s < offs.count, e < offs.count else { return nil }
        let lastLen = ps.utf16.count - offs[e] >= 1 ? 1 : 0
        guard let sel = page.selection(for: NSRange(location: offs[s], length: offs[e] - offs[s] + lastLen)) else { return nil }
        let rects = sel.selectionsByLine().map { l -> [Double] in
            let b = l.bounds(for: page)
            return [b.minX, b.minY, b.width, b.height].map { Double($0) }
        }.filter { $0[2] > 0 && $0[3] > 0 }
        return rects.isEmpty ? nil : rects
    }

    public func deleteTranslation(_ pid: String, _ id: String) {
        store.saveTranslations(pid, store.translations(pid).filter { $0.id != id })
        onPaperChanged?(pid)
    }

    func translateBlocks(_ run: LiveRun, _ blocks: [PDFLayout.Block], _ sys: String) async -> [Int: String]? {
        let items = blocks.enumerated().filter { PDFLayout.translatable($0.element.text) }
        guard !items.isEmpty else { return [:] }
        guard let data = try? JSONSerialization.data(withJSONObject: items.map { ["i": $0.offset, "t": $0.element.text] as [String: Any] }),
              let c = try? await call(run, role: "util", messages: [LLMMessage(role: "system", text: sys), LLMMessage(role: "user", text: String(decoding: data, as: UTF8.self))]) else { return nil }
        return PDFLayout.parseTranslations(c.result.text)
    }

    /// 翻译全文：默认英译中（原文主要是中文时译成英文），保留版式和插图，结果存成 paper.translated.pdf
    @discardableResult
    public func translatePDF(_ pid: String) -> LiveRun {
        start(kind: "trpdf", pid: pid, title: "翻译全文", key: "\(pid):trpdf") { [unowned self] run in
            try await self.ensurePDF(pid)
            guard var doc = PDFDocument(url: self.store.pdfURL(pid)) else { throw FetchError.failed("打不开这篇论文的 PDF") }
            func head(_ d: PDFDocument) -> String { (0..<min(3, d.pageCount)).compactMap { d.page(at: $0)?.string }.joined() }
            var sample = head(doc)
            if sample.trimmingCharacters(in: .whitespacesAndNewlines).count <= 100 {
                // 扫描件：先自动识别文字、加上文字层，再翻译
                run.addLog("这个 PDF 是纯图片，先识别文字…")
                _ = try await self.buildTextLayer(pid, run)
                guard let d2 = PDFDocument(url: self.store.pdfURL(pid)) else { throw FetchError.failed("打不开这篇论文的 PDF") }
                doc = d2
                sample = head(doc)
                guard sample.trimmingCharacters(in: .whitespacesAndNewlines).count > 100 else { throw FetchError.failed("没能从这个 PDF 里识别出文字，无法翻译") }
            }
            let cjk = Double(sample.unicodeScalars.filter { $0.value >= 0x4E00 && $0.value <= 0x9FFF }.count) / Double(max(sample.unicodeScalars.count, 1))
            let chinese = cjk < 0.2
            var sys = self.prompts.text("_translate_page.md").replacingOccurrences(of: "{{lang}}", with: chinese ? "中文" : "英文")
                + "\n\n论文题目：\(self.store.meta(pid)?.title ?? "")"
            // 先让模型看论文开头，定下术语表，全文按同一套译法翻译
            run.addLog("整理术语表…")
            if let g = try? await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_translate_terms.md").replacingOccurrences(of: "{{lang}}", with: chinese ? "中文" : "英文")),
                                                                              LLMMessage(role: "user", text: String(sample.prefix(12000)))]) {
                let t = g.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { sys += "\n\n术语表（全文统一按这个译法）：\n" + t.prefix(2000) }
            }
            let n = doc.pageCount, width = max(1, min(self.config.concurrency, 4))
            run.total = n
            run.addLog("共 \(n) 页，译成\(chinese ? "中文" : "英文")…")
            let blocks: [[PDFLayout.Block]] = (0..<n).map { doc.page(at: $0).map(PDFLayout.blocks) ?? [] }
            var out: [[PDFLayout.Placed]] = Array(repeating: [], count: n)
            var failed = 0, i = 0
            while i < n {
                try Task.checkCancellation()
                let batch = Array(i..<min(i + width, n))
                let tasks = batch.map { p in Task { @MainActor [unowned self] in await self.translateBlocks(run, blocks[p], sys) } }
                for (k, t) in tasks.enumerated() {
                    let p = batch[k]
                    guard let tr = await t.value else { failed += 1; continue }
                    out[p] = blocks[p].enumerated().compactMap { j, b in (tr[j] ?? "").isEmpty ? nil : (rect: b.rect, text: tr[j]!, size: b.size) }
                }
                i += width
                run.done = min(i, n)
            }
            guard failed < n else { throw FetchError.failed("每一页都没有翻译成功，请检查模型设置后重试") }
            if failed > 0 { run.addLog("\(failed) 页没有翻译成功，这几页保留原文") }
            let tmp = self.store.paperDir(pid).appendingPathComponent(".translating.pdf")
            guard PDFLayout.render(doc, pages: out, to: tmp, chinese: chinese) else { throw FetchError.failed("译文 PDF 没有生成成功") }
            let dest = self.store.translatedPDFURL(pid)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            self.onPaperChanged?(pid)
        }
    }

    /// 没有文字层的页占一半以上，就算是图片 PDF（扫描件、导出成图片的译文）
    public nonisolated static func needsTextLayer(_ url: URL) -> Bool {
        guard let d = PDFDocument(url: url), d.pageCount > 0 else { return false }
        let n = min(d.pageCount, 40)
        let empty = (0..<n).filter { (d.page(at: $0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count <= 20 }.count
        return empty * 2 >= n
    }

    /// 图片 PDF：识别文字，生成带文字层的 PDF 替换原文件（原文留作 paper.orig.pdf）。translated 为真时处理的是译文 PDF
    @discardableResult
    public func makeSearchable(_ pid: String, translated: Bool = false) -> LiveRun {
        start(kind: "ocrpdf", pid: pid, title: translated ? "识别译文 PDF 的文字" : "识别扫描件的文字", key: "\(pid):ocrpdf\(translated ? ":tr" : "")") { [unowned self] run in
            _ = try await self.buildTextLayer(pid, run, translated: translated)
        }
    }

    /// 打开论文、导入或拖入 PDF 之后调用：原文或译文是图片 PDF、还没有文字层的，自动补上，这样才能选中、标注和翻译。
    /// 每个文件每次运行只检查一次；识别不出文字的文件记下来，以后不再重复尝试
    public func autoTextLayer(_ pid: String) {
        guard config.autoTextLayer else { return }
        for tr in [false, true] {
            let url = tr ? store.translatedPDFURL(pid) : store.pdfURL(pid)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
            guard let size else { continue }
            let tag = "\(pid):\(tr):\(size)"
            guard !triedTextLayer.contains(tag), !store.readString(pid, ".ocr-skip").contains("\(url.lastPathComponent):\(size)") else { continue }
            triedTextLayer.insert(tag)
            Task { @MainActor [weak self] in
                let need = await Task.detached(priority: .utility) { Engine.needsTextLayer(url) }.value
                if need { self?.makeSearchable(pid, translated: tr) }
            }
        }
    }

    /// 给没有文字的页识别文字并加上文字层（已经有文字的页不动）。不需要处理时返回 false
    @discardableResult
    func buildTextLayer(_ pid: String, _ run: LiveRun, translated: Bool = false) async throws -> Bool {
        let fm = FileManager.default, url = translated ? store.translatedPDFURL(pid) : store.pdfURL(pid)
        guard fm.fileExists(atPath: url.path), let doc = PDFDocument(url: url) else { throw FetchError.failed("本地没有这个 PDF") }
        guard Engine.needsTextLayer(url) else { return false }
        run.total = doc.pageCount
        var lines: [[(CGRect, String)]] = []
        for i in 0..<doc.pageCount {
            try Task.checkCancellation()
            guard let page = doc.page(at: i), (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count <= 20, let img = PDFLayout.pageImage(page) else { lines.append([]); run.done = i + 1; continue }
            let box = page.bounds(for: .mediaBox), b = UncheckedBox(img)
            lines.append(await Task.detached(priority: .utility) { PDFLayout.ocrLines(b.v, box: box) }.value)
            run.done = i + 1
        }
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard lines.contains(where: { !$0.isEmpty }) else {
            // 一个字都没认出来（例如全是图）：记下来，以后不再试
            store.writeString(pid, ".ocr-skip", store.readString(pid, ".ocr-skip") + "\(url.lastPathComponent):\(size ?? 0)\n")
            run.addLog("没有识别出文字，保持原样")
            return false
        }
        let tmp = store.paperDir(pid).appendingPathComponent(".ocr.pdf")
        guard PDFLayout.addTextLayer(doc, lines: lines, to: tmp), let check = PDFDocument(url: tmp), check.pageCount == doc.pageCount,
              (check.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count > 30 else {
            try? fm.removeItem(at: tmp)
            throw FetchError.failed("文字层没有生成成功，原来的 PDF 没有改动")
        }
        if translated {
            try fm.removeItem(at: url)
        } else {
            let orig = store.paperDir(pid).appendingPathComponent("paper.orig.pdf")
            if fm.fileExists(atPath: orig.path) { try fm.removeItem(at: url) } else { try fm.moveItem(at: url, to: orig) }
        }
        try fm.moveItem(at: tmp, to: url)
        if !translated {
            let newSize = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
            store.updateMeta(pid) { $0.pdfBytes = newSize ?? $0.pdfBytes; $0.pdfEdited = true }
        }
        run.addLog("已加上文字层，可以选中、标注和翻译了")
        pdfVersion += 1
        onPaperChanged?(pid)
        return true
    }

    // MARK: 研究画像

    /// 读文件夹里最近改过的文档（PDF 取前几页，文本文件取开头），用来总结研究方向
    public nonisolated static func profileDocs(_ folder: URL, maxFiles: Int = 40, perFile: Int = 2500) -> [(name: String, text: String)] {
        let exts: Set<String> = ["pdf", "md", "markdown", "txt", "tex", "bib"]
        var files: [(URL, Date)] = []
        if let en = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
            while let f = en.nextObject() as? URL {
                guard exts.contains(f.pathExtension.lowercased()) else { continue }
                files.append((f, (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast))
                if files.count > 2000 { break }
            }
        }
        return files.sorted { $0.1 > $1.1 }.prefix(maxFiles).compactMap { f, _ in
            var t = ""
            if f.pathExtension.lowercased() == "pdf" {
                guard let d = PDFDocument(url: f) else { return nil }
                t = (0..<min(3, d.pageCount)).compactMap { d.page(at: $0)?.string }.joined(separator: "\n")
            } else { t = (try? String(contentsOf: f, encoding: .utf8)) ?? "" }
            t = String(t.trimmingCharacters(in: .whitespacesAndNewlines).prefix(perFile))
            return t.count > 40 ? (f.lastPathComponent, t) : nil
        }
    }

    /// 让模型读指定文件夹，总结研究者当前的研究方向。结果交给调用方保存（可以再手动修改）
    @discardableResult
    public func summarizeProfile(folder: String, onDone: @escaping @MainActor (String) -> Void) -> LiveRun {
        start(kind: "profile", pid: nil, title: "总结研究方向", key: "profile") { [unowned self] run in
            guard !folder.isEmpty, FileManager.default.fileExists(atPath: folder) else { throw FetchError.failed("请先选择一个放着你自己的论文、开题报告或笔记的文件夹") }
            run.addLog("读取文件夹…")
            let docs = await Task.detached(priority: .utility) { Engine.profileDocs(URL(fileURLWithPath: folder)) }.value
            guard !docs.isEmpty else { throw FetchError.failed("文件夹里没有找到可以读的文件（支持 PDF、Markdown、txt、tex）") }
            run.addLog("读到 \(docs.count) 个文件，正在总结…")
            var rc = self.config.role(self.config.profileRole.isEmpty ? "strong" : self.config.profileRole)
            if !self.config.profileEffort.isEmpty { rc.effort = self.config.profileEffort }
            let user = "研究者自己填写的研究方向：\(self.config.focus.isEmpty ? "（未填写）" : self.config.focus)\n\n" + docs.map { "<文件 \($0.name)>\n\($0.text)\n</文件>" }.joined(separator: "\n\n")
            let c = try await self.callOnce(run, rc, [LLMMessage(role: "system", text: self.prompts.text("_profile.md")), LLMMessage(role: "user", text: String(user.prefix(120_000)))], onEvent: nil, allowWait: true)
            let t = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { throw LLMError.empty }
            onDone(t)
        }
    }
}
