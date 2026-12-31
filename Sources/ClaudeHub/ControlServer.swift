import Foundation

/// A local socket other programs of this user can hand a message to, to be
/// sent in a tab as if it had been typed there. lark-bridge uses it to deliver
/// what you write in Feishu.
///
/// One JSON object per line in each direction; the protocol is in
/// docs/launch-and-integrations.md. Off unless turned on (Claude → Accept
/// Input from Other Apps): whatever connects speaks with your voice, and a
/// session cannot tell its messages from yours.
final class ControlServer {
    static let shared = ControlServer()
    static let enabledKey = "controlSocketEnabled"

    /// Owner-only folder: that is what keeps other users out.
    static let socketURL: URL = {
        if let path = ProcessInfo.processInfo.environment["CLAUDEHUB_CONTROL_SOCKET"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude-hub/control.sock")
    }()

    private static let maxLine = 1 << 20

    private weak var tabs: TabsModel?
    private var listener: Int32 = -1

    /// Starts or stops listening to match the setting. Main thread.
    func update(tabs: TabsModel? = nil) {
        if let tabs { self.tabs = tabs }
        if UserDefaults.standard.bool(forKey: Self.enabledKey) { start() } else { stop() }
    }

    private func start() {
        guard listener < 0, tabs != nil else { return }
        let url = Self.socketURL
        let folder = url.deletingLastPathComponent().path
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Another ClaudeHub is answering there: leave it alone. A socket nobody
        // answers is left over from one that is gone.
        if let other = Self.open(url.path, connect) { close(other); return }
        unlink(url.path)
        guard let fd = Self.open(url.path, bind) else {
            return NSLog("ClaudeHub: control socket: %s", strerror(errno))
        }
        chmod(url.path, 0o600)
        guard listen(fd, 8) == 0 else { close(fd); return }
        listener = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return     // closed by stop()
                }
                DispatchQueue.global(qos: .userInitiated).async { self?.serve(client) }
            }
        }
    }

    private func stop() {
        guard listener >= 0 else { return }
        unlink(Self.socketURL.path)
        shutdown(listener, SHUT_RDWR)
        close(listener)
        listener = -1
    }

    /// A stream socket after `call` (bind or connect) on `path`, nil if it failed.
    private static func open(_ path: String,
                             _ call: (Int32, UnsafePointer<sockaddr>?, socklen_t) -> Int32) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            errno = ENAMETOOLONG
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            bytes.withUnsafeBytes { target.copyMemory(from: $0) }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        // Sessions started from here must not inherit it.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                call(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let failure = errno
            close(fd)
            errno = failure
            return nil
        }
        return fd
    }

    // MARK: - Requests

    private func serve(_ client: Int32) {
        defer { close(client) }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var idle = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &idle, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &idle, socklen_t(MemoryLayout<timeval>.size))

        var uid = uid_t.max, gid = gid_t.max
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return }

        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(client, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            pending.append(contentsOf: chunk[0..<count])
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending = Data(pending[pending.index(after: newline)...])
                guard !line.isEmpty else { continue }
                guard Self.send(answer(line), to: client) else { return }
            }
            guard pending.count <= Self.maxLine else { return }
        }
    }

    private static func send(_ reply: [String: Any], to client: Int32) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: reply) else { return false }
        data.append(0x0A)
        return data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(client, bytes.baseAddress! + sent, bytes.count - sent)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    /// Runs on a connection's own thread; the work itself happens on main.
    private func answer(_ line: Data) -> [String: Any] {
        guard let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return ["ok": false, "retryable": false, "reason": "bad-request"]
        }
        let params = request["params"] as? [String: Any] ?? [:]
        var reply: [String: Any] = [:]
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            switch request["method"] as? String {
            case "list":
                reply = ["ok": true, "sessions": self.sessions()]
                done.signal()
            case "inject":
                self.inject(params) { reply = $0; done.signal() }
            default:
                reply = ["ok": false, "retryable": false, "reason": "unknown-method"]
                done.signal()
            }
        }
        done.wait()
        if let id = request["id"] { reply["id"] = id }
        return reply
    }

    private func sessions() -> [[String: Any]] {
        (tabs?.tabs ?? []).filter(\.isConversation).map { tab in
            ["sessionId": tab.sessionID ?? "", "tabId": tab.id, "title": tab.title, "cwd": tab.cwd,
             "activity": String(describing: TerminalManager.shared.activity(of: tab.id))]
        }
    }

    private func inject(_ params: [String: Any], done: @escaping ([String: Any]) -> Void) {
        guard let sessionID = params["sessionId"] as? String,
              let text = params["text"] as? String else {
            return done(["ok": false, "retryable": false, "reason": "bad-request"])
        }
        let open = (tabs?.tabs ?? []).filter { $0.isConversation && $0.sessionID == sessionID }
        // The same session can be open under two accounts; take the one running.
        guard let tab = open.first(where: { TerminalManager.shared.isRunning($0.id) }) ?? open.first else {
            return done(["ok": false, "retryable": false, "reason": "no-tab"])
        }
        TerminalManager.shared.submitMessage(text, to: tab.id) { result in
            // Who said what stays out of the log; that something did is in it.
            NSLog("ClaudeHub: control inject session=%@ chars=%d result=%@",
                  String(sessionID.prefix(8)), text.count, String(describing: result))
            switch result {
            case .submitted(let queued):
                done(["ok": true, "submitted": true, "queued": queued, "tabId": tab.id])
            case .refused(let reason, let retryable):
                done(["ok": false, "retryable": retryable, "reason": reason, "tabId": tab.id])
            }
        }
    }
}
