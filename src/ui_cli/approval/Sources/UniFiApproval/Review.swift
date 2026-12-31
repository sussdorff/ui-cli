import AppKit
import Foundation

func safeDisplay(_ text: String) -> String {
    // Keep controls and invisible direction changes out of trusted labels and JSON.
    text.unicodeScalars.map { scalar in
        if scalar == "\n" || scalar == "\t" { return String(scalar) }
        if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) ||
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
        let titles = ["createFirewallPolicy": "Firewall-Regel erstellen", "updateFirewallPolicy": "Firewall-Regel ändern",
                      "patchFirewallPolicy": "Firewall-Regel ändern", "deleteFirewallPolicy": "Firewall-Regel löschen",
                      "updateFirewallPolicyOrdering": "Firewall-Regeln verschieben", "createFirewallZone": "Firewall-Zone erstellen",
                      "deleteFirewallZone": "Firewall-Zone löschen", "updateFirewallZone": "Firewall-Zone ändern"]
        return titles[request.operation] ?? request.operation
    }

    func reviewText() throws -> String {
        var sections: [String] = []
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

extension Read {
    var summary: String {
        let titles = [
            "getCountries": "Länder", "getDpiApplications": "Anwendungen", "getDpiApplicationCategories": "Anwendungskategorien",
            "getInfo": "UniFi-Version", "getPendingDevicePage": "Neue Geräte", "getSiteOverviewPage": "Alle sichtbaren Standorte",
            "getConnectedClientOverviewPage": "Verbundene Geräte mit Namen und Adressen",
            "getConnectedClientDetails": "Gerätedetails und Adressen", "getDeviceTagPage": "Gerätegruppen",
            "getAdoptedDeviceOverviewPage": "Verwaltete Geräte", "getAdoptedDeviceDetails": "Gerätedetails",
            "getAdoptedDeviceLatestStatistics": "Gerätestatistik", "getNetworksOverviewPage": "Netzwerke und VLANs",
            "getNetworkDetails": "Netzwerkkonfiguration", "getNetworkReferences": "Netzwerkverweise",
            "getFirewallPolicies": "Firewall-Regeln", "getFirewallPolicy": "Firewall-Regel",
            "getFirewallPolicyOrdering": "Reihenfolge der Firewall-Regeln", "getFirewallZones": "Firewall-Zonen",
            "getFirewallZone": "Firewall-Zone", "getTrafficMatchingLists": "Adress- und Portlisten",
            "getTrafficMatchingList": "Adress- oder Portliste", "getDnsPolicyPage": "DNS-Regeln",
            "getDnsPolicy": "DNS-Regel", "getAclRulePage": "Zugriffsregeln", "getAclRule": "Zugriffsregel",
            "getAclRuleOrdering": "Reihenfolge der Zugriffsregeln", "getGuests": "Gastzugänge", "getGuest": "Gastzugang",
            "getVoucher": "Zugangsgutschein", "getVouchers": "Zugangsgutscheine", "getRadiusProfileOverviewPage": "RADIUS-Profile",
            "getLagPage": "Portbündel", "getLag": "Portbündel", "getMcLagDomainPage": "MC-LAG-Domänen",
            "getMcLagDomain": "MC-LAG-Domäne", "getSwitchStackPage": "Switch-Stacks", "getSwitchStack": "Switch-Stack",
            "getVpnServerPage": "VPN-Server", "getSiteToSiteVpnTunnelPage": "VPN-Tunnel zwischen Standorten",
            "getWansOverviewPage": "Internetzugänge", "getWifiBroadcastPage": "WLANs", "getWifiBroadcastDetails": "WLAN-Konfiguration"
        ]
        let scope = all ? "alle Seiten" : "eine Abfrage"
        let lines = parameters.sorted { $0.key < $1.key }.map { "\($0.key)\t\($0.value)" }
        return ([titles[operation] ?? operation, scope + (details ? " mit Einzelkonfigurationen" : "")] + lines)
            .joined(separator: "\n")
    }
}

@MainActor
enum Review {
    private static let application: NSApplication = {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        return app
    }()

    static func approve(_ plan: Plan) throws {
        let details = try plan.reviewText()
        try show(title: plan.reviewTitle, target: plan.target,
                 note: "Eine Änderung · \(plan.fingerprint.prefix(12)) · macOS fragt anschließend getrennt nach.",
                 summary: plan.firewall ? try plan.firewallSummary() : details,
                 details: plan.firewall ? details : nil, write: true)
    }

    static func show(title: String, target: Target, note: String, summary: String, details: String?,
                     write: Bool = false, window: ReadWindow? = nil) throws {
        let app = application
        let alert = NSAlert()
        alert.alertStyle = write ? .warning : .informational
        alert.messageText = title
        let heading = "\(target.controller)\nStandort · \(target.siteId)\n\n"
        alert.informativeText = heading + note
        alert.addButton(withTitle: "Ablehnen")
        alert.addButton(withTitle: write ? "Weiter zu macOS" : "Einmal lesen").keyEquivalent = ""
        var countdown: Timer?
        if let window {
            alert.addButton(withTitle: "Sitzung sperren").keyEquivalent = ""
            let timer = Timer(timeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    let seconds = window.remaining()
                    if seconds == 0 { NSApp.abortModal() }
                    alert.informativeText = heading + String(
                        format: "Nur lesen · Sitzung noch %d:%02d min", seconds / 60, seconds % 60
                    )
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            countdown = timer
        }
        defer { countdown?.invalidate() }
        let tabs = NSTabView(frame: NSRect(x: 0, y: 0, width: 580, height: 355))
        func tab(_ title: String, _ body: String, technical: Bool) {
            let item = NSTabViewItem(identifier: title)
            item.label = title
            let scroll = NSScrollView(frame: tabs.contentRect)
            scroll.hasVerticalScroller = true
            let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
            text.isEditable = false
            text.isSelectable = true
            text.isVerticallyResizable = true
            text.textContainerInset = NSSize(width: 8, height: 8)
            text.textContainer?.widthTracksTextView = true
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = 7
            style.tabStops = [NSTextTab(textAlignment: .left, location: 150)]
            style.lineBreakMode = .byWordWrapping
            let formatted = NSMutableAttributedString()
            for line in safeDisplay(body).components(separatedBy: "\n") {
                let row = NSMutableAttributedString(string: line + "\n", attributes: [
                    .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
                    .font: technical ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) : NSFont.systemFont(ofSize: 14)
                ])
                if !technical, let end = line.firstIndex(of: "\t") {
                    row.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 14),
                                     range: NSRange(line.startIndex..<end, in: line))
                }
                formatted.append(row)
            }
            text.textStorage?.setAttributedString(formatted)
            scroll.documentView = text
            item.view = scroll
            tabs.addTabViewItem(item)
        }
        tab("Übersicht", summary, technical: false)
        if let details { tab("Technische Details", details, technical: true) }
        alert.accessoryView = tabs
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .canJoinAllApplications]
        app.activate()
        let choice = alert.runModal()
        if window != nil && choice == .alertThirdButtonReturn { exit(0) }
        guard choice == .alertSecondButtonReturn else {
            throw Failure("Review cancelled. No request sent.")
        }
    }
}
