// swift-tools-version: 6.2
import PackageDescription

let runtime: Target.Dependency = .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")
let http: Target.Dependency = .product(name: "HTTPTypes", package: "swift-http-types")
let kouch: Target.Dependency = .product(name: "Kouch", package: "kouch")

let package = Package(
    name: "GoodBaseSwift",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "GoodBaseAPI", targets: ["GoodBaseAPI"]),
        .library(name: "GoodBaseScope", targets: ["GoodBaseScope"]),
        .library(name: "GoodBaseMobile", targets: ["GoodBaseMobile"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-urlsession", exact: "1.4.0"),
        .package(url: "https://github.com/knocklabs/PhoenixNectar", exact: "0.2.0"),
        .package(url: "https://github.com/apple/swift-openapi-generator", exact: "1.14.4"),
        .package(url: "https://github.com/apple/swift-openapi-runtime", exact: "1.13.4", traits: []),
        .package(url: "https://github.com/apple/swift-http-types", from: "1.7.0"),
        .package(url: "https://github.com/jonathangaldino/kouch", exact: "0.1.0"),
    ],
    targets: [
        .target(
            name: "GoodBaseScope",
            dependencies: [runtime, http, kouch]
        ),
        .target(
            name: "GoodBaseAPI",
            dependencies: [runtime, http, kouch, "GoodBaseScope"],
            plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
        ),
        .target(
            name: "GoodBaseMobile",
            dependencies: [
                "GoodBaseAPI",
                "GoodBaseScope",
                runtime,
                http,
                kouch,
                .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession"),
                .product(name: "PhoenixNectar", package: "PhoenixNectar"),
            ]
        ),
        .testTarget(
            name: "GoodBaseAPITests",
            dependencies: ["GoodBaseAPI", "GoodBaseScope", "GoodBaseMobile", runtime, http, kouch],
            resources: [.copy("Fixtures")]
        ),
    ]
)
