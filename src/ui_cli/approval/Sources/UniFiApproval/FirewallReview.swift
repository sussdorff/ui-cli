import Foundation
import Network

// Render only selectors we understand. Never turn an unfamiliar restriction into "all".
private let unsupported = Failure("Cannot safely describe this firewall rule. Check its filters in UniFi. No change sent.")

private func checked(_ input: Any?, _ fields: Set<String>) throws -> Object {
    guard let raw = input as? Object else { throw unsupported }
    // UniFi detail responses use null for disabled optional filters.
    let object = raw.filter { !($0.value is NSNull) }
    guard Set(object.keys).isSubset(of: fields) else { throw unsupported }
    return object
}

private func flag(_ value: Any?) throws -> Bool {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw unsupported }
    return number.boolValue
}

private func number(_ value: Any?, _ range: ClosedRange<Int>) throws -> Int {
    guard let n = value as? Int, (try? flag(value)) == nil, range.contains(n) else { throw unsupported }
    return n
}

private func list(_ value: Any?) throws -> [String] {
    guard let values = value as? [String], !values.isEmpty, !values.contains("") else { throw unsupported }
    return values
}

private func except(_ filter: Object) throws -> String {
    try flag(filter["matchOpposite"]) ? "ALLES AUSSER " : ""
}

private func address(_ value: Any?) throws -> String {
    guard let ip = value as? String, IPv4Address(ip) != nil || IPv6Address(ip) != nil,
          !ip.contains("%") else { throw unsupported }
    return ip
}

