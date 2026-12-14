// swift-tools-version: 5.10
import PackageDescription

let package = Package(
  name: "BeyPassBLE",
  platforms: [
    .iOS(.v17),
    .macOS(.v14),
  ],
  products: [
    .library(
      name: "BeyPassBLE",
      targets: ["BeyPassBLE"]
    ),
    .executable(
      name: "beypass-probe",
      targets: ["beypass-probe"]
    ),
  ],
  targets: [
    .target(
      name: "BeyPassBLE",
      path: "Sources/BeyPassBLE"
    ),
    .executableTarget(
      name: "beypass-probe",
      path: "Sources/beypass-probe"
    ),
    .testTarget(
      name: "BeyPassBLETests",
      dependencies: ["BeyPassBLE"],
      path: "Tests/BeyPassBLETests"
    ),
  ]
)
