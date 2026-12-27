import Foundation

struct LeaseCheck {
    let vlan: Int

    init(_ input: Object) throws {
        guard input.count == 2, input["version"] as? String == apiVersion,
              let raw = input["vlan"] as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
              let value = raw as? Int, (1...4009).contains(value)
        else { throw Failure("Expected an API version and VLAN ID for DHCP leases.") }
        vlan = value
    }

    func fetch(_ client: Sending, _ target: Target) async throws -> Object {
        let sites = try await Read("getSiteOverviewPage", all: true).fetch(client, target)
        let enrolled = (sites as? [Object])?.filter {
            ($0["id"] as? String)?.lowercased() == target.siteId
        }
        guard enrolled?.count == 1, let reference = enrolled?.first?["internalReference"] as? String
        else { throw Failure("Could not identify the enrolled site's internal reference.") }
        let request = try Request(activeLeasesFor: reference, target: target)
        let networks = try await Read("getNetworksOverviewPage", all: true).fetch(client, target)
        let matches = (networks as? [Object])?.filter { $0["vlanId"] as? Int == vlan }
        guard matches?.count == 1, let id = matches?.first?["id"] as? String else {
            throw Failure("Expected exactly one network matching this VLAN.")
        }
        let details = try await Read("getNetworkDetails", ["networkId": id]).fetch(client, target)
        guard let network = details as? Object, network["id"] as? String == id,
              network["vlanId"] as? Int == vlan, network["enabled"] as? Bool == true,
              let config = network["ipv4Configuration"] as? Object,
              let host = ipNumber(config["hostIpAddress"] as? String ?? ""),
              let prefix = config["prefixLength"] as? Int, (1...30).contains(prefix),
              let dhcp = config["dhcpConfiguration"] as? Object,
              let limits = dhcp["ipAddressRange"] as? [String: String],
              let range = try pool(network)
        else { throw Failure("Expected an enabled IPv4 DHCP server on the requested VLAN.") }
        let mask = UInt32.max << (32 - prefix)
        let subnet = (host & mask)...(host | ~mask)
        guard subnet.contains(range.lowerBound), subnet.contains(range.upperBound) else {
            throw Failure("DHCP pool does not match the VLAN subnet.")
        }

        let reply = try await client.send(request)
        guard reply.status == 200 else {
            throw Failure("Internal active-leases returned HTTP \(reply.status). DHCP leases unknown.")
        }
        let rows = try Self.rows(reply.value)
        var addresses = Set<UInt32>()
        var leases: [Object] = []
        for row in rows {
            guard let ip = row["ip"] as? String, let address = ipNumber(ip) else {
                throw Failure("Unrecognized IPv4 lease entry. DHCP leases unknown.")
            }
            guard subnet.contains(address) else { continue }
            addresses.insert(address)
            let flag = row["use_fixedip"] ?? row["is_static"]
            let reserved = flag as? Bool ?? (flag as? String).flatMap(Bool.init)
            let assignment = reserved.map { $0 ? "reserved" : "dynamic" } ?? "unknown"
            var lease: Object = ["ipAddress": ip, "assignment": assignment, "inPool": range.contains(address)]
            if let expiry = row["lease_expiration_time"] as? NSNumber, expiry.doubleValue > 0 {
                lease["expiresAt"] = expiry
            }
            leases.append(lease)
        }
        let clients = try await Read("getConnectedClientOverviewPage", all: true).fetch(client, target)
        guard let clients = clients as? [Object] else { throw Failure("Invalid connected clients.") }
        let unmatched = clients.compactMap { client -> String? in
            guard let ip = client["ipAddress"] as? String, let addr = ipNumber(ip),
                  subnet.contains(addr), !addresses.contains(addr) else { return nil }
            return ip
        }
        return [
            "vlan": vlan, "source": "active-leases", "leases": leases,
            "pool": limits.filter { $0.key == "start" || $0.key == "stop" },
            "connectedWithoutLease": unmatched,
            "warning": "No matching lease does not prove a static address. " +
                "The internal API may omit reservations or offline devices."
        ]
    }

    private static func rows(_ value: Any) throws -> [Object] {
        if let rows = value as? [Object] { return rows }
        guard let page = value as? Object,
              (page["dhcp_lease_info"] != nil) != (page["data"] != nil),
              let rows = (page["dhcp_lease_info"] ?? page["data"]) as? [Object],
              page["meta"] == nil || (page["meta"] as? Object)?["rc"] as? String == "ok",
              page["totalCount"] == nil || page["totalCount"] as? Int == rows.count,
              page["totalElements"] == nil || page["totalElements"] as? Int == rows.count,
              page["total"] == nil || page["total"] as? Int == rows.count,
              page["count"] == nil || page["count"] as? Int == rows.count,
              page["offset"] == nil || page["offset"] as? Int == 0,
              page["hasMore"] == nil || page["hasMore"] as? Bool == false
        else { throw Failure("Invalid or incomplete active-leases response. DHCP leases unknown.") }
        return rows
    }
}

private func ipNumber(_ text: String) -> UInt32? {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var number: UInt32 = 0
    for part in parts {
        guard let octet = UInt8(part), String(octet) == part else { return nil }
        number = (number << 8) | UInt32(octet)
    }
    return number
}

private func pool(_ network: Object?) throws -> ClosedRange<UInt32>? {
    guard let config = network?["ipv4Configuration"] as? Object,
          let dhcp = config["dhcpConfiguration"] as? Object, dhcp["mode"] as? String == "SERVER"
    else { return nil }
    guard let range = dhcp["ipAddressRange"] as? [String: String],
          let first = ipNumber(range["start"] ?? ""), let last = ipNumber(range["stop"] ?? ""),
          first <= last else { throw Failure("Invalid DHCP address range.") }
    return first...last
}

extension Plan {
    func dhcpChanged() throws -> Bool {
        guard networkUpdate else { return false }
        return try pool(previous) != pool(request.body)
    }

    func affectedClients(_ clients: [Object]) throws -> [Object] {
        let before = try pool(previous), after = try pool(request.body)
        var impacted: [Object] = []
        for client in clients {
            guard let ip = client["ipAddress"] as? String, let number = ipNumber(ip),
                  (before?.contains(number) ?? false) != (after?.contains(number) ?? false) else {
                continue
            }
            guard let id = client["id"] as? String, let name = client["name"] as? String else {
                throw Failure("Invalid connected client.")
            }
            impacted.append(["id": id, "name": name, "ipAddress": ip])
        }
        return impacted.sorted { ($0["id"] as? String ?? "") < ($1["id"] as? String ?? "") }
    }
}
