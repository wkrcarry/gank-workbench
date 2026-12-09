import Darwin
import Foundation

enum DesktopDropError: LocalizedError {
    case invalidFiles, limit, changed, unavailable

    var errorDescription: String? {
        switch self {
        case .invalidFiles: return "请选择普通文件。文件夹、替身链接和特殊文件不能拖入。"
        case .limit: return "每次最多拖入 16 个文件，总大小不能超过 100 MiB。"
        case .changed: return "读取期间文件发生了变化，请在保存完成后重新拖入。"
        case .unavailable: return "无法读取或暂存文件，请检查文件权限和剩余空间。"
        }
    }
}

struct DesktopDrop {
    static let maxFiles = 16
    private static let maxBytes = 100 * 1024 * 1024
    let id = UUID().uuidString.lowercased()
    private let inputs: [(name: String, handle: FileHandle, stat: stat)]
    private let location: CGPoint

    // Pin the selected objects at drop time. Later path replacement cannot
    // redirect the worker, and FIFOs cannot block the window's event loop.
    init(urls: [URL], location: CGPoint) throws {
        guard !urls.isEmpty else { throw DesktopDropError.invalidFiles }
        guard urls.count <= Self.maxFiles else { throw DesktopDropError.limit }
        var total = 0
        var opened: [(String, FileHandle, stat)] = []
        for url in urls {
            let name = url.lastPathComponent
            guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
                  !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
                  !url.path.utf8.contains(0), !name.contains("/") else { throw DesktopDropError.invalidFiles }
            let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw errno == ELOOP ? DesktopDropError.invalidFiles : .unavailable }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw DesktopDropError.invalidFiles
            }
            if try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true {
                throw DesktopDropError.invalidFiles
            }
            guard info.st_size >= 0, info.st_size <= Self.maxBytes - total else { throw DesktopDropError.limit }
            total += Int(info.st_size)
            opened.append((name, input, info))
        }
        self.inputs = opened
        self.location = location
    }

    // The guest consumes only published UUIDs. Its read-only bind exposes
    // contents, never a host path, resource fork or extended attribute.
    func stage(in drops: URL) throws -> URL {
        let fm = FileManager.default
        let staging = drops.appendingPathComponent(".\(id).partial", isDirectory: true)
        let payload = staging.appendingPathComponent("files", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var completed = false
        defer { if !completed { try? fm.removeItem(at: staging) } }
        try fm.createDirectory(at: payload, withIntermediateDirectories: false)
        for (index, input) in inputs.enumerated() {
            let outputURL = payload.appendingPathComponent(String(index))
            let fd = open(outputURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw DesktopDropError.unavailable }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var remaining = Int(input.stat.st_size)
            while remaining > 0 {
                guard let data = try input.handle.read(upToCount: min(256 * 1024, remaining)),
                      !data.isEmpty else { throw DesktopDropError.changed }
                try output.write(contentsOf: data)
                remaining -= data.count
            }
            var after = stat()
            guard fstat(input.handle.fileDescriptor, &after) == 0,
                  input.stat.st_size == after.st_size,
                  input.stat.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  input.stat.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  input.stat.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                  input.stat.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
                throw DesktopDropError.changed
            }
            guard fchmod(fd, 0o644) == 0 else { throw DesktopDropError.unavailable }
            try output.close()
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: payload.path)
        completed = true
        return staging
    }

    func publish(_ staging: URL, attach: Bool) throws {
        let fm = FileManager.default
        let manifest: [String: Any] = ["names": inputs.map(\.name), "x": location.x, "y": location.y, "attach": attach]
        let manifestURL = staging.appendingPathComponent("manifest.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifestURL.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
        try fm.moveItem(at: staging, to: staging.deletingLastPathComponent().appendingPathComponent(id))
    }
}
