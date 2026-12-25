//
//  DNSResolverWriter.swift
//  StaticRouteHelper · misnet
//

import Darwin
import Foundation

/// A fixed XPC entry point. No caller-supplied file paths, file contents or shell commands.
enum DNSResolverWriter {
    private static let lock = NSLock()
    private static let marker = "cn.magicdian.staticrouter.dns.v1"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private typealias Config = DNSResolverConfiguration

    static func handle(request: DNSResolverRequest) -> DNSResolverReply {
        guard geteuid() == 0 else {
            return DNSResolverReply(current: .empty, conflicts: [], errorMessage: "The DNS helper must run as root.")
        }
        return process(request, directory: "/private/etc/resolver")
    }

    /// Test with a private temporary directory and injected failures, without administrator access.
    static func process(_ request: DNSResolverRequest, directory: String,
                        beforeMove: (Int) throws -> Void = { _ in }) -> DNSResolverReply {
        lock.lock()
        defer { lock.unlock() }
        var current = Config.empty
        func reply(_ message: String? = nil, conflicts: [String] = []) -> DNSResolverReply {
            DNSResolverReply(current: current, conflicts: conflicts, errorMessage: message)
        }

        let desired = request.desired
        guard request.expected.isValid, desired.isValid else { return reply("Invalid DNS configuration.") }
        do {
            var dir = open(directory, directoryFlags)
            if dir < 0 && errno == ENOENT {
                guard request.expected == .empty || request.action == .inspect else {
                    return reply("DNS rules changed. Refresh before applying.")
                }
                guard request.action == .apply, desired != .empty else { return reply() }
                guard mkdir(directory, 0o755) == 0 else { throw systemError() }
                dir = open(directory, directoryFlags)
            }
            guard dir >= 0 else { throw systemError() }
            defer { close(dir) }
            guard trusted(dir, directory: true) else { return reply("Unsafe resolver directory permissions.") }
            guard flock(dir, LOCK_EX | LOCK_NB) == 0 else { throw systemError() }
            current = try inspect(dir)
            guard request.action != .inspect else { return reply() }

            // Probe each requested name directly, including on case-insensitive file systems.
            let owned = Set(current.domains)
            let conflicts = try desired.domains.filter { name in
                if owned.contains(name) { return false }
                var info = stat()
                if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
                if errno != ENOENT { throw systemError() }
                return false
            }
            guard conflicts.isEmpty else { return reply(conflicts: conflicts) }
            guard current == request.expected else { return reply("DNS rules changed. Refresh before applying.") }
            guard request.action == .apply, current != desired else { return reply() }
            do {
                try replace(dir, from: current, to: desired, beforeMove: beforeMove)
                current = desired
            } catch {
                current = try inspect(dir)
                throw error
            }
            return reply()
        } catch {
            return reply("DNS resolver: " + error.localizedDescription)
        }
    }

