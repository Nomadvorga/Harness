// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Harness",
    platforms: [.macOS(.v13), .iOS("26.0")],
    products: [.library(name: "HarnessCore", targets: ["HarnessCore"])],
    dependencies: [],
    targets: [
        .target(name: "HarnessCore", path: "Harness/Core", resources: [.copy("Resources/Skills")]),
        .testTarget(name: "HarnessCoreTests", dependencies: ["HarnessCore"], path: "Tests/HarnessCoreTests")
    ],
    swiftLanguageVersions: [.v5]
)
