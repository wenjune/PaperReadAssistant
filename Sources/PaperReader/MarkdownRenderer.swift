import AppKit
import PaperCore

/// 圆角气泡：自己画背景，只画在左边距之外（系统默认的背景会把边距也涂上）
final class BubbleBlock: NSTextBlock {
    var fill: NSColor = .clear
    var stroke: NSColor = .clear
    var leftMargin: CGFloat = 0

    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView, characterRange charRange: NSRange, layoutManager: NSLayoutManager) {
        var r = frameRect
        r.origin.x += leftMargin
        r.size.width -= leftMargin
        r = r.insetBy(dx: 0.5, dy: 0.5)
        guard r.width > 4, r.height > 4 else { return }
        let path = NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
        fill.setFill(); path.fill()
        stroke.setStroke(); path.lineWidth = 1; path.stroke()
    }
}

/// 把 Markdown 渲染成富文本，交给系统文本引擎显示（不使用 WebView，省内存、启动快）。
/// 解析用 Foundation 自带的 Markdown 解析器，这里只负责排版：标题、列表、表格、引用、代码块、引文标签、折叠的参考答案。
enum MarkdownRenderer {
    struct Options {
        var streaming = false
        var revealed: Set<Int> = []
        var size: CGFloat = 14
        /// 在每一条列表项后面加一个"深挖"入口
        var dig = false
    }

    static let citeScheme = "prcite", revealScheme = "prreveal", digScheme = "prdig", actionScheme = "pract"
    static let placeholderRx = Rx(#"⟦C(\d+)⟧"#)

    static func font(_ size: CGFloat, bold: Bool = false, italic: Bool = false, mono: Bool = false) -> NSFont {
        var f = mono ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: bold ? .semibold : .regular)
            : NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        if italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
        return f
    }

    static func render(_ md: String, pages: PaperPages?, _ o: Options = Options()) -> NSAttributedString {
        let (text, cites) = CiteParser.extract(md)
        let out = NSMutableAttributedString()
        let opts = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: true, interpretedSyntax: .full,
                                                           failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: text, options: opts) else {
            out.append(NSAttributedString(string: text, attributes: [.font: font(o.size), .foregroundColor: NSColor.labelColor]))
            return out
        }

        var tables: [Int: NSTextTable] = [:], boxes: [Int: NSTextBlock] = [:]
        var seenItems = Set<Int>(), answers: [Int: Int] = [:], hidden = Set<Int>()
        var curBlock = -1, curStyle = NSParagraphStyle.default, curFont = font(o.size), curColor = NSColor.labelColor
        var first = true
        var curDig = false, curPlain = ""

