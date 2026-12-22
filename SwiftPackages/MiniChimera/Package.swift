// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "MiniChimera",
    products: [
        .library(
            name: "MiniChimeraAU",
            type: .dynamic,
            targets: [ "MiniChimeraAU" ]
        ),
    ],
    targets: [
        .target(name: "ChimeraCore"),
        .testTarget(
            name: "ChimeraCoreTests",
            dependencies: [ "ChimeraCore" ]
        ),
        .target(name: "ChimeraEngine"),
        .target(name: "ChimeraBridge"),
        .target(
            name: "ChimeraUI",
            dependencies: [ "ChimeraEngine" ]
        ),
        .target(
            name: "ChimeraAudio",
            dependencies: [
                "ChimeraCore",
                "ChimeraEngine",
                "ChimeraBridge"
            ]
        ),
        .testTarget(
            name: "ChimeraAudioTests",
            dependencies: [
                "ChimeraAudio",
                "ChimeraCore",
                "ChimeraEngine",
                "ChimeraBridge"
            ]
        ),
        .target(name: "ChimeraComponent"),
        .target(
            name: "MiniChimeraAU",
            dependencies: [
                "ChimeraAudio",
                "ChimeraCore",
                "ChimeraEngine",
                "ChimeraBridge",
                "ChimeraUI",
                "ChimeraComponent"
            ]
        ),
        .testTarget(
            name: "MiniChimeraAUTests",
            dependencies: [
                "MiniChimeraAU",
                "ChimeraCore",
                "ChimeraEngine",
                "ChimeraBridge",
                "ChimeraComponent"
            ]
        ),
    ]
)
