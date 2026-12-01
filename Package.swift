// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Electricitree",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "ElectricitreeKit", targets: ["ElectricitreeKit"]),
        .executable(name: "Electricitree", targets: ["Electricitree"]),
        .executable(name: "lightctl", targets: ["lightctl"]),
    ],
    targets: [
        .target(name: "ElectricitreeKit"),
        .executableTarget(name: "Electricitree", dependencies: ["ElectricitreeKit"]),
        .executableTarget(name: "lightctl", dependencies: ["ElectricitreeKit"]),
        .testTarget(name: "ElectricitreeKitTests", dependencies: ["ElectricitreeKit"]),
    ]
)
