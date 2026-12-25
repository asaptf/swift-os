// SPDX-License-Identifier: Apache-2.0
// kernel_style_test.swift — host check for the rules in docs/KERNEL_STYLE.md that
// a program can check. The rules about milestone codes also cover userland/.
//
// A rule the kernel already follows allows nothing. A rule it does not follow yet
// has a budget: today's count. The count may fall but not rise; when it falls,
// lower the budget in the same change.

import Foundation

struct Rule {
    let name: String
    var coversUserland = false
    let budget: Int
    let advice: String
    let find: (SourceFile) -> [String]
}

struct SourceFile {
    let path: String
    let lines: [String]
}

func regex(_ pattern: String) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern)
}

func matches(_ line: String, _ expression: NSRegularExpression) -> Bool {
    expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
}

/// Places in `file` whose line matches, as "path:line: text".
func linesMatching(_ expression: NSRegularExpression) -> (SourceFile) -> [String] {
    { file in
        file.lines.enumerated().compactMap { index, line in
            matches(line, expression)
                ? "\(file.path):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))" : nil
        }
    }
}

/// `while true` loops with nothing in the braces, on one line or two.
func emptyEndlessLoops(_ file: SourceFile) -> [String] {
    let start = regex(#"\bwhile true \{\s*(\}|$)"#)
    return file.lines.enumerated().compactMap { index, line in
        guard matches(line, start) else { return nil }
        let rest = file.lines[(index + 1)...].first { !$0.allSatisfy(\.isWhitespace) } ?? ""
        let empty = line.contains("}") || rest.trimmingCharacters(in: .whitespaces).hasPrefix("}")
        return empty ? "\(file.path):\(index + 1)" : nil
    }
}

/// Milestone codes as they appear in names and comments. U8, U16, U32 and U64 are
/// integer widths.
let milestoneCode = #"((?!U(8|16|32|64))[SMCDHKPU]\d{1,2}[a-jA-F]?|(NS|LA|QW|HC)\d{1,2})"#

/// Milestone codes in string literals, which end up in the log. `\n` may stand right
/// before one.
func codesInStrings(_ file: SourceFile) -> [String] {
    let literal = regex(#""(\\.|[^"\\])*""#)
    let code = regex(#"(\b|\\n)(\#(milestoneCode)|[LV]\d[a-h]?|LM\d[a-h]?|GL\d|USB\d|net-[a-h]\d?|(?<!-)[BI]\d(?=-(OK|FAIL)))\b"#)
    return file.lines.enumerated().compactMap { index, line in
        let source = line.components(separatedBy: " //")[0]
        let range = NSRange(source.startIndex..., in: source)
        let found = literal.matches(in: source, range: range).contains {
            matches(String(source[Range($0.range, in: source)!]), code)
        }
        return found ? "\(file.path):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))" : nil
    }
}

let functionStart = regex(#"^\s*(@\w+(\([^)]*\))?\s+)*((private|fileprivate|static|mutating)\s+)*func\s+\w+"#)
let functionLineLimit = 100

/// Functions longer than the limit. The end is the first line that closes a brace
/// at the indentation the function started with.
func longFunctions(_ file: SourceFile) -> [String] {
    var found: [String] = []
    for (start, line) in file.lines.enumerated()
    where matches(line, functionStart) && !line.hasSuffix("}") {
        let close = line.prefix { $0 == " " } + "}"
        guard let end = file.lines[start...].firstIndex(where: { $0 == close }) else { continue }
        let length = end - start + 1
        if length > functionLineLimit { found.append("\(file.path):\(start + 1): \(length) lines") }
    }
    return found
}

let rules = [
    Rule(name: "endless loop with an empty body", budget: 0,
         advice: "call kpanic, or wfi() in the loop if waiting forever is intended",
         find: emptyEndlessLoops),
    Rule(name: "milestone code in a declared name", coversUserland: true, budget: 0,
         advice: "name what it does, not when it was written",
         find: linesMatching(regex(
            #"\b(func|var|let|struct|enum|class)\s+(\w*[a-z]\#(milestoneCode)(?=[A-Z]|\b)|[smcdhkp]\d{1,2}[a-h]?(?=[A-Z]))"#
                + #"|\b(static|const|void|bool|char|int|long|unsigned|struct|enum|define|u?int\d+_t)\b[^"/]*\b(?!s6_addr)(\w+_)?(?!u(8|16|32|64)_)[smcdhkpu]\d{1,2}[a-j]?_[a-z]"#))),
    Rule(name: "milestone code in a comment", coversUserland: true, budget: 0,
         advice: "explain the code; docs/NOTES.md keeps the history",
         find: linesMatching(regex(#"(//|/\*|^\s*\*).*\b(\#(milestoneCode)|V[0-7][a-h]?|TH\d|LM\d\w?|OS-\d\w*|SU-[ABC]|PT\d\w?|(NC|GL|CR)\d|NPM\d+|(net|rt)-[a-h]\d?|Track [A-D])\b"#))),
    Rule(name: "milestone code in a string", coversUserland: true, budget: 0,
         advice: "write \"subsystem: what happened\"",
         find: codesInStrings),
    Rule(name: "function over \(functionLineLimit) lines", budget: 20,
         advice: "split it by responsibility",
         find: longFunctions),
]

/// The sources under `directory`, new ones included. Those that git ignores are
/// third-party trees that a port's build script downloaded.
func sources(in directory: String) -> [SourceFile] {
    let git = Process()
    git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    git.arguments = ["git", "ls-files", "--cached", "--others", "--exclude-standard", "--", directory]
    let output = Pipe()
    git.standardOutput = output
    try! git.run()
    let listing = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    git.waitUntilExit()
    let files = listing.components(separatedBy: "\n")
        .filter { path in [".swift", ".c", ".h", ".S"].contains { path.hasSuffix($0) } }
        .compactMap { path in
            // A file deleted but not yet committed is still listed.
            (try? String(contentsOfFile: path, encoding: .utf8))
                .map { SourceFile(path: path, lines: $0.components(separatedBy: "\n")) }
        }
    guard files.count > 50 else {
        print("FAIL: found only \(files.count) sources in \(directory)/; run this from the repository root")
        exit(1)
    }
    return files
}

let kernel = sources(in: "kernel")
// node-compat holds headers with Linux's names, which are not ours to choose.
let userland = sources(in: "userland").filter { !$0.path.hasPrefix("userland/node-compat/") }

// A budget says how many, not which one is new; compare two lists to find it.
let listAll = CommandLine.arguments.contains("--list")
var failed = false
for rule in rules {
    let found = (rule.coversUserland ? kernel + userland : kernel).flatMap(rule.find)
    if listAll {
        print("\(rule.name): \(found.count)")
        for place in found { print("  \(place)") }
    }
    if found.count > rule.budget {
        failed = true
        print("FAIL: \(rule.name): \(found.count), allowed \(rule.budget); \(rule.advice)")
    } else if found.count < rule.budget {
        print("note: \(rule.name): \(found.count), allowed \(rule.budget); lower the budget to \(found.count)")
    }
}
if failed {
    print("Rules: docs/KERNEL_STYLE.md. To see every place: build/kernel_style_test --list")
    exit(1)
}
print("PASS: kernel style (\(kernel.count) kernel files, \(userland.count) userland files)")
