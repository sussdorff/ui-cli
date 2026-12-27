import AppKit
import Foundation

private func safeDisplay(_ text: String) -> String {
    // Keep controls and invisible direction changes out of trusted labels and JSON.
    text.unicodeScalars.map { scalar in
        if scalar == "\n" { return "\n" }
        if CharacterSet.controlCharacters.contains(scalar) ||
            scalar.properties.generalCategory == .format {
            return String(format: "\\u{%04X}", scalar.value)
        }
        return String(scalar)
    }.joined()
}

extension Plan {
    private func fieldsChanged(from before: Object, to after: Object, prefix: String = "") throws -> [String] {
        var fields: [String] = []
        let keys = request.method == "PATCH" ? Set(after.keys) : Set(after.keys).union(before.keys)
        for field in keys.sorted() {
            if prefix.isEmpty && ["id", "metadata", "index", "default"].contains(field) { continue }
            let label = prefix + field
            let old = before[field] ?? NSNull()
            let new = after[field] ?? NSNull()
            if let a = old as? Object, let b = new as? Object {
                fields += try fieldsChanged(from: a, to: b, prefix: label + ".")
            } else if try encoded(old) != encoded(new) {
                let a = String(decoding: try encoded(old), as: UTF8.self)
                let b = String(decoding: try encoded(new), as: UTF8.self)
                fields.append("\(label)\n  \(a) → \(b)")
            }
        }
        return fields
    }

    var reviewTitle: String {
        if let clients = expected["affectedClients"] as? [Object] {
            return "DHCP range · \(clients.count) connected clients in changed addresses"
        }
        if let body = request.body, let action = body["action"] as? Object,
           let type = action["type"] as? String, ["ALLOW", "REJECT", "BLOCK"].contains(type) {
            return "\(request.operation) · \(type)"
        }
        return request.operation
    }

    private func policySummary() throws -> String? {
        guard request.operation.hasSuffix("FirewallPolicy"),
              let zones = expected["getFirewallZones"] as? [Object] else { return nil }
        var policy = request.body ?? previous ?? [:]
        if request.method == "PATCH" {
            policy = (previous ?? [:]).merging(policy) { _, new in new }
        }
        func compact(_ value: Any) throws -> String {
            String(decoding: try encoded(value), as: UTF8.self)
        }
        var lines: [String] = []
        for field in ["name", "enabled", "action", "source", "destination", "ipProtocolScope"] {
            guard let value = policy[field] else { continue }
            if ["source", "destination"].contains(field),
               let endpoint = value as? Object, let id = endpoint["zoneId"] as? String,
               let name = zones.first(where: { $0["id"] as? String == id })?["name"] as? String {
                let filter = try endpoint["trafficFilter"].map(compact) ?? "entire zone"
                lines.append("\(field)  \(try compact(name)) · \(filter)")
            } else {
                lines.append("\(field)  \(try compact(value))")
            }
        }
        guard !lines.isEmpty else { return nil }
        return (request.method == "DELETE" ? "Policy to delete\n" : "Policy overview\n") +
            lines.joined(separator: "\n")
    }

    func reviewText() throws -> String {
        var sections: [String] = []
        if let policy = try policySummary() { sections.append(policy) }
        if let before = previous, let body = request.body {
            let changes = try fieldsChanged(from: before, to: body)
            if !changes.isEmpty {
                sections.append("Changes\n" + changes.joined(separator: "\n"))
            }
        }
        if let clients = expected["affectedClients"] {
            let vlan = previous?["vlanId"] as? Int
            sections.append("""
            DHCP range · VLAN \(vlan.map(String.init) ?? "unknown")
            UniFi reports connected clients only. Check IP Leases for automatic assignments
            and offline clients before approving. The API does not identify static addresses.
            \(String(decoding: try encoded(clients, pretty: true), as: UTF8.self))
            """)
        }
        if request.operation == "deleteFirewallPolicy" {
            sections.append("Deletion is permanent. Re-creation gets a new ID and may change order.")
        }
        if let zones = expected["getFirewallZones"] as? [Object] {
            let identifiers = ["source", "destination"].compactMap { key in
                ((request.body ?? previous)?[key] as? Object)?["zoneId"] as? String
            } + Array(request.parameters.values)
            let names: [Object] = zones.filter { identifiers.contains($0["id"] as? String ?? "") }
                .map { ["id": $0["id"] ?? NSNull(), "name": $0["name"] ?? NSNull()] }
            if !names.isEmpty {
                sections.append("Zones\n" + String(decoding: try encoded(names), as: UTF8.self))
            }
        }
        sections.append("Exact outgoing request\n" + request.display)
        if let before = previous {
            sections.append("Previous state\n" + String(decoding: try encoded(before, pretty: true), as: UTF8.self))
        }
        sections.append("Review ID: \(fingerprint)")
        return safeDisplay(sections.joined(separator: "\n\n"))
    }
}

@MainActor
enum Review {
    // Only an explicit apply opens this read-only review of the proposed change.
    static func approve(_ plan: Plan) throws {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = plan.reviewTitle
        alert.informativeText = """
        \(plan.target.controller)
        Site: \(plan.target.siteId)
        One change · \(plan.fingerprint.prefix(12))
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Continue to macOS")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 580, height: 380))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        text.string = try plan.reviewText()
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .canJoinAllApplications]
        application.activate()
        guard alert.runModal() == .alertSecondButtonReturn else {
            throw Failure("Review cancelled. No write sent.")
        }
    }
}
