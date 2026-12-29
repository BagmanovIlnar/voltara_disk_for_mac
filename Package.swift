// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Voltara",
    platforms: [.macOS(.v26)],   // FSKit needs 15.4; 26 keeps the manifest free of availability noise
    products: [.library(name: "VoltaraCore", targets: ["VoltaraCore"])],
    targets: [
        .target(name: "VoltaraCore"),
        // FSKit module sources; Xcode wraps them into VoltaraFS.appex (see project.yml). SwiftPM only type-checks them.
        .target(name: "VoltaraFS", dependencies: ["VoltaraCore"], exclude: ["Ext4Extension.swift"], linkerSettings: [.linkedFramework("FSKit"), .linkedFramework("ExtensionFoundation")]),
        .executableTarget(name: "voltara-ls", dependencies: ["VoltaraCore"]),
        // SwiftUI app; Xcode wraps it into Voltara.app (project.yml). Runs from SwiftPM too, minus the bundle niceties.
        .executableTarget(name: "voltara-app", dependencies: ["VoltaraCore"], path: "Sources/VoltaraApp", linkerSettings: [.linkedFramework("FSKit")]),
        // ponytail: hand-rolled checks because Command Line Tools ship no XCTest; swap for swift-testing once Xcode is in
        .executableTarget(name: "voltara-test", dependencies: ["VoltaraCore", "VoltaraFS"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
