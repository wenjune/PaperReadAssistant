import AppKit
import Foundation
import PDFKit
import Vision

/// 用 PDFKit 提取每页文本并切分章节。
public enum PDFText {
    public struct Extracted {
        public var pages: [String]
        public var toc: [(title: String, page: Int)]?
        public var title: String?
        /// PDFKit 给出的每页原始文字（没有清洗），和 PDF 里的选区位置一一对应
        public var raw: [String] = []
        /// 文字来自系统文字识别（扫描件）
        public var ocr = false
    }

    static let kindRules: [(String, Rx)] = [
        ("references", Rx(#"^(references|bibliography|works cited|参考文献|注释)"#)),
        ("appendix", Rx(#"^(appendix|appendices|supplementary|附录)"#)),
        ("abstract", Rx(#"^(abstract|摘要)"#)),
        ("intro", Rx(#"^(introduction|引言|绪论|导言|导论|问题的提出|研究缘起)"#)),
        ("related", Rx(#"(related work|background|preliminar|prior work|literature|theor|conceptual|hypothes|文献|理论|假设|概念)"#)),
        ("experiments", Rx(#"(experiment|evaluation|results|findings|benchmark|ablation|empirical|analysis|study|结果|发现|分析)"#)),
        ("conclusion", Rx(#"(conclusion|discussion|limitation|future work|broader impact|implication|acknowledg|结论|讨论|结语|余论)"#)),
        ("method", Rx(#"(method|approach|framework|model|formulation|proposed|our |architecture|design|pipeline|system|algorithm|data|sample|measure|procedure|participant|方法|设计|数据|样本|测量)"#)),
    ]
    /// 没有编号的常见章节标题（社科期刊常见）
    static let plainHeadRx = Rx(#"^(introduction|literature review|theoretical (framework|background)|conceptual framework|background|related work|research questions?( and hypotheses)?|hypotheses|methods?|methodology|data and methods?|materials and methods|research design|results|findings|analysis|discussion|general discussion|discussion and conclusions?|conclusions?|limitations( and future (research|directions))?|notes|引言|文献综述|研究方法|研究设计|研究发现|结论与讨论|结语|结论)\s*$"#, [.caseInsensitive])
    /// 中文论文里用阿拉伯数字编号的章节："1 引言"、"2. 文献综述"
    static let cnNumHeadRx = Rx(#"^(\d{1,2})[\s\.、．]+([\u4e00-\u9fff][^\s，。；,;：:]{1,24})$"#)
    /// 中文论文的章节："一、引言"
    static let cnHeadRx = Rx(#"^[一二三四五六七八九十]{1,3}[、．.]\s*[^\s，。；,;]{2,24}$"#)
    static let headRx = Rx(#"^(?:(\d{1,2}|[A-H])\.?\s+)?([A-Z][A-Za-z0-9 ,:;&/()'\-]{2,70})$"#)
    static let bareRx = Rx(#"^(abstract|references|bibliography|works cited|appendix|appendices|acknowledge?ments?|参考文献|参考资料|致谢|附录)[:：]?\s*$"#, [.caseInsensitive])
    static let numPrefixRx = Rx(#"^\s*(\d{1,2}|[A-Z])(\.\d+)*\.?\s+"#)
    static let leadTokenRx = Rx(#"^\S+\s+"#)
    /// 有些排版把章节号和标题拆成两行（"1\nIntroduction"），合并回一行
    static let numSplitRx = Rx(#"^[ \t]*((?:\d{1,2}|[A-H])(?:\.\d{1,2})*\.?)[ \t]*\n[ \t]*([A-Z][^\n]{1,78})$"#, [.anchorsMatchLines])

    static func compact(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) })
    }

    public static func clean(_ raw: String) -> String {
        var t = raw.precomposedStringWithCompatibilityMapping
        t = t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        t = Rx(#"[ \t]+\n"#).replace(t, "\n")
        t = Rx(#"(\w)-\n(\w)"#).replace(t, "$1$2")
        t = numSplitRx.replace(t, "$1 $2")
        t = Rx(#"\n{3,}"#).replace(t, "\n\n")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func extract(doc: PDFDocument) -> Extracted {
        var pages: [String] = [], raw: [String] = []
        for i in 0..<doc.pageCount {
            let s = doc.page(at: i)?.string ?? ""
            raw.append(s)
            pages.append(clean(s))
        }

        var toc: [(String, Int)] = []
        if var root = doc.outlineRoot, root.numberOfChildren > 0 {
            // 有的 PDF 目录最外层只有一个"文档标题"节点，章节挂在它下面
            if root.numberOfChildren == 1, let c = root.child(at: 0), c.numberOfChildren >= 3 { root = c }
            for i in 0..<root.numberOfChildren {
                guard let c = root.child(at: i), let label = c.label, let page = c.destination?.page else { continue }
                let idx = doc.index(for: page)
                if idx != NSNotFound, !compact(label).isEmpty { toc.append((label, idx + 1)) }
            }
        }
        return Extracted(pages: pages, toc: toc.count >= 3 ? toc : nil, title: guessTitle(doc: doc, firstPage: pages.first ?? ""), raw: raw)
    }

    public static func extract(data: Data) -> Extracted? {
        guard let doc = PDFDocument(data: data) else { return nil }
        return extract(doc: doc)
    }

    /// 纯文本文件：按换页符或 [[P n]] 标记分页，都没有就每 4000 字符一页
    public static func pages(fromText text: String) -> [String] {
        var parts = text.components(separatedBy: "\u{0C}")
        let marker = Rx(#"\[\[P\s*\d+\]\]"#)
        if parts.count == 1, marker.test(text) {
            parts = marker.replace(text, "\u{0C}").components(separatedBy: "\u{0C}")
            if parts.first?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { parts.removeFirst() }
        }
        if parts.count == 1 {
            let chars = Array(text)
            parts = stride(from: 0, to: max(chars.count, 1), by: 4000).map { String(chars[$0..<min($0 + 4000, chars.count)]) }
        }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    static func guessTitle(doc: PDFDocument, firstPage: String) -> String? {
        if let t = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String {
            let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.count >= 8, !s.lowercased().hasPrefix("microsoft word"), !s.lowercased().hasSuffix(".pdf"),
               !s.lowercased().hasSuffix(".dvi"), !s.lowercased().hasSuffix(".tex"), s.lowercased() != "untitled" { return s }
        }
        // 第一页字号最大的那段文字通常就是标题
        if let attr = doc.page(at: 0)?.attributedString, attr.length > 0 {
            var runs: [(CGFloat, String)] = []
            attr.enumerateAttribute(.font, in: NSRange(location: 0, length: min(attr.length, 6000))) { v, r, _ in
                guard let f = v as? NSFont else { return }
                runs.append((f.pointSize, attr.attributedSubstring(from: r).string))
            }
            // 页边竖排的 arXiv 戳字号很大，要排除
            runs.removeAll { $0.1.contains("arXiv:") }
            let big = runs.filter { $0.1.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 }.map(\.0).max() ?? 0
            if big > 0 {
                var parts: [String] = [], started = false
                for (size, text) in runs {
                    if size >= big - 0.6 { parts.append(text); started = true }
                    else if started, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
                }
                let t = Rx(#"\s+"#).replace(parts.joined(), " ").precomposedStringWithCompatibilityMapping
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if t.count >= 8, t.count <= 250, t.split(separator: " ").count >= 2 || t.count >= 12 { return t }
            }
        }
        let skip = Rx(#"^(arxiv:|published as|under review|preprint|accepted|proceedings|provided proper|\d+$)"#, [.caseInsensitive])
        let lines = firstPage.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let i = lines.firstIndex(where: { $0.count >= 12 && $0.split(separator: " ").count >= 2 && !skip.test($0) }) else { return nil }
        var title = lines[i]
        // 标题常常折成两行：下一行不像作者行（没有逗号、数字、@）就拼上
        if i + 1 < lines.count {
            let n = lines[i + 1]
            if n.count >= 4, n.count <= 90, !Rx(#"[,@\d∗†*]"#).test(n), n.first?.isUppercase == true || title.hasSuffix(":") { title += " " + n }
        }
        return title.count <= 250 ? title : nil
    }

    static func classify(_ title: String, _ prev: String?) -> String {
        let low = title.lowercased().trimmingCharacters(in: .whitespaces)
        for (kind, rx) in kindRules where rx.test(low) {
            if let prev, ["references", "appendix"].contains(prev), !["references", "appendix", "related"].contains(kind) { return "appendix" }
            if kind == "method", prev == "conclusion" { return "appendix" }
            return kind
        }
        guard let prev else { return "method" }
        if ["references", "appendix"].contains(prev) { return "appendix" }
        if ["abstract", "intro", "related"].contains(prev) { return "method" }
        return prev
    }

    public static func splitSections(pages: [String], toc: [(title: String, page: Int)]?) -> [Section] {
        struct Tmp { var title: String; var kind: String; var page: Int; var lines: [(Int, Substring)] }
        var secs: [Tmp] = []
        var prevKind: String?
        var seenNumbered = false, afterRefs = false
        var lastNum = 0, plainHeads = 0
        var lastLetter: UInt32 = 64
        var pending: [Int: [String]] = [:]
        for (t, p) in toc ?? [] { pending[p, default: []].append(compact(numPrefixRx.replace(t, ""))) }

        for (i, text) in pages.enumerated() {
            let pno = i + 1
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let s = line.trimmingCharacters(in: .whitespaces)
                var g = s.count < 80 ? headRx.groups(s) : nil
                var isHead = false
                if toc != nil, !s.isEmpty, s.count < 120 {
                    let ns = compact(s)
                    if let idx = pending[pno]?.firstIndex(where: { !$0.isEmpty && ns.hasSuffix($0) && ns.count - $0.count <= 4 }) {
                        pending[pno]?.remove(at: idx)
                        isHead = true
                        seenNumbered = true
                        g = headRx.groups(s)
                    }
                }
                if !isHead {
                    if bareRx.test(s) {
                        isHead = true
                    } else if toc == nil, plainHeadRx.test(s) || cnHeadRx.test(s) {
                        isHead = true
                        plainHeads += 1
                    } else if toc == nil, let cg = cnNumHeadRx.groups(s), let n = cg[1].flatMap(Int.init), n == lastNum + 1 || (lastNum == 0 && n <= 2) {
                        isHead = true
                        seenNumbered = true
                        lastNum = n
                        g = [s, cg[1], nil]
                    } else if toc == nil, let g, let num = g[1], let tt = g[2] {
                        // 没有 PDF 目录时靠版式猜：编号必须连续递增，避免把表格行、列表项当成章节
                        let words = tt.split(separator: " ")
                        let alpha = words.filter { $0.first?.isLetter == true }
                        let upper = Double(alpha.filter { $0.first?.isUppercase == true }.count) / Double(max(1, words.count))
                        var sequential = false
                        if let n = Int(num) {
                            sequential = n == lastNum + 1 || (lastNum == 0 && n <= 2)
                        } else if let a = num.unicodeScalars.first?.value,
                                  afterRefs || ["references", "appendix", "conclusion"].contains(prevKind ?? "") {
                            sequential = a == lastLetter + 1 || (lastLetter == 64 && a <= 66)
                        }
                        if (1...9).contains(words.count), upper >= 0.5, !s.hasSuffix("."), !s.hasSuffix(","), sequential {
                            isHead = true
                            seenNumbered = true
                            if let n = Int(num) { lastNum = n } else if let a = num.unicodeScalars.first?.value { lastLetter = a }
                        }
                    }
                }
                if isHead {
                    let hasNum = g?[1] != nil
                    let kind = classify(hasNum ? leadTokenRx.replace(s, "") : Rx(#"^[一二三四五六七八九十]{1,3}[、．.]\s*"#).replace(s, ""), prevKind)
                    secs.append(Tmp(title: s, kind: kind, page: pno, lines: []))
                    prevKind = kind
                    afterRefs = afterRefs || kind == "references" || kind == "appendix"
                    continue
                }
                if secs.isEmpty { secs.append(Tmp(title: "Front matter", kind: "front", page: pno, lines: [])) }
                secs[secs.count - 1].lines.append((pno, line))
            }
        }

        var out: [Section] = []
        for s in secs {
            var body: [String] = []
            var last = -1
            for (pno, line) in s.lines {
                if pno != last { body.append("[[P\(pno)]]"); last = pno }
                body.append(String(line))
            }
            out.append(Section(title: s.title, kind: s.kind, page: s.page,
                               text: body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if !seenNumbered, plainHeads < 3, out.count <= 3 {
            let full = pages.enumerated().map { "[[P\($0.offset + 1)]]\n\($0.element)" }.joined(separator: "\n")
            out = [Section(title: "全文", kind: "body", page: 1, text: full)]
        }
        return out
    }

    public static func build(pages: [String], toc: [(title: String, page: Int)]?, source: String, isPDF: Bool) -> TextInfo {
        var sections = splitSections(pages: pages, toc: toc)
        // PDF 目录和正文对不上时，退回按版式识别
        if toc != nil, sections.count < 4 { sections = splitSections(pages: pages, toc: nil) }
        let chars = pages.reduce(0) { $0 + $1.count }
        return TextInfo(nPages: pages.count, nChars: chars, source: source, isPDF: isPDF,
                        time: Date().timeIntervalSince1970, sections: sections)
    }

    // MARK: 扫描版 PDF 的文字识别

    /// 知网上较早的论文常常是扫描件，PDF 里没有文字层。用系统自带的文字识别（在本机完成，不联网）逐页识别。
    public static func ocr(doc: PDFDocument, progress: ((Int, Int) -> Void)? = nil) -> [String] {
        var out: [String] = []
        for i in 0..<doc.pageCount {
            autoreleasepool {
                progress?(i + 1, doc.pageCount)
                guard let page = doc.page(at: i) else { out.append(""); return }
                let box = page.bounds(for: .cropBox)
                let scale = 2200 / max(box.width, box.height, 1)
                let img = page.thumbnail(of: NSSize(width: box.width * scale, height: box.height * scale), for: .cropBox)
                guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { out.append(""); return }
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                req.usesLanguageCorrection = true
                try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                // 识别结果按从上到下、从左到右排；双栏时先左栏后右栏
                let obs = (req.results ?? []).filter { $0.topCandidates(1).first != nil }
                let twoCol = obs.filter { $0.boundingBox.width < 0.48 }.count > obs.count * 6 / 10
                let sorted = obs.sorted { a, b in
                    if twoCol {
                        let ca = a.boundingBox.midX < 0.5 ? 0 : 1, cb = b.boundingBox.midX < 0.5 ? 0 : 1
                        if ca != cb { return ca < cb }
                    }
                    return a.boundingBox.midY > b.boundingBox.midY
                }
                out.append(sorted.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n"))
            }
        }
        return out
    }

    // MARK: 页面图像（给多模态模型）

    /// 页面上的一块区域（页面坐标系）渲染成 PNG
    public static func regionPNG(_ page: PDFPage, rect: CGRect, scale: CGFloat = 2.5) -> Data? {
        let box = page.bounds(for: .cropBox)
        let r = rect.intersection(box)
        guard r.width > 4, r.height > 4 else { return nil }
        let full = page.thumbnail(of: NSSize(width: box.width * scale, height: box.height * scale), for: .cropBox)
        guard let cg = full.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // 缩略图的实际像素尺寸可能和请求的不完全一致，按实际比例换算
        let sx = CGFloat(cg.width) / box.width, sy = CGFloat(cg.height) / box.height
        let crop = CGRect(x: (r.minX - box.minX) * sx, y: (box.maxY - r.maxY) * sy, width: r.width * sx, height: r.height * sy).integral
        guard let part = cg.cropping(to: crop) else { return nil }
        let rep = NSBitmapImageRep(cgImage: part)
        return rep.representation(using: .png, properties: [:])
    }

    static func encode(_ img: NSImage, type: NSBitmapImageRep.FileType, quality: CGFloat) -> Data? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // 铺一层白底，避免透明背景的页面在 JPEG 里变黑
        guard let ctx = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard let flat = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: flat).representation(using: type, properties: [.compressionFactor: quality])
    }
}
