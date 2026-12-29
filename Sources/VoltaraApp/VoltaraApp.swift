import SwiftUI
import FSKit
import VoltaraCore

/// Voltara: mounts ext2/3/4 images and disks through the VoltaraFS module. The module does the work; this app is a launcher.
@main
struct VoltaraApp: App {
    var body: some Scene { WindowGroup { VolumesView() } }
}

// ponytail: ObservableObject, not @Observable: Command Line Tools ship no SwiftUI/Observation macro plugins; Xcode can switch it back
@MainActor
final class Model: ObservableObject {
    static let moduleID = Bundle.main.bundleIdentifier! + ".VoltaraFS"   // appex id = app id + suffix, see project.yml

    struct Volume: Identifiable { let url: URL; var id: URL { url } }
    @Published var volumes: [Volume] = []
    @Published var status = ""
    @Published var moduleEnabled: Bool?
    @Published var importing = false

    init() { refresh(); Task { await checkModule() } }

    func refresh() { volumes = Self.mountedVolumes() }

    /// Mounted volumes whose `statfs` type name is the module's `FSShortName`.
    static func mountedVolumes() -> [Volume] {
        (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [])
            .filter { volumeType($0) == Ext4.fsTypeName }.map(Volume.init)
    }

    static func volumeType(_ url: URL) -> String {
        var st = statfs()
        guard url.withUnsafeFileSystemRepresentation({ statfs($0!, &st) }) == 0 else { return "" }
        return withUnsafePointer(to: &st.f_fstypename) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
    }

    func checkModule() async {
        guard #available(macOS 27, *) else { return }
        moduleEnabled = (try? await FSClient.shared.installedExtensions)?.first { $0.bundleIdentifier == Self.moduleID }?.isEnabled
    }

    /// Image → `diskutil image attach --noMount` (hdiutil is deprecated on 27) → FSKit mounts every ext slice.
    func openImage(_ url: URL) async {
        status = "Attaching \(url.lastPathComponent)…"
        do {
            let out = try shell("/usr/sbin/diskutil", ["image", "attach", "--noMount", "--plist", url.path])
            let entities = (try PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any])?["system-entities"] as? [[String: Any]] ?? []
            let devices = entities.compactMap { $0["dev-entry"] as? String }.map { "/dev/" + $0.split(separator: "/").last! }
            guard !devices.isEmpty else { throw POSIXError(.ENODEV, userInfo: [NSLocalizedDescriptionKey: "no devices from diskutil"]) }
            guard #available(macOS 27, *) else { throw POSIXError(.ENOTSUP, userInfo: [NSLocalizedDescriptionKey: "mounting from the app needs macOS 27; use Disk Utility"]) }
            var mounted = 0
            for dev in devices {
                do {
                    let path = try await FSClient.shared.mountSingleVolume(resource: FSPathURLResource(url: URL(fileURLWithPath: dev), writable: false), bundleID: Self.moduleID, options: [])
                    mounted += 1
                    NSWorkspace.shared.open(path)
                } catch {   // slices that aren't ext: skip, anything else: report
                    let e = error as NSError
                    let notExt = e.domain == NSPOSIXErrorDomain && e.code == ENOENT || e.domain == FSKitErrorDomain && e.code == FSError.Code.resourceUnrecognized.rawValue
                    if !notExt { status = "\(dev): \(error.localizedDescription)" }
                }
            }
            status = mounted == 0 ? "no ext2/3/4 volume in \(url.lastPathComponent). \(status)" : "\(url.lastPathComponent): mounted \(mounted) volume(s)"
        } catch { status = "\(error)" }
        refresh()
    }

    func eject(_ volume: Volume) {
        do { _ = try shell("/usr/sbin/diskutil", ["unmount", volume.url.path]); status = "Ejected \(volume.url.lastPathComponent)" }
        catch { status = "\(error)" }
        refresh()
    }

    func shell(_ tool: String, _ args: [String]) throws -> Data {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw POSIXError(.init(rawValue: p.terminationStatus) ?? .EIO, userInfo: [NSLocalizedDescriptionKey: "\(tool) exited \(p.terminationStatus)"]) }
        return data
    }
}

struct VolumesView: View {
    @StateObject private var model = Model()

    var body: some View {
        NavigationStack {
            List {
                if model.volumes.isEmpty {
                    ContentUnavailableView("No ext volumes", systemImage: "externaldrive", description: Text("Open a .img disk image or plug in a disk."))
                }
                ForEach(model.volumes) { v in
                    Button { NSWorkspace.shared.open(v.url) } label: { Label(v.url.lastPathComponent, systemImage: "externaldrive") }
                        .swipeActions { Button("Eject", role: .destructive) { model.eject(v) } }
                }
            }
            .navigationTitle("Voltara")
            .toolbar {
                ToolbarItemGroup {
                    Button { model.importing = true } label: { Label("Open image…", systemImage: "folder") }
                    if #available(macOS 27, *) { Button { FSClient.shared.openFileSystemExtensionsSettings() } label: { Label("Module settings", systemImage: "gearshape") } }
                    Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    if let enabled = model.moduleEnabled { Label(enabled ? "module enabled" : "module disabled", systemImage: enabled ? "checkmark.circle" : "exclamationmark.triangle") }
                    Spacer(); Text(model.status).lineLimit(2)
                }.font(.footnote).padding(8)
            }
            .fileImporter(isPresented: $model.importing, allowedContentTypes: [.data]) { result in
                if case .success(let url) = result { Task { await model.openImage(url) } }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didMountNotification)) { _ in model.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didUnmountNotification)) { _ in model.refresh() }
        }
    }
}
