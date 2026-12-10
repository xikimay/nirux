import Darwin

/// What a process holds open, as the kernel lists it (libproc).
enum OpenFiles {
    /// `pid`'s file descriptors; nil when the kernel won't list them (the
    /// process is gone, or isn't the user's).
    static func descriptors(of pid: pid_t) -> [proc_fdinfo]? {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bufferSize) / stride + 1)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard filled > 0 else { return nil }
        return Array(fds.prefix(Int(filled) / stride))
    }

    /// A peer can open its controlling terminal by its device or through /dev/tty.
    static func canReadTerminal(of pid: pid_t, device: dev_t?) -> Bool? {
        guard let device, let fds = descriptors(of: pid) else { return nil }
        for fd in fds where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            guard let info = vnode(fd, of: pid) else { return nil }
            let stat = info.pvip.vip_vi.vi_stat
            guard info.pfi.fi_openflags & UInt32(FREAD) != 0, stat.vst_mode & S_IFMT == S_IFCHR else { continue }
            if stat.vst_rdev == UInt32(bitPattern: device) || path(of: info) == "/dev/tty" { return true }
        }
        return false
    }

    /// The real paths of the files and folders `pid` holds open; nil as for
    /// `descriptors(of:)`. One closed meanwhile is left out.
    static func paths(of pid: pid_t) -> Set<String>? {
        guard let fds = descriptors(of: pid) else { return nil }
        return Set(fds.filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }.compactMap { vnode($0, of: pid).map(path) })
    }

    private static func vnode(_ fd: proc_fdinfo, of pid: pid_t) -> vnode_fdinfowithpath? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        return info
    }

    private static func path(of info: vnode_fdinfowithpath) -> String {
        withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
