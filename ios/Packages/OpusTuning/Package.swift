// swift-tools-version:5.9
// Opus encoder settings the app sets through opus_encoder_ctl, a C
// variadic function Swift can't call. A few lines of C over the same
// libopus the app already uses (alta/swift-opus, at the same revision as
// project.yml, so there's only one copy).
import PackageDescription

let package = Package(
    name: "OpusTuning",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "OpusTuning", targets: ["OpusTuning"]),
    ],
    dependencies: [
        .package(url: "https://github.com/alta/swift-opus", revision: "6f3cb6bd3ffed1fe5f06d00a962d5c191a50daf8"),
    ],
    targets: [
        .target(
            name: "OpusTuning",
            dependencies: [.product(name: "Copus", package: "swift-opus")],
            path: "Sources/OpusTuning"
        ),
    ]
)
