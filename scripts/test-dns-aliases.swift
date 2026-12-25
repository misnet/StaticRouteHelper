// Included by the DNS routing test executable. Pure model fixtures only.
import Foundation

@MainActor
enum DNSAliasModelTests {
    private static let image = "img.example.org"
    private static let video = "video.example.net"
    private static let edge = "edge.cache.example.com"
    private static let shared = "shared.cache.example.com"

    private static func reject(_ draft: inout DNSDraft, host: String, aliases: [String], line: UInt = #line) {
        let original = draft
        precondition((try? draft.supplement(host: host, aliases: aliases)) == nil, "unexpected alias approval", line: line)
        precondition(draft == original, "partially changed rules after rejection", line: line)
    }

    static func run() throws {
        var draft = DNSDraft()
        try draft.insert("example.org\n\(video)\nmanual.example.com")
        let manual = draft.rules
        try draft.supplement(host: " IMG.EXAMPLE.ORG. ", aliases: [
            "manual.example.com", "one.manual.example.com", "sub.example.org", edge, edge, shared.uppercased() + "."
        ])
        precondition(draft.rules == manual + [DNSRule(name: edge, sources: [image]), DNSRule(name: shared, sources: [image])])
        precondition(draft.coversSource(image) && !draft.coversSource("notexample.org") && !draft.coversSource(edge))
        reject(&draft, host: edge, aliases: ["second.example.com"])
        reject(&draft, host: "notexample.org", aliases: [edge])
        let original = draft
        try draft.supplement(host: image, aliases: [edge, shared])
        try draft.supplement(host: video, aliases: ["a." + edge])
        precondition(draft == original)
        let copy = try JSONDecoder().decode(DNSDraft.self, from: JSONEncoder().encode(draft))
        precondition(copy == draft)
        let old = try JSONDecoder().decode(DNSRule.self, from: Data(#"{"name":"old.example.org","enabled":true}"#.utf8))
        precondition(old.sources == nil && draft.isEnabled(old))
        print("PASS exact alias targets, manual coverage, source boundaries, idempotency and persisted ownership")

        try draft.supplement(host: video, aliases: [shared])
        precondition(draft.rules.last?.sources == [image, video])
        draft.rules[0].enabled = false
        precondition(draft.pruneAliases().isEmpty && !draft.domains.contains(edge) && draft.domains.contains(shared))
        reject(&draft, host: image, aliases: [shared])
        draft.rules[1].enabled = false
        precondition(draft.domains == ["manual.example.com"] && draft.pruneAliases().isEmpty)
        draft.rules[0].enabled = true
        precondition(draft.domains.contains(edge) && draft.domains.contains(shared))
        draft.rules.removeFirst()
        precondition(draft.pruneAliases() == [edge] && draft.rules.last?.sources == [video])
        precondition(!draft.domains.contains(shared))
        draft.rules[0].enabled = true
        precondition(draft.domains.contains(shared))
        try draft.insert("different.example.net", replacing: video)
        precondition(draft.pruneAliases() == [shared] && draft.rules.last == manual.last)
        precondition(draft.pruneAliases().isEmpty)
        print("PASS shared sources, reversible disable, final owner deletion, edit and cleanup")

        draft = DNSDraft()
        try draft.insert("\(image)\nexample.org")
        try draft.supplement(host: image, aliases: [shared])
        draft.rules.removeFirst()
        precondition(draft.pruneAliases().isEmpty && draft.domains.contains(shared))
        try draft.insert("other.example.org", replacing: "example.org")
        precondition(draft.pruneAliases() == [shared])
        print("PASS overlapping ordinary rules protect the same source only while covered")

        draft = DNSDraft()
        try draft.insert("\(image)\n\(video)\nmanual.example.com")
        try draft.supplement(host: image, aliases: [shared])
        reject(&draft, host: video, aliases: [shared, edge, "*.example.com"])
        reject(&draft, host: image, aliases: [edge, "example.org"])
        reject(&draft, host: image, aliases: ["127.0.0.1"])
        draft.rules[2].enabled = false
        reject(&draft, host: video, aliases: [shared, "manual.example.com"])
        draft.rules[3].enabled = false
        reject(&draft, host: video, aliases: [edge, shared])
        precondition(!draft.domains.contains(shared))
        let room = DNSResolverConfiguration.maxDomains - draft.rules.count
        try draft.insert((1..<room).map { "\($0).example.com" }.joined(separator: "\n"))
        reject(&draft, host: image, aliases: [edge, "extra.example.com"])
        try draft.supplement(host: image, aliases: [edge])
        try draft.supplement(host: video, aliases: [edge])
        precondition(draft.rules.count == DNSResolverConfiguration.maxDomains && draft.rules.last?.sources == [image, video])
        print("PASS atomic rejection of malformed aliases, parent expansion, disabled rules and over-limit input")
    }
}
