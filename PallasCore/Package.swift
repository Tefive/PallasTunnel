// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PallasCore",
    platforms: [.iOS(.v14)],
    products: [
        .library(name: "PallasCore", targets: ["PallasCore"])
    ],
    targets: [
        // 与 minimuxer/DeviceGateway 同一份预编译 libimobiledevice（含 mobilebackup2 C 接口）。
        // 同进程内 minimuxer 已 setenv USBMUXD_SOCKET_ADDRESS 指向假 usbmuxd，
        // 故本库所有连接自动走回环隧道。
        .binaryTarget(
            name: "PallasImobiledevice",
            url: "https://github.com/SideStore/libimobiledevice-xcframework/releases/download/1.4.0-ss-0f88f7b/libimobiledevice.xcframework.zip",
            checksum: "7ccbdd56b074807461fc43d2e32ba92f20df2501a6c14cf9f64a917e7f3fe6e7"
        ),
        .target(
            name: "CPallas",
            dependencies: ["PallasImobiledevice"],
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