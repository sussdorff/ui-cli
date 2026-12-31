import Foundation
import LocalAuthentication
import Security
import Testing
@testable import UniFiApproval

private let site = "00000000-0000-4000-8000-000000000001"
private let resource = "00000000-0000-4000-8000-000000000002"
private let second = "00000000-0000-4000-8000-000000000003"
private let controller = "https://gateway.test"
private let timestamp = 1_800_000_000
private var now: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }

private func target() throws -> Target {
    try Target(controller: controller, site: site)
}

private let closedLid = Credential.Capabilities(secureEnclave: true, ownerAuthentication: true,
                                              ownerStatus: 0, touchID: false, biometryStatus: -4)

@Test func passwordApprovalDoesNotRequireABiometricSensor() throws {
    #expect(Credential.policy == .deviceOwnerAuthentication)
    let expected = try #require(SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                              [.privateKeyUsage, .userPresence], nil))
    #expect(try CFEqual(Credential.keyAccess(), expected))
    let status = UniFiApproval.status(closedLid, record: nil)
    #expect(status["approvalReady"] as? Bool == true)
    #expect(status["ownerAuthentication"] as? Bool == true)
    #expect(status["touchID"] as? Bool == false)
    #expect(status["enrolled"] as? Bool == false)
    #expect(status["enrollmentInput"] as? String == "key-stdin")
    #expect(status["approvalHint"] == nil)
    for (enclave, owner) in [(true, false), (false, true)] {
        let state = Credential.Capabilities(secureEnclave: enclave, ownerAuthentication: owner,
                                            ownerStatus: 0, touchID: true, biometryStatus: 0)
        #expect(!state.ready)
    }
}

@Test func oldEnvelopesRequireExplicitReenrollment() throws {
    let record: Object = [
        "target": ["controller": controller, "siteId": site],
        "privateKeyRepresentation": "", "encapsulatedKey": "", "ciphertext": ""
    ]
    let old = try JSONDecoder().decode(Credential.self, from: encoded(record))
    let status = UniFiApproval.status(closedLid, record: old)
    #expect(status["reenrollmentRequired"] as? Bool == true)
    #expect(status["enrolled"] as? Bool == false)
    #expect(throws: Failure.self) { try old.open(context: LAContext()) }
    let new = record.merging(["protection": Credential.policyName]) { _, value in value }
    let replacement = try JSONDecoder().decode(Credential.self, from: encoded(new))
    #expect(!replacement.needsReenrollment)
}

@Test func approvalTestRefusesCredentialsAndArbitraryTargets() async {
    await #expect(throws: Failure.self) {
        try await UniFiApproval.handle("test-approval", ["controller": controller], "test")
    }
}

@Test func enrollmentConsumesOnlyOneBoundedKeyWithoutEchoingIt() throws {
    func read(_ bytes: Data) throws -> String {
        let stream = Pipe()
        try stream.fileHandleForWriting.write(contentsOf: bytes)
        try stream.fileHandleForWriting.close()
        return try Credential.readKey(stream.fileHandleForReading)
    }
    for end in ["", "\n", "\r\n"] {
        #expect(try read(Data(("test-only" + end).utf8)) == "test-only")
    }
    for data in [Data(), Data([0xff]), Data("private sample".utf8), Data("private\nextra".utf8),
                 Data("private\n\n".utf8), Data(repeating: 65, count: 4097)] {
        do {
            _ = try read(data)
            Issue.record("Invalid enrollment input accepted")
        } catch let error as Failure {
            #expect(!error.description.contains("private"))
        }
    }
}

private final class Fake: Sending {
    var replies: [Reply]
    var requests: [Request] = []

    init(_ values: [Any]) {
        replies = values.map { $0 as? Reply ?? Reply(status: 200, value: $0) }
    }

    func send(_ request: Request) async throws -> Reply {
        requests.append(request)
        guard !replies.isEmpty else { throw Failure("No reply") }
        return replies.removeFirst()
    }

