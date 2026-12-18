import Foundation

/// TeX formulas as Unicode text: `x^2 + \frac{a}{b} \leq \sqrt{\alpha}` reads "x² + a/b ≤ √α".
/// No layout engine, no web view: Greek letters, operators, relations, arrows, sets, sub- and
/// superscripts (Unicode where every character has one), fractions, roots, accents, `\text{}`,
/// `\mathbb{}`, matrices and aligned environments (one line per row). An unknown command keeps its
/// name. Used by the Markdown view when "Render math" is on (`MarkdownTextStyle.renderMath`).
public enum MathText {
    /// The formula as Unicode text.
    public static func render(_ tex: String) -> String {
        var p = Parser(Array(tex))
        let out = p.sequence(until: nil)
        return out.split(separator: "\n", omittingEmptySubsequences: false)
            .map { collapseSpaces(String($0)) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Inline Markdown with its math spans (`$…$`, `\(…\)`) rendered as italic Unicode text. Code
    /// spans are left alone, and a `$` that opens or closes on a space, or closes before a digit, is
    /// plain text ("costs $5 and $10" stays as written). Returns `text` itself when it has no math.
    public static func inlineMarkdown(_ text: String) -> String {
        guard text.contains("$") || text.contains("\\(") else { return text }
        let c = Array(text)
        var out = ""
        var i = 0
        var changed = false
        while i < c.count {
            let ch = c[i]
            if ch == "`" {
                // Code span: copied as is up to the same run of backticks.
                var n = 0
                while i + n < c.count, c[i + n] == "`" { n += 1 }
                let fence = String(repeating: "`", count: n)
                if let close = find(fence, in: c, from: i + n) {
                    out += String(c[i..<close + n]); i = close + n
                } else {
                    out += fence; i += n
                }
                continue
            }
            if ch == "\\", i + 1 < c.count, c[i + 1] == "$" { out += "\\$"; i += 2; continue }
            if ch == "\\", i + 1 < c.count, c[i + 1] == "(", let close = find("\\)", in: c, from: i + 2) {
                let tex = String(c[(i + 2)..<close])
                let rendered = render(tex)
                if !rendered.isEmpty {
                    out += emphasized(rendered); i = close + 2; changed = true
                    continue
                }
            }
            if ch == "$", let close = inlineDollarClose(c, open: i) {
                let rendered = render(String(c[(i + 1)..<close]))
                if !rendered.isEmpty {
                    out += emphasized(rendered); i = close + 1; changed = true
                    continue
                }
            }
            out.append(ch); i += 1
        }
        return changed ? out : text
    }

    // MARK: Inline spans

    /// Closing `$` of an inline formula opened at `open`, or nil when that `$` is plain text.
    private static func inlineDollarClose(_ c: [Character], open: Int) -> Int? {
        let start = open + 1
        guard start < c.count, c[start] != "$", !c[start].isWhitespace else { return nil }
        if open > 0, c[open - 1] == "$" { return nil }
        var j = start
        while j < c.count, j - start <= 300 {
            if c[j] == "\n" { return nil }
            if c[j] == "\\" { j += 2; continue }
            if c[j] == "$" {
                if c[j - 1].isWhitespace { return nil }
                if j + 1 < c.count, c[j + 1].isNumber || c[j + 1] == "$" { return nil }
                return j
            }
            j += 1
        }
        return nil
    }

    private static func find(_ s: String, in c: [Character], from: Int) -> Int? {
        let p = Array(s)
        guard !p.isEmpty, from <= c.count - p.count else { return nil }
        var i = from
        while i <= c.count - p.count {
            if Array(c[i..<(i + p.count)]) == p { return i }
            i += 1
        }
        return nil
    }

    /// Italic Markdown of `s`, its Markdown characters escaped.
    private static func emphasized(_ s: String) -> String {
        var e = ""
        for ch in s {
            if "\\`*_[]<>#|~".contains(ch) { e.append("\\") }
            e.append(ch == "\n" ? " " : ch)
        }
        return "*\(e)*"
    }

    private static func collapseSpaces(_ s: String) -> String {
        var out = ""
        var lastSpace = false
        for ch in s {
            if ch == " " {
                if !lastSpace { out.append(ch) }
                lastSpace = true
            } else {
                out.append(ch); lastSpace = false
            }
        }
        return out
    }

    // MARK: Parser

    private struct Parser {
        let c: [Character]
        var i = 0
        init(_ c: [Character]) { self.c = c }

        var atEnd: Bool { i >= c.count }

        /// Text up to `stop` (consumed) or the end.
        mutating func sequence(until stop: Character?) -> String {
            var out = ""
            while !atEnd {
                let ch = c[i]
                if let stop, ch == stop { i += 1; return out }
                switch ch {
                case "{": i += 1; out += sequence(until: "}")
                case "}": i += 1 // stray closing brace
                case "^", "_":
                    i += 1
                    out += MathText.script(argument(), sup: ch == "^")
                case "\\": out += command()
                case "&": i += 1; out += " "
                case "~": i += 1; out += " "
                case "-": i += 1; out += "−"
                case "'": i += 1; out += "′"
                case "\n", "\t", "\r": i += 1; out += " "
                default: i += 1; out.append(ch)
                }
            }
            return out
        }

        /// One argument: a `{group}`, a command or a single character.
        mutating func argument() -> String {
            while !atEnd, c[i] == " " { i += 1 }
            guard !atEnd else { return "" }
            let ch = c[i]
            if ch == "{" { i += 1; return sequence(until: "}") }
            if ch == "\\" { return command() }
            i += 1
            return ch == "-" ? "−" : String(ch)
        }

        /// Raw text of a `{group}` (for `\text{}`), braces balanced.
        mutating func rawArgument() -> String {
            while !atEnd, c[i] == " " { i += 1 }
            guard !atEnd else { return "" }
            guard c[i] == "{" else { let s = String(c[i]); i += 1; return s }
            i += 1
            var depth = 1
            var out = ""
            while !atEnd {
                let ch = c[i]; i += 1
                if ch == "{" { depth += 1 } else if ch == "}" { depth -= 1; if depth == 0 { break } }
                if ch == "\\", !atEnd, "{}$%&#_ ".contains(c[i]) { out.append(c[i]); i += 1; continue }
                out.append(ch)
            }
            return out
        }

        mutating func optionalBracket() -> String? {
            guard !atEnd, c[i] == "[" else { return nil }
            i += 1
            var out = ""
            while !atEnd, c[i] != "]" { out.append(c[i]); i += 1 }
            if !atEnd { i += 1 }
            return MathText.render(out)
        }

        mutating func command() -> String {
            i += 1 // backslash
            guard !atEnd else { return "" }
            let first = c[i]
            if !first.isLetter {
                i += 1
                switch first {
                case "\\": return "\n"
                case ",", ":", ";", " ", ">": return " "
                case "!": return ""
                case "{": return "{"
                case "}": return "}"
                case "|": return "‖"
                default: return String(first)
                }
            }
            var name = ""
            while !atEnd, c[i].isLetter { name.append(c[i]); i += 1 }
            switch name {
            case "frac", "dfrac", "tfrac", "cfrac":
                let a = argument(), b = argument()
                return MathText.fraction(a, b)
            case "binom":
                let a = argument(), b = argument()
                return "(\(a) choose \(b))"
            case "sqrt":
                let index = optionalBracket()
                let a = argument()
                return (index.map { MathText.script($0, sup: true) } ?? "") + "√" + MathText.wrap(a)
            case "text", "textrm", "textit", "textbf", "textsf", "texttt", "mbox", "operatorname", "mathrm", "mathit",
                 "mathbf", "mathsf", "mathtt", "boldsymbol", "bm", "mathcal", "mathscr", "mathfrak":
                return name.hasPrefix("text") || name == "mbox" ? rawArgument() : argument()
            case "mathbb":
                return String(argument().map { MathText.doubleStruck[$0] ?? $0 })
            case "left", "right", "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr", "big", "Big", "bigg", "Bigg", "middle":
                if !atEnd, c[i] == "." { i += 1 }
                return ""
            case "displaystyle", "textstyle", "scriptstyle", "limits", "nolimits", "nonumber", "notag":
                return ""
            case "begin", "end":
                _ = rawArgument()
                // Matrix column specification (`{array}{cc}`).
                if !atEnd, c[i] == "{", name == "begin" { _ = rawArgument() }
                return name == "end" ? "\n" : ""
            case "hat", "widehat": return MathText.accent(argument(), "\u{0302}")
            case "bar", "overline": return MathText.accent(argument(), "\u{0305}")
            case "underline": return MathText.accent(argument(), "\u{0332}")
            case "vec", "overrightarrow": return MathText.accent(argument(), "\u{20D7}")
            case "dot": return MathText.accent(argument(), "\u{0307}")
            case "ddot": return MathText.accent(argument(), "\u{0308}")
            case "tilde", "widetilde": return MathText.accent(argument(), "\u{0303}")
            case "quad": return "  "
            case "qquad": return "    "
            case "not":
                let a = argument()
                return a + "\u{0338}"
            default:
                if let sym = MathText.symbols[name] { return sym }
                return name
            }
        }
    }

    // MARK: Pieces

    static func fraction(_ a: String, _ b: String) -> String {
        if let v = vulgar["\(a)/\(b)"] { return v }
        if a.allSatisfy(\.isNumber), b.allSatisfy(\.isNumber), let sa = convert(a, superscripts), let sb = convert(b, subscripts) {
            return "\(sa)⁄\(sb)"
        }
        return "\(wrap(a))/\(wrap(b))"
    }

    /// `s` in parentheses unless it is one term.
    static func wrap(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.count <= 1 { return t }
        if t.hasPrefix("("), t.hasSuffix(")") { return t }
        let simple = t.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || superscripts.values.contains($0) || subscripts.values.contains($0) }
        return simple ? t : "(\(t))"
    }

    static func script(_ s: String, sup: Bool) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "" }
        if ["′", "″", "∗", "†", "‡", "*"].contains(t) { return t == "*" ? "∗" : t }
        if let mapped = convert(t, sup ? superscripts : subscripts) { return mapped }
        let mark = sup ? "^" : "_"
        return t.count == 1 ? mark + t : "\(mark)(\(t))"
    }

    private static func convert(_ s: String, _ table: [Character: Character]) -> String? {
        var out = ""
        for ch in s {
            if ch == " " { continue }
            guard let m = table[ch] else { return nil }
            out.append(m)
        }
        return out.isEmpty ? nil : out
    }

    static func accent(_ s: String, _ mark: Character) -> String {
        guard !s.isEmpty else { return "" }
        return s.map { "\($0)\(mark)" }.joined()
    }

    static let vulgar: [String: String] = [
        "1/2": "½", "1/3": "⅓", "2/3": "⅔", "1/4": "¼", "3/4": "¾", "1/5": "⅕", "1/6": "⅙", "1/8": "⅛",
    ]

    static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "−": "⁻", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ", "f": "ᶠ", "g": "ᵍ", "h": "ʰ", "i": "ⁱ", "j": "ʲ",
        "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "n": "ⁿ", "o": "ᵒ", "p": "ᵖ", "r": "ʳ", "s": "ˢ", "t": "ᵗ", "u": "ᵘ",
        "v": "ᵛ", "w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ",
        "A": "ᴬ", "B": "ᴮ", "D": "ᴰ", "E": "ᴱ", "G": "ᴳ", "H": "ᴴ", "I": "ᴵ", "J": "ᴶ", "K": "ᴷ", "L": "ᴸ",
        "M": "ᴹ", "N": "ᴺ", "O": "ᴼ", "P": "ᴾ", "R": "ᴿ", "T": "ᵀ", "U": "ᵁ", "V": "ⱽ", "W": "ᵂ",
        "α": "ᵅ", "β": "ᵝ", "γ": "ᵞ", "δ": "ᵟ", "ε": "ᵋ", "θ": "ᶿ", "ι": "ᶥ", "φ": "ᵠ", "χ": "ᵡ",
        "′": "′", "∗": "∗",
    ]

    static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "−": "₋", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ", "o": "ₒ",
        "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
        "β": "ᵦ", "γ": "ᵧ", "ρ": "ᵨ", "φ": "ᵩ", "χ": "ᵪ",
    ]

    static let doubleStruck: [Character: Character] = [
        "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "R": "ℝ", "C": "ℂ", "P": "ℙ", "H": "ℍ", "E": "𝔼", "1": "𝟙",
    ]

    static let symbols: [String: String] = [
        // Greek
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ",
        "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν",
        "xi": "ξ", "omicron": "ο", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ", "varsigma": "ς",
        "tau": "τ", "upsilon": "υ", "phi": "ϕ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ",
        "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        // Operators
        "times": "×", "cdot": "·", "div": "÷", "pm": "±", "mp": "∓", "ast": "∗", "star": "⋆", "circ": "∘",
        "bullet": "•", "oplus": "⊕", "ominus": "⊖", "otimes": "⊗", "odot": "⊙", "wedge": "∧", "vee": "∨",
        "land": "∧", "lor": "∨", "neg": "¬", "lnot": "¬", "setminus": "∖", "dagger": "†", "ddagger": "‡",
        "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮",
        "bigcup": "⋃", "bigcap": "⋂", "bigoplus": "⨁", "bigotimes": "⨂",
        "partial": "∂", "nabla": "∇", "infty": "∞", "prime": "′", "degree": "°",
        // Relations
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠", "approx": "≈", "equiv": "≡",
        "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝", "ll": "≪", "gg": "≫", "leqslant": "⩽",
        "geqslant": "⩾", "prec": "≺", "succ": "≻", "perp": "⊥", "parallel": "∥", "mid": "∣", "vdash": "⊢",
        "models": "⊨", "doteq": "≐", "coloneqq": "≔", "triangleq": "≜",
        // Sets and logic
        "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
        "subsetneq": "⊊", "cup": "∪", "cap": "∩", "emptyset": "∅", "varnothing": "∅", "forall": "∀",
        "exists": "∃", "nexists": "∄", "top": "⊤", "bot": "⊥", "therefore": "∴", "because": "∵",
        // Arrows
        "to": "→", "rightarrow": "→", "leftarrow": "←", "gets": "←", "leftrightarrow": "↔", "Rightarrow": "⇒",
        "Leftarrow": "⇐", "Leftrightarrow": "⇔", "implies": "⇒", "impliedby": "⇐", "iff": "⇔", "mapsto": "↦",
        "uparrow": "↑", "downarrow": "↓", "longrightarrow": "⟶", "longleftarrow": "⟵", "Longrightarrow": "⟹",
        "hookrightarrow": "↪", "rightleftharpoons": "⇌", "nearrow": "↗", "searrow": "↘",
        // Delimiters and dots
        "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋", "lceil": "⌈", "rceil": "⌉",
        "lvert": "|", "rvert": "|", "vert": "|", "lVert": "‖", "rVert": "‖", "Vert": "‖", "lbrace": "{",
        "rbrace": "}", "ldots": "…", "dots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱",
        // Letters and misc
        "hbar": "ℏ", "ell": "ℓ", "Re": "ℜ", "Im": "ℑ", "aleph": "ℵ", "wp": "℘", "angle": "∠",
        "triangle": "△", "square": "□", "checkmark": "✓", "S": "§", "P": "¶", "%": "%",
    ]
}
