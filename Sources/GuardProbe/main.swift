import CoreAudio
import Darwin
import SystemConfiguration

private func dropPrivileges(to text: String) -> Bool {
    guard getuid() == 0, geteuid() == 0,
          let uid = uid_t(text), uid > 0, uid != uid_t.max, String(uid) == text else {
        return false
    }

    var consoleUID: uid_t = 0
    guard let consoleUser = SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil),
          (consoleUser as String) != "loginwindow",
          consoleUID == uid,
          let account = getpwuid(uid),
          account.pointee.pw_uid == uid,
          account.pointee.pw_gid != 0,
          account.pointee.pw_gid != gid_t.max else { return false }

    let gid = account.pointee.pw_gid
    var group = gid
    guard setgroups(1, &group) == 0, setgid(gid) == 0, setuid(uid) == 0,
          getuid() == uid, geteuid() == uid, getgid() == gid, getegid() == gid else {
        return false
    }
    group = 0
    return getgroups(1, &group) == 1 && group == gid
}

private func writeLine(_ text: String) -> Bool {
    let bytes = Array((text + "\n").utf8)
    return bytes.withUnsafeBytes { buffer in
        guard let base = buffer.baseAddress else { return false }
        var offset = 0
        while offset < buffer.count {
            let written = write(STDOUT_FILENO, base.advanced(by: offset), buffer.count - offset)
            if written == -1 && errno == EINTR { continue }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }
}

private func run() -> Int32 {
    // A stopped parent must not leave the query process waiting indefinitely.
    alarm(5)
    var arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.first == "--drop" {
        guard arguments.count >= 2,
              arguments.count == 2 || arguments == ["--drop", arguments[1], "--control"] else { return 64 }
        guard dropPrivileges(to: arguments[1]) else { return 64 }
        arguments.removeFirst(2)
    }
    guard getuid() != 0, getuid() == geteuid(), getgid() == getegid(),
          arguments.isEmpty || arguments == ["--control"] else { return 64 }

    if arguments == ["--control"] {
        return writeLine("READY") && writeLine("1") ? 0 : 74
    }

    let system = AudioObjectID(kAudioObjectSystemObject)
    let deviceSize = MemoryLayout<AudioObjectID>.stride
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard writeLine("READY") else { return 74 }
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
          Int(size) <= 65_536 * deviceSize, Int(size).isMultiple(of: deviceSize) else { return 1 }
    if size == 0 { return writeLine("0") ? 0 : 74 }

    let devices = UnsafeMutablePointer<AudioObjectID>.allocate(capacity: Int(size) / deviceSize)
    defer { devices.deallocate() }
    let capacity = size
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, devices) == noErr,
          size <= capacity, Int(size).isMultiple(of: deviceSize) else { return 1 }
    return writeLine(String(Int(size) / deviceSize)) ? 0 : 74
}

exit(run())