    var writes: [Request] { requests.filter { $0.method != "GET" } }
}

private func page(_ values: [Object]) -> Object {
    ["data": values, "offset": 0, "totalCount": values.count, "count": values.count]
}

private let rule: Object = ["id": resource, "name": "Office", "loggingEnabled": false]

private func patch() -> Object {
    ["controller": controller, "siteId": site, "version": apiVersion, "createdAt": timestamp,
     "operation": "patchFirewallPolicy", "parameters": ["firewallPolicyId": resource],
     "body": ["loggingEnabled": true],
     "expected": ["getFirewallPolicies": [rule], "getFirewallZones": [Object]()]]
}

@Test func compiledRoutesSeparateReadsAndChanges() throws {
    let console = try target()
    for (name, route) in routes where route.method != "GET" {
        #expect(throws: Failure.self) { try Request(name, [:], console) }
    }
    #expect(throws: Failure.self) { try Request("getInfo", [:], console, write: true) }
    #expect(throws: Failure.self) { try Request("getSiteOverviewPage", ["siteId": second], console) }
    #expect(throws: Failure.self) { try Request("getFirewallPolicy", ["firewallPolicyId": "bad"], console) }
    #expect(throws: Failure.self) { try Request("getFirewallPolicyOrdering", [:], console) }
    let read = try Request("getFirewallPolicyOrdering",
                           ["sourceFirewallZoneId": second, "destinationFirewallZoneId": resource], console)
    #expect(read.url.path == "/proxy/network/integration/v1/sites/\(site)/firewall/policies/ordering")
    #expect(read.url.query == "sourceFirewallZoneId=\(second)&destinationFirewallZoneId=\(resource)")
}

@Test func plansBindTargetTimeStateAndMethod() throws {
    let console = try target()
    for (field, value) in [
        ("controller", "https://other.test" as Any), ("siteId", second), ("version", "old"),
        ("operation", "getInfo"), ("method", "DELETE"), ("createdAt", timestamp - 600),
        ("createdAt", timestamp + 1), ("expected", Object()), ("body", NSNull())
    ] {
        var input = patch()
        input[field] = value
        #expect(throws: Failure.self) { try Plan(input: input, target: console, now: now) }
    }
}

@Test func oneMutationThenReadBack() async throws {
    let change = try Plan(input: patch(), target: target(), now: now)
    let fresh: Object = ["id": resource, "name": "Office", "loggingEnabled": true]
    let client = Fake([page([rule]), page([]), fresh, fresh])
    let receipt = try await change.execute(client, now: { now })
    #expect(client.requests.map(\.method) == ["GET", "GET", "PATCH", "GET"])
    #expect(client.writes.first?.wireBody == Data(#"{"loggingEnabled":true}"#.utf8))
    #expect(receipt["status"] as? String == "verified")
    #expect((receipt["after"] as? Object)?["id"] as? String == resource)
    #expect(try change.reviewText().contains("loggingEnabled"))
}

private let zones = [["id": resource, "name": "Office"], ["id": second, "name": "DMZ"]]
private let printer: Object = ["id": second, "ipAddress": "192.0.2.10", "name": "Printer"]
private let printRule: Object = [
    "name": "Print", "enabled": true, "loggingEnabled": false,
    "action": ["type": "ALLOW", "allowReturnTraffic": true] as Object,
    "source": ["zoneId": resource],
    "destination": ["zoneId": second, "trafficFilter": [
        "type": "IP_ADDRESS",
        "ipAddressFilter": ["type": "IP_ADDRESSES", "matchOpposite": false,
                            "items": [["type": "IP_ADDRESS", "value": "192.0.2.10"]]] as Object,
        "portFilter": ["type": "PORTS", "matchOpposite": true, "items": [
            ["type": "PORT_NUMBER", "value": 631] as Object,
            ["type": "PORT_NUMBER_RANGE", "start": 9000, "stop": 9005] as Object]] as Object
    ] as Object] as Object,
    "ipProtocolScope": ["ipVersion": "IPV4", "protocolFilter": [
        "type": "NAMED_PROTOCOL", "protocol": ["name": "tcp"], "matchOpposite": false
    ] as Object] as Object
]