    private static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func trusted(_ fd: Int32, directory: Bool) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0 else { return false }
        if !directory {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o644,
                  info.st_nlink == 1, info.st_size <= 128 else { return false }
        }
        // Extended ACLs could grant write access even with safe POSIX mode bits.
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            return false
        }
        return errno == ENOENT
    }

    /// Rebuild ownership from the actual files; an interrupted transition can leave a subset.
    private static func inspect(_ dir: Int32) throws -> Config {
        let fd = openat(dir, ".", directoryFlags)
        guard fd >= 0 else { throw systemError() }
        guard let stream = fdopendir(fd) else {
            let error = systemError()
            close(fd)
            throw error
        }
        defer { closedir(stream) }
        var config = Config.empty
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw systemError() }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard Config.canonicalDomain(name) == name,
                  let servers = try owner(dir, file: name, domain: name) else { continue }
            guard config.servers.isEmpty || config.servers == servers,
                  config.domains.count < Config.maxDomains else {
                throw POSIXError(.EINVAL)
            }
            config.servers = servers
            config.domains.append(name)
        }
        config.domains.sort()
        return config
    }

    private static func contents(_ servers: [String]) -> [UInt8] {
        Array(("# Managed by Static Router\n" + servers.map { "nameserver \($0)\n" }.joined()).utf8)
    }

    /// An xattr binds the exact payload to its original inode and domain. A plain text
    /// look-alike, edited file, symlink, hard link or copied resolver is never adopted.
    private static func owner(_ dir: Int32, file: String, domain: String) throws -> [String]? {
        var info = stat()
        guard fstatat(dir, file, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw systemError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else { return nil }
        let fd = openat(dir, file, O_NOFOLLOW | O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw systemError() }
        defer { close(fd) }
        guard trusted(fd, directory: false) else { return nil }
        var tag = [UInt8](repeating: 0, count: 320)
        let size = fgetxattr(fd, marker, &tag, tag.count, 0, 0)
        if size < 0 {
            if errno == ENOATTR || errno == ERANGE { return nil }
            throw systemError()
        }
        let fields = String(decoding: tag.prefix(size), as: UTF8.self).components(separatedBy: " ")
        guard fields.count >= 3, fields[0] == String(info.st_ino), fields[1] == domain else { return nil }
        let servers = Array(fields.dropFirst(2))
        guard Config(domains: [domain], servers: servers).isValid else { return nil }
        var buffer = [UInt8](repeating: 0, count: 129)
        let length = read(fd, &buffer, buffer.count)
        guard length >= 0 else { throw systemError() }
        return buffer.prefix(length).elementsEqual(contents(servers)) ? servers : nil
    }

    private static func create(_ dir: Int32, file: String, domain: String, servers: [String]) throws {
        let fd = openat(dir, file, O_WRONLY | O_NOFOLLOW | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw systemError() }
        let tag = Array(([String(info.st_ino), domain] + servers).joined(separator: " ").utf8)
        let data = contents(servers)
        guard write(fd, data, data.count) == data.count,
              fsetxattr(fd, marker, tag, tag.count, 0, XATTR_CREATE) == 0,
              fchmod(fd, 0o644) == 0 else { throw systemError() }
    }

    /// Stage all additions before touching live names. Retire old files first so even
    /// a termination between moves cannot mix two sets of upstream DNS addresses.
    private static func replace(_ dir: Int32, from old: Config, to new: Config,
                                beforeMove: (Int) throws -> Void) throws {
        let keep = old.servers == new.servers ? Set(old.domains).intersection(new.domains) : []
        let removed = old.domains.filter { !keep.contains($0) }
        let added = new.domains.filter { !keep.contains($0) }
        let scratch = ".static-router-" + UUID().uuidString
        guard mkdirat(dir, scratch, 0o700) == 0 else { throw systemError() }
        defer { unlinkat(dir, scratch, AT_REMOVEDIR) }
        let staging = openat(dir, scratch, directoryFlags)
        guard staging >= 0 else { throw systemError() }
        defer { close(staging) }
        func move(_ from: Int32, _ source: String, _ to: Int32, _ target: String) throws {
            guard renameatx_np(from, source, to, target, UInt32(RENAME_EXCL)) == 0 else { throw systemError() }
        }

        var retired = 0, installed = 0
        defer {
            for index in added.indices { unlinkat(staging, "new-\(index)", 0) }
        }
        for (index, name) in added.enumerated() {
            try create(staging, file: "new-\(index)", domain: name, servers: new.servers)
        }
        do {
            for (index, name) in removed.enumerated() {
                try beforeMove(index)
                guard try owner(dir, file: name, domain: name) == old.servers else { throw POSIXError(.ESTALE) }
                try move(dir, name, staging, "old-\(index)")
                retired += 1
            }
            for (index, name) in added.enumerated() {
                try beforeMove(retired + index)
                try move(staging, "new-\(index)", dir, name)
                installed += 1
            }
            guard try inspect(dir) == new else { throw POSIXError(.ESTALE) }
            // A separate administrator could have edited the old inode between
            // validation and rename, or still hold it open. Do not discard an edit.
            for (index, name) in removed.enumerated() {
                guard try owner(staging, file: "old-\(index)", domain: name) == old.servers else {
                    throw POSIXError(.ESTALE)
                }
            }
        } catch {
            // Never replace a conflicting file, even during rollback. An unrestorable
            // original is retained in the private staging directory.
            for (index, name) in added.prefix(installed).enumerated() {
                if (try? owner(dir, file: name, domain: name)) == new.servers {
                    try? move(dir, name, staging, "new-\(index)")
                }
            }
            for (index, name) in removed.prefix(retired).enumerated() {
                try? move(staging, "old-\(index)", dir, name)
            }
            throw error
        }
        for index in removed.indices { unlinkat(staging, "old-\(index)", 0) }
    }
}
