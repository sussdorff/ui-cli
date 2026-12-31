import Foundation

private let orderOperation = "updateFirewallPolicyOrdering"

private func same(_ left: Any, _ right: Any) throws -> Bool {
    try encoded(left) == encoded(right)
}

private func contains(_ observed: Any, _ desired: Any, replacing previous: Any? = nil) throws -> Bool {
    if let values = desired as? Object {
        guard let actual = observed as? Object else { return false }
        let prior = previous as? Object ?? [:]
        // A PUT can clear an optional setting by omitting it (for example DHCP DNS).
        for field in prior.keys where values[field] == nil &&
            !["id", "metadata", "default", "index"].contains(field) {
            if let retained = actual[field], !(retained is NSNull) { return false }
        }
        for (field, wanted) in values {
            guard let found = actual[field], try contains(found, wanted, replacing: prior[field])
            else { return false }
        }
        return true
    }
    return try same(observed, desired)
}

private func orderIDs(_ value: Any?) throws -> [String] {
    guard let order = (value as? Object)?["orderedFirewallPolicyIds"] as? [String: [String]],
          let before = order["beforeSystemDefined"], let after = order["afterSystemDefined"],
          order.count == 2, !before.isEmpty || !after.isEmpty else {
        throw Failure("Expected both parts of the zone-pair policy order.")
    }
    let ids = try (before + after).map { try uuid($0) }
    guard Set(ids).count == ids.count else { throw Failure("Duplicate policy in order.") }
    return ids.sorted()
}

extension Plan {
    var firewall: Bool { request.operation.contains("Firewall") }
    var networkUpdate: Bool { request.operation == "updateNetwork" }
    var ordering: Bool { request.operation == orderOperation }
    var zone: Bool { request.operation.hasSuffix("FirewallZone") }
    var resourceKey: String { zone ? "firewallZoneId" : "firewallPolicyId" }
    var resourceList: String { zone ? "getFirewallZones" : "getFirewallPolicies" }

    // Derive the preconditions from the compiled route. Callers cannot opt out by omitting them.
    var checks: [Read] {
        if firewall {
            var reads = [Read("getFirewallPolicies", all: true), Read("getFirewallZones", all: true)]
            if ordering { reads.append(Read("getFirewallPolicyOrdering", request.parameters)) }
            if expected["getNetworksOverviewPage"] != nil {
                reads.append(Read("getNetworksOverviewPage", all: true, details: true))
            }
            return reads
        }
        if ["PUT", "DELETE", "PATCH"].contains(request.method),
           let (name, route) = routes.first(where: { _, candidate in
               candidate.method == "GET" && candidate.path == routes[request.operation]?.path &&
                   !candidate.query.contains("offset")
           }) {
            let args = request.parameters.filter { route.path.contains("{\($0.key)}") }
            return [Read(name, args)]
        }
        return []
    }

    var previous: Object? {
        if ordering { return expected["getFirewallPolicyOrdering"] as? Object }
        if firewall {
            guard let id = request.parameters[resourceKey],
                  let resources = expected[resourceList] as? [Object] else { return nil }
            return resources.first { $0["id"] as? String == id }
        }
        guard let name = checks.first?.operation else { return nil }
        return expected[name] as? Object
    }

    func validateExpectations() throws {
        var names = Set(checks.map(\.operation))
        if try dhcpChanged() { names.insert("affectedClients") }
        if request.operation == "createFirewallPolicy", expected["ruleClients"] != nil {
            names.insert("ruleClients")
        }
        guard names == Set(expected.keys) else { throw Failure("Missing or unexpected preconditions.") }
        if firewall {
            guard expected["getFirewallPolicies"] is [Object], expected["getFirewallZones"] is [Object]
            else { throw Failure("Missing firewall snapshot.") }
            if ordering {
                guard try orderIDs(previous) == orderIDs(request.body) else {
                    throw Failure("The zone pair must retain every user policy exactly once.")
                }
            } else if request.method != "POST" && previous == nil {
                throw Failure("No matching firewall object in the snapshot.")
            }
        }
        if networkUpdate, previous?["id"] as? String != request.parameters["networkId"] {
            throw Failure("Network ID does not match the previous configuration.")
        }
    }

