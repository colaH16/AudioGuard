import Darwin
import Foundation

public enum ProbeResult: Equatable, Sendable {
    case devices(Int), timeout, invalid, unreaped
}

/// Synchronous; call from a worker thread only. Concurrent calls on one instance are serialized.
/// The host must not reap arbitrary children (e.g. `waitpid(-1, ...)`): this class must be the
/// sole reaper of its child, so that an unreaped PID can never be reused when it is signalled.
public final class ProbeRunner: @unchecked Sendable {
    private enum Child { case running, exited(Int32), lost }

    private static let ready = Array("READY\n".utf8)
    private static let maxOutput = 12 // "READY\n65536\n"
    private static let reapGrace: UInt64 = 1_000_000_000

    private let lock = NSLock()
    private var pendingOutput: Int32?
    private var pending: pid_t? // Killed but not yet reaped; guarded by lock.

    public init() {}

    public func run(executable: URL, arguments: [String] = [], timeout: TimeInterval = 3) -> ProbeResult {
        precondition(!Thread.isMainThread, "ProbeRunner.run must not be called on the main thread")
        lock.lock()
        defer { lock.unlock() }

        if let pid = pending {
            if case .running = Self.check(pid) { return .unreaped }
            pending = nil
        }
        // A launcher can leave a descendant holding its stdout. Do not
        // start another check until that writer has gone away.
        if let fd = pendingOutput {
            var byte: UInt8 = 0
            guard read(fd, &byte, 1) == 0 else { return .unreaped }
            close(fd)
            pendingOutput = nil
        }
        let argv = [executable.path] + arguments
        guard executable.isFileURL, timeout.isFinite, timeout > 0,
              !argv.contains(where: { $0.utf8.contains(0) }),
              Self.childrenAreWaitable() else { return .invalid }

        let limit = UInt64(min(timeout, 86_400) * 1_000_000_000)
        var deadline = Self.now() + 1_000_000_000
        var started = false
        guard let (pid, fd) = Self.spawn(argv) else { return .invalid }
        defer { if pendingOutput != fd { close(fd) } }

        var output: [UInt8] = []
        var open = true
        while true {
            Self.drain(fd, &output, &open)
            switch Self.check(pid) {
            case .exited(let status):
                // Everything the child wrote is already buffered; never wait for EOF,
                // since a descendant may still hold the write end.
                Self.drain(fd, &output, &open)
                return status == 0 ? Self.parse(output) : .invalid
            case .lost:
                return .invalid // No longer our child: never signal it.
            case .running:
                break
            }
            if output.count > Self.maxOutput { return terminate(pid, .invalid) }
            let time = Self.now()
            if !started, output == Self.ready, time < deadline {
                started = true
                deadline = time + limit
            }
            if time >= deadline {
                let timedOut = started && open && output == Self.ready
                let result = terminate(pid, timedOut ? .timeout : .invalid)
                Self.drain(fd, &output, &open)
                if open {
                    pendingOutput = fd
                    return .unreaped
                }
                if result == .timeout && output != Self.ready { return .invalid }
                return result
            }
            // Short slices notice child exit even when no pipe event arrives.
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&event, open ? 1 : 0, Int32(min(10, (deadline - time) / 1_000_000 + 1)))
        }
    }

    /// Also own the lifetime of the optional system sampler. Only the
    /// application's fixed command and arguments are passed by IncidentStore.
    func sample(_ pid: pid_t, to file: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let child = pending {
            if case .running = Self.check(child) { return false }
            pending = nil
        }
        guard Self.childrenAreWaitable() else { return false }
        let deadline = Self.now() + 4_800_000_000
        let sink = Darwin.open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard sink >= 0 else { return false }
        defer { close(sink) }
        var child: pid_t = 0
        guard Self.launch(["/usr/bin/sample", String(pid), "3", "-file", file],
                          stdout: sink, pid: &child) else { return false }
        while true {
            switch Self.check(child) {
            case .exited(let status): return status == 0
            case .lost: return false
            case .running: break
            }
            if Self.now() >= deadline {
                _ = terminate(child, .invalid)
                return false
            }
            usleep(10_000)
        }
    }

    /// Precondition: `check(pid)` just returned `.running`, so the PID is still reserved for our child.
    private func terminate(_ pid: pid_t, _ result: ProbeResult) -> ProbeResult {
        let killed = kill(-pid, SIGKILL) == 0
        let deadline = Self.now() + Self.reapGrace
        while true {
            switch Self.check(pid) {
            case .exited(let status): return killed && (status & 0x7f) == SIGKILL ? result : .invalid
            case .lost: return .invalid
            case .running: break
            }
            if Self.now() >= deadline { break }
            usleep(5_000)
        }
        pending = pid
        return .unreaped
    }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    private static func check(_ pid: pid_t) -> Child {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return .exited(status) }
            if result == 0 { return .running }
            if errno != EINTR { return .lost }
        }
    }

    /// If SIGCHLD is ignored, the kernel auto-reaps children and PIDs could be reused under us.
    private static func childrenAreWaitable() -> Bool {
        var action = sigaction()
        guard sigaction(SIGCHLD, nil, &action) == 0 else { return false }
        let handler = unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
        return handler != 1 /* SIG_IGN */ && action.sa_flags & SA_NOCLDWAIT == 0
    }

    private static func drain(_ fd: Int32, _ output: inout [UInt8], _ open: inout Bool) {
        var buffer = [UInt8](repeating: 0, count: 64)
        while open && output.count <= maxOutput {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                output.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                open = false
            } else if errno != EINTR {
                if errno != EAGAIN { open = false }
                return
            }
        }
    }

    private static func parse(_ output: [UInt8]) -> ProbeResult {
        guard output.count <= maxOutput, output.starts(with: ready), output.last == 10 else { return .invalid }
        let digits = output.dropFirst(ready.count).dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ (48...57).contains($0) }) else { return .invalid }
        let value = digits.reduce(0) { $0 * 10 + Int($1 - 48) }
        return value <= 65_536 ? .devices(value) : .invalid
    }

    private static func spawn(_ arguments: [String]) -> (pid_t, Int32)? {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        defer { close(fds[1]) }
        var pid: pid_t = 0
        guard fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0,
              launch(arguments, stdout: fds[1], pid: &pid) else {
            close(fds[0])
            return nil
        }
        return (pid, fds[0])
    }

    private static func launch(_ arguments: [String], stdout: Int32, pid: inout pid_t) -> Bool {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return false }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }

        var mask = sigset_t(), defaults = sigset_t()
        sigemptyset(&mask)
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        guard posix_spawnattr_setpgroup(&attributes, 0) == 0 else { return false }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        // dup2 comes first in case the pipe itself landed on descriptor 0 or 2.
        guard posix_spawn_file_actions_adddup2(&actions, stdout, 1) == 0,
              posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawnattr_setsigmask(&attributes, &mask) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(&attributes, Int16(flags)) == 0 else { return false }

        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard !argv.contains(where: { $0 == nil }) else { return false }
        argv.append(nil)
        let environment: [UnsafeMutablePointer<CChar>?] = [nil] // Inherit nothing from the host.
        return posix_spawn(&pid, arguments[0], &actions, &attributes, argv, environment) == 0
    }
}
