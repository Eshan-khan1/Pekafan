// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "Pekafan",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "Pekafan", targets: ["Pekafan"])
  ],
  dependencies: [
    // Exact pin: the LocalProcessTerminalViewDelegate API differs between
    // 1.20 and 1.99; 1.99.x needs Swift 6.2+ (Xcode 26).
    .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.1"),
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0")
  ],
  targets: [
    .target(
      name: "PekafanCore",
      path: "Sources/PekafanCore"
    ),
    .executableTarget(
      name: "Pekafan",
      dependencies: ["SwiftTerm", "PekafanCore", "Sparkle"],
      path: "Sources/Pekafan",
      resources: [
        .copy("Resources/macmon"),
        .copy("Resources/macmon10")
      ]
    ),
    .testTarget(
      name: "PekafanTests",
      dependencies: ["PekafanCore"]
    )
  ]
)