private func scopeText(_ input: Any?) throws -> String {
    let scope = try checked(input, ["ipVersion", "protocolFilter"])
    guard let version = scope["ipVersion"] as? String,
          let family = ["IPV4": "IPv4", "IPV6": "IPv6", "IPV4_AND_IPV6": "IPv4 und IPv6"][version]
    else { throw unsupported }
    guard let raw = scope["protocolFilter"] else { return "Alle Protokolle · " + family }
    let text: String
    switch (raw as? Object)?["type"] as? String {
    case "PRESET":
        let value = try checked(raw, ["type", "preset"])
        guard try checked(value["preset"], ["name"])["name"] as? String == "TCP_UDP" else { throw unsupported }
        text = "TCP und UDP"
    case "NAMED_PROTOCOL":
        let value = try checked(raw, ["type", "protocol", "matchOpposite"])
        let proto = try checked(value["protocol"], ["name", "typenameFilter"])
        guard let name = proto["name"] as? String, name.range(of: #"\A[a-z0-9.-]+\z"#, options: .regularExpression) != nil else { throw unsupported }
        text = try except(value) + name.uppercased() + (try proto["typenameFilter"].map { " · " + (try label($0)) } ?? "")
    case "PROTOCOL_NUMBER":
        let value = try checked(raw, ["type", "protocolNumber", "matchOpposite"])
        text = try except(value) + "IP-Protokoll \(number(value["protocolNumber"], 0...255))"
    default: throw unsupported
    }
    return text + " · " + family
}

private func label(_ value: Any?) throws -> String {
    guard let text = value as? String else { throw unsupported }
    return safeDisplay(String(decoding: try encoded(text), as: UTF8.self))
}

extension Plan {
    private func named(_ id: String, in key: String) throws -> String {
        _ = try uuid(id)
        let matches = (expected[key] as? [Object] ?? []).filter { $0["id"] as? String == id }
        guard matches.count == 1, let row = matches.first, let name = row["name"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Cannot resolve a unique firewall or network name. Prepare a new plan.")
        }
        let vlan = (row["vlanId"] as? Int).map { " · VLAN \($0)" } ?? ""
        return try label(name) + vlan + " (\(id))"
    }

    private func item(_ object: Object, ports: Bool) throws -> String {
        let type = object["type"] as? String
        if type == (ports ? "PORT_NUMBER_RANGE" : "IP_ADDRESS_RANGE") {
            let item = try checked(object, ["type", "start", "stop"])
            if ports {
                let start = try number(item["start"], 1...65535)
                return try "\(start)–\(number(item["stop"], start...65535))"
            }
            return try address(item["start"]) + " – " + address(item["stop"])
        }
        let value = try checked(object, ["type", "value"])["value"]
        if ports {
            guard type == "PORT_NUMBER" else { throw unsupported }
            return try String(number(value, 1...65535))
        }
        if type == "SUBNET", let cidr = value as? String {
            let parts = cidr.components(separatedBy: "/")
            guard parts.count == 2, let prefix = Int(parts[1]),
                  (0...(try address(parts[0]).contains(":") ? 128 : 32)).contains(prefix) else { throw unsupported }
            return cidr
        }
        guard type == "IP_ADDRESS" else { throw unsupported }
        let ip = try address(value)
        let clients = (expected["ruleClients"] as? [Object] ?? []).filter { $0["ipAddress"] as? String == ip }
        if clients.count == 1, let name = clients.first?["name"] as? String, !name.isEmpty {
            return try ip + " · " + label(name)
        }
        return ip
    }

    private func items(_ raw: Any?, ports: Bool) throws -> String {
        let filter = try checked(raw, ["type", "matchOpposite", "items"])
        guard filter["type"] as? String == (ports ? "PORTS" : "IP_ADDRESSES"),
              let rows = filter["items"] as? [Object], !rows.isEmpty else { throw unsupported }
        return try except(filter) + rows.map { try item($0, ports: ports) }.joined(separator: ", ")
    }

    private func endpoint(_ raw: Any?) throws -> (String, String) {
        let side = try checked(raw, ["zoneId", "trafficFilter"])
        let zone = try named(uuid(side["zoneId"] as? String), in: "getFirewallZones")
        guard let traffic = side["trafficFilter"] else { return ("Ganze Zone " + zone, "Alle") }
        guard let type = (traffic as? Object)?["type"] as? String,
              let key = ["IP_ADDRESS": "ipAddressFilter", "NETWORK": "networkFilter", "PORT": "portFilter",
                         "MAC_ADDRESS": "macAddressFilter", "DOMAIN": "domainFilter", "REGION": "regionFilter"][type]
        else { throw unsupported }
        var allowed: Set<String> = ["type", key, "portFilter"]
        if ["IP_ADDRESS", "NETWORK"].contains(type) { allowed.insert("macAddressFilter") }
        let filter = try checked(traffic, allowed)
        guard let value = filter[key] else { throw unsupported }
        var selection: String
        switch type {
        case "IP_ADDRESS": selection = try items(value, ports: false)
        case "PORT": selection = "Ganze Zone"
        case "NETWORK":
            let net = try checked(value, ["networkIds", "matchOpposite"])
            selection = try except(net) + "Netze " + list(net["networkIds"]).map {
                try named($0, in: "getNetworksOverviewPage")
            }.joined(separator: ", ")
        case "DOMAIN":
            let domain = try checked(value, ["type", "domains"])
            guard domain["type"] as? String == "DOMAINS" else { throw unsupported }
            selection = try "Domains " + list(domain["domains"]).map { try label($0) }.joined(separator: ", ")
        case "REGION":
            selection = try "Regionen " + list(checked(value, ["regions"])["regions"]).map { try label($0) }.joined(separator: ", ")
        case "MAC_ADDRESS": selection = ""
        default: throw unsupported
        }
        if let mac = filter["macAddressFilter"] {
            selection += (selection.isEmpty ? "" : " UND ") + "MAC "
            if type == "MAC_ADDRESS" {
                let addresses = try list(checked(mac, ["macAddresses"])["macAddresses"])
                selection += try addresses.map { try label($0) }.joined(separator: ", ")
            } else {
                guard let address = mac as? String, !address.isEmpty else { throw unsupported }
                selection += try label(address)
            }
        }
        let ports = try filter["portFilter"].map { try items($0, ports: true) } ?? "Alle"
        return (selection + " · " + zone, ports)
    }

    private func policy(_ input: Object) throws -> [(String, String)] {
        let p = try checked(input,
            ["id", "index", "default", "metadata", "name", "enabled", "action", "source", "destination",
             "ipProtocolScope", "loggingEnabled", "reportFlowEnabled", "description", "ipsecFilter",
             "connectionStateFilter", "schedule"])
        let action = try checked(p["action"], ["type", "allowReturnTraffic"])
        guard let kind = action["type"] as? String,
              let verb = ["ALLOW": "Erlauben", "BLOCK": "Blockieren", "REJECT": "Aktiv ablehnen"][kind],
              (kind == "ALLOW") == (action["allowReturnTraffic"] != nil) else { throw unsupported }
        let from = try endpoint(p["source"]), to = try endpoint(p["destination"])
        var rows = try [
            ("Aktion", verb + (flag(p["enabled"]) ? " · aktiv" : " · DEAKTIVIERT")),
            ("Von", from.0), ("Nach", to.0), ("Zielport", to.1), ("Quellport", from.1),
            ("Protokoll", scopeText(p["ipProtocolScope"])), ("Regel", label(p["name"]))
        ]
        for (key, title) in [("allowReturnTraffic", "Antwortverkehr"), ("loggingEnabled", "Protokollieren"),
                             ("reportFlowEnabled", "Datenflüsse melden")] {
            if let value = action[key] ?? p[key] { rows.append((title, try flag(value) ? "Ja" : "Nein")) }
        }
        if let states = p["connectionStateFilter"] {
            rows.append(("Verbindungen", try list(states).map { try label($0) }.joined(separator: ", ")))
        }
        if let filter = p["ipsecFilter"] { rows.append(("IPsec", try label(filter))) }
        if let schedule = p["schedule"] {
            let times = try checked(schedule, ["mode", "repeatOnDays", "startDate", "stopDate", "date", "timeFilter"])
            var parts = [try label(times["mode"])]
            for key in ["date", "startDate", "stopDate"] {
                if let date = times[key] { parts.append(try key + " " + label(date)) }
            }
            if let days = times["repeatOnDays"] { parts += try list(days).map { try label($0) } }
            if let time = times["timeFilter"] {
                let span = try checked(time, ["startTime", "stopTime"])
                parts.append(try label(span["startTime"]) + "–" + label(span["stopTime"]))
            }
            rows.append(("Zeitplan", parts.joined(separator: " ")))
        }
        if let description = p["description"] { rows.append(("Beschreibung", try label(description))) }
        return rows
    }

    private func firewallRows(_ object: Object) throws -> [(String, String)] {
        if ordering {
            let order = try checked(object, ["orderedFirewallPolicyIds"])["orderedFirewallPolicyIds"] as? Object
            return try [("beforeSystemDefined", "Vor Systemregeln"), ("afterSystemDefined", "Nach Systemregeln")].map { key, title in
                guard let ids = order?[key] as? [String] else { throw unsupported }
                let names = try ids.enumerated().map { index, id in
                    try "\(index + 1). " + named(id, in: "getFirewallPolicies")
                }
                return (title, names.isEmpty ? "Keine" : names.joined(separator: ", "))
            }
        }
        if zone {
            let z = try checked(object, ["id", "name", "networkIds", "metadata", "default", "index"])
            guard let ids = z["networkIds"] as? [String] else { throw unsupported }
            return try [("Zone", label(z["name"])), ("Netze", ids.isEmpty ? "Keine" :
                ids.map { try named($0, in: "getNetworksOverviewPage") }.joined(separator: ", "))]
        }
        return try policy(object)
    }

    func firewallSummary() throws -> String {
        var lines: [String] = []
        if ordering {
            for (key, title) in [("sourceFirewallZoneId", "Von"), ("destinationFirewallZoneId", "Nach")] {
                lines.append(try title + "\t" + named(uuid(request.parameters[key]), in: "getFirewallZones"))
            }
        } else if let id = request.parameters[resourceKey] { lines.append("ID\t" + id) }
        let before = try previous.map(firewallRows) ?? []
        var after = before
        if var body = request.body {
            if request.method == "PATCH" {
                _ = try checked(body, ["loggingEnabled", "reportFlowEnabled"])
                body = (previous ?? [:]).merging(body) { _, value in value }
            }
            after = try firewallRows(body)
        }
        for (title, value) in after {
            let old = before.first { $0.0 == title }?.1
            if ordering, let old, old != value {
                lines.append(title + " · bisher\t" + old)
                lines.append(title + " · neu\t" + value)
                continue
            }
            let change = !before.isEmpty && old != value ? (old ?? "–") + " → " : ""
            lines.append(title + "\t" + change + value)
        }
        for (title, value) in before where !after.contains(where: { $0.0 == title }) {
            lines.append(title + "\t" + value + " → entfällt")
        }
        if let clients = expected["ruleClients"] as? [Object], !clients.isEmpty {
            lines.append("Gerätenamen zeigen die aktuelle Zuordnung. Die Regel gilt für die IP-Adresse.")
        }
        if request.method == "DELETE" { lines.append("Löschen ist dauerhaft. ID und Position können sich beim Neuanlegen ändern.") }
        lines.append("Die Reihenfolge der Regeln kann das Ergebnis beeinflussen. Angaben aus dem Plan werden vor dem Schreiben geprüft.")
        return lines.joined(separator: "\n")
    }
}
