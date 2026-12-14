import AppKit

/// 把回答里的 LaTeX 公式排成原生富文本（不用 WebView、不引第三方库）。
/// 支持常见写法：行内 \( … \) 和 $ … $，单独一行 \[ … \] 和 $$ … $$；上下标、分式、根号、上划线等重音、希腊字母、运算符和关系符、
/// \text \mathrm \mathbf \mathcal \mathbb、\left \right、空格命令、aligned 等环境里的换行。排不了的命令原样显示名字，不会整段乱掉。
enum MathRenderer {
    // MARK: 从 Markdown 里取出公式

    struct Formula { var tex: String; var display: Bool }

    /// 把公式换成占位符 ⟦M序号⟧（单独一行的公式前后加空行，自成一段），代码块和行内代码里的不动
    static func extract(_ text: String) -> (String, [Formula]) {
        var out = "", formulas: [Formula] = []
        let s = Array(text)
        var i = 0
        var inFence = false
        func starts(_ p: String, at k: Int) -> Bool {
            let a = Array(p)
            guard k + a.count <= s.count else { return false }
            return Array(s[k..<k + a.count]) == a
        }
        func find(_ p: String, from k: Int, sameLine: Bool) -> Int? {
            var j = k
            while j < s.count {
                if sameLine, s[j] == "\n" { return nil }
                if starts(p, at: j), j == 0 || s[j - 1] != "\\" || p.hasPrefix("\\") { return j }
                j += 1
            }
            return nil
        }
        func add(_ tex: String, display: Bool) {
            formulas.append(Formula(tex: tex.trimmingCharacters(in: .whitespacesAndNewlines), display: display))
            out += display ? "\n\n⟦M\(formulas.count - 1)⟧\n\n" : "⟦M\(formulas.count - 1)⟧"
        }
        while i < s.count {
            // 代码块：``` 到 ``` 之间原样保留
            if (i == 0 || s[i - 1] == "\n"), starts("```", at: i) { inFence.toggle() }
            if inFence { out.append(s[i]); i += 1; continue }
            if s[i] == "`" {
                if let e = find("`", from: i + 1, sameLine: true) { out += String(s[i...e]); i = e + 1; continue }
            }
            if starts("$$", at: i), let e = find("$$", from: i + 2, sameLine: false) {
                add(String(s[(i + 2)..<e]), display: true); i = e + 2; continue
            }
            if starts("\\[", at: i), let e = find("\\]", from: i + 2, sameLine: false) {
                add(String(s[(i + 2)..<e]), display: true); i = e + 2; continue
            }
            if starts("\\(", at: i), let e = find("\\)", from: i + 2, sameLine: false) {
                add(String(s[(i + 2)..<e]), display: false); i = e + 2; continue
            }
            // $…$：开头后面、结尾前面不是空白，结尾后面不是数字（避免把"$5 和 $10"当成公式）
            if s[i] == "$", i + 1 < s.count, !s[i + 1].isWhitespace, s[i + 1] != "$", i == 0 || s[i - 1] != "\\" {
                var j = i + 1, end: Int?
                while j < s.count, s[j] != "\n" {
                    if s[j] == "$", s[j - 1] != "\\", !s[j - 1].isWhitespace, j + 1 >= s.count || !s[j + 1].isNumber { end = j; break }
                    j += 1
                }
                if let e = end { add(String(s[(i + 1)..<e]), display: false); i = e + 1; continue }
            }
            out.append(s[i]); i += 1
        }
        return (out, formulas)
    }

    static let placeholderRx = try! NSRegularExpression(pattern: "⟦M(\\d+)⟧")

