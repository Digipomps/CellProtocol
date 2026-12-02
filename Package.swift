// swift-tools-version:5.9
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "CellProtocol",
    platforms: [
        .macOS(.v13), .iOS(.v16), .tvOS(.v13)
    ],
    products: [
        // Products define the executables and libraries a package produces, and make them visible to other packages.
        .library(name: "CellBase", targets: ["CellBase"]),
        // Test doubles for packages that test against CellBase. Not for production targets.
        // Holds the in-memory CellStorage, the group entity's test host with its own clock,
        // the accepting fresh-authentication verifier (AcceptingFreshAuthVerifier), and the
        // group test rig (IsolatedGroupTestNode: isolated resolvers on one in-memory storage,
        // restart, timeout). Besides CellBase and the test targets, only this target may name
        // CellBase's package-level test API, the clocked initialiser and the isolated resolver.
        .library(name: "CellBaseTestSupport", targets: ["CellBaseTestSupport"]),
        .library(name: "CellNearby", targets: ["CellNearby"]),
        .library(name: "CombineHelpers", targets: ["CombineHelpers"]),
        .library(name: "CodableHelpers", targets: ["CodableHelpers"]),
        .library(name: "CellApple", targets: ["CellApple"]),
        .library(name: "CellVapor", targets: ["CellVapor"]),
        .library(name: "HavenCoreSchemas", targets: ["HavenCoreSchemas"]),
        .library(name: "HavenPerspectiveSchemas", targets: ["HavenPerspectiveSchemas"]),
        .library(name: "TaxonomyResolver", targets: ["TaxonomyResolver"]),
        .library(name: "KeyPathResolver", targets: ["KeyPathResolver"]),
        .executable(name: "haven-commons", targets: ["HavenCommonsCLI"]),
        .executable(name: "skeleton-check", targets: ["SkeletonCheckCLI"]),
        .executable(name: "CellRuntimeBenchmarks", targets: ["CellRuntimeBenchmarks"]),
    ],
    dependencies: [
        .package(url: "https://github.com/krzyzanowskim/CryptoSwift.git", from: "1.4.1"),
        .package(url: "https://github.com/OpenCombine/OpenCombine.git", from: "0.13.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.5.2"),
        .package(url: "https://github.com/GiacomoLeopizzi/random-swift", from: "1.0.0"),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.0.1"),
        // CellVapor explicitly retains these products so SwiftPM cannot prune
        // their security floors when this package is consumed downstream.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.2"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.45.0"),
        .package(
            url: "https://github.com/Digipomps/FileUtils-c.git",
            exact: "2026.9.1"
        ),
        .package(url: "https://github.com/apple/swift-collections.git", "1.1.0" ..< "2.0.0"),
        .package(url: "https://github.com/attaswift/BigInt.git", from: "5.4.0"),
    ],
    targets: [
        .target(name: "CellNearby", path: "Packages/CellNearby/Sources/CellNearby", packageAccess: false),
        .testTarget(name: "CellNearbyTests", dependencies: ["CellNearby"], path: "Packages/CellNearby/Tests/CellNearbyTests"),
        .target(name: "CombineHelpers",
                dependencies: [
                    "OpenCombine",
                    .product(name: "OpenCombineFoundation", package: "OpenCombine"),
                    .product(name: "OpenCombineDispatch", package: "OpenCombine"),
                ],
                packageAccess: false),
        .target(name: "CodableHelpers", packageAccess: false),
        .target(
            name: "CellBase",
            dependencies: [
                "OpenCombine",
                .product(name: "OpenCombineFoundation", package: "OpenCombine"),
                .product(name: "OpenCombineDispatch", package: "OpenCombine"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Random", package: "random-swift"),
                .product(name: "CryptoSwift", package: "CryptoSwift"),
                .product(name: "Collections", package: "swift-collections"),
                .product(name: "BigInt", package: "bigint"),
                .target(name: "HavenCoreSchemas"),
                .target(name: "CombineHelpers"),
                .target(name: "CodableHelpers"),
                .target(name: "KeyPathResolver"),
            ]),
        .target(
            name: "CellBaseTestSupport",
            dependencies: [
                .target(name: "CellBase"),
            ]),
        .target(name: "CellApple",
                dependencies: [
                    .target(name: "CellBase"),
                    .target(name: "CombineHelpers"),
                    .target(name: "CodableHelpers"),
                    .product(name: "CFileUtils", package: "fileutils-c"),
                ],
                resources: [.copy("Resources/haven-localization.js"), .copy("Resources/haven-localization-NOTICES.txt")],
                // Only CellBase, CellBaseTestSupport and the test targets
                // take package access: CellBase's package-level test API
                // (the group entity's clocked test host) is out of reach of
                // every other target. The Linux gate checks the manifest
                // (Tests/Linux/PackageAccessCheck.swift).
                packageAccess: false),
        .target(name: "CellVapor",
                dependencies: [
                    .target(name: "CellBase"),
                    .product(name: "Crypto", package: "swift-crypto"),
                    .product(name: "Vapor", package: "vapor"),
                    .product(name: "NIOCore", package: "swift-nio"),
                    .product(name: "NIOSSL", package: "swift-nio-ssl"),
                    .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                    .product(name: "CFileUtils", package: "fileutils-c"),
                ],
                packageAccess: false),
        .target(
            name: "HavenCoreSchemas",
            path: "commons/schemas/haven.core/Sources/HavenCoreSchemas",
            packageAccess: false
        ),
        .target(
            name: "HavenPerspectiveSchemas",
            dependencies: [
                .target(name: "HavenCoreSchemas"),
            ],
            path: "commons/schemas/haven.perspective/Sources/HavenPerspectiveSchemas",
            packageAccess: false
        ),
        .target(
            name: "TaxonomyResolver",
            dependencies: [
                .target(name: "HavenCoreSchemas"),
            ],
            path: "commons/resolver/taxonomy-resolver/Sources/TaxonomyResolver",
            packageAccess: false
        ),
        .target(
            name: "KeyPathResolver",
            dependencies: [
                .target(name: "HavenCoreSchemas"),
                .target(name: "TaxonomyResolver"),
            ],
            path: "commons/resolver/keypath-resolver/Sources/KeyPathResolver",
            packageAccess: false
        ),
        .target(
            name: "PurposeInterestBenchmarkSupport",
            dependencies: [
                .target(name: "CellBase"),
                .target(name: "HavenPerspectiveSchemas"),
            ],
            path: "commons/benchmarks/purpose-interest/Sources/PurposeInterestBenchmarkSupport",
            packageAccess: false
        ),
        .executableTarget(
            name: "ReferenceLoadBenchmark",
            dependencies: [
                .target(name: "CellBase"),
            ],
            packageAccess: false
        ),
        .executableTarget(
            name: "SkeletonCheckCLI",
            dependencies: [
                .target(name: "CellBase"),
            ],
            packageAccess: false
        ),
        .executableTarget(
            name: "HavenCommonsCLI",
            dependencies: [
                .target(name: "KeyPathResolver"),
                .target(name: "PurposeInterestBenchmarkSupport"),
            ],
            path: "commons/cli/haven-commons/Sources/haven-commons",
            packageAccess: false
        ),
        .executableTarget(
            name: "CellRuntimeBenchmarks",
            dependencies: [
                .target(name: "CellBase"),
                .target(name: "CellVapor"),
            ],
            path: "Benchmarks/CellRuntimeBenchmarks",
            packageAccess: false
        ),
//        .target(name: "CellVaporV2",
//                dependencies: [
//                    .product(name: "Vapor", package: "vapor"),
//                ]),
        .testTarget(
            name: "CellBaseTests",
            dependencies: [
                "CellBase",
                .target(name: "CellBaseTestSupport"),
                .target(name: "CodableHelpers"),
                .target(name: "HavenPerspectiveSchemas"),
                .target(name: "PurposeInterestBenchmarkSupport"),
                "CellApple",
                .target(name: "CellVapor", condition: .when(platforms: [.macOS])),
            ],
            exclude: ["Fixtures", "GroupEntity/Fixtures"]
        ),
        .testTarget(
            name: "HavenCommonsTests",
            dependencies: [
                .target(name: "TaxonomyResolver"),
                .target(name: "KeyPathResolver"),
                .target(name: "HavenPerspectiveSchemas"),
            ],
            path: "Tests/HavenCommonsTests"
        ),
    ]
)
