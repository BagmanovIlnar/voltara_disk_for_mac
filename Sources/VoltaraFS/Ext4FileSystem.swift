import FSKit
import VoltaraCore

/// FSKit's device → `BlockDevice`. Only sector-aligned reads go through here, so callers wrap it in `AlignedBlockDevice`.
final class FSKitReader: BlockDevice, @unchecked Sendable {
    let resource: FSBlockDeviceResource
    init(_ resource: FSBlockDeviceResource) { self.resource = resource }

    func read(offset: UInt64, length: Int) throws -> Data {
        guard let off = Int64(exactly: offset) else { throw POSIXError(.EIO) }
        var data = Data(count: length)
        let n: Int = try data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in try resource.read(into: buf, startingAt: off, length: buf.count) }
        guard n == length else { throw POSIXError(.EIO, userInfo: [NSLocalizedDescriptionKey: "short read at \(offset): wanted \(length), got \(n)"]) }
        return data
    }
}

/// Module: probe → load → unload. Stateless; every call opens the resource afresh (two reads).
final class Ext4FileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, FSManageableResourceMaintenanceOperations, @unchecked Sendable {
    static let shortName = Ext4.fsTypeName

    func open(_ resource: FSResource) throws -> Ext4 {
        switch resource {
        case let b as FSBlockDeviceResource:
            return try Ext4(device: AlignedBlockDevice(base: FSKitReader(b), sector: b.physicalBlockSize))
        case let p as FSPathURLResource:
            let path = p.url.path
            let base = try FileBlockDevice(path: path)
            return try Ext4(device: path.hasPrefix("/dev/") ? AlignedBlockDevice(base: base, sector: 512) : base)
        default:
            throw Ext4Error.notExt4("unsupported resource \(type(of: resource))")
        }
    }

    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        do {
            let fs = try open(resource)
            reply(FSProbeResult.usable(name: Self.volumeName(fs), containerID: Self.containerID(fs)), nil)
        } catch let error as Ext4Error {
            switch error {
            case .notExt4: reply(.notRecognized, nil)
            case .corrupt, .unsupported: reply(.recognized(name: "", containerID: FSContainerIdentifier()), nil)   // ext, but unreadable: let the system say so
            default: reply(nil, error)
            }
        } catch { reply(nil, error) }
    }

    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (FSVolume?, (any Error)?) -> Void) {
        do {
            let volume = try Ext4Volume(fs: try open(resource))
            containerStatus = .ready
            reply(volume, nil)
        } catch { reply(nil, error) }
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping ((any Error)?) -> Void) {
        containerStatus = .notReady(status: POSIXError(.ENOTCONN))
        reply(nil)
    }

    /// The system checks a block device before mounting it. Probe/load already validated and we never write, so: pass.
    func startCheck(task: FSTask, options: FSTaskOptions) throws -> Progress {
        let progress = Progress(totalUnitCount: 1)
        DispatchQueue.global().async { progress.completedUnitCount = 1; task.didComplete(error: nil) }
        return progress
    }

    func startFormat(task: FSTask, options: FSTaskOptions) throws -> Progress { throw POSIXError(.ENOTSUP) }

    static func volumeName(_ fs: Ext4) -> String { fs.volumeName.isEmpty ? shortName : fs.volumeName }
    static func containerID(_ fs: Ext4) -> FSContainerIdentifier { FSContainerIdentifier(uuid: UUID(uuidString: fs.uuidString) ?? UUID()) }
}

/// One FSKit item per inode. Immutable; `ext4Parent` is the directory the item was reached through (0 = root).
final class Ext4Item: FSItem, @unchecked Sendable {
    let ext4: Inode
    let ext4Parent: UInt32
    init(_ inode: Inode, parent: UInt32) { ext4 = inode; ext4Parent = parent }
}

extension FSItem {
    var inode: Inode { (self as! Ext4Item).ext4 }
    var parentInode: UInt32 { (self as! Ext4Item).ext4Parent }
}

/// Read-only volume over an `Ext4` reader.
final class Ext4Volume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations, FSVolume.PathConfOperations, @unchecked Sendable {
    let fs: Ext4
    private let lock = NSLock()
    private var items: [UInt32: Ext4Item] = [:]
    private let capabilities: FSVolume.SupportedCapabilities