    /// 把占位符换成排好的公式。单独一行的公式居中
    static func insert(_ out: NSMutableAttributedString, _ formulas: [Formula], size: CGFloat) {
        let ns = out.string as NSString
        for m in placeholderRx.matches(in: out.string, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let i = Int(ns.substring(with: m.range(at: 1))), i < formulas.count else { continue }
            let f = formulas[i]
            let base = out.attributes(at: m.range.location, effectiveRange: nil)
            let color = base[.foregroundColor] as? NSColor ?? .labelColor
            let fontSize = ((base[.font] as? NSFont)?.pointSize ?? size) * (f.display ? 1.12 : 1.02)
            let math = NSMutableAttributedString(attributedString: render(f.tex, size: fontSize, color: color))
            if f.display {
                // 整段居中，前后留点空
                let para = (out.string as NSString).paragraphRange(for: m.range)
                let ps = ((base[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                ps.alignment = .center
                ps.paragraphSpacingBefore = 6
                ps.paragraphSpacing = 10
                math.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: math.length))
                out.replaceCharacters(in: m.range, with: math)
                let newPara = NSRange(location: para.location, length: para.length - m.range.length + math.length)
                out.addAttribute(.paragraphStyle, value: ps, range: newPara)
            } else {
                if let ps = base[.paragraphStyle] { math.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: math.length)) }
                out.replaceCharacters(in: m.range, with: math)
            }
        }
    }

    // MARK: 排版

    /// 一段 LaTeX 公式 → 富文本
    static func render(_ tex: String, size: CGFloat, color: NSColor) -> NSAttributedString {
        var p = Parser(Array(tex))
        let nodes = p.parseList(until: nil)
        let out = NSMutableAttributedString()
        emit(nodes, into: out, ctx: Ctx(size: size, level: 0, baseline: 0, style: .normal, color: color))
        return out
    }

    indirect enum Node {
        case char(Character)
        case cmd(String, [[Node]], [Node]?)   // 命令名、参数、可选参数
        case group([Node])
        case scripts(base: Node, sub: [Node]?, sup: [Node]?)
    }

    struct Parser {
        let s: [Character]
        var i = 0
        init(_ s: [Character]) { self.s = s }

        static let argCount: [String: Int] = ["frac": 2, "dfrac": 2, "tfrac": 2, "cfrac": 2, "binom": 2, "sqrt": 1, "text": 1, "textbf": 1, "textit": 1, "textrm": 1, "mathrm": 1,
                                              "mathbf": 1, "mathit": 1, "mathcal": 1, "mathbb": 1, "mathsf": 1, "mathtt": 1, "boldsymbol": 1, "bm": 1, "operatorname": 1,
                                              "bar": 1, "overline": 1, "hat": 1, "widehat": 1, "tilde": 1, "widetilde": 1, "vec": 1, "dot": 1, "ddot": 1, "underline": 1,
                                              "begin": 1, "end": 1, "mbox": 1, "overset": 2, "underset": 2, "stackrel": 2, "boxed": 1, "color": 1, "textcolor": 2]

        mutating func skipSpaces() { while i < s.count, s[i].isWhitespace { i += 1 } }

        mutating func parseList(until close: Character?) -> [Node] {
            var out: [Node] = []
            while i < s.count {
                let c = s[i]
                if let close, c == close { i += 1; return out }
                if c == "^" || c == "_" {
                    i += 1
                    let arg = parseArg()
                    let base = out.popLast() ?? .group([])
                    switch base {
                    case let .scripts(b, sub, sup): out.append(c == "_" ? .scripts(base: b, sub: arg, sup: sup) : .scripts(base: b, sub: sub, sup: arg))
                    default: out.append(c == "_" ? .scripts(base: base, sub: arg, sup: nil) : .scripts(base: base, sub: nil, sup: arg))
                    }
                    continue
                }
                if let n = parseAtom() { out.append(n) }
            }
            return out
        }

        mutating func parseArg() -> [Node] {
            skipSpaces()
            guard i < s.count else { return [] }
            if s[i] == "{" { i += 1; return parseList(until: "}") }
            return parseAtom().map { [$0] } ?? []
        }

        mutating func parseAtom() -> Node? {
            guard i < s.count else { return nil }
            let c = s[i]
            if c == "{" { i += 1; return .group(parseList(until: "}")) }
            if c == "\\" {
                i += 1
                guard i < s.count else { return nil }
                var name = ""
                if s[i].isLetter {
                    while i < s.count, s[i].isLetter { name.append(s[i]); i += 1 }
                } else { name = String(s[i]); i += 1 }
                // \text{...} 里的内容原样保留空格
                if ["text", "textrm", "textbf", "textit", "mbox", "operatorname"].contains(name) {
                    skipSpaces()
                    var raw = ""
                    if i < s.count, s[i] == "{" {
                        i += 1
                        var depth = 1
                        while i < s.count { if s[i] == "{" { depth += 1 } else if s[i] == "}" { depth -= 1; if depth == 0 { i += 1; break } }; raw.append(s[i]); i += 1 }
                    }
                    return .cmd(name, [raw.map { Node.char($0) }], nil)
                }
                var opt: [Node]?
                if name == "sqrt" { skipSpaces(); if i < s.count, s[i] == "[" { i += 1; opt = parseList(until: "]") } }
                let n = Parser.argCount[name] ?? 0
                var args: [[Node]] = []
                for _ in 0..<n { args.append(parseArg()) }
                return .cmd(name, args, opt)
            }
            i += 1
            return .char(c)
        }
    }

    enum Style { case normal, upright, bold, cal, bb, mono }

    struct Ctx {
        var size: CGFloat
        var level: Int
        var baseline: CGFloat
        var style: Style
        var color: NSColor
        var fontSize: CGFloat { size * [1, 0.72, 0.6, 0.55][min(level, 3)] }
    }

    static func mathFont(_ size: CGFloat, italic: Bool, bold: Bool = false) -> NSFont {
        // 衬线体：变量用斜体，数字和运算符用正体，和论文里的公式一致
        let base = NSFont(name: bold ? "TimesNewRomanPS-BoldMT" : "TimesNewRomanPSMT", size: size) ?? NSFont.systemFont(ofSize: size)
        return italic ? NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask) : base
    }

    static func put(_ str: String, _ ctx: Ctx, into out: NSMutableAttributedString, italic: Bool? = nil, font: NSFont? = nil) {
        guard !str.isEmpty else { return }
        let letterish = str.count == 1 && (str.first!.isLetter && str.first!.isASCII)
        let f = font ?? {
            switch ctx.style {
            case .upright: return mathFont(ctx.fontSize, italic: false)
            case .bold: return mathFont(ctx.fontSize, italic: false, bold: true)
            case .mono: return NSFont.monospacedSystemFont(ofSize: ctx.fontSize * 0.92, weight: .regular)
            default: return mathFont(ctx.fontSize, italic: italic ?? letterish)
            }
        }()
        out.append(NSAttributedString(string: str, attributes: [.font: f, .foregroundColor: ctx.color, .baselineOffset: ctx.baseline]))
    }

    static let thin = "\u{2009}"

    static func emit(_ nodes: [Node], into out: NSMutableAttributedString, ctx: Ctx) {
        for n in nodes { emit(n, into: out, ctx: ctx) }
    }

    static func flat(_ nodes: [Node]) -> String {
        nodes.map { n -> String in
            switch n {
            case let .char(c): return String(c)
            case let .group(g): return flat(g)
            case let .cmd(name, args, _): return symbols[name] ?? args.map(flat).joined()
            case let .scripts(b, _, _): return flat([b])
            }
        }.joined()
    }

    /// 参数是不是只有一个"字"（决定分式要不要加括号、重音怎么加）
    static func isSimple(_ nodes: [Node]) -> Bool {
        let t = flat(nodes)
        return t.count <= 1 || t.allSatisfy { $0.isNumber || $0 == "." } || (t.allSatisfy { $0.isLetter } && t.count <= 3)
    }

    static func emit(_ n: Node, into out: NSMutableAttributedString, ctx: Ctx) {
        switch n {
        case let .char(c):
            if c.isWhitespace { return }
            if c == "~" { put(" ", ctx, into: out); return }
            if c == "&" { put("  ", ctx, into: out); return }
            if "+=<>±".contains(c), ctx.level == 0 { put(thin + String(c == "-" ? "−" : c) + thin, ctx, into: out, italic: false); return }
            if c == "-" { put(ctx.level == 0 ? thin + "−" + thin : "−", ctx, into: out, italic: false); return }
            if c == "'" { put("′", ctx, into: out, italic: false); return }
            if c == "," || c == ";" { put(String(c) + (ctx.level == 0 ? thin : ""), ctx, into: out, italic: false); return }
            if "()[]|".contains(c) { put(String(c), ctx, into: out, italic: false); return }
            if c == "*" { put("∗", ctx, into: out, italic: false); return }
            if ctx.style == .cal, let m = calMap[c] { put(m, ctx, into: out, italic: false); return }
            if ctx.style == .bb, let m = bbMap[c] { put(m, ctx, into: out, italic: false); return }
            put(String(c), ctx, into: out)
        case let .group(g):
            emit(g, into: out, ctx: ctx)
        case let .scripts(base, sub, sup):
            emit(base, into: out, ctx: ctx)
            var subWidth: CGFloat = 0
            let h = ctx.fontSize
            if let sub {
                var c = ctx; c.level += 1; c.baseline = ctx.baseline - h * 0.22
                let start = out.length
                emit(sub, into: out, ctx: c)
                // 同时有上标和下标：上标退回到下标的起点，叠在一起（像 x_i^2、∑_{i=1}^n）
                if sup != nil, out.length > start {
                    subWidth = out.attributedSubstring(from: NSRange(location: start, length: out.length - start)).size().width
                    out.addAttribute(.kern, value: -subWidth, range: NSRange(location: out.length - 1, length: 1))
                }
            }
            if let sup {
                var c = ctx; c.level += 1; c.baseline = ctx.baseline + h * 0.38
                let start = out.length
                emit(sup, into: out, ctx: c)
                // 上标比下标短时补上差的宽度，后面的字不会压上来
                if subWidth > 0, out.length > start {
                    let w = out.attributedSubstring(from: NSRange(location: start, length: out.length - start)).size().width
                    if subWidth > w { out.addAttribute(.kern, value: subWidth - w, range: NSRange(location: out.length - 1, length: 1)) }
                }
            }
        case let .cmd(name, args, opt):
            emitCommand(name, args, opt, into: out, ctx: ctx)
        }
    }

    static func emitCommand(_ name: String, _ args: [[Node]], _ opt: [Node]?, into out: NSMutableAttributedString, ctx: Ctx) {
        func arg(_ k: Int) -> [Node] { k < args.count ? args[k] : [] }
        switch name {
        case "frac", "dfrac", "tfrac", "cfrac":
            let a = arg(0), b = arg(1)
            if !isSimple(a) { put("(", ctx, into: out, italic: false) }
            emit(a, into: out, ctx: ctx)
            if !isSimple(a) { put(")", ctx, into: out, italic: false) }
            put("/", ctx, into: out, italic: false)
            if !isSimple(b) { put("(", ctx, into: out, italic: false) }
            emit(b, into: out, ctx: ctx)
            if !isSimple(b) { put(")", ctx, into: out, italic: false) }
        case "binom":
            put("(", ctx, into: out, italic: false); emit(arg(0), into: out, ctx: ctx); put(" choose ", ctx, into: out, italic: false); emit(arg(1), into: out, ctx: ctx); put(")", ctx, into: out, italic: false)
        case "sqrt":
            if let opt { var c = ctx; c.level += 1; c.baseline += ctx.fontSize * 0.35; emit(opt, into: out, ctx: c) }
            put("√", ctx, into: out, italic: false)
            // 根号下的内容加上划线（每个字后面加组合上划线）
            let start = out.length
            let simple = isSimple(arg(0))
            if !simple { put("(", ctx, into: out, italic: false) }
            emit(arg(0), into: out, ctx: ctx)
            if !simple { put(")", ctx, into: out, italic: false) } else { overline(out, from: start) }
        case "text", "textrm", "mbox", "operatorname", "mathrm", "textit", "mathit", "textbf", "mathbf", "boldsymbol", "bm", "mathsf", "mathtt", "mathcal", "mathbb":
            var c = ctx
            switch name {
            case "mathcal": c.style = .cal
            case "mathbb": c.style = .bb
            case "textbf", "mathbf", "boldsymbol", "bm": c.style = .bold
            case "mathtt": c.style = .mono
            case "textit", "mathit": c.style = .normal
            default: c.style = .upright
            }
            if ["text", "textrm", "mbox", "textbf", "textit"].contains(name) {
                // 文字用正文字体，保留空格
                let t = flat(arg(0))
                let f = name == "textbf" ? NSFont.systemFont(ofSize: c.fontSize, weight: .semibold) : NSFont.systemFont(ofSize: c.fontSize * 0.95)
                put(t, c, into: out, font: name == "textit" ? NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) : f)
            } else if name == "operatorname" {
                put(flat(arg(0)), c, into: out, italic: false, font: mathFont(c.fontSize, italic: false))
            } else {
                emit(arg(0), into: out, ctx: c)
            }
        case "bar", "overline", "hat", "widehat", "tilde", "widetilde", "vec", "dot", "ddot", "underline":
            let mark: Character = ["bar": "\u{0304}", "overline": "\u{0305}", "hat": "\u{0302}", "widehat": "\u{0302}", "tilde": "\u{0303}", "widetilde": "\u{0303}",
                                   "vec": "\u{20D7}", "dot": "\u{0307}", "ddot": "\u{0308}", "underline": "\u{0332}"][name]!
            let start = out.length
            emit(arg(0), into: out, ctx: ctx)
            // 单个字母：重音加在它后面；多个字：上划线、下划线加在每个字上，其余加在最后一个字上
            let ns = out.mutableString
            if out.length > start {
                if name == "overline" || name == "underline" || name == "bar" && out.length - start > 1 {
                    var k = out.length - 1
                    while k >= start {
                        let attrs = out.attributes(at: k, effectiveRange: nil)
                        out.insert(NSAttributedString(string: String(name == "underline" ? "\u{0332}" : "\u{0305}"), attributes: attrs), at: k + 1)
                        k -= 1
                    }
                } else {
                    let attrs = out.attributes(at: out.length - 1, effectiveRange: nil)
                    out.append(NSAttributedString(string: String(mark), attributes: attrs))
                }
            }
            _ = ns
        case "overset", "stackrel":
            var c = ctx; c.level += 1; c.baseline += ctx.fontSize * 0.55
            emit(arg(1), into: out, ctx: ctx); emit(arg(0), into: out, ctx: c)
        case "underset":
            var c = ctx; c.level += 1; c.baseline -= ctx.fontSize * 0.3
            emit(arg(1), into: out, ctx: ctx); emit(arg(0), into: out, ctx: c)
        case "boxed":
            put("[", ctx, into: out, italic: false); emit(arg(0), into: out, ctx: ctx); put("]", ctx, into: out, italic: false)
        case "color":
            break
        case "textcolor":
            emit(arg(1), into: out, ctx: ctx)
        case "begin", "end", "left", "right", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr", "displaystyle", "textstyle", "scriptstyle", "limits", "nolimits", "nonumber", "notag", "label":
            break
        case "\\":
            out.append(NSAttributedString(string: "\n", attributes: [.font: mathFont(ctx.fontSize, italic: false)]))
        case ",", ":", ">": put("\u{2009}", ctx, into: out)
        case ";": put("\u{2005}", ctx, into: out)
        case " ": put(" ", ctx, into: out)
        case "!": break
        case "quad": put("\u{2003}", ctx, into: out)
        case "qquad": put("\u{2003}\u{2003}", ctx, into: out)
        case "{", "}", "_", "%", "&", "#", "$", "|":
            put(name == "|" ? "‖" : name, ctx, into: out, italic: false)
        default:
            if let sym = symbols[name] {
                let rel = relations.contains(name) && ctx.level == 0
                let op = largeOps.contains(name)
                let f = op ? mathFont(ctx.fontSize * 1.15, italic: false) : nil
                put(rel ? thin + sym + thin : sym, ctx, into: out, italic: false, font: f)
            } else if functions.contains(name) {
                put(name, ctx, into: out, italic: false, font: mathFont(ctx.fontSize, italic: false))
            } else {
                // 不认识的命令：显示名字，不显示反斜杠
                put(name, ctx, into: out, italic: false, font: mathFont(ctx.fontSize, italic: false))
            }
        }
    }

    static func overline(_ out: NSMutableAttributedString, from start: Int) {
        var k = out.length - 1
        while k >= start {
            let attrs = out.attributes(at: k, effectiveRange: nil)
            out.insert(NSAttributedString(string: "\u{0305}", attributes: attrs), at: k + 1)
            k -= 1
        }
    }

    static let functions: Set<String> = ["sin", "cos", "tan", "cot", "sec", "csc", "log", "ln", "exp", "lim", "max", "min", "sup", "inf", "arg", "det", "dim", "deg", "ker", "Pr",
                                         "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh", "gcd", "argmax", "argmin", "mod", "softmax", "Var", "Cov", "tr", "rank", "diag"]
    static let relations: Set<String> = ["le", "leq", "ge", "geq", "ne", "neq", "approx", "sim", "simeq", "equiv", "propto", "in", "notin", "subset", "subseteq", "supset",
                                         "supseteq", "to", "rightarrow", "leftarrow", "Rightarrow", "Leftarrow", "leftrightarrow", "Leftrightarrow", "mapsto", "implies", "iff",
                                         "ll", "gg", "cong", "perp", "parallel", "models", "vdash", "coloneqq", "triangleq", "doteq", "mid"]
    static let largeOps: Set<String> = ["sum", "prod", "int", "iint", "oint", "bigcup", "bigcap", "coprod", "bigoplus", "bigotimes"]
    static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι",
        "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ", "varsigma": "ς", "tau": "τ",
        "upsilon": "υ", "phi": "ϕ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥", "ne": "≠", "neq": "≠", "approx": "≈", "sim": "∼", "simeq": "≃", "equiv": "≡", "propto": "∝", "cong": "≅",
        "ll": "≪", "gg": "≫", "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇", "cup": "∪", "cap": "∩",
        "setminus": "∖", "emptyset": "∅", "varnothing": "∅", "forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬", "lnot": "¬", "land": "∧", "wedge": "∧",
        "lor": "∨", "vee": "∨", "oplus": "⊕", "otimes": "⊗", "odot": "⊙", "circ": "∘", "bullet": "•", "cdot": "·", "cdots": "⋯", "ldots": "…", "dots": "…",
        "vdots": "⋮", "ddots": "⋱", "times": "×", "div": "÷", "pm": "±", "mp": "∓", "ast": "∗", "star": "⋆", "dagger": "†", "infty": "∞", "partial": "∂",
        "nabla": "∇", "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬", "oint": "∮", "bigcup": "⋃", "bigcap": "⋂", "bigoplus": "⨁", "bigotimes": "⨂",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "Rightarrow": "⇒", "Leftarrow": "⇐", "leftrightarrow": "↔", "Leftrightarrow": "⇔", "mapsto": "↦",
        "implies": "⟹", "iff": "⟺", "uparrow": "↑", "downarrow": "↓", "longrightarrow": "⟶", "longleftarrow": "⟵", "hookrightarrow": "↪",
        "langle": "⟨", "rangle": "⟩", "lceil": "⌈", "rceil": "⌉", "lfloor": "⌊", "rfloor": "⌋", "lvert": "|", "rvert": "|", "vert": "|", "mid": "∣", "Vert": "‖",
        "lVert": "‖", "rVert": "‖", "perp": "⊥", "parallel": "∥", "angle": "∠", "triangle": "△", "square": "□", "prime": "′", "hbar": "ℏ", "ell": "ℓ",
        "Re": "ℜ", "Im": "ℑ", "aleph": "ℵ", "wp": "℘", "top": "⊤", "bot": "⊥", "models": "⊨", "vdash": "⊢", "coloneqq": "≔", "triangleq": "≜", "doteq": "≐",
        "lbrace": "{", "rbrace": "}", "backslash": "\\", "checkmark": "✓", "degree": "°", "S": "§", "P": "¶",
    ]
    static let bbMap: [Character: String] = ["R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "E": "𝔼", "P": "ℙ", "1": "𝟙", "I": "𝕀", "H": "ℍ", "F": "𝔽", "S": "𝕊"]
    static let calMap: [Character: String] = ["A": "𝒜", "B": "ℬ", "C": "𝒞", "D": "𝒟", "E": "ℰ", "F": "ℱ", "G": "𝒢", "H": "ℋ", "I": "ℐ", "J": "𝒥", "K": "𝒦", "L": "ℒ",
                                              "M": "ℳ", "N": "𝒩", "O": "𝒪", "P": "𝒫", "Q": "𝒬", "R": "ℛ", "S": "𝒮", "T": "𝒯", "U": "𝒰", "V": "𝒱", "W": "𝒲", "X": "𝒳",
                                              "Y": "𝒴", "Z": "𝒵"]
}
