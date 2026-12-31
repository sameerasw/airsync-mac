// swift-tools-version: 6.0
import PackageDescription
import Foundation

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let libDir = "\(packageDir)/Lib"

let package = Package(
    name: "PhoneLinkEngine",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PhoneLinkEngine",
            targets: ["PhoneLinkEngine"]
        ),
        .library(
            name: "PhoneLinkKit",
            targets: ["PhoneLinkKit"]
        )
    ],
    targets: [
        .target(
            name: "PhoneLinkEngineFFI",
            path: "Sources/PhoneLinkEngineFFI",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PhoneLinkEngine",
            dependencies: ["PhoneLinkEngineFFI"],
            path: "Sources/PhoneLinkEngine",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(libDir)", "-lphonelink_engine", "-liconv"])
            ]
        ),
        .target(
            name: "PhoneLinkKit",
            dependencies: ["PhoneLinkEngine"],
            path: "Sources/PhoneLinkKit"
        )
    ]
)
