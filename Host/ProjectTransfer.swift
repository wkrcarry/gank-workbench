import Darwin
import Foundation
import Virtualization

private struct TransferError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func failure(_ action: String) -> TransferError {
    TransferError(action + "：" + String(cString: strerror(errno)))
}

private let maxBytes: Int64 = 1_073_741_824
private let maxEntries = 100_000
private let magic = Data("WBPROJECT1\n".utf8)

private func excluded(_ name: String) -> Bool {
    let n = name.lowercased()
    return [".git", ".hg", ".svn", ".ssh", ".gnupg", ".aws", ".claude", ".claude.json", ".ds_store", ".env",
            ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".docker", ".kube"].contains(n)
        || n.hasPrefix(".env.") || [".pem", ".key", ".p12", ".pfx"].contains(where: { n.hasSuffix($0) })
}

private func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) throws {
    var offset = 0
    while offset < bytes.count {
        let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw failure("写入项目传输数据失败") }
        offset += n
    }
}

private func writeData(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { try writeAll(fd, $0) }
}

private func readInto(_ fd: Int32, _ bytes: UnsafeMutableRawBufferPointer) throws {
    var offset = 0
    while offset < bytes.count {
        let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if n < 0 && errno == EINTR { continue }
        guard n >= 0 else { throw failure("读取项目传输数据失败") }
        guard n > 0 else { throw TransferError("项目传输数据提前结束") }
        offset += n
    }
}

private func readData(_ fd: Int32, _ count: Int) throws -> Data {
    var data = Data(count: count)
    try data.withUnsafeMutableBytes { try readInto(fd, $0) }
    return data
}

private func copyBytes(from input: Int32, to output: Int32, size: Int64) throws {
    var remaining = size
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while remaining > 0 {
        let chunk = min(Int(remaining), buffer.count)
        try buffer.withUnsafeMutableBytes { raw in
            let used = UnsafeMutableRawBufferPointer(rebasing: raw[..<chunk])
            try readInto(input, used)
            try writeAll(output, UnsafeRawBufferPointer(used))
        }
        remaining -= Int64(chunk)
    }
}

private struct Record {
    // 0 = end, 1 = directory, 2 = regular file, 3 = executable regular file.
    let kind: UInt8
    let name: String
    let size: Int64

    func send(to fd: Int32) throws {
        let nameBytes = Data(name.utf8)
        guard nameBytes.count <= 4096 else { throw TransferError("项目内相对路径过长") }
        var pathSize = UInt32(nameBytes.count).bigEndian
        var length = UInt64(size).bigEndian
        var header = Data([kind])
        withUnsafeBytes(of: &pathSize) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
        header.append(nameBytes)
        try writeData(fd, header)
    }

    init(kind: UInt8, name: String, size: Int64 = 0) {
        self.kind = kind; self.name = name; self.size = size
    }

    init(from fd: Int32) throws {
        let header = [UInt8](try readData(fd, 13))
        let length = header[1..<5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let bytes = header[5..<13].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard length <= 4096, bytes <= UInt64(maxBytes), header[0] <= 3,
              header[0] >= 2 || bytes == 0, (header[0] == 0) == (length == 0) else {
            throw TransferError("项目传输包含无效记录")
        }
        let path = try readData(fd, Int(length))
        guard let name = String(data: path, encoding: .utf8) else { throw TransferError("文件名需要 UTF-8 编码") }
        self.init(kind: header[0], name: name, size: Int64(bytes))
    }
}

private struct TransferBudget {
    var entries = 0
    var bytes: Int64 = 0
    var skipped = 0
    mutating func count(_ size: Int64) throws {
        guard entries < maxEntries, size >= 0, size <= maxBytes - bytes else {
            throw TransferError("每次传输最多 100,000 项、1 GiB 文件内容，请选择更小的目录")
        }
        entries += 1
        bytes += size
    }
}

private func sendTree(_ root: Int32, prefix: String, device: dev_t, stream: Int32, budget: inout TransferBudget) throws {
    let iterator = dup(root)
    guard iterator >= 0 else { throw failure("项目目录打开失败") }
    guard let dir = fdopendir(iterator) else { close(iterator); throw failure("无法读取项目目录") }
    defer { closedir(dir) }
    while true {
        errno = 0
        guard let entry = readdir(dir) else {
            if errno != 0 { throw failure("遍历项目目录失败") }
            return
        }
        var cName = entry.pointee.d_name
        guard let name = withUnsafeBytes(of: &cName, { raw in
            String(validatingUTF8: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
        }) else { throw TransferError("源目录包含非 UTF-8 文件名") }
        if name == "." || name == ".." { continue }
        if excluded(name) { budget.skipped += 1; continue }
        let path = prefix.isEmpty ? name : prefix + "/" + name
        guard path.utf8.count <= 4096, path.split(separator: "/").count <= 256,
              name.utf8.count <= 255 else { throw TransferError("项目内相对路径过长") }
        var info = stat()
        guard fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure("检查源项目条目失败") }
        if info.st_dev != device { budget.skipped += 1; continue }
        let type = info.st_mode & S_IFMT
        if type == S_IFDIR {
            let child = openat(root, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard child >= 0 else { throw failure("打开源项目子目录失败") }
            defer { close(child) }
            var stable = stat()
            guard fstat(child, &stable) == 0, stable.st_dev == device, stable.st_ino == info.st_ino else {
                throw TransferError("传输时源目录发生变化，请重试")
            }
            try budget.count(0)
            try Record(kind: 1, name: path).send(to: stream)
            try sendTree(child, prefix: path, device: device, stream: stream, budget: &budget)
        } else if type == S_IFREG && info.st_nlink == 1 {
            let child = openat(root, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard child >= 0 else { throw failure("打开源项目文件失败") }
            defer { close(child) }
            var stable = stat()
            guard fstat(child, &stable) == 0, stable.st_mode & S_IFMT == S_IFREG,
                  stable.st_nlink == 1, stable.st_dev == info.st_dev, stable.st_ino == info.st_ino,
                  stable.st_size >= 0 else { throw TransferError("传输时源文件发生变化，请重试") }
            try budget.count(stable.st_size)
            try Record(kind: stable.st_mode & 0o111 == 0 ? 2 : 3, name: path, size: stable.st_size).send(to: stream)
            try copyBytes(from: child, to: stream, size: stable.st_size)
            var after = stat()
            guard fstat(child, &after) == 0, after.st_size == stable.st_size,
                  after.st_mtimespec.tv_sec == stable.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == stable.st_mtimespec.tv_nsec else {
                throw TransferError("传输时源文件发生变化，请重试")
            }
        } else {
            budget.skipped += 1
        }
    }
}

private func receiveTree(_ stream: Int32, target: Int32) throws {
    guard try readData(stream, magic.count) == magic else { throw TransferError("客机没有返回有效的项目数据") }
    var budget = TransferBudget()
    while true {
        let record = try Record(from: stream)
        if record.kind == 0 { return }
        try budget.count(record.size)
        let parts = record.name.components(separatedBy: "/")
        guard !record.name.utf8.contains(0), parts.count <= 256,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 && !excluded($0) })
        else { throw TransferError("导出包含不允许的文件路径") }
        var parent = dup(target)
        guard parent >= 0 else { throw failure("无法打开目标") }
        defer { close(parent) }
        for part in parts.dropLast() {
            let next = openat(parent, part, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard next >= 0 else { throw failure("导出目录结构无效") }
            close(parent); parent = next
        }
        let name = parts.last!
        if record.kind == 1 {
            guard mkdirat(parent, name, 0o700) == 0 else { throw failure("无法创建导出目录（可能存在大小写同名项）") }
        } else {
            let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                            record.kind == 3 ? 0o700 : 0o600)
            guard fd >= 0 else { throw failure("无法创建导出文件（可能存在大小写同名项）") }
            defer { close(fd) }
            try copyBytes(from: stream, to: fd, size: record.size)
        }
    }
}

// Remove only our unpublished staging entries, relative to the already opened directories.
private func removeTemporaryTree(parent: Int32, name: String) {
    let child = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
    if child < 0 {
        _ = unlinkat(parent, name, 0)
        return
    }
    guard let entries = fdopendir(child) else { close(child); return }
    while let item = readdir(entries) {
        var field = item.pointee.d_name
        let leaf = withUnsafeBytes(of: &field) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        if leaf != "." && leaf != ".." { removeTemporaryTree(parent: child, name: leaf) }
    }
    closedir(entries)
    _ = unlinkat(parent, name, AT_REMOVEDIR)
}

final class ProjectTransfer {
    let action: String
    let image: URL
    private let selected: URL
    private let temporary: URL
    private var selectionFD: Int32 = -1
    private(set) var omitted = 0