    init(fs: Ext4) throws {
        self.fs = fs
        let c = FSVolume.SupportedCapabilities()
        c.supportsPersistentObjectIDs = true; c.supportsSymbolicLinks = true; c.supportsHardLinks = true
        c.supportsJournal = fs.hasJournal; c.supportsSparseFiles = true; c.supportsZeroRuns = true
        c.supports2TBFiles = true; c.caseFormat = .sensitive
        capabilities = c
        super.init(volumeID: FSVolume.Identifier(uuid: UUID(uuidString: fs.uuidString) ?? UUID()),
                   volumeName: FSFileName(string: Ext4FileSystem.volumeName(fs)))
    }

    func item(_ n: UInt32, parent: UInt32) throws -> Ext4Item {
        lock.lock(); defer { lock.unlock() }
        if let i = items[n] { return i }
        let i = Ext4Item(try fs.inode(n), parent: parent)
        items[n] = i
        return i
    }

    // MARK: capabilities / pathconf

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities { capabilities }

    var volumeStatistics: FSStatFSResult {
        let s = FSStatFSResult(fileSystemTypeName: Ext4FileSystem.shortName)
        s.blockSize = Int(fs.blockSize); s.ioSize = Int(fs.blockSize) * 16
        s.totalBlocks = fs.blockCount; s.freeBlocks = fs.freeBlockCount
        s.availableBlocks = fs.freeBlockCount > fs.reservedBlockCount ? fs.freeBlockCount - fs.reservedBlockCount : 0
        s.usedBlocks = fs.blockCount > fs.freeBlockCount ? fs.blockCount - fs.freeBlockCount : 0
        s.totalFiles = UInt64(fs.inodesCount); s.freeFiles = UInt64(fs.freeInodeCount)
        return s
    }

    let maximumLinkCount: NSInteger = 65000
    let maximumNameLength: NSInteger = 255
    let restrictsOwnershipChanges = false
    let truncatesLongNames = false

    /// Lets the kernel itself refuse writes and show the volume as read-only. Older systems get `EROFS` from each handler below.
    @available(macOS 26.4, *)
    var requestedMountOptions: FSVolume.MountOptions { [.readOnly] }

    // MARK: lifecycle

    func activate(options: FSTaskOptions, replyHandler reply: @escaping (FSItem?, (any Error)?) -> Void) {
        do { reply(try item(2, parent: 0), nil) } catch { reply(nil, error) }
    }
    func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping ((any Error)?) -> Void) { reply(nil) }
    func mount(options: FSTaskOptions, replyHandler reply: @escaping ((any Error)?) -> Void) { reply(nil) }
    func unmount(replyHandler reply: @escaping () -> Void) { reply() }
    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping ((any Error)?) -> Void) { reply(nil) }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping ((any Error)?) -> Void) {
        let drop = { [self] in lock.lock(); items[item.inode.id] = nil; lock.unlock() }   // the item holds nothing else
        if #available(macOS 27, *) { _ = item.tryReclaim(drop) } else { drop() }   // tryReclaim refuses while the kernel still holds the item
        reply(nil)
    }

    // MARK: namespace

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        do {
            let dir = directory.inode
            let found: FSItem
            if name.data == Data(".".utf8) { found = directory }
            else if name.data == Data("..".utf8) {
                let p = directory.parentInode == 0 ? 2 : directory.parentInode   // the parent may be uncached: read its own ".." so it gets a correct parent
                found = try item(p, parent: try fs.parent(of: fs.inode(p)))
            }
            else {
                // ponytail: a lookup re-reads the whole directory; cache per inode if deep trees ever feel slow
                guard let e = try fs.list(dir).first(where: { $0.name.elementsEqual(name.data) }) else { throw POSIXError(.ENOENT) }
                found = try item(e.inode, parent: dir.id)
            }
            reply(found, FSFileName(data: name.data), nil)
        } catch { reply(nil, nil, error) }
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier,
                            attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker,
                            replyHandler reply: @escaping (FSDirectoryVerifier, (any Error)?) -> Void) {
        do {
            // Cookie = entries packed so far; "." and ".." come first and only when no attributes are wanted.
            let dir = directory.inode, dots = attributes == nil
            let entries = try fs.list(dir)
            var i = Int(cookie.rawValue)
            while i < entries.count + (dots ? 2 : 0) {
                let name: FSFileName, type: FSItem.ItemType, id: FSItem.Identifier, attrs: FSItem.Attributes?
                if dots && i < 2 {
                    let n = i == 0 ? dir.id : (directory.parentInode == 0 ? 2 : directory.parentInode)
                    (name, type, id, attrs) = (FSFileName(string: i == 0 ? "." : ".."), .directory,
                                               dir.id == 2 ? .rootDirectory : FSItem.Identifier(UInt64(n)), nil)
                } else if let attributes {
                    let item = try item(entries[i].inode, parent: dir.id)
                    (name, type, id, attrs) = (FSFileName(data: Data(entries[i].name)), Self.itemType(item.inode.type), FSItem.Identifier(UInt64(item.inode.id)), self.attributes(of: item.inode, parent: dir.id, wanted: attributes))
                } else {
                    let e = entries[i - 2]
                    (name, type, id, attrs) = (FSFileName(data: Data(e.name)), Self.itemType(e.type), FSItem.Identifier(UInt64(e.inode)), nil)
                }
                i += 1
                if !packer.packEntry(name: name, itemType: type, itemID: id, nextCookie: FSDirectoryCookie(rawValue: UInt64(i)), attributes: attrs) { break }
            }
            reply(FSDirectoryVerifier(rawValue: 1), nil)   // read-only: the directory never changes
        } catch { reply(verifier, error) }
    }

    func readSymbolicLink(_ item: FSItem, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) {
        do { reply(FSFileName(data: Data(try fs.readLink(item.inode))), nil) } catch { reply(nil, error) }
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        reply(attributes(of: item.inode, parent: item.parentInode, wanted: desiredAttributes), nil)
    }

    // Read-only: everything that would change the volume.
    private let rofs = POSIXError(.EROFS)
    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) { reply(nil, nil, rofs) }
    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest, linkContents: FSFileName, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) { reply(nil, nil, rofs) }
    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) { reply(nil, rofs) }
    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName, to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) { reply(nil, rofs) }
    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem, replyHandler reply: @escaping ((any Error)?) -> Void) { reply(rofs) }
    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void) { reply(nil, rofs) }

    // MARK: data

    func read(from item: FSItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        do {
            let data = try fs.read(item.inode, offset: UInt64(max(0, offset)), length: min(length, Int(buffer.length)))
            let n = data.withUnsafeBytes { src in buffer.withUnsafeMutableBytes { dst in dst.baseAddress!.copyMemory(from: src.baseAddress!, byteCount: src.count); return src.count } }
            reply(n, nil)
        } catch { reply(0, error) }
    }

    func write(contents: Data, to item: FSItem, at offset: Int64, replyHandler reply: @escaping (Int, (any Error)?) -> Void) { reply(0, rofs) }

    // MARK: attributes

    func attributes(of i: Inode, parent: UInt32, wanted: FSItem.GetAttributesRequest) -> FSItem.Attributes {
        let a = FSItem.Attributes()
        a.type = Self.itemType(i.type)
        a.mode = UInt32(i.mode & 0o7777); a.linkCount = UInt32(i.links)
        a.uid = i.uid; a.gid = i.gid
        a.size = i.size; a.allocSize = i.allocatedBytes
        a.fileID = FSItem.Identifier(UInt64(i.id))
        a.parentID = parent == 0 ? .parentOfRoot : FSItem.Identifier(UInt64(parent))
        a.accessTime = Self.ts(i.accessed); a.modifyTime = Self.ts(i.modified)
        a.changeTime = Self.ts(i.changed); a.birthTime = Self.ts(i.created)
        return a
    }

    static func itemType(_ t: FileType) -> FSItem.ItemType {
        switch t {
        case .regular: .file
        case .directory: .directory
        case .symlink: .symlink
        case .charDevice: .charDevice
        case .blockDevice: .blockDevice
        case .fifo: .fifo
        case .socket: .socket
        case .unknown: .unknown
        }
    }

    static func ts(_ d: Date) -> timespec {
        let t = d.timeIntervalSince1970
        return timespec(tv_sec: Int(t.rounded(.down)), tv_nsec: Int((t - t.rounded(.down)) * 1e9))
    }
}
