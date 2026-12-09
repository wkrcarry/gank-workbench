import Darwin
import Foundation

enum ProjectAccess: String, Codable {
    case readOnly = "ro"
    case readWrite = "rw"
}

/// The path is for display and mounting. The file number and volume identity
/// prevent a replacement at the same path from inheriting an old grant.
struct SharedProjectFolder: Codable {
    let path: String
    private let volume: String
    private let inode: UInt64
    private let grantedAccess: ProjectAccess?
    // Grants saved before access modes were introduced must be explicitly upgraded.
    var accessMode: ProjectAccess { grantedAccess ?? .readOnly }
    var identity: String { "\(volume):\(inode)" }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
    var mountPath: String { "/mnt/host-project/" + name }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    init(_ folder: URL, accessMode: ProjectAccess = .readOnly, excluding protected: [URL]) throws {
        let selected = try Self.validate(folder, accessMode: accessMode, excluding: protected)
        grantedAccess = accessMode
        var info = stat()
        guard lstat(selected.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw Failure(message: "授权目录已移动或无法访问，请重新选择。")
        }
        path = selected.path
        volume = try selected.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            ?? "dev-\(info.st_dev)"
        inode = info.st_ino
    }

    func checkedGrant(for mode: ProjectAccess, excluding protected: [URL]) throws -> Self {
        let current = try SharedProjectFolder(URL(fileURLWithPath: path, isDirectory: true), accessMode: mode, excluding: protected)
        guard current.path == path, current.volume == volume, current.inode == inode else {
            throw Failure(message: "授权目录已移动或被替换，请在工作台重新选择。")
        }
        return current
    }

    func resolved(excluding protected: [URL]) throws -> URL {
        let checked = try checkedGrant(for: accessMode, excluding: protected)
        return URL(fileURLWithPath: checked.path, isDirectory: true)
    }

    private static func validate(_ folder: URL, accessMode: ProjectAccess, excluding protected: [URL]) throws -> URL {
        let files = FileManager.default
        let selected = folder.resolvingSymlinksInPath().standardizedFileURL
        let home = files.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        func contains(_ parent: URL, _ child: URL) -> Bool {
            if child.pathComponents.starts(with: parent.pathComponents) { return true }
            var relation = FileManager.URLRelationship.other
            // Compare filesystem identities as well, including case-insensitive volumes.
            try? files.getRelationship(&relation, ofDirectoryAt: parent, toItemAt: child)
            return relation == .same || relation == .contains
        }
        var directory: ObjCBool = false
        guard folder.isFileURL, files.fileExists(atPath: selected.path, isDirectory: &directory),
              directory.boolValue, access(selected.path, R_OK | X_OK) == 0 else {
            throw Failure(message: "请选择一个存在且可读取的本机项目文件夹。")
        }
        if accessMode == .readWrite && access(selected.path, W_OK) != 0 {
            throw Failure(message: "当前 Mac 用户没有该文件夹的写入权限。")
        }
        guard selected.lastPathComponent.utf8.count <= 255 else {
            throw Failure(message: "此文件夹的原名超过 Debian 的 255 字节限制。请缩短文件夹名称后重新选择。")
        }
        let sensitive = [".ssh", ".gnupg", "Library/Keychains"].map { home.appendingPathComponent($0) }
        guard !contains(selected, home), try selected.resourceValues(forKeys: [.isVolumeKey]).isVolume != true,
              !(protected + sensitive).contains(where: { directory in
                  let reserved = directory.resolvingSymlinksInPath().standardizedFileURL
                  return contains(selected, reserved) || contains(reserved, selected)
              }) else {
            throw Failure(message: "请选择单独的项目文件夹，并将个人主目录、凭据目录和工作台内部文件留在共享范围外。")
        }
        return selected
    }
}
