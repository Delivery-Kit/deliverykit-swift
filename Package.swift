// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeliveryKitLicensing",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "DeliveryKitLicensing", targets: ["DeliveryKitLicensing"]),
    ],
    targets: [
        .target(
            name: "DeliveryKitLicensing",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        .testTarget(
            name: "DeliveryKitLicensingTests",
            dependencies: ["DeliveryKitLicensing"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
