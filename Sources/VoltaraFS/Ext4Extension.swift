import FSKit

/// Entry point of VoltaraFS.appex. ExtensionFoundation boots the process and serves `fileSystem`; `Info.plist` only names the extension point.
/// Excluded from the SwiftPM target (it would define `main` for every executable linking the module); Xcode compiles the whole folder.
@main
struct Ext4Extension: UnaryFileSystemExtension {
    let fileSystem = Ext4FileSystem()
}
