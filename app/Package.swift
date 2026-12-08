// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FlightRunner",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "FlightRunner", targets: ["FlightRunner"])
    ],
    targets: [
        .executableTarget(
            name: "FlightRunner",
            path: "Sources",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("UserNotifications")
            ]
        )
    ]
)