    init(action: String, path: String, state: URL, assets: URL) throws {
        guard path.hasPrefix("/") else { throw TransferError("需要所选目录的绝对路径") }
        self.action = action
        selected = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let resolved = selected.resolvingSymlinksInPath()
        let protected = [state.resolvingSymlinksInPath(), assets.resolvingSymlinksInPath()]
        guard action != "import" || !excluded(resolved.lastPathComponent),
              !protected.contains(where: { resolved.pathComponents.starts(with: $0.pathComponents) }),
              action != "import" || (!FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().pathComponents.starts(with: resolved.pathComponents)
              && !protected.contains(where: { $0.pathComponents.starts(with: resolved.pathComponents) }))
        else { throw TransferError("请选择独立的项目目录，并将它与工作台的内部数据分开") }
        temporary = state.appendingPathComponent("transfer-" + UUID().uuidString, isDirectory: true)
        image = temporary.appendingPathComponent("payload.bin")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            selectionFD = open(selected.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard selectionFD >= 0 else { throw failure("无法打开用户选择的目录") }
            let fd = open(image.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw failure("无法创建临时传输盘") }
            defer { close(fd) }
            if action == "import" {
                var budget = TransferBudget()
                var rootInfo = stat()
                guard fstat(selectionFD, &rootInfo) == 0 else { throw failure("读取项目目录失败") }
                try writeData(fd, magic)
                try sendTree(selectionFD, prefix: "", device: rootInfo.st_dev, stream: fd, budget: &budget)
                try Record(kind: 0, name: "").send(to: fd)
                omitted = budget.skipped
                let used = lseek(fd, 0, SEEK_CUR)
                guard used >= 0, ftruncate(fd, ((used + 511) / 512) * 512) == 0 else { throw failure("准备传输盘失败") }
            } else {
                // Includes room for bounded file headers in addition to the payload.
                let capacity = maxBytes + Int64(maxEntries * (4096 + 13)) + Int64(magic.count + 13)
                let sectors = (capacity + 511) / 512
                guard ftruncate(fd, sectors * 512) == 0 else { throw failure("准备导出传输盘失败") }
            }
        } catch {
            if selectionFD >= 0 { close(selectionFD); selectionFD = -1 }
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    deinit {
        if selectionFD >= 0 { close(selectionFD) }
        try? FileManager.default.removeItem(at: temporary)
    }

    // Called under the per-workspace VM lock. A killed runner may leave its transfer image behind.
    static func clearInterrupted(in state: URL) throws {
        let manager = FileManager.default
        for entry in try manager.contentsOfDirectory(at: state, includingPropertiesForKeys: nil) {
            let name = entry.lastPathComponent
            guard name.hasPrefix("transfer-"), UUID(uuidString: String(name.dropFirst(9))) != nil else { continue }
            let fd = open(entry.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            // Only remove our known scratch file; leave any unexpected content alone.
            _ = unlinkat(fd, "payload.bin", 0)
            _ = rmdir(entry.path)
        }
    }

    func device() throws -> VZVirtioBlockDeviceConfiguration {
        let source = try VZDiskImageStorageDeviceAttachment(url: image, readOnly: action == "import",
                                                            cachingMode: .automatic, synchronizationMode: .full)
        return VZVirtioBlockDeviceConfiguration(attachment: source)
    }

    func finish() throws -> String {
        if action == "import" { return "已将项目副本保存在客机。已排除 \(omitted) 个敏感目录、链接或特殊条目。" }
        let id = UUID().uuidString
        let intermediate = ".workbench-export-" + id
        let final = "工作区导出-" + id
        guard mkdirat(selectionFD, intermediate, 0o700) == 0 else { throw failure("无法创建导出临时目录") }
        var published = false
        defer {
            if !published {
                removeTemporaryTree(parent: selectionFD, name: intermediate)
            }
        }
        let root = openat(selectionFD, intermediate, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw failure("无法打开导出临时目录") }
        defer { close(root) }
        let stream = open(image.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard stream >= 0 else { throw failure("无法读取导出结果") }
        defer { close(stream) }
        try receiveTree(stream, target: root)
        guard renameatx_np(selectionFD, intermediate, selectionFD, final, UInt32(RENAME_EXCL)) == 0 else {
            throw failure("无法完成导出；现有目录没有改动")
        }
        published = true
        return selected.appendingPathComponent(final, isDirectory: true).path
    }
}
