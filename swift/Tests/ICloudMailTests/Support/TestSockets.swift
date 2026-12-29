import Foundation
import Synchronization

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// One blocking TCP socket, for tests: the far end of the client under test. Plain POSIX, so the
/// tests do not reuse the code they are checking.
final class TestSocket: Sendable {
    private let descriptor: Int32
    private let pending = Mutex<[UInt8]>([])
    private let closed = Atomic<Bool>(false)

    init(descriptor: Int32) {
        self.descriptor = descriptor
        #if canImport(Darwin)
            // Darwin has no MSG_NOSIGNAL, so without this a send to a closed connection ends the tests.
            var yes: Int32 = 1
            setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    /// Connects to a server on this machine.
    static func connect(port: Int) throws -> TestSocket {
        #if os(Linux)
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else { throw POSIXError(.ECONNREFUSED) }
        var address = loopback(port: port)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if os(Linux)
                    Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard result == 0 else {
            _ = systemClose(descriptor)
            throw POSIXError(.ECONNREFUSED)
        }
        return TestSocket(descriptor: descriptor)
    }

    static func loopback(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    func send(_ text: String) { send(Array(text.utf8)) }

    func send(_ bytes: [UInt8]) {
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { systemSend(descriptor, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            sent += count
        }
    }

    /// The next line without its CRLF, or nil when the other side has closed.
    func readLine() -> String? {
        while true {
            let line = pending.withLock { bytes -> String? in
                guard let end = bytes.firstIndex(of: 0x0A) else { return nil }
                var line = Array(bytes[..<end])
                if line.last == 0x0D { line.removeLast() }
                bytes.removeSubrange(...end)
                return String(decoding: line, as: UTF8.self)
            }
            if let line { return line }
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return nil }
            pending.withLock { $0 += buffer[..<count] }
        }
    }

    /// Exactly `count` bytes, or nil when the other side closed first.
    func read(_ count: Int) -> [UInt8]? {
        while true {
            let ready = pending.withLock { bytes -> [UInt8]? in
                guard bytes.count >= count else { return nil }
                defer { bytes.removeFirst(count) }
                return Array(bytes[..<count])
            }
            if let ready { return ready }
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let received = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            guard received > 0 else { return nil }
            pending.withLock { $0 += buffer[..<received] }
        }
    }

    /// Hangs up. The descriptor itself is only released when nothing can use this socket any
    /// more: released here, its number could go to another connection while a thread of this one
    /// is still sending, and that thread would then write into a stranger's connection.
    func close() {
        guard !closed.exchange(true, ordering: .relaxed) else { return }
        _ = shutdown(descriptor, Int32(SHUT_RDWR))
    }

    deinit {
        close()
        _ = systemClose(descriptor)
    }
}

private func systemClose(_ descriptor: Int32) -> Int32 {
    #if os(Linux)
        Glibc.close(descriptor)
    #else
        Darwin.close(descriptor)
    #endif
}

private func systemSend(_ descriptor: Int32, _ bytes: UnsafeRawPointer?, _ count: Int) -> Int {
    #if os(Linux)
        Glibc.send(descriptor, bytes, count, Int32(MSG_NOSIGNAL))
    #else
        Darwin.send(descriptor, bytes, count, 0)
    #endif
}

/// A server that plays one side of an IMAP conversation from a script, to show the client what a
/// broken server looks like: silence, a dropped connection, nonsense, far too much data.
final class ScriptedServer: Sendable {
    let port: Int
    private let listener: Int32
    private let state = Log()

    final class Log: Sendable {
        private let state = Mutex<(connections: Int, lines: [String], sockets: [TestSocket])>((0, [], []))
        func withLock<Result>(
            _ body: (inout (connections: Int, lines: [String], sockets: [TestSocket])) -> Result
        ) -> Result {
            state.withLock { value in body(&value) }
        }
    }

    /// `script` runs once per connection on its own thread. When it returns the connection closes.
    init(_ script: @escaping @Sendable (Peer) -> Void) throws {
        #if os(Linux)
            let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
            let listener = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard listener >= 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = TestSocket.loopback(port: 0)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listener, 16) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        self.listener = listener
        self.port = Int(in_port_t(bigEndian: actual.sin_port))

        // The accepting thread owns the listening socket and is the only one to close it. Were it
        // closed from outside, its number could be handed to another test's server while this
        // thread is still accepting on it.
        let accepting = Thread { [state, stopped] in
            while true {
                let descriptor = accept(listener, nil, nil)
                if stopped.isSet || descriptor < 0 {
                    if descriptor >= 0 { _ = systemClose(descriptor) }
                    _ = systemClose(listener)
                    return
                }
                let socket = TestSocket(descriptor: descriptor)
                state.withLock {
                    $0.connections += 1
                    $0.sockets.append(socket)
                }
                let thread = Thread {
                    script(Peer(socket: socket, state: state))
                    socket.close()
                }
                thread.start()
            }
        }
        accepting.start()
    }

    /// How many connections the client opened. A client that reconnects shows up here.
    var connections: Int { state.withLock { $0.connections } }
    /// Every line the client sent, on any connection, in order.
    var received: [String] { state.withLock { $0.lines } }

    private let stopped = Flag()

    final class Flag: Sendable {
        private let value = Atomic<Bool>(false)
        var isSet: Bool { value.load(ordering: .relaxed) }
        func set() -> Bool { value.exchange(true, ordering: .relaxed) }
    }

    /// Stops accepting and closes every connection. Safe to call twice.
    func stop() {
        guard !stopped.set() else { return }
        // Wake the accepting thread with one last connection, so it sees the flag and closes up.
        (try? TestSocket.connect(port: port))?.close()
        for socket in state.withLock({ $0.sockets }) { socket.close() }
    }

    deinit { stop() }

    /// One connection, seen from the script.
    struct Peer: Sendable {
        let socket: TestSocket
        fileprivate let state: Log

        func send(_ text: String) { socket.send(text) }

        /// The client's next line, recorded. Nil when the client has gone.
        func readLine() -> String? {
            guard let line = socket.readLine() else { return nil }
            state.withLock { $0.lines.append(line) }
            return line
        }

        /// Reads a command and returns its tag and the rest, such as ("A1", "CAPABILITY").
        func command() -> (tag: String, rest: String)? {
            guard let line = readLine(), let space = line.firstIndex(of: " ") else { return nil }
            return (String(line[..<space]), String(line[line.index(after: space)...]))
        }

        /// Greets, then accepts LOGIN and answers CAPABILITY with `capabilities`. Returns false
        /// when the client went away first.
        func logIn(capabilities: String = "IMAP4rev1 UIDPLUS") -> Bool {
            send("* OK ready\r\n")
            guard let login = command(), login.rest.hasPrefix("LOGIN ") else { return false }
            send("\(login.tag) OK [CAPABILITY \(capabilities)] Logged in\r\n")
            return true
        }

        /// Answers every further command with OK until the client leaves.
        func agreeToEverything() {
            while let next = command() {
                if next.rest == "LOGOUT" { send("* BYE bye\r\n") }
                send("\(next.tag) OK done\r\n")
            }
        }

        func close() { socket.close() }
    }
}

#if os(Linux)
    /// A port on this machine that refuses connections for as long as this object lives: it is
    /// bound, so no other test can be given it, but nothing listens on it.
    final class RefusingPort: Sendable {
        let port: Int
        private let descriptor: Int32

        init() throws {
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            guard descriptor >= 0 else { throw POSIXError(.EADDRNOTAVAIL) }
            var address = TestSocket.loopback(port: 0)
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &actual) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(descriptor, $0, &length)
                }
            }
            self.descriptor = descriptor
            self.port = Int(in_port_t(bigEndian: actual.sin_port))
        }

        deinit { _ = systemClose(descriptor) }
    }
#else
    /// A port on this machine that refuses connections. macOS ignores a connection to a port that is
    /// bound without a listener, where Linux refuses it. Nothing listens on port 1, and the system
    /// never hands it to another test.
    final class RefusingPort: Sendable {
        let port = 1

        init() throws {}
    }
#endif
