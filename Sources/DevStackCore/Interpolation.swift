import Foundation

/// Replaces `${name}` references in config strings.
public enum Interpolation {
    public static func expand(_ text: String, _ vars: [String: String], in place: String) throws -> String {
        var out = ""
        var rest = Substring(text)
        while let start = rest.range(of: "${") {
            out += rest[..<start.lowerBound]
            guard let end = rest[start.upperBound...].firstIndex(of: "}") else {
                throw ConfigError("\(place): \"${\" is never closed")
            }
            let name = String(rest[start.upperBound..<end]).trimmingCharacters(in: .whitespaces)
            guard let value = vars[name] else {
                let known = vars.keys.sorted().joined(separator: ", ")
                throw ConfigError("\(place): unknown reference ${\(name)}. Known: \(known)")
            }
            out += value
            rest = rest[rest.index(after: end)...]
        }
        return out + rest
    }

    /// The variables a stack's strings can refer to, for one process (`self`) given every process's port.
    public static func variables(
        project: String, checkout: Checkout, host: String, ports: [String: Int], process: String
    ) -> [String: String] {
        var vars: [String: String] = [
            "project": project,
            "checkout": checkout.name,
            "root": checkout.root,
            "host": host,
        ]
        for (name, port) in ports {
            vars["\(name).port"] = String(port)
            vars["\(name).url"] = "http://\(host):\(port)"
            vars["\(name).host"] = host
        }
        if let port = ports[process] {
            vars["port"] = String(port)
            vars["url"] = "http://\(host):\(port)"
        }
        return vars
    }

    /// `DEV_STACK_<NAME>_PORT` style variable names.
    public static func envName(_ process: String, _ suffix: String) -> String {
        let upper = process.uppercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return "DEV_STACK_\(String(upper))_\(suffix)"
    }
}
