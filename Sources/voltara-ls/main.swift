import Foundation
import VoltaraCore

let args = Array(CommandLine.arguments.dropFirst())
guard let path = args.first else {
    FileHandle.standardError.write(Data("usage: voltara-ls <image.img | /dev/rdiskNsM> [path]\n".utf8))
    exit(64)
}

do {
    let fs = try Ext4(device: try FileBlockDevice(path: path))
    print("ext2/3/4 \(fs.volumeName.isEmpty ? "-" : fs.volumeName) uuid=\(fs.uuidString) blockSize=\(fs.blockSize) blocks=\(fs.blockCount) inodeSize=\(fs.inodeSize)\(fs.needsRecovery ? "  ⚠︎ unclean unmount, reading anyway" : "")")
    try walk(fs, try fs.inode(at: args.count > 1 ? args[1] : "/"), "")
} catch let error as Ext4Error {
    var hint = ""
    if case .notExt4 = error, let dev = try? FileBlockDevice(path: path), let head = try? dev.read(offset: 0, length: 520),
       (head[510] == 0x55 && head[511] == 0xAA) || String(decoding: head[512..<520], as: UTF8.self) == "EFI PART" {
        hint = "\n  hint: whole disk with a partition table? feed a slice: `hdiutil attach -nomount \(path)` then /dev/rdiskNsM"
    }
    FileHandle.standardError.write(Data("voltara-ls: \(path): \(error)\(hint)\n".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data("voltara-ls: \(path): \(error)\n".utf8))
    exit(1)
}

func walk(_ fs: Ext4, _ dir: Inode, _ indent: String) throws {
    for entry in try fs.list(dir) {
        let ino = try fs.inode(entry.inode)
        let line = indent + entry.nameString
        switch ino.type {
        case .directory:
            print(line + "/")
            try walk(fs, ino, indent + "    ")
        case .symlink:
            print(line + " -> " + String(decoding: try fs.readLink(ino), as: UTF8.self))
        default:
            print(line + "  \(ino.size) B")
        }
    }
}
