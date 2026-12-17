// swiftc -O -parse-as-library Mocca/Markdown{LiteralRanges,MathSyntax}.swift CandidateTests/check_markdown_code_math.swift -o /tmp/code-math
import Foundation

@main
struct CodeMathChecks {
    static func main() throws {
        let tick = String(UnicodeScalar(96))
        let face = "(๑´ڡ" + tick + "๑)"
        var checked = 0
        var failures = 0

        func check(_ source: String, _ expected: [String], pipes: Int? = nil) {
            let prepared = MarkdownMathSyntax.prepare(source)
            let pieces = prepared.tokens.map(\.source)
            let bytes = Array(source.utf8)
            let masked = MarkdownMathSyntax.blockMask(in: source, bytes: bytes) ?? bytes
            let ok = pieces == expected && prepared.tokens.allSatisfy {
                $0.isClosed && (source as NSString).substring(with: $0.range) == $0.source
            } && masked.count == bytes.count && (pipes == nil || masked.filter { $0 == 124 }.count == pipes)
            checked += 1
            if !ok {
                failures += 1
                if failures <= 4 { print("Mismatch", source.debugDescription, pieces, expected) }
            }
        }

        // A run after a backslash can be an escaped opener outside of a span
        // or an unescaped closer inside it. Compare code content to Foundation.
        var reference = 0
        for width in 1...5 {
            let delim = String(repeating: tick, count: width)
            for prefix in 0...3 {
                let opening = String(repeating: "\\", count: prefix) + delim + (prefix % 2 == 1 ? tick : "")
                for trailing in 0...5 {
                    let slash = String(repeating: "\\", count: trailing)
                    for inner in 0...6 where inner != width {
                        let other = String(repeating: tick, count: inner)
                        let body = "$x$|a" + slash + other + "中\\(z\\)" + slash
                        let code = "前 " + opening + body + delim
                        let native = try AttributedString(markdown: code, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                        let spans = native.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
                        let literal = spans.map { String(native[$0.range].characters) }.joined()
                        guard literal == body else {
                            print("Unexpected native code",code.debugDescription,literal.debugDescription)
                            exit(2)
                        }
                        reference += 1
                        check(code, [], pipes: 0)
                        check("| " + code + " | $y$ |", ["$y$"], pipes: 3)
                        check(face + " " + code + " 和 $y$ <!--mocca-reaction:😼-->", ["$y$"], pipes: 0)
                    }
                }
            }
        }
        check("\\" + tick + "$x$" + tick, ["$x$"])
        check(tick + "$x$\\" + tick + " 和 " + tick + "$y$" + tick, [])
        check(tick + "$x$\\" + tick + tick + "a" + tick, [])
        check(tick + "a\\" + tick + tick + "$x$" + tick, [])
        check(tick + "未闭合 $x$", ["$x$"])
        check("前 " + tick + "a\n\n$x$" + tick, ["$x$"])
        check("前 $a$ " + face + " 和 $b$", ["$a$", "$b$"])
        let fence = String(repeating: tick, count: 3)
        check(fence + "swift\nlet s = \"$x$\"\n" + fence + "\n$y$", ["$y$"])
        print("Code/math checks",checked,"Foundation references",reference,"failures",failures)
        if failures > 0 { exit(1) }
    }
}