    func compareLiveState(_ client: Sending) async throws {
        for read in checks {
            let live = try await read.fetch(client, target)
            guard let snapshot = expected[read.operation], try same(live, snapshot) else {
                throw Failure("State changed since planning (\(read.operation)). No write sent.")
            }
        }
        if let clients = expected["ruleClients"] {
            let live = try await Read("getConnectedClientOverviewPage", all: true).fetch(client, target)
            let hosts = ["source", "destination"].compactMap { key -> String? in
                guard let side = request.body?[key] as? Object,
                      let traffic = side["trafficFilter"] as? Object,
                      let filter = traffic["ipAddressFilter"] as? Object,
                      let items = filter["items"] as? [Object], items.count == 1 else { return nil }
                return items[0]["value"] as? String
            }
            guard let rows = live as? [Object] else { throw Failure("Cannot verify client names.") }
            let relevant = rows.filter { hosts.contains($0["ipAddress"] as? String ?? "") }
                .map { $0.filter { ["id", "name", "ipAddress"].contains($0.key) } }
            guard try same(relevant, clients) else { throw Failure("Device identity changed. Review again.") }
        }
        if try dhcpChanged() {
            let live = try await Read("getConnectedClientOverviewPage", all: true).fetch(client, target)
            guard let clients = live as? [Object], let reviewed = expected["affectedClients"],
                  try same(affectedClients(clients), reviewed) else {
                throw Failure("Affected clients changed. Review the DHCP range again.")
            }
        }
    }

    // This is the only mutation point. A write with an uncertain outcome is never retried.
    func execute(_ client: Sending, now: () -> Date = Date.init) async throws -> Object {
        try checkTime(now())
        try await compareLiveState(client)
        try checkTime(now())
        var receipt: Object = [
            "controller": target.controller, "siteId": target.siteId, "operation": request.operation,
            "parameters": request.parameters, "planFingerprint": fingerprint,
            "status": "unknown", "changedFields": request.body?.keys.sorted() ?? [],
            "previous": (firewall || networkUpdate) ? (previous as Any? ?? NSNull()) : NSNull()
        ]
        let reply: Reply
        do {
            reply = try await client.send(request)
        } catch {
            receipt["warning"] = "Write outcome unknown. Check the console before any new request."
            return receipt
        }
        receipt["httpStatus"] = reply.status
        guard (200..<300).contains(reply.status) else {
            receipt["warning"] = "Unexpected HTTP response. Check the console before retrying."
            return receipt
        }
        if !firewall && !networkUpdate {
            receipt["status"] = "acknowledged"
            receipt["response"] = reply.value
            return receipt
        }
        do {
            let observed = try await verify(client, reply)
            receipt["after"] = observed
            receipt["status"] = "verified"
        } catch {
            receipt["status"] = "unverified"
            receipt["warning"] = "Write accepted but read-back failed or differed. Check the console."
        }
        return receipt
    }

    private func verify(_ client: Sending, _ reply: Reply) async throws -> Any {
        let read: Read
        var id: String?
        if ordering {
            read = Read("getFirewallPolicyOrdering", request.parameters)
        } else if networkUpdate {
            read = Read("getNetworkDetails", request.parameters)
            id = request.parameters["networkId"]
        } else {
            let resource = try uuid(request.parameters[resourceKey] ?? (reply.value as? Object)?["id"] as? String)
            id = resource
            read = Read(zone ? "getFirewallZone" : "getFirewallPolicy", [resourceKey: resource])
        }
        let response = try await client.send(Request(read.operation, read.parameters, target))
        if request.method == "DELETE" {
            guard response.status == 404 else { throw Failure("Deletion unconfirmed.") }
            return NSNull()
        }
        guard response.status == 200, let observed = response.value as? Object,
              id == nil || observed["id"] as? String == id,
              let desired = request.body,
              try contains(observed, desired, replacing: request.method == "PUT" ? previous : nil)
        else { throw Failure("Read-back differs.") }
        return observed
    }
}