private func create(_ body: Object = printRule) throws -> Plan {
    var input = patch()
    input["operation"] = "createFirewallPolicy"
    input["parameters"] = [String: String]()
    input["body"] = body
    input["expected"] = ["getFirewallPolicies": [Object](), "getFirewallZones": zones,
                         "ruleClients": [printer]] as Object
    return try Plan(input: input, target: target(), now: now)
}

@Test func nativeReviewNamesBothSidesOfAZonePolicy() throws {
    let plan = try create()
    let text = try safeDisplay(plan.firewallSummary())
    for phrase in ["Von\tGanze Zone \"Office\"", "Nach\t192.0.2.10 · \"Printer\" · \"DMZ\"",
                   "Zielport\tALLES AUSSER 631, 9000–9005", "TCP · IPv4", "Erlauben", "Antwortverkehr\tJa"] {
        #expect(text.contains(phrase))
    }
    #expect(!text.contains("trafficFilter"))
    #expect(try plan.reviewText().contains(plan.request.display))
}

@Test func namesAreUntrustedAndClientDriftBlocksWrite() async throws {
    var body = printRule
    body["name"] = "Hi\nAktion\t\u{202e}Fake"
    let plan = try create(body)
    let text = try plan.firewallSummary()
    #expect(!text.contains("\nAktion\t") && !text.contains("\u{202e}"))
    let fake = Fake([page([]), page(zones), page([])])
    await #expect(throws: Failure.self) { try await plan.execute(fake, now: { now }) }
    #expect(fake.requests.map(\.operation) == ["getFirewallPolicies", "getFirewallZones", "getConnectedClientOverviewPage"])
    #expect(fake.writes.isEmpty)
}

@Test func cannotApproveUnknownOrAmbiguousFilters() throws {
    for (field, value) in [
        ("source", ["zoneId": resource, "trafficFilter": ["type": "NEW"]] as Object),
        ("action", ["type": "BLOCK", "future": true] as Object),
        ("ipProtocolScope", ["ipVersion": "IPV4", "except": true] as Object)
    ] {
        var body = printRule
        body[field] = value
        #expect(throws: Failure.self) { try create(body).firewallSummary() }
    }
}

@Test func updateAndDeleteDescribeTheActualRule() throws {
    var input = patch()
    var old = printRule
    old["id"] = resource
    old["action"] = ["type": "BLOCK"]
    input["expected"] = ["getFirewallPolicies": [old], "getFirewallZones": zones] as Object
    func summary() throws -> String { try Plan(input: input, target: target(), now: now).firewallSummary() }
    #expect(try summary().contains("Protokollieren\tNein → Ja"))
    input["operation"] = "updateFirewallPolicy"
    var updated = printRule
    updated["action"] = ["type": "REJECT"]
    input["body"] = updated
    #expect(try summary().contains("Blockieren · aktiv → Aktiv ablehnen · aktiv"))
    input["operation"] = "deleteFirewallPolicy"
    input["body"] = NSNull()
    #expect(try summary().contains("Blockieren · aktiv"))
    #expect(try summary().contains("Löschen ist dauerhaft"))
}

@Test func readWindowHasAnAbsoluteDeadline() throws {
    let start = ContinuousClock.now
    let window = ReadWindow(start: start)
    #expect(window.remaining(at: start) == 600)
    try window.check(at: start + .seconds(599))
    #expect(window.remaining(at: start + .milliseconds(599999)) == 1)
    #expect(throws: Failure.self) { try window.check(at: start + .seconds(600)) }
    #expect(window.remaining(at: start + .seconds(601)) == 0)
}