        func endBlock() {
            guard !first else { return }
            if curDig {
                // 标签性质的条目（很短，或者以冒号结尾）不加入口
                let t = placeholderRx.replace(curPlain, "").trimmingCharacters(in: .whitespacesAndNewlines)
                var c = URLComponents()
                c.scheme = digScheme
                c.host = "d"
                c.queryItems = [URLQueryItem(name: "t", value: String(t.prefix(80)))]
                if t.count >= 12, !t.hasSuffix("："), !t.hasSuffix(":"), let u = c.url {
                    out.append(NSAttributedString(string: "\u{2009}⊕", attributes: [
                        .font: font(o.size), .foregroundColor: NSColor.controlAccentColor.withAlphaComponent(0.6), .paragraphStyle: curStyle, .link: u,
                        .toolTip: "深挖这一条：只带相关的几页回原文查证，把依据和判断写在它下面"]))
                }
                curDig = false
            }
            out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: curStyle, .font: curFont]))
        }

        for run in parsed.runs {
            let comps = run.presentationIntent?.components ?? []
            let blockID = comps.first?.identity ?? -2
            var runText = String(parsed[run.range].characters)

            // 这一块所在的结构
            var level = 0, isCode = false, isRule = false, quoteID: Int?, listDepth = 0
            var item: (id: Int, ordinal: Int, ordered: Bool)?
            var cell: (table: Int, cols: Int, row: Int, col: Int)?
            var row = 0, col = 0
            for (i, c) in comps.enumerated() {
                switch c.kind {
                case let .header(l): level = l
                case .codeBlock: isCode = true
                case .thematicBreak: isRule = true
                case .blockQuote: if quoteID == nil { quoteID = c.identity }
                case let .listItem(ord):
                    listDepth += 1
                    if item == nil {
                        var ordered = false
                        if i + 1 < comps.count, case .orderedList = comps[i + 1].kind { ordered = true }
                        item = (c.identity, ord, ordered)
                    }
                case .tableHeaderRow: row = 0
                case let .tableRow(r): row = r
                case let .tableCell(cc): col = cc
                case let .table(columns): cell = (c.identity, columns.count, row, col)
                default: break
                }
            }

            // 折叠的参考答案：以"参考答案"开头的引用块
            if let q = quoteID {
                if hidden.contains(q) { continue }
                if answers[q] == nil, blockID != curBlock, runText.trimmingCharacters(in: .whitespaces).hasPrefix("参考答案") {
                    let n = answers.count
                    answers[q] = n
                    let shown = o.revealed.contains(n)
                    endBlock(); first = false
                    let ps = NSMutableParagraphStyle()
                    ps.paragraphSpacing = 6
                    curStyle = ps; curFont = font(o.size - 1); curBlock = -3
                    out.append(NSAttributedString(string: shown ? "▾ 隐藏参考答案" : "▸ 显示参考答案", attributes: [
                        .font: font(o.size - 1, bold: true), .foregroundColor: NSColor.controlAccentColor, .paragraphStyle: ps,
                        .link: URL(string: "\(revealScheme)://\(n)")!]))
                    if !shown { hidden.insert(q); continue }
                }
            }

            if blockID != curBlock {
                endBlock()
                first = false
                curBlock = blockID
                curPlain = ""
                let ps = NSMutableParagraphStyle()
                ps.lineSpacing = 3.5
                ps.paragraphSpacing = 8
                curFont = font(o.size)
                curColor = .labelColor
                var blocks: [NSTextBlock] = []
                if let q = quoteID {
                    let b = boxes[q] ?? {
                        let b = NSTextBlock()
                        b.setContentWidth(100, type: .percentageValueType)
                        b.setBorderColor(.controlAccentColor.withAlphaComponent(0.55), for: .minX)
                        b.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
                        b.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
                        b.setWidth(4, type: .absoluteValueType, for: .padding, edge: .minY)
                        b.setWidth(4, type: .absoluteValueType, for: .padding, edge: .maxY)
                        b.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.05)
                        boxes[q] = b
                        return b
                    }()
                    blocks.append(b)
                    curColor = .secondaryLabelColor
                }
                if let c = cell {
                    let t = tables[c.table] ?? {
                        let t = NSTextTable()
                        t.numberOfColumns = c.cols
                        t.collapsesBorders = true
                        t.hidesEmptyCells = false
                        tables[c.table] = t
                        return t
                    }()
                    let b = NSTextTableBlock(table: t, startingRow: c.row, rowSpan: 1, startingColumn: c.col, columnSpan: 1)
                    b.setBorderColor(.separatorColor)
                    b.setWidth(0.5, type: .absoluteValueType, for: .border)
                    b.setWidth(5, type: .absoluteValueType, for: .padding)
                    b.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                    b.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
                    if c.row == 0 { b.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06) }
                    blocks.append(b)
                    ps.paragraphSpacing = 0
                    ps.lineSpacing = 2
                    curFont = font(o.size - 1, bold: c.row == 0)
                }
                if isCode {
                    let b = boxes[blockID] ?? NSTextBlock()
                    boxes[blockID] = b
                    b.setContentWidth(100, type: .percentageValueType)
                    b.backgroundColor = NSColor.labelColor.withAlphaComponent(0.055)
                    b.setWidth(9, type: .absoluteValueType, for: .padding)
                    blocks.append(b)
                    ps.paragraphSpacing = 0
                    ps.lineSpacing = 2
                    curFont = font(o.size, mono: true)
                }
                if level > 0 {
                    let sizes: [CGFloat] = [o.size + 6, o.size + 3.5, o.size + 1.5, o.size + 0.5]
                    curFont = font(sizes[min(level, 4) - 1], bold: true)
                    ps.paragraphSpacingBefore = level <= 2 ? 16 : 11
                    ps.paragraphSpacing = 6
                }
                if listDepth > 0 {
                    let indent = CGFloat(listDepth) * 20
                    ps.firstLineHeadIndent = indent - 14
                    ps.headIndent = indent + 4
                    ps.tabStops = [NSTextTab(textAlignment: .left, location: indent + 4)]
                    ps.paragraphSpacing = 4
                }
                ps.textBlocks = blocks
                curStyle = ps
                if isRule {
                    let line = NSMutableParagraphStyle()
                    line.paragraphSpacing = 10
                    line.paragraphSpacingBefore = 6
                    curStyle = line
                    out.append(NSAttributedString(string: String(repeating: "─", count: 30), attributes: [
                        .font: font(8), .foregroundColor: NSColor.separatorColor, .paragraphStyle: line]))
                    continue
                }
                if let it = item {
                    if seenItems.insert(it.id).inserted {
                        out.append(NSAttributedString(string: (it.ordered ? "\(it.ordinal)." : "•") + "\t", attributes: [
                            .font: font(o.size), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: ps]))
                        curDig = o.dig && !o.streaming && quoteID == nil && !isCode && cell == nil
                    } else {
                        out.append(NSAttributedString(string: "\t", attributes: [.font: font(o.size), .paragraphStyle: ps]))
                    }
                }
            } else if isRule { continue }

            if isCode, runText.hasSuffix("\n") { runText.removeLast() }
            let intent = run.inlinePresentationIntent ?? []
            var attrs: [NSAttributedString.Key: Any] = [.paragraphStyle: curStyle, .foregroundColor: curColor]
            let bold = intent.contains(.stronglyEmphasized), italic = intent.contains(.emphasized)
            if intent.contains(.code) {
                attrs[.font] = font(curFont.pointSize, mono: true)
                attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.07)
            } else if bold || italic {
                attrs[.font] = NSFontManager.shared.convert(italic ? font(curFont.pointSize, italic: true) : curFont, toHaveTrait: bold ? .boldFontMask : [])
                if bold { attrs[.foregroundColor] = quoteID == nil ? NSColor.labelColor : curColor }
            } else {
                attrs[.font] = curFont
            }
            if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = NSColor.linkColor
            }
            out.append(NSAttributedString(string: runText, attributes: attrs))
            if curDig { curPlain += runText }
        }
        endBlock()
        insertCitations(out, cites, pages)
        if o.streaming {
            out.append(NSAttributedString(string: " ▍", attributes: [.font: font(o.size), .foregroundColor: NSColor.controlAccentColor]))
        }
        return out
    }

    /// 把占位符换成可以点击的引文标签，颜色表示核验结果
    static func insertCitations(_ out: NSMutableAttributedString, _ cites: [Citation], _ pages: PaperPages?) {
        for m in placeholderRx.all(out.string).reversed() {
            guard let r = Range(m.range(at: 1), in: out.string), let i = Int(out.string[r]), i < cites.count else { continue }
            let c = cites[i]
            let check = pages?.check(c) ?? CiteCheck(status: .pageOnly, page: c.page, range: nil)
            var label = "P\(c.page)"
            if check.page != c.page { label += "→\(check.page)" }
            if !c.label.isEmpty { label += "·\(c.label)" }
            let color: NSColor
            switch check.status {
            case .exact: color = .systemGreen
            case .approx: color = .systemOrange
            case .missing, .badPage: color = .systemRed; label += " ?"
            case .pageOnly: color = .controlAccentColor
            }
            var comps = URLComponents()
            comps.scheme = citeScheme
            comps.host = "c"
            comps.queryItems = [URLQueryItem(name: "p", value: "\(check.page)"), URLQueryItem(name: "st", value: check.status.rawValue),
                                URLQueryItem(name: "s", value: "\(check.range?.location ?? -1)"), URLQueryItem(name: "l", value: "\(check.range?.length ?? 0)")]
            var attrs = out.attributes(at: m.range.location, effectiveRange: nil)
            let base = (attrs[.font] as? NSFont)?.pointSize ?? 14
            attrs[.font] = NSFont.systemFont(ofSize: max(10, base - 2.5), weight: .semibold)
            attrs[.foregroundColor] = color
            attrs[.backgroundColor] = color.withAlphaComponent(0.13)
            attrs[.link] = comps.url
            attrs[.baselineOffset] = 1
            let tip: String
            switch check.status {
            case .exact: tip = "已在原文中核对到这句话"
            case .approx: tip = "原文中有相近的句子，但不完全一致"
            case .missing: tip = "原文中没有找到这句话，可能是模型编造或改写的"
            case .badPage: tip = "页码超出了论文的页数"
            case .pageOnly: tip = "只标注了页码，没有可核对的引句"
            }
            attrs[.toolTip] = c.quote.isEmpty ? tip : "\(tip)\n“\(c.quote)”"
            out.replaceCharacters(in: m.range, with: NSAttributedString(string: "\u{2009}\(label)\u{2009}", attributes: attrs))
        }
    }

    /// 给一段富文本套上背景块（TextKit 1 的 NSTextBlock）：同一个块对象的连续段落画成一个框
    static func boxed(_ s: NSAttributedString, block: NSTextBlock) -> NSAttributedString {
        let m = NSMutableAttributedString(attributedString: s)
        // 去掉末尾多余的换行，避免框底下空一行
        while m.string.hasSuffix("\n") { m.deleteCharacters(in: NSRange(location: m.length - 1, length: 1)) }
        m.append(NSAttributedString(string: "\n", attributes: m.length > 0 ? m.attributes(at: m.length - 1, effectiveRange: nil) : [:]))
        let full = NSRange(location: 0, length: m.length)
        m.enumerateAttribute(.paragraphStyle, in: full) { v, r, _ in
            let ps = ((v as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            ps.textBlocks = [block]
            m.addAttribute(.paragraphStyle, value: ps, range: r)
        }
        // 没有段落样式的部分也要套上
        var loc = 0
        while loc < m.length {
            var r = NSRange()
            if m.attribute(.paragraphStyle, at: loc, effectiveRange: &r) == nil {
                let ps = NSMutableParagraphStyle(); ps.textBlocks = [block]
                m.addAttribute(.paragraphStyle, value: ps, range: r)
            }
            loc = NSMaxRange(r)
        }
        return m
    }

    /// 问答记录：研究者的消息在右侧、带底色的气泡里；AI 的回答在左侧，上面一行小字标明模型，下面一行是操作。width 是文字区域的宽度
    /// continuing：接在前面已经排好的记录后面（第一条消息前也要留出轮次间距）
    static func renderChat(_ msgs: [ChatMsg], live: String?, liveNote: String, pages: PaperPages?, dir: URL, size: CGFloat = 14, actions: Bool = false, width: CGFloat = 700, continuing: Bool = false) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let small = font(size - 3)
        func spacer(_ h: CGFloat) {
            let ps = NSMutableParagraphStyle()
            ps.minimumLineHeight = h; ps.maximumLineHeight = h
            out.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 2), .paragraphStyle: ps]))
        }
        /// 回答下面的一行小字：有动作的是链接，没有的是说明
        func line(_ items: [(String, String?)], _ mid: String) {
            let ps = NSMutableParagraphStyle()
            ps.paragraphSpacingBefore = 8
            let row = NSMutableAttributedString()
            for (i, it) in items.enumerated() {
                if i > 0 { row.append(NSAttributedString(string: "   ", attributes: [.font: small])) }
                var a: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: it.1 == nil ? NSColor.tertiaryLabelColor : NSColor.secondaryLabelColor]
                if let act = it.1 { a[.link] = URL(string: "\(actionScheme)://\(act)?m=\(mid)")!; a[.cursor] = NSCursor.pointingHand }
                row.append(NSAttributedString(string: it.0, attributes: a))
            }
            row.append(NSAttributedString(string: "\n", attributes: [.font: small]))
            row.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: row.length))
            out.append(row)
        }
        func head(_ s: String) {
            let ps = NSMutableParagraphStyle()
            ps.paragraphSpacing = 6
            let h = NSMutableAttributedString(string: "✦ ", attributes: [.font: font(size - 2, bold: true), .foregroundColor: NSColor.controlAccentColor, .paragraphStyle: ps])
            h.append(NSAttributedString(string: s + "\n", attributes: [.font: font(size - 3, bold: true), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: ps]))
            out.append(h)
        }
        /// 研究者的消息：右对齐的气泡，宽度跟着文字走，最宽占四分之三
        func userBubble(_ m: ChatMsg) {
            let body = NSMutableAttributedString()
            if let img = m.image, let image = NSImage(contentsOf: dir.appendingPathComponent(img)) {
                let att = NSTextAttachment()
                let w = min(360, image.size.width / 2.5)
                att.image = image
                att.bounds = CGRect(x: 0, y: 0, width: w, height: w * image.size.height / max(1, image.size.width))
                body.append(NSAttributedString(attachment: att))
                body.append(NSAttributedString(string: "\n", attributes: [.font: font(size)]))
            }
            body.append(render(m.content, pages: pages, Options(size: size - 0.5)))
            let pad: CGFloat = 12, maxW = max(200, width * 0.76) - pad * 2
            let measured = body.boundingRect(with: CGSize(width: maxW, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).width
            let content = min(maxW, ceil(measured) + 4)
            let block = BubbleBlock()
            block.fill = NSColor.controlAccentColor.withAlphaComponent(0.13)
            block.stroke = NSColor.controlAccentColor.withAlphaComponent(0.2)
            block.leftMargin = max(0, width - content - pad * 2 - 2)
            block.setWidth(pad, type: .absoluteValueType, for: .padding)
            block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minY)
            block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxY)
            block.setContentWidth(content, type: .absoluteValueType)
            block.setWidth(block.leftMargin, type: .absoluteValueType, for: .margin, edge: .minX)
            out.append(boxed(body, block: block))
        }
        for (i, m) in msgs.enumerated() {
            if m.role == "user" {
                if i > 0 || continuing { spacer(22) }
                userBubble(m)
                spacer(14)
                continue
            }
            head("AI" + (m.model.map { " · \($0)" } ?? ""))
            out.append(render(m.displayContent, pages: pages, Options(size: size)))
            if let p = m.proposal {
                // 笔记草稿：浅色框起来，下面是替换 / 加入 / 放弃
                spacer(8)
                let t = NSMutableAttributedString(string: "整理后的笔记（草稿）\n", attributes: [.font: font(size - 1.5, bold: true), .foregroundColor: NSColor.systemOrange])
                t.append(render(p, pages: pages, Options(size: size - 1)))
                let block = BubbleBlock()
                block.fill = NSColor.systemOrange.withAlphaComponent(0.07)
                block.stroke = NSColor.systemOrange.withAlphaComponent(0.35)
                block.setWidth(12, type: .absoluteValueType, for: .padding)
                out.append(boxed(t, block: block))
                if actions {
                    if let st = m.proposalState {
                        line([(["replace": "✓ 已替换笔记", "append": "✓ 已加入笔记", "discard": "已放弃"][st] ?? st, nil)], m.id)
                    } else {
                        line([("替换笔记", "replace"), ("加入笔记", "append"), ("放弃", "discard")], m.id)
                    }
                }
            }
            if actions { line([("＋ 加入笔记", "note"), ("复制", "copy"), ("↻ 重新回答", "again")] + (m.contextNote.map { [("依据：" + $0, nil)] } ?? []), m.id) }
        }
        if let live {
            head("AI" + (liveNote.isEmpty ? "" : " · \(liveNote)"))
            out.append(render(live.isEmpty ? "思考中…" : live, pages: pages, Options(streaming: true, size: size)))
        }
        return out
    }
}
