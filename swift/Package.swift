// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "parallax", platforms: [.iOS("26.0")], products: [.library(name: "ParallaxKit", targets: ["ParallaxKit"])], targets: [.target(name: "ParallaxKit", path: "Sources/ParallaxKit")])