@Test func sessionOnlyAcceptsReadsAndDescribesScope() throws {
    let input: Object = ["version": apiVersion, "controller": controller, "siteId": site, "requests": [
        ["operation": "getNetworksOverviewPage", "parameters": ["filter": "name.eq(Office)"],
         "all": true, "details": true] as Object
    ]]
    let read = try ReadIntent("read", input, target: target())
    #expect(read.summary.contains("alle Seiten mit Einzelkonfigurationen"))
    #expect(read.summary.contains("filter\tname.eq(Office)"))
    let lease = try ReadIntent("leases", ["version": apiVersion, "vlan": 30], target: target())
    #expect(lease.summary.contains("VLAN 30"))
    for action in ["apply", "apply-reviewed", "enroll", "test-approval"] {
        #expect(throws: Failure.self) { try ReadIntent(action, input, target: target()) }
    }
    var write = input
    write["requests"] = [["operation": "deleteFirewallPolicy", "parameters": ["firewallPolicyId": resource],
                          "all": false, "details": false] as Object]
    #expect(throws: Failure.self) { try ReadIntent("read", write, target: target()) }
    for (name, route) in routes where route.method == "GET" {
        #expect(!Read(name).summary.hasPrefix(name))
    }
}

@Test func driftExpiryOrMissingPageBlocksWrite() async throws {
    let change = try Plan(input: patch(), target: target(), now: now)
    for client in [Fake([page([])]), Fake([page([rule]), page([])]),
                   Fake([["data": [], "offset": 0, "count": 0, "totalCount": 1]])] {
        var clock = now
        do {
            _ = try await change.execute(client) {
                defer { clock = clock.addingTimeInterval(600) }
                return clock
            }
            Issue.record("Expected plan refusal")
        } catch is Failure {
            #expect(client.writes.isEmpty)
        }
    }
}

@Test func neverRetriesAmbiguousWritesOrClaimsVerificationOnMismatch() async throws {
    let change = try Plan(input: patch(), target: target(), now: now)
    let mismatch = Fake([page([rule]), page([]), rule, rule])
    let receipt = try await change.execute(mismatch, now: { now })
    #expect(receipt["status"] as? String == "unverified")
    #expect(mismatch.writes.count == 1)
    for client in [Fake([page([rule]), page([])]),
                   Fake([page([rule]), page([]), Reply(status: 307, value: NSNull())])] {
        let uncertain = try await change.execute(client, now: { now })
        #expect(uncertain["status"] as? String == "unknown")
        #expect(client.requests.count == 3)
        #expect(client.writes.count == 1)
    }
}

private func network(_ start: Int) -> Object {
    ["vlanId": 60, "ipv4Configuration": ["dhcpConfiguration": [
        "mode": "SERVER", "ipAddressRange": ["start": "192.168.60.\(start)", "stop": "192.168.60.254"]
    ] as Object]]
}

private func leaseFixture(_ response: Any) -> Fake {
    let details: Object = [
        "id": resource, "vlanId": 60, "enabled": true,
        "ipv4Configuration": [
            "hostIpAddress": "10.8.2.1", "prefixLength": 23, "dhcpConfiguration": [
                "mode": "SERVER", "ipAddressRange": ["start": "10.8.2.6", "stop": "10.8.3.254"]
            ] as Object
        ] as Object
    ]
    return Fake([
        page([["id": second, "internalReference": "other"], ["id": site, "internalReference": "abc_123"]]),
        page([["id": resource, "vlanId": 60]]), details, response,
        page([["ipAddress": "10.8.2.21"], ["ipAddress": "10.8.3.44"], ["ipAddress": "10.8.4.1"]])
    ])
}

