// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "MelismaKit",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "MelismaModel", targets: ["MelismaModel"]),
        .library(name: "MelismaKit", targets: ["MelismaKit"]),
        .library(name: "MelismaFormats", targets: ["MelismaFormats"]),
        .library(name: "MelismaBackground", targets: ["MelismaBackground"]),
        .library(name: "MelismaControls", targets: ["MelismaControls"]),
        .library(name: "MelismaStage", targets: ["MelismaStage"]),
    ],
    targets: [
        .target(name: "MelismaModel", resources: [.copy("PrivacyInfo.xcprivacy")]),
        .target(name: "MelismaTTML", dependencies: ["MelismaModel"]),
        .target(name: "MelismaKit", dependencies: ["MelismaModel", "MelismaTTML"], resources: [.copy("Shaders"), .copy("PrivacyInfo.xcprivacy")]),
        .target(name: "MelismaStage", dependencies: ["MelismaKit", "MelismaBackground"], resources: [.copy("PrivacyInfo.xcprivacy")]),
        .target(name: "MelismaFormats", dependencies: ["MelismaModel", "MelismaTTML"], resources: [.copy("PrivacyInfo.xcprivacy")]),
        .target(name: "MelismaBackground", resources: [.copy("Shaders"), .copy("PrivacyInfo.xcprivacy")]),
        .target(name: "MelismaControls", resources: [.copy("PrivacyInfo.xcprivacy")]),
        // Sylara local patch: 仅声明 App 使用的库 target，移除上游 demo/bench/test
        // target（本地包未拷贝 Tests/，否则 Xcode 解析包图会因缺失目录报 exit 74）。
    ],
    swiftLanguageModes: [.v5]
)
