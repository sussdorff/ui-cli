import AppKit
import LocalAuthentication
import os

struct ReadWindow {
    let deadline: ContinuousClock.Instant

    init(start: ContinuousClock.Instant = .now) {
        deadline = start + .seconds(600)
    }

    func remaining(at now: ContinuousClock.Instant = .now) -> Int {
        let duration = now.duration(to: deadline)
        return duration > .zero ? Int(duration.components.seconds) + (duration.components.attoseconds > 0 ? 1 : 0) : 0
    }

    func check(at now: ContinuousClock.Instant = .now) throws {
        guard now < deadline else { throw Failure("Read session expired. Request a new review.") }
    }
}

enum ReadIntent {
    case batch([Read])
    case leases(LeaseCheck)

    init(_ action: String, _ input: Object, target: Target) throws {
        switch action {
        case "read":
            try target.check(input)
            guard let entries = input["requests"] as? [Object], (1...16).contains(entries.count)
            else { throw Failure("Expected a limited batch of reads.") }
            self = .batch(try entries.map { try Read(input: $0, target: target) })
        case "leases":
            self = .leases(try LeaseCheck(input))
        default: throw Failure("Read sessions cannot authorize this operation.")
        }
    }

    var summary: String {
        switch self {
        case .batch(let reads): return reads.map(\.summary).joined(separator: "\n\n")
        case .leases(let check):
            return """
            DHCP-Adressen für VLAN \(check.vlan)
            Standort, Netzwerke, aktive DHCP-Leases und verbundene Geräte werden abgerufen.
            UniFi liefert die Leases für den Standort. Nur das gewählte Netz wird ausgegeben.
            """
        }
    }

    func fetch(_ client: Sending, target: Target) async throws -> Object {
        switch self {
        case .leases(let check): return try await check.fetch(client, target)
        case .batch(let reads):
            var values: [Any] = []
            for read in reads { values.append(try await read.fetch(client, target)) }
            return ["results": values]
        }
    }
}

private func desktopActive() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? Object,
          session[kCGSessionOnConsoleKey as String] as? Bool == true,
          session[kCGSessionLoginDoneKey as String] as? Bool == true else { return false }
    return session["CGSSessionScreenIsLocked"] as? Bool != true
}

private struct SessionReader: Sending {
    let window: ReadWindow
    let console: Console

    func send(_ request: Request) async throws -> Reply {
        try window.check()
        guard desktopActive(), request.method == "GET", request.wireBody == nil else {
            throw Failure("Read unavailable.")
        }
        return try await console.send(request)
    }
}

// One process per user. Only the authenticated context survives a request.
// Process exit also revokes pending dialogs and in-flight work during a lock.
@MainActor
final class ReadSession {
    private var context: LAContext?
    private var enrollment: Credential?
    private let window = OSAllocatedUnfairLock<ReadWindow?>(initialState: nil)

