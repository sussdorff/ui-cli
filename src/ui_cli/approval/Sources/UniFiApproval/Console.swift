import Foundation
import Security

struct Reply {
    let status: Int
    let value: Any
}

protocol Sending {
    func send(_ request: Request) async throws -> Reply
}

// The Keychain credential never leaves this process, even on a redirect or an HTTP error.
final class Console: NSObject, Sending, URLSessionTaskDelegate, @unchecked Sendable {
    private let key: String
    private let target: Target

    init(_ target: Target, key: String) {
        self.target = target
        self.key = key
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let pin = target.certificateSHA256 else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let trust = space.serverTrust,
              let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = certificates.first,
              digest(SecCertificateCopyData(leaf) as Data) == pin
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func send(_ request: Request) async throws -> Reply {
        let address = request.url.absoluteString
        let leaseRead = request.operation == "activeLeases" && request.method == "GET" &&
            request.wireBody == nil && address.hasPrefix(target.controller + "/proxy/network/v2/api/site/") &&
            address.hasSuffix("/active-leases")
        guard leaseRead || address.hasPrefix(target.controller + "/proxy/network/integration/v1/") else {
            throw Failure("Target mismatch.")
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var message = URLRequest(url: request.url)
        message.httpMethod = request.method
        message.setValue("application/json", forHTTPHeaderField: "Accept")
        message.setValue(key, forHTTPHeaderField: "X-API-Key")
        if let body = request.wireBody {
            message.setValue("application/json", forHTTPHeaderField: "Content-Type")
            message.httpBody = body
        }
        let (data, response) = try await session.data(for: message)
        guard let http = response as? HTTPURLResponse else { throw Failure("Invalid HTTP response.") }
        guard (200..<300).contains(http.statusCode), !data.isEmpty else {
            return Reply(status: http.statusCode, value: NSNull())
        }
        let parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return Reply(status: http.statusCode, value: redact(parsed, key: key, operation: request.operation))
    }
}

private let mask = "[redacted]"
private let privateFields: Set<String> = ["passphrase", "password", "personalwifipassword", "presharedkeys", "code"]

func rejectMaskedSecrets(_ value: Any) throws {
    if let object = value as? Object {
        for (field, child) in object {
            if privateFields.contains(field.lowercased()), child as? String == mask {
                throw Failure("Cannot write a redaction placeholder as a credential.")
            }
            try rejectMaskedSecrets(child)
        }
    } else if let list = value as? [Any] {
        for child in list { try rejectMaskedSecrets(child) }
    }
}

func redact(_ value: Any, key: String, operation: String? = nil) -> Any {
    if let object = value as? Object {
        var safe = Object()
        for (field, child) in object {
            let publicCode = operation == "getCountries" && field == "code"
            if privateFields.contains(field.lowercased()) && !publicCode {
                safe[field] = mask
            } else {
                safe[field] = redact(child, key: key, operation: operation)
            }
        }
        return safe
    }
    if let items = value as? [Any] { return items.map { redact($0, key: key, operation: operation) } }
    if let text = value as? String { return text.replacingOccurrences(of: key, with: mask) }
    return value
}

struct Read {
    let operation: String
    let parameters: [String: String]
    let all: Bool
    let details: Bool

    init(_ operation: String, _ parameters: [String: String] = [:], all: Bool = false, details: Bool = false) {
        self.operation = operation
        self.parameters = parameters
        self.all = all
        self.details = details
    }

    init(input: Object, target: Target) throws {
        guard let operation = input["operation"] as? String,
              let parameters = input["parameters"] as? [String: String],
              let all = input["all"] as? Bool, let details = input["details"] as? Bool,
              !details || (all && operation == "getNetworksOverviewPage"),
              !all || (routes[operation]?.query.contains("offset") == true &&
                        parameters["offset"] == nil && parameters["limit"] == nil)
        else { throw Failure("Invalid read request.") }
        _ = try Request(operation, parameters, target)
        self.init(operation, parameters, all: all, details: details)
    }

    func fetch(_ client: Sending, _ target: Target) async throws -> Any {
        var items: [Object] = []
        while true {
            var args = parameters
            if all {
                args["offset"] = String(items.count)
                args["limit"] = "100"
            }
            let response = try await client.send(Request(operation, args, target))
            guard (200..<300).contains(response.status) else {
                throw Failure("\(operation) returned HTTP \(response.status).")
            }
            if !all { return response.value }
            guard let page = response.value as? Object,
                  let rows = page["data"] as? [Object],
                  let total = page["totalCount"] as? Int,
                  page["count"] as? Int == rows.count,
                  page["offset"] as? Int == items.count,
                  total <= 100_000, items.count + rows.count <= total
            else { throw Failure("Invalid pagination response.") }
            items.append(contentsOf: rows)
            if items.count == total { break }
            if rows.isEmpty { throw Failure("Incomplete page.") }
        }
        if !details { return items }
        var networks: [Any] = []
        for network in items {
            let id = try uuid(network["id"] as? String)
            let read = Read("getNetworkDetails", ["networkId": id])
            networks.append(try await read.fetch(client, target))
        }
        return networks
    }
}