@Test func leaseCheckBindsSiteAndSubnetAndIncludesDisconnectedLeases() async throws {
    let rows: [Object] = [
        ["ip": "10.8.2.21", "use_fixedip": true, "hostname": "private", "lease_expiration_time": timestamp],
        ["ip": "10.8.3.11", "is_static": "false"], ["ip": "10.8.2.3"], ["ip": "10.8.4.1"]
    ]
    let check = try LeaseCheck(["version": apiVersion, "vlan": 60])
    for data in [rows as Any, page(rows), ["dhcp_lease_info": rows]] {
        let client = leaseFixture(data)
        let result = try await check.fetch(client, target())
        let leases = try #require(result["leases"] as? [Object])
        #expect(leases.compactMap { $0["assignment"] as? String } == ["reserved", "dynamic", "unknown"])
        #expect(leases.compactMap { $0["inPool"] as? Bool } == [true, true, false])
        #expect(result["connectedWithoutLease"] as? [String] == ["10.8.3.44"])
        #expect(leases.first?["hostname"] == nil)
        #expect(leases.first?["expiresAt"] as? Int == timestamp)
        #expect(client.requests[3].url.absoluteString == controller + "/proxy/network/v2/api/site/abc_123/active-leases")
        #expect(client.requests.count == 5 && client.writes.isEmpty)
    }
}

@Test func leaseCheckRejectsOtherRoutesAndUncertainResults() async throws {
    let console = try target()
    for reference in ["", "..", "default/../other", "other?site=default", "x%2Fy", "abc\n"] {
        #expect(throws: Failure.self) { try Request(activeLeasesFor: reference, target: console) }
    }
    #expect(throws: Failure.self) { try Request("activeLeases", [:], console) }
    #expect(throws: Failure.self) { try Request("activeLeases", [:], console, write: true) }
    for bad: Object in [["version": apiVersion, "vlan": true], ["version": apiVersion, "vlan": 0],
                        ["version": apiVersion, "vlan": 60, "site": "other"]] {
        #expect(throws: Failure.self) { try LeaseCheck(bad) }
    }
    let check = try LeaseCheck(["version": apiVersion, "vlan": 60])
    let failures: [Any] = [Reply(status: 403, value: []), ["data": [], "totalCount": 1] as Object,
                           ["dhcp_lease_info": [], "data": [["ip": "10.8.2.21"]]] as Object,
                           [["ip": "invalid"]], ["error": "failed"]]
    for response in failures {
        let client = leaseFixture(response)
        await #expect(throws: Failure.self) { try await check.fetch(client, console) }
        #expect(client.requests.count == 4 && client.writes.isEmpty)
    }
}

@Test func dhcpRechecksConnectedDevicesAndVerifiesAppliedRange() async throws {
    let before = network(6).merging(["id": resource]) { a, _ in a }
    let after = network(100).merging(["id": resource]) { a, _ in a }
    let client: Object = ["id": second, "ipAddress": "192.168.60.21", "name": "Server"]
    let input: Object = [
        "controller": controller, "siteId": site, "version": apiVersion, "createdAt": timestamp,
        "operation": "updateNetwork", "parameters": ["networkId": resource], "body": network(100),
        "expected": ["getNetworkDetails": before, "affectedClients": [client]] as Object
    ]
    let change = try Plan(input: input, target: target(), now: now)
    #expect(try change.reviewText().contains("192.168.60.21"))
    let stale = Fake([before, page([])])
    await #expect(throws: Failure.self) { try await change.execute(stale, now: { now }) }
    #expect(stale.writes.isEmpty)
    let verified = Fake([before, page([client]), after, after])
    let result = try await change.execute(verified, now: { now })
    #expect(result["status"] as? String == "verified")
    #expect(verified.writes.count == 1)
}

@Test func sensitiveValuesNeverReachAgentOutput() throws {
    let payload: Object = ["passphrase": "private", "items": [["personalWifiPassword": "private"]],
                           "value": "test-key"]
    let output = try encoded(redact(payload, key: "test-key"))
    let text = String(decoding: output, as: UTF8.self)
    #expect(!text.contains("private") && !text.contains("test-key"))
    let codes = ["code": "DE"]
    let country = redact(codes, key: "test-key", operation: "getCountries") as? Object
    let voucher = redact(codes, key: "test-key", operation: "getVoucher") as? Object
    #expect(country?["code"] as? String == "DE")
    #expect(voucher?["code"] as? String == "[redacted]")
}

