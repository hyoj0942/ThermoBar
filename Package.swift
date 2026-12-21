// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ThermoBar",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ThermalKit", targets: ["ThermalKit"]),
        .executable(name: "tbctl", targets: ["tbctl"]),
        .executable(name: "ThermoBar", targets: ["ThermoBarApp"]),
        .executable(name: "ThermoBarHelper", targets: ["ThermoBarHelper"]),
    ],
    targets: [
        .target(
            name: "CThermalBridge",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .target(name: "ThermalKit", dependencies: ["CThermalBridge"]),
        .target(name: "FanControlKit", dependencies: ["ThermalKit"]),
        .executableTarget(name: "tbctl", dependencies: ["ThermalKit", "FanControlKit"]),
        .executableTarget(name: "ThermoBarHelper", dependencies: ["ThermalKit", "FanControlKit"]),
        .executableTarget(name: "ThermoBarApp", dependencies: ["ThermalKit"]),
        .testTarget(name: "ThermalKitTests", dependencies: ["ThermalKit", "FanControlKit"]),
    ]
)
