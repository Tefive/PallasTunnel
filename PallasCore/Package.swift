// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PallasCore",
    platforms: [.iOS(.v14)],
    products: [
        .library(name: "PallasCore", targets: ["PallasCore"])
    ],
    dependencies: [
        // 复用 minimuxer 自带的 DeviceGateway 包（vendor 由 CI 克隆），
        // 其 libimobiledevice 二进制只处理一次，避免 Multiple commands produce。
        .package(path: "../vendor/minimuxer/DeviceGateway")
    ],
    targets: [
        .target(
            name: "CPallas",
            dependencies: [
                .product(name: "LibimobiledeviceGateway", package: "MinimuxerGateway")
            ],
            path: "Sources/CPallas",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PallasCore",
            dependencies: ["CPallas"],
            path: "Sources/PallasCore"
        )
    ]
)