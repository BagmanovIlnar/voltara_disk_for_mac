import FSKit
import VoltaraCore

/// FSKit's device → `BlockDevice`. Only sector-aligned access goes through here, so callers wrap it in `AlignedBlockDevice`.
final class FSKitReader: WritableBlockDevice, @unchecked Sendable {
    let resource: FSBlockDeviceResource
    init(_ resource: FSBlockDeviceResource) { self.resource = resource }

    func read(offset: UInt64, length: Int) throws -> Data {
        guard let off = Int64(exactly: offset) else { throw POSIXError(.EIO) }
        var data = Data(count: length)
        let n: Int = try data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in try resource.read(into: buf, startingAt: off, length: buf.count) }
        guard n == length else { throw POSIXError(.EIO, userInfo: [NSLocalizedDescriptionKey: "short read at \(offset): wanted \(length), got \(n)"]) }
        return data
    }

    func write(offset: UInt64, _ data: Data) throws {
        guard let off = Int64(exactly: offset) else { throw POSIXError(.EIO) }
        let n: Int = try data.withUnsafeBytes { try resource.write(from: $0, startingAt: off, length: $0.count) }
        guard n == data.count else { throw POSIXError(.EIO, userInfo: [NSLocalizedDescriptionKey: "short write at \(offset): wanted \(data.count), got \(n)"]) }
    }
}

/// Module: probe → load → unload. Stateless; every call opens the resource afresh.
final class Ext4FileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, FSManageableResourceMaintenanceOperations, @unchecked Sendable {
    static let shortName = Ext4.fsTypeName

    /// The resource as a block device plus whether it may be written (`FSPathURLResource` carries the flag; devices are writable).
    static func device(_ resource: FSResource) throws -> (any BlockDevice, Bool) {
        switch resource {
        case let b as FSBlockDeviceResource:
            return (AlignedBlockDevice(base: FSKitReader(b), sector: b.physicalBlockSize), b.isWritable)
        case let p as FSPathURLResource:
            let path = p.url.path
            let base = try FileBlockDevice(path: path, writable: p.isWritable)
            return (path.hasPrefix("/dev/") ? AlignedBlockDevice(base: base, sector: 512) : base, p.isWritable)
        default:
            throw Ext4Error.notExt4("unsupported resource \(type(of: resource))")
        }
    }

    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        do {
            let fs = try Ext4(device: try Self.device(resource).0)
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
            let (device, writable) = try Self.device(resource)
            let volume = try Ext4Volume(device: device, writable: writable)
            containerStatus = .ready
            reply(volume, nil)
        } catch { reply(nil, error) }
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping ((any Error)?) -> Void) {
        containerStatus = .notReady(status: POSIXError(.ENOTCONN))
        reply(nil)
    }

    /// The system checks a block device before mounting it. Probe/load already validated the metadata: pass.
    func startCheck(task: FSTask, options: FSTaskOptions) throws -> Progress {
        let progress = Progress(totalUnitCount: 1)
        DispatchQueue.global().async { progress.completedUnitCount = 1; task.didComplete(error: nil) }
        return progress
    }

    func startFormat(task: FSTask, options: FSTaskOptions) throws -> Progress { throw POSIXError(.ENOTSUP) }

    static func volumeName(_ fs: Ext4) -> String { fs.volumeName.isEmpty ? shortName : fs.volumeName }
    static func containerID(_ fs: Ext4) -> FSContainerIdentifier { FSContainerIdentifier(uuid: UUID(uuidString: fs.uuidString) ?? UUID()) }
}

/// One FSKit item per inode. `ext4` is a snapshot; after every change the volume replaces the cached item with a fresh one.
final class Ext4Item: FSItem, @unchecked Sendable {
    let ext4: Inode
    let ext4Parent: UInt32   // the directory the item was reached through (0 = root)
    init(_ inode: Inode, parent: UInt32) { ext4 = inode; ext4Parent = parent }
}

extension FSItem {
    var inode: Inode { (self as! Ext4Item).ext4 }
    var parentInode: UInt32 { (self as! Ext4Item).ext4Parent }
}

/// Read-write volume. Every FSKit call runs under `lock`; each mutation is one journal transaction in `Ext4Writer`.
final class Ext4Volume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations, FSVolume.PathConfOperations, @unchecked Sendable {
    let fs: Ext4                 // reader on the same device
    let writer: Ext4Writer?      // nil: the resource is read-only and every mutation answers EROFS
    private let lock = NSRecursiveLock()
    private var items: [UInt32: Ext4Item] = [:]
    private var generation: UInt64 = 1     // bumped by every namespace change; enumeration verifiers carry it
    private var unlinked: Set<UInt32> = [] // inodes whose name is gone while the kernel may still hold them: freed on reclaim
    private let capabilities: FSVolume.SupportedCapabilities

    init(device: any BlockDevice, writable: Bool) throws {
        var w: Ext4Writer? = nil
        if writable, let wd = device as? any WritableBlockDevice { w = try? Ext4Writer(device: wd) }   // not writable after all → read-only
        writer = w
        fs = try w?.fs ?? Ext4(device: device)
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

    /// Drops the cached item so the next lookup sees the new state.
    func changed(_ n: UInt32) { lock.lock(); items[n] = nil; lock.unlock() }

    /// A mutation: serialized, read-only checked, errors passed through as `NSError`s.
    func rw<T>(_ body: (Ext4Writer) throws -> T) throws -> T {
        guard let w = writer else { throw POSIXError(.EROFS) }
        lock.lock(); defer { lock.unlock() }
        return try body(w)
    }

    // MARK: capabilities / pathconf

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities { capabilities }

    var volumeStatistics: FSStatFSResult {
        lock.lock(); defer { lock.unlock() }
        let s = FSStatFSResult(fileSystemTypeName: Ext4FileSystem.shortName)
        s.blockSize = Int(fs.blockSize); s.ioSize = Int(fs.blockSize) * 16
        s.totalBlocks = fs.blockCount; s.freeBlocks = writer?.freeBlocks ?? fs.freeBlockCount
        s.availableBlocks = s.freeBlocks > fs.reservedBlockCount ? s.freeBlocks - fs.reservedBlockCount : 0
        s.usedBlocks = fs.blockCount > s.freeBlocks ? fs.blockCount - s.freeBlocks : 0
        s.totalFiles = UInt64(fs.inodesCount); s.freeFiles = UInt64(writer?.freeInodes ?? fs.freeInodeCount)
        return s
    }

    let maximumLinkCount: NSInteger = 65000
    let maximumNameLength: NSInteger = 255
    let restrictsOwnershipChanges = false
    let truncatesLongNames = false

    @available(macOS 26.4, *)
    var requestedMountOptions: FSVolume.MountOptions { writer == nil ? [.readOnly] : [] }

    // MARK: lifecycle

    func activate(options: FSTaskOptions, replyHandler reply: @escaping (FSItem?, (any Error)?) -> Void) {
        do { reply(try item(2, parent: 0), nil) } catch { reply(nil, error) }
    }
    func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping ((any Error)?) -> Void) { reply(nil) }
    func mount(options: FSTaskOptions, replyHandler reply: @escaping ((any Error)?) -> Void) { reply(nil) }
    func unmount(replyHandler reply: @escaping () -> Void) {
        // Clean unmount: needs-recovery cleared, journal clean. After a crash the next mount replays instead.
        _ = try? rw { try $0.close() }
        reply()
    }
    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping ((any Error)?) -> Void) {
        do { try rw { try $0.flush() }; reply(nil) } catch { reply(error) }
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping ((any Error)?) -> Void) {
        let n = item.inode.id
        lock.lock(); defer { lock.unlock() }
        if unlinked.remove(n) != nil { _ = try? writer?.release(n) }   // the last reference to a deleted file
        items[n] = nil
        if #available(macOS 27, *) { item.tryReclaim {} }   // lets FSKit drop its bookkeeping when it no longer holds the item
        reply(nil)
    }

    // MARK: namespace

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        do {
            lock.lock(); defer { lock.unlock() }
            let dir = directory.inode
            let found: FSItem
            if name.data == Data(".".utf8) { found = directory }
            else if name.data == Data("..".utf8) {
                let p = directory.parentInode == 0 ? 2 : directory.parentInode
                found = try item(p, parent: try fs.parent(of: fs.inode(p)))   // the parent may be uncached: read its own ".." so it gets a correct parent
            } else {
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
            lock.lock(); defer { lock.unlock() }
            guard cookie.rawValue == 0 || verifier.rawValue == generation else { throw POSIXError(.ENOENT) }   // changed under the cursor: the kernel restarts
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
            reply(FSDirectoryVerifier(rawValue: generation), nil)
        } catch { reply(verifier, error) }
    }

    func readSymbolicLink(_ item: FSItem, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) {
        do { reply(FSFileName(data: Data(try fs.readLink(item.inode))), nil) } catch { reply(nil, error) }
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        // The kernel may hand back an item object from before a change: answer from the current state.
        do {
            lock.lock(); defer { lock.unlock() }
            let cur = try items[item.inode.id] ?? Ext4Item(fs.inode(item.inode.id), parent: item.parentInode)
            reply(attributes(of: cur.inode, parent: item.parentInode, wanted: desiredAttributes), nil)
        } catch { reply(nil, error) }
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest,
                    replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        do {
            let dir = directory.inode.id, bytes = [UInt8](name.data)
            let n = try rw { w -> UInt32 in
                let n: UInt32
                switch type {
                case .file: n = try w.createFile(in: dir, name: bytes, perm: Self.perm(attributes, 0o644))
                case .directory: n = try w.makeDirectory(in: dir, name: bytes, perm: Self.perm(attributes, 0o755))
                default: throw POSIXError(.EPERM)
                }
                try Self.apply(attributes, to: n, w)
                return n
            }
            generation += 1
            reply(try item(n, parent: dir), FSFileName(data: name.data), nil)
        } catch { reply(nil, nil, error) }
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest, linkContents: FSFileName,
                            replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        do {
            let dir = directory.inode.id
            let n = try rw { try $0.makeSymlink(in: dir, name: [UInt8](name.data), target: [UInt8](linkContents.data)) }
            generation += 1
            reply(try item(n, parent: dir), FSFileName(data: name.data), nil)
        } catch { reply(nil, nil, error) }
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) {
        do {
            try rw { try $0.link(item.inode.id, to: directory.inode.id, name: [UInt8](name.data)) }
            generation += 1; changed(item.inode.id)
            reply(FSFileName(data: name.data), nil)
        } catch { reply(nil, error) }
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName, to destinationName: FSFileName,
                    inDirectory destinationDirectory: FSItem, overItem: FSItem?, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) {
        do {
            try rw { w in
                try w.rename([UInt8](sourceName.data), in: sourceDirectory.inode.id, to: [UInt8](destinationName.data), in: destinationDirectory.inode.id, keepReplaced: overItem != nil)
                if let over = overItem { unlinked.insert(over.inode.id); changed(over.inode.id) }   // freed on reclaim, the kernel may still hold it
                changed(item.inode.id)
            }
            generation += 1
            reply(FSFileName(data: destinationName.data), nil)
        } catch { reply(nil, error) }
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem, replyHandler reply: @escaping ((any Error)?) -> Void) {
        do {
            let dir = directory.inode.id, bytes = [UInt8](name.data), n = item.inode.id
            try rw { w in
                if item.inode.isDirectory { try w.removeDirectory(in: dir, name: bytes) }
                else { _ = try w.unlink(in: dir, name: bytes, keepInode: true); unlinked.insert(n) }   // freed on reclaim
                changed(n)
            }
            generation += 1
            reply(nil)
        } catch { reply(error) }
    }

    func setAttributes(_ a: FSItem.SetAttributesRequest, on item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        do {
            let n = item.inode.id
            try rw { w in
                if a.isValid(.mode) { try w.setMode(n, UInt16(truncatingIfNeeded: a.mode)); a.consumedAttributes.insert(.mode) }
                if a.isValid(.size) { try w.truncate(n, to: a.size); a.consumedAttributes.insert(.size) }
                try Self.apply(a, to: n, w)
            }
            reply(try attributes(of: self.item(n, parent: item.parentInode).inode, parent: item.parentInode, wanted: FSItem.GetAttributesRequest()), nil)
        } catch { reply(nil, error) }
    }

    /// Mode bits of a set-attributes request, `fallback` when the host did not send one.
    static func perm(_ a: FSItem.SetAttributesRequest, _ fallback: UInt16) -> UInt16 {
        guard a.isValid(.mode) else { return fallback }
        a.consumedAttributes.insert(.mode)
        return UInt16(truncatingIfNeeded: a.mode)
    }

    /// Timestamps of a set-attributes request (ctime is whatever the host asked for, or now).
    static func apply(_ a: FSItem.SetAttributesRequest, to n: UInt32, _ w: Ext4Writer) throws {
        let access = a.isValid(.accessTime), modify = a.isValid(.modifyTime), change = a.isValid(.changeTime), birth = a.isValid(.birthTime)
        guard access || modify || change || birth else { return }
        try w.setTimes(n, access: access ? date(a.accessTime) : nil, modification: modify ? date(a.modifyTime) : nil, change: change ? date(a.changeTime) : nil)
        a.consumedAttributes.formUnion([.accessTime, .modifyTime, .changeTime, .birthTime])
    }

    // MARK: data

    func read(from item: FSItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        do {
            let data = try fs.read(item.inode, offset: UInt64(max(0, offset)), length: min(length, Int(buffer.length)))
            let n = data.withUnsafeBytes { src in buffer.withUnsafeMutableBytes { dst in dst.baseAddress!.copyMemory(from: src.baseAddress!, byteCount: src.count); return src.count } }
            reply(n, nil)
        } catch { reply(0, error) }
    }

    func write(contents: Data, to item: FSItem, at offset: Int64, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        do {
            try rw { try $0.write(item.inode.id, offset: UInt64(max(0, offset)), contents) }
            changed(item.inode.id)
            reply(contents.count, nil)
        } catch { reply(0, error) }
    }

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

    static func date(_ ts: timespec) -> Date { Date(timeIntervalSince1970: TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1e9) }
}
