// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "March7thCoreContracts",
    products: [.library(name: "March7thCoreContracts", targets: ["March7thCoreContracts"])],
    targets: [
        .target(name: "March7thCoreContracts", path: "March7thiOS", sources: ["CoreModels.swift"]),
        .testTarget(name: "March7thCoreContractsTests",
                    dependencies: ["March7thCoreContracts"],
                    path: "Tests/CoreContracts"),
    ]
)