@Test func redactedValuesCannotBecomeLiteralCredentials() throws {
    let console = try target()
    let parameters = ["wifiBroadcastId": resource]
    let original = ["securityConfiguration": ["passphrase": "test-password"]]
    let masked = try #require(redact(original, key: "test-key") as? Object)
    for replacement in [masked, ["securityConfiguration": ["presharedKeys": [masked]]]] {
        #expect(throws: Failure.self) {
            try Request("updateWifiBroadcast", parameters, console, body: replacement, write: true)
        }
    }
    _ = try Request("updateWifiBroadcast", parameters, console, body: original, write: true)
}

@Test func removingDnsMustBeConfirmedAndCannotOmitRangeReview() async throws {
    let console = try target()
    let config = ["mode": "SERVER", "ipAddressRange": ["start": "192.168.60.6", "stop": "192.168.60.254"],
                  "dnsServerIpAddressesOverride": ["192.168.60.3"]] as Object
    let before: Object = ["id": resource, "vlanId": 60, "ipv4Configuration": ["dhcpConfiguration": config]]
    var input: Object = [
        "controller": controller, "siteId": site, "version": apiVersion, "createdAt": timestamp,
        "operation": "updateNetwork", "parameters": ["networkId": resource], "body": network(6),
        "expected": ["getNetworkDetails": before]
    ]
    let change = try Plan(input: input, target: console, now: now)
    let ignored = Fake([before, before, before])
    let result = try await change.execute(ignored, now: { now })
    #expect(result["status"] as? String == "unverified")
    input["body"] = network(100)
    #expect(throws: Failure.self) { try Plan(input: input, target: console, now: now) }
}

@Test func reorderShowsBothSidesOfSystemRulesAndZonePair() throws {
    var input = patch()
    input["operation"] = "updateFirewallPolicyOrdering"
    input["parameters"] = ["sourceFirewallZoneId": resource, "destinationFirewallZoneId": second]
    input["expected"] = [
        "getFirewallPolicies": [rule, ["id": second, "name": "Print"]], "getFirewallZones": zones,
        "getFirewallPolicyOrdering": ["orderedFirewallPolicyIds":
            ["beforeSystemDefined": [resource, second], "afterSystemDefined": [String]()]]
    ] as Object
    input["body"] = ["orderedFirewallPolicyIds":
        ["beforeSystemDefined": [second, resource], "afterSystemDefined": [String]()]]
    let text = try Plan(input: input, target: target(), now: now).firewallSummary()
    #expect(text.contains("Von\t\"Office\"") && text.contains("Nach\t\"DMZ\""))
    #expect(text.contains("Vor Systemregeln · bisher\t1. \"Office\" (\(resource)), 2. \"Print\""))
    #expect(text.contains("Vor Systemregeln · neu\t1. \"Print\" (\(second)), 2. \"Office\""))
    #expect(text.contains("Nach Systemregeln\tKeine"))
}

@Test func networkSelectorRequiresOneNameAndShowsTheAdditionalMAC() throws {
    var input = patch()
    var old = printRule
    old["id"] = resource
    old["source"] = ["zoneId": resource, "trafficFilter": [
        "type": "NETWORK", "macAddressFilter": "02:00:00:00:00:01",
        "networkFilter": ["matchOpposite": false, "networkIds": [site]] as Object
    ] as Object] as Object
    let network: Object = ["id": site, "name": "Studio", "vlanId": 20]
    func summary(_ networks: [Object]) throws -> String {
        input["expected"] = ["getFirewallPolicies": [old], "getFirewallZones": zones,
                             "getNetworksOverviewPage": networks] as Object
        return try Plan(input: input, target: target(), now: now).firewallSummary()
    }
    #expect(throws: Failure.self) { try summary([]) }
    #expect(throws: Failure.self) { try summary([network, network]) }
    #expect(try summary([network]).contains("Netze \"Studio\" · VLAN 20 (\(site)) UND MAC \"02:00:00:00:00:01\""))
}
