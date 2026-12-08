import Foundation

/// A value read from a TOML document.
public indirect enum TOMLValue: Equatable, Sendable {
    case string(String)
    case integer(Int)
    case double(Double)
    case boolean(Bool)
    case array([TOMLValue])
    case table(TOMLTable)

    public var string: String? { if case .string(let s) = self { return s } else { return nil } }
    public var integer: Int? { if case .integer(let i) = self { return i } else { return nil } }
    public var boolean: Bool? { if case .boolean(let b) = self { return b } else { return nil } }
    public var array: [TOMLValue]? { if case .array(let a) = self { return a } else { return nil } }
    public var table: TOMLTable? { if case .table(let t) = self { return t } else { return nil } }

    var typeName: String {
        switch self {
        case .string: "a string"
        case .integer: "an integer"
        case .double: "a number"
        case .boolean: "true or false"
        case .array: "a list"
        case .table: "a table"
        }
    }
}

/// A TOML table that remembers the order its keys were written in.
public struct TOMLTable: Equatable, Sendable {
    public private(set) var keys: [String] = []
    private var values: [String: TOMLValue] = [:]

    public init() {}

    public subscript(key: String) -> TOMLValue? {
        get { values[key] }
        set {
            if let newValue {
                if values[key] == nil { keys.append(key) }
                values[key] = newValue
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public var isEmpty: Bool { keys.isEmpty }

    /// Follows a dotted path of tables, returning nil if any step is missing or not a table.
    public func value(at path: [String]) -> TOMLValue? {
        guard let first = path.first else { return .table(self) }
        guard let value = self[first] else { return nil }
        if path.count == 1 { return value }
        return value.table?.value(at: Array(path.dropFirst()))
    }

    /// Returns `overlay` laid over `self`: tables merge key by key, everything else is replaced.
    public func merged(with overlay: TOMLTable) -> TOMLTable {
        var result = self
        for key in overlay.keys {
            let new = overlay[key]!
            if case .table(let mine) = result[key], case .table(let theirs) = new {
                result[key] = .table(mine.merged(with: theirs))
            } else {
                result[key] = new
            }
        }
        return result
    }
}

public struct TOMLError: Error, CustomStringConvertible, Equatable {
    public let line: Int
    public let message: String
    public var description: String { "line \(line): \(message)" }
}

/// Reads the subset of TOML that config files need: tables, dotted keys, strings, numbers, booleans,
/// arrays and inline tables. Array-of-tables (`[[x]]`) and multi-line strings are not supported.
public enum TOML {
    public static func parse(_ text: String) throws -> TOMLTable {
        var parser = Parser(Array(text.unicodeScalars))
        return try parser.document()
    }
}

private struct Parser {
    let chars: [Unicode.Scalar]
    var index = 0
    var line = 1

    init(_ chars: [Unicode.Scalar]) { self.chars = chars }

    var current: Unicode.Scalar? { index < chars.count ? chars[index] : nil }

    func fail(_ message: String) -> TOMLError { TOMLError(line: line, message: message) }

    mutating func advance() {
        if current == "\n" { line += 1 }
        index += 1
    }

    mutating func skipSpaces() {
        while let c = current, c == " " || c == "\t" { advance() }
    }

    mutating func skipComment() {
        if current == "#" { while let c = current, c != "\n" { advance() } }
    }

    /// Skips whitespace, newlines and comments.
    mutating func skipBlank() {
        while let c = current {
            if c == " " || c == "\t" || c == "\n" || c == "\r" { advance() }
            else if c == "#" { skipComment() }
            else { break }
        }
    }

    mutating func expectLineEnd() throws {
        skipSpaces()
        skipComment()
        if current == "\r" { advance() }
        guard current == nil || current == "\n" else {
            throw fail("expected the end of the line, found \"\(current!)\"")
        }
    }

    mutating func document() throws -> TOMLTable {
        var root = TOMLTable()
        var path: [String] = []
        var defined: Set<[String]> = []
        while true {
            skipBlank()
            guard let c = current else { break }
            if c == "[" {
                advance()
                if current == "[" { throw fail("arrays of tables ([[...]]) are not supported") }
                skipSpaces()
                path = try keyPath()
                skipSpaces()
                guard current == "]" else { throw fail("expected \"]\" to close the table header") }
                advance()
                try expectLineEnd()
                if defined.contains(path) { throw fail("table [\(path.joined(separator: "."))] is defined twice") }
                defined.insert(path)
                try ensureTable(&root, path)
            } else {
                let key = try keyPath()
                skipSpaces()
                guard current == "=" else { throw fail("expected \"=\" after \(key.joined(separator: "."))") }
                advance()
                skipSpaces()
                let v = try value()
                try expectLineEnd()
                try set(&root, path + key, v)
            }
        }
        return root
    }

    mutating func keyPath() throws -> [String] {
        var parts = [try key()]
        while true {
            skipSpaces()
            guard current == "." else { break }
            advance()
            skipSpaces()
            parts.append(try key())
        }
        return parts
    }

    mutating func key() throws -> String {
        if current == "\"" { return try basicString() }
        if current == "'" { return try literalString() }
        var s = ""
        while let c = current, isBareKeyChar(c) {
            s.unicodeScalars.append(c)
            advance()
        }
        guard !s.isEmpty else { throw fail(current.map { "unexpected \"\($0)\"" } ?? "unexpected end of file") }
        return s
    }

    func isBareKeyChar(_ c: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(c) || ("A"..."Z").contains(c) || ("0"..."9").contains(c) || c == "_" || c == "-"
    }

    mutating func value() throws -> TOMLValue {
        guard let c = current else { throw fail("expected a value") }
        switch c {
        case "\"":
            if index + 2 < chars.count, chars[index + 1] == "\"", chars[index + 2] == "\"" {
                throw fail("multi-line strings are not supported")
            }
            return .string(try basicString())
        case "'":
            return .string(try literalString())
        case "[":
            return try array()
        case "{":
            return try inlineTable()
        default:
            return try bareValue()
        }
    }

    mutating func basicString() throws -> String {
        advance() // opening quote
        var s = ""
        while true {
            guard let c = current, c != "\n" else { throw fail("unterminated string") }
            advance()
            if c == "\"" { return s }
            if c == "\\" {
                guard let e = current else { throw fail("unterminated string") }
                advance()
                switch e {
                case "n": s += "\n"
                case "t": s += "\t"
                case "r": s += "\r"
                case "\"": s += "\""
                case "\\": s += "\\"
                case "u", "U":
                    let count = e == "u" ? 4 : 8
                    var hex = ""
                    for _ in 0..<count {
                        guard let h = current else { throw fail("unterminated escape") }
                        hex.unicodeScalars.append(h)
                        advance()
                    }
                    guard let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) else {
                        throw fail("invalid escape \\\(e)\(hex)")
                    }
                    s.unicodeScalars.append(scalar)
                default:
                    throw fail("unknown escape \\\(e)")
                }
            } else {
                s.unicodeScalars.append(c)
            }
        }
    }

    mutating func literalString() throws -> String {
        advance()
        var s = ""
        while true {
            guard let c = current, c != "\n" else { throw fail("unterminated string") }
            advance()
            if c == "'" { return s }
            s.unicodeScalars.append(c)
        }
    }

    mutating func array() throws -> TOMLValue {
        advance()
        var items: [TOMLValue] = []
        while true {
            skipBlank()
            if current == "]" { advance(); return .array(items) }
            items.append(try value())
            skipBlank()
            if current == "," { advance(); continue }
            if current == "]" { advance(); return .array(items) }
            throw fail("expected \",\" or \"]\" in the list")
        }
    }

    mutating func inlineTable() throws -> TOMLValue {
        advance()
        var table = TOMLTable()
        skipSpaces()
        if current == "}" { advance(); return .table(table) }
        while true {
            skipSpaces()
            let k = try keyPath()
            skipSpaces()
            guard current == "=" else { throw fail("expected \"=\" in the inline table") }
            advance()
            skipSpaces()
            try set(&table, k, try value())
            skipSpaces()
            if current == "," { advance(); continue }
            if current == "}" { advance(); return .table(table) }
            throw fail("expected \",\" or \"}\" in the inline table")
        }
    }

    mutating func bareValue() throws -> TOMLValue {
        var s = ""
        while let c = current, c != ",", c != "]", c != "}", c != "#", c != "\n", c != " ", c != "\t", c != "\r" {
            s.unicodeScalars.append(c)
            advance()
        }
        if s == "true" { return .boolean(true) }
        if s == "false" { return .boolean(false) }
        let digits = s.replacingOccurrences(of: "_", with: "")
        if let i = Int(digits) { return .integer(i) }
        if digits.contains("."), let d = Double(digits) { return .double(d) }
        throw fail(s.isEmpty ? "expected a value" : "\"\(s)\" is not a value; strings need quotes")
    }

    func ensureTable(_ table: inout TOMLTable, _ path: [String]) throws {
        guard let first = path.first else { return }
        var child: TOMLTable
        switch table[first] {
        case nil: child = TOMLTable()
        case .table(let t): child = t
        default: throw fail("\(first) is already a value, not a table")
        }
        try ensureTable(&child, Array(path.dropFirst()))
        table[first] = .table(child)
    }

    func set(_ table: inout TOMLTable, _ path: [String], _ value: TOMLValue) throws {
        if path.count == 1 {
            if table[path[0]] != nil { throw fail("\(path[0]) is set twice") }
            table[path[0]] = value
            return
        }
        var child: TOMLTable
        switch table[path[0]] {
        case nil: child = TOMLTable()
        case .table(let t): child = t
        default: throw fail("\(path[0]) is already a value, not a table")
        }
        try set(&child, Array(path.dropFirst()), value)
        table[path[0]] = .table(child)
    }
}