    static func serve() async {
        signal(SIGPIPE, SIG_IGN)
        let session = ReadSession()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.willPowerOffNotification, NSWorkspace.screensDidSleepNotification] {
            _ = workspace.addObserver(forName: name, object: nil, queue: nil) { _ in exit(0) }
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screensaver.didstart"] {
            _ = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: nil
            ) { _ in exit(0) }
        }
        // The blocking accept loop must not occupy a cooperative executor.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                session.listen()
                done.resume()
            }
        }
    }

    // Only the read protocol is accepted on the inherited local listening socket.
    // The control channel remains responsive even during a modal review.
    nonisolated private func listen() {
        let busy = DispatchSemaphore(value: 1)
        let startup = ContinuousClock.now
        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { [window] in
            let active = window.withLock { $0 }
            if (active?.remaining() == 0) || (active == nil && .now >= startup + .seconds(180)) || !desktopActive() {
                exit(0)
            }
        }
        watchdog.resume()
        defer { watchdog.cancel() }
        while true {
            let fd = accept(STDIN_FILENO, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                exit(1)
            }
            let peer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var uid = uid_t(), gid = gid_t()
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
            else { continue }
            do {
                var bytes = Data()
                while bytes.count <= 8_388_608, let part = try peer.read(upToCount: 65536), !part.isEmpty {
                    bytes.append(part)
                }
                guard bytes.count <= 8_388_608,
                      let message = try JSONSerialization.jsonObject(with: bytes) as? Object,
                      let action = message["action"] as? String, let input = message["input"] as? Object
                else { throw Failure("Invalid read request.") }
                if action == "lock" {
                    close(STDIN_FILENO)
                    try? peer.write(contentsOf: encoded(["locked": true]))
                    exit(0)
                }
                if action == "status" {
                    let seconds = window.withLock { $0?.remaining() ?? 0 }
                    try peer.write(contentsOf: encoded(["readSessionSeconds": seconds]))
                    continue
                }
                guard ["read", "leases"].contains(action), busy.wait(timeout: .now()) == .success else {
                    throw Failure("Invalid request or another review in progress.")
                }
                Task { @MainActor in
                    defer { busy.signal() }
                    do {
                        let reply = try await self.perform(action, input)
                        let data = try encoded(reply)
                        try self.checkActive()
                        try peer.write(contentsOf: data)
                    } catch {
                        let reason = (error as? Failure)?.description ?? "Read failed. Check macOS authentication and controller access."
                        try? peer.write(contentsOf: encoded(["error": reason]))
                        if self.context == nil { exit(1) }
                    }
                    try? peer.close()
                }
            } catch {
                try? peer.write(contentsOf: encoded(["error": "Invalid read request or review in progress."]))
            }
        }
    }

    private func checkActive() throws {
        guard let current = window.withLock({ $0 }), desktopActive() else { throw Failure("Read session locked.") }
        try current.check()
    }

    private func perform(_ action: String, _ input: Object) async throws -> Object {
        guard let record = try Credential.load(), !record.needsReenrollment else {
            throw Failure("Run ui api enroll --key-stdin first.")
        }
        guard enrollment == nil || enrollment == record, desktopActive() else {
            context?.invalidate()
            context = nil
            throw Failure("Enrollment or desktop changed. Lock the session first.")
        }
        let intent = try ReadIntent(action, input, target: record.target)
        let note: String
        let active = window.withLock { $0 }
        if let current = active {
            try current.check()
            let left = current.remaining()
            note = String(format: "Nur lesen · Sitzung noch %d:%02d min", left / 60, left % 60)
        } else {
            note = "Nur lesen · macOS entsperrt die Sitzung für bis zu 10 Minuten. Jede Abfrage braucht deine Zustimmung."
        }
        try Review.show(title: "Einmaliger Lesezugriff", target: record.target, note: note,
                        summary: intent.summary, details: String(decoding: try encoded(input, pretty: true), as: UTF8.self),
                        window: active)
        if context == nil {
            let authenticated = try await Credential.authenticate(
                reason: "UniFi lesen · \(record.target.controller) · maximal 10 Minuten, jede Abfrage einzeln bestätigen."
            )
            context = authenticated
            enrollment = record
            window.withLock { $0 = ReadWindow() }
        }
        try checkActive()
        guard let context, try Credential.load() == record else {
            self.context?.invalidate()
            self.context = nil
            throw Failure("Enrollment changed.")
        }
        let key: String
        do {
            key = try record.open(context: context)
            // Allow the initial system check to finish normally. Subsequent
            // opens must either reuse it or end the session.
            context.interactionNotAllowed = true
        } catch {
            context.invalidate()
            self.context = nil
            throw Failure("macOS requires fresh authentication. Request a new review.")
        }
        guard let current = window.withLock({ $0 }) else { throw Failure("Session ended.") }
        let reader = SessionReader(window: current, console: Console(record.target, key: key))
        return try await intent.fetch(reader, target: record.target)
    }
}
