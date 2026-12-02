// swift-tools-version:5.9
// RNNoise 0.2 (https://github.com/xiph/rnnoise, BSD 3-clause, see COPYING)
// with its trained model, built from source for the iPhone app: the same
// files as the desktop's rnnoise/ folder, so both clean up a microphone
// exactly the same way. VoiceEngine.swift uses its C API (`import RNNoise`).
import PackageDescription

let package = Package(
    name: "RNNoise",
    // (.v18 only exists from tools version 6.0; the app itself sets 18.)
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "RNNoise", targets: ["RNNoise"]),
    ],
    targets: [
        .target(
            name: "RNNoise",
            path: "Sources/RNNoise",
            publicHeadersPath: "include",
            cSettings: [
                .define("RNNOISE_BUILD"),
                .headerSearchPath("."),
                // Optimised even in Debug builds: unoptimised, the neural
                // network costs several times more of the phone's processor
                // for every 10 ms of microphone. -w: it's not our code to
                // tidy (the desktop builds it the same way).
                .unsafeFlags(["-O2", "-w"]),
            ]
        ),
    ]
)
