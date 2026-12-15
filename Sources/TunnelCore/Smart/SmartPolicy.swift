import Foundation
import Darwin
import SystemConfiguration

/// Keep names in macOS search and split-DNS domains on the direct path.
/// Missing resolver state disables fallback until the next network update.
struct LocalDomains {
    let suffixes: Set<String>?

    init(_ names: [String]?) {
        suffixes = names.map { Set($0.compactMap { name in
            let suffix = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return suffix.isEmpty ? nil : suffix
        }) }
    }

    static func current() -> Self {
        let patterns = ["State:/Network/Service/.*/DNS", "Setup:/Network/Service/.*/DNS",
                        "State:/Network/Global/DNS"]
        guard let data = SCDynamicStoreCopyMultiple(nil, nil, patterns as CFArray)
                as? [String: [String: Any]] else { return Self(nil) }
        var names: [String] = []
        for service in data.values {
            for key in ["SupplementalMatchDomains", "SearchDomains"] {
                names += service[key] as? [String] ?? []
            }
            if let name = service["DomainName"] as? String { names.append(name) }
        }
        return Self(names)
    }

    func permits(_ host: String) -> Bool {
        guard let suffixes else { return false }
        return !suffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

struct WebTarget: Equatable {
    let host: String
    let canTryHome: Bool

    // Parse the authority, never the encrypted request inside CONNECT.
    init?(_ header: Data) {
        guard header.count <= 16_384,
              let end = header.range(of: Data([13, 10])),
              let line = String(data: header[..<end.lowerBound], encoding: .ascii),
              line.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        let fields = line.components(separatedBy: " ")
        guard fields.count == 3, fields[0] == "CONNECT",
              ["HTTP/1.0", "HTTP/1.1"].contains(fields[2]),
              fields[1].hasSuffix(":443") else { return nil }
        var name = String(fields[1].dropLast(4)).lowercased()
        if name.first == "[", name.last == "]" {
            name = String(name.dropFirst().dropLast())
            guard !name.contains("%"), validIP(name, family: AF_INET6) else { return nil }
            host = name
            canTryHome = false
            return
        }
        if name.hasSuffix(".") { name.removeLast() }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...253).contains(name.utf8.count), labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { $0 == 45 || (48...57).contains($0) || (97...122).contains($0) }
        }) else { return nil }
        host = name
        let local = ["local", "internal", "localhost", "localdomain", "lan", "home", "arpa", "onion",
                     "invalid", "test", "example", "corp", "ts.net", "netbird.cloud"]
        canTryHome = labels.count > 1 && labels.last!.contains(where: { $0.isLetter })
            && !local.contains { name == $0 || name.hasSuffix("." + $0) }
    }
}

/// Exact-host preferences are deliberately ephemeral and bounded. A slow
/// direct attempt is not evidence of failure, even if home wins the race.
struct SmartCache {
    private var expiry: [String: ContinuousClock.Instant] = [:]

    mutating func prefersHome(_ host: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let deadline = expiry[host] else { return false }
        if deadline > now { return true }
        expiry[host] = nil
        return false
    }

    mutating func remember(_ host: String, directFailed: Bool, now: ContinuousClock.Instant = .now) {
        guard directFailed else { return }
        if expiry.count >= 512, let first = expiry.min(by: { $0.value < $1.value }) {
            expiry[first.key] = nil
        }
        expiry[host] = now + .seconds(900)
    }

    mutating func forget(_ host: String) { expiry[host] = nil }
}
