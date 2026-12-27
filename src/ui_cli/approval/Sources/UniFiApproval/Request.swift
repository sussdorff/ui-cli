import CryptoKit
import Foundation

typealias Object = [String: Any]

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
}

func encoded(_ value: Any, pretty: Bool = false) throws -> Data {
    var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
    if pretty { options.insert(.prettyPrinted) }
    return try JSONSerialization.data(withJSONObject: value, options: options)
}

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func uuid(_ value: String?) throws -> String {
    guard let value, UUID(uuidString: value)?.uuidString.lowercased() == value.lowercased() else {
        throw Failure("Expected a UniFi UUID.")
    }
    return value.lowercased()
}

struct Target: Codable, Equatable {
    let controller: String
    let siteId: String
    let certificateSHA256: String?

    init(controller: String, site: String, pin: String? = nil) throws {
        guard let url = URLComponents(string: controller),
              url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.path.isEmpty, url.query == nil,
              url.fragment == nil, (1...65535).contains(url.port ?? 443),
              controller.range(of: #"^https://[a-z0-9.\[\]:-]+$"#, options: .regularExpression) != nil
        else { throw Failure("Enrollment requires a plain HTTPS origin.") }
        if let pin, pin.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) == nil {
            throw Failure("Expected a SHA-256 leaf certificate fingerprint in hex.")
        }
        self.controller = controller
        self.siteId = try uuid(site)
        self.certificateSHA256 = pin
    }

    var binding: Data {
        Data("ui-cli/2/owner\n\(controller)\n\(siteId)\n\(certificateSHA256 ?? "system")".utf8)
    }

    func check(_ input: Object) throws {
        guard input["version"] as? String == apiVersion,
              input["controller"] as? String == controller, input["siteId"] as? String == siteId
        else { throw Failure("API version, controller or site does not match enrollment.") }
    }
}

// The official operations are confined to the compiled integration routes.
struct Route {
    let method: String
    let path: String
    let query: [String]
    let hasBody: Bool

    init(_ method: String, _ path: String, _ query: String, _ body: Bool) {
        self.method = method
        self.path = path
        self.query = query.split(separator: " ").map(String.init)
        self.hasBody = body
    }

    func url(target: Target, parameters: [String: String]) throws -> URL {
        var rest = parameters
        var segments: [String] = []
        for component in path.split(separator: "/") {
            if component.first != "{" {
                segments.append(String(component))
                continue
            }
            let name = String(component.dropFirst().dropLast())
            if name == "siteId" {
                segments.append(target.siteId)
            } else if name == "portIdx" {
                guard let text = rest.removeValue(forKey: name),
                      let number = Int32(text), number >= 0, String(number) == text
                else { throw Failure("Invalid switch port.") }
                segments.append(text)
            } else {
                segments.append(try uuid(rest.removeValue(forKey: name)))
            }
        }
        var items: [URLQueryItem] = []
        for label in query {
            let required = label.hasSuffix("!")
            let name = required ? String(label.dropLast()) : label
            guard let value = rest.removeValue(forKey: name) else {
                if required { throw Failure("Missing required query parameter.") }
                continue
            }
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.count <= 4096, value.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw Failure("Invalid query parameter.") }
            if name.hasSuffix("Id") { _ = try uuid(value) }
            if name == "force", !["true", "false"].contains(value) {
                throw Failure("Invalid force flag.")
            }
            if name == "offset" || name == "limit" {
                guard let int = Int32(value), int >= 0, String(int) == value else {
                    throw Failure("Invalid pagination parameter.")
                }
            }
            items.append(URLQueryItem(name: name, value: value))
        }
        guard rest.isEmpty, var parts = URLComponents(string: target.controller) else {
            throw Failure("Unexpected parameters for this operation.")
        }
        parts.path = "/proxy/network/integration/" + segments.joined(separator: "/")
        if !items.isEmpty {
            parts.queryItems = items
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw Failure("Invalid request URL.") }
        return url
    }
}

struct Request {
    let operation: String
    let parameters: [String: String]
    let method: String
    let url: URL
    let body: Object?
    let wireBody: Data?

    // The sole internal API exception. Only the enrolled site's discovered reference
    // can reach this initializer. It cannot be selected by a plan or generic read.
    init(activeLeasesFor reference: String, target: Target) throws {
        guard reference.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil,
              let endpoint = URL(string: target.controller + "/proxy/network/v2/api/site/" +
                                 reference + "/active-leases") else {
            throw Failure("Invalid site reference for DHCP leases.")
        }
        operation = "activeLeases"
        parameters = [:]
        method = "GET"
        url = endpoint
        body = nil
        wireBody = nil
    }

    init(_ operation: String, _ parameters: [String: String], _ target: Target,
         body: Object? = nil, write: Bool = false) throws {
        guard let route = routes[operation], (route.method != "GET") == write,
              route.hasBody == (body != nil), body?.isEmpty != true
        else { throw Failure("Operation, mode or request body does not match the compiled API.") }
        if let body { try rejectMaskedSecrets(body) }
        self.operation = operation
        self.parameters = parameters
        method = route.method
        url = try route.url(target: target, parameters: parameters)
        self.body = body
        wireBody = try body.map { try encoded($0) }
    }

    var display: String {
        // This is the same normalized object used to build the outgoing request.
        let payload = body.flatMap { try? encoded($0, pretty: true) } ?? Data()
        return "\(operation)\n\(method) \(url.absoluteString)\n\n" + String(decoding: payload, as: UTF8.self)
    }
}

struct Plan {
    let request: Request
    let expected: Object
    let created: TimeInterval
    let target: Target
    let fingerprint: String

    init(input: Object, target: Target, now: Date = Date(), fingerprint: String? = nil) throws {
        try target.check(input)
        guard Set(input.keys) == ["controller", "siteId", "version", "operation", "parameters",
                                  "body", "createdAt", "expected"],
              let operation = input["operation"] as? String,
              let params = input["parameters"] as? [String: String],
              let expected = input["expected"] as? Object,
              let created = input["createdAt"] as? Int,
              input["body"] is NSNull || input["body"] is Object
        else { throw Failure("Malformed change plan.") }
        self.target = target
        self.created = TimeInterval(created)
        self.expected = expected
        request = try Request(operation, params, target, body: input["body"] as? Object, write: true)
        self.fingerprint = try fingerprint ?? digest(encoded(input))
        try checkTime(now)
        try validateExpectations()
    }

    func checkTime(_ now: Date = Date()) throws {
        let age = now.timeIntervalSince1970 - created
        guard age >= 0 && age < 600 else { throw Failure("Plan expired. Prepare a new one.") }
    }
}
