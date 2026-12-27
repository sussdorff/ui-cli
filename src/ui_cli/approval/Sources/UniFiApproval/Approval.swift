import CryptoKit
import Foundation

@main
struct UniFiApproval {
    static func main() async {
        do {
            var bytes = Data()
            while bytes.count <= 8_388_608,
                  let chunk = try FileHandle.standardInput.read(upToCount: 65_536), !chunk.isEmpty {
                bytes.append(chunk)
            }
            let args = CommandLine.arguments
            guard args.count >= 2, args.count == (args[1] == "enroll" ? 3 : 2),
                  bytes.count <= 8_388_608,
                  let input = try JSONSerialization.jsonObject(with: bytes) as? Object
            else { throw Failure("Expected one JSON request (maximum 8 MiB).") }
            let result: Object
            if args[1] == "enroll" {
                guard let fd = Int32(args[2]), fd > STDERR_FILENO, isatty(fd) == 0 else {
                    throw Failure("Expected a redirected key descriptor.")
                }
                let secret = try Credential.readKey(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
                result = try await enroll(input, secret: secret)
            } else {
                result = try await handle(args[1], input, digest(bytes))
            }
            FileHandle.standardOutput.write(try encoded(result))
        } catch {
            let reason = (error as? Failure)?.description ??
                "Approval failed. Check macOS authentication, Keychain, TLS and controller access."
            if let data = try? encoded(["error": reason]) { FileHandle.standardOutput.write(data) }
            exit(1)
        }
    }

    static func status(_ state: Credential.Capabilities, record: Credential?) -> Object {
        var result: Object = [
            "helperVersion": apiVersion, "approvalPolicy": Credential.policyName,
            "secureEnclave": state.secureEnclave, "ownerAuthentication": state.ownerAuthentication,
            "ownerAuthenticationStatus": state.ownerStatus, "approvalReady": state.ready,
            "touchID": state.touchID, "biometryStatus": state.biometryStatus,
            "enrollmentInput": "key-stdin", "enrolled": record?.needsReenrollment == false,
            "reenrollmentRequired": record?.needsReenrollment ?? false
        ]
        if !state.ready { result["approvalHint"] = Credential.unavailable }
        if let record {
            if record.needsReenrollment { result["enrollmentHint"] = Credential.upgrade }
            result["controller"] = record.target.controller
            result["siteId"] = record.target.siteId
            result["certificatePinned"] = record.target.certificateSHA256 != nil
        }
        return result
    }

    static func handle(_ action: String, _ input: Object, _ fingerprint: String) async throws -> Object {
        if action == "test-approval" {
            // Exercise the same policy and envelope as enrollment without opening a stored
            // credential, saving anything to the Keychain or contacting a controller.
            guard input.isEmpty else { throw Failure("The approval test accepts no input.") }
            let context = try await Credential.authenticate(
                reason: "Test local UniFi approval. No controller access or settings changes."
            )
            defer { context.invalidate() }
            let target = try Target(controller: "https://approval.invalid", site: UUID().uuidString)
            _ = try Credential(target: target, secret: UUID().uuidString, context: context)
            return ["status": "verified", "approvalPolicy": Credential.policyName,
                    "secureEnclave": true, "controllerAccess": false]
        }
        let record = try Credential.load()
        switch action {
        case "status":
            return status(Credential.capabilities(), record: record)
        case "read", "apply", "leases":
            guard let record else { throw Failure("Run ui api enroll --key-stdin first.") }
            guard !record.needsReenrollment else { throw Failure(Credential.upgrade) }
            let target = record.target
            if action == "leases" {
                let check = try LeaseCheck(input)
                let context = try await Credential.authenticate(
                    reason: "Read DHCP leases, networks and connected clients for VLAN \(check.vlan) " +
                        "on \(target.controller) · site \(target.siteId)"
                )
                defer { context.invalidate() }
                let console = Console(target, key: try record.open(context: context))
                return try await check.fetch(console, target)
            }
            try target.check(input)
            if action == "read" {
                guard let entries = input["requests"] as? [Object], (1...16).contains(entries.count)
                else { throw Failure("Expected a limited batch of reads.") }
                let reads = try entries.map { try Read(input: $0, target: target) }
                let operations = reads.map(\.operation).joined(separator: ", ")
                let context = try await Credential.authenticate(reason: "Read \(target.controller): \(operations)")
                defer { context.invalidate() }
                let console = Console(target, key: try record.open(context: context))
                var values: [Any] = []
                for read in reads { values.append(try await read.fetch(console, target)) }
                return ["results": values]
            }
            let plan = try Plan(input: input, target: target, fingerprint: fingerprint)
            try await Review.approve(plan)
            try plan.checkTime()
            let context = try await Credential.authenticate(
                reason: "Approve \(plan.request.operation) on \(target.controller) · \(plan.fingerprint.prefix(12))"
            )
            defer { context.invalidate() }
            let console = Console(target, key: try record.open(context: context))
            return try await plan.execute(console)
        default:
            throw Failure("Unknown helper command.")
        }
    }

    static func enroll(_ input: Object, secret: String) async throws -> Object {
        guard Credential.capabilities().ready else {
            throw Failure(Credential.unavailable)
        }
        guard let controller = input["controller"] as? String else { throw Failure("Missing controller.") }
        let site = try (input["siteId"] as? String).map { try uuid($0) }
        let pin = (input["certificateSHA256"] as? String)?.lowercased()
        // The discovery endpoint has no site segment. Bind only the verified UUID below.
        let discovery = try Target(controller: controller, site: site ?? UUID().uuidString, pin: pin)
        let replacing = try Credential.load() != nil
        let intent = replacing ? "Replace the saved UniFi key" : "Enroll a UniFi key"
        let reason = "\(intent) for \(controller)\nSite: \(site ?? "single site")\nTLS: \(pin ?? "system trust")"
        let context = try await Credential.authenticate(reason: reason)
        defer { context.invalidate() }
        let console = Console(discovery, key: secret)
        let listed = try await Read("getSiteOverviewPage", all: true).fetch(console, discovery)
        guard let sites = listed as? [Object] else { throw Failure("Invalid site response.") }
        let id: String
        if let site {
            guard sites.contains(where: { $0["id"] as? String == site }) else {
                throw Failure("Requested site is not visible to this key.")
            }
            id = site
        } else if sites.count == 1 {
            id = try uuid(sites[0]["id"] as? String)
        } else if !sites.isEmpty {
            throw Failure("Multiple sites found. Specify the intended UUID with --site.")
        } else {
            throw Failure("The key cannot access a UniFi site.")
        }
        let target = try Target(controller: controller, site: id, pin: pin)
        let info = try await Read("getInfo").fetch(console, discovery)
        let record = try Credential(target: target, secret: secret, context: context)
        try record.save(replace: replacing)
        return ["enrolled": true, "approvalPolicy": Credential.policyName,
                "controller": controller, "siteId": id, "application": info]
    }
}
