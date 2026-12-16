// swift-tools-version: 5.9
import PackageDescription

// On-device dictation for the iOS app, as the light iPhone app (ios-shell) did it: typhoon-speech.js stands in for the
// page's SpeechRecognition and routes each take by language (models.json); sherpa-onnx models such as Typhoon (Thai)
// and Parakeet (English) run here, the rest stay with Apple's recognizer. Run ./fetch.sh first: it puts the prebuilt
// sherpa-onnx and onnxruntime in vendor/ and the models in Resources/model/.
let package = Package(
    name: "OvisSpeechCore",
    platforms: [.iOS(.v15)],
    products: [.library(name: "OvisSpeech", targets: ["OvisSpeech"])],
    targets: [
        .binaryTarget(name: "SherpaOnnx", path: "vendor/sherpa-onnx.xcframework"),
        .binaryTarget(name: "OnnxRuntime", path: "vendor/onnxruntime.xcframework"),
        .target(
            name: "OvisSpeech",
            dependencies: ["SherpaOnnx", "OnnxRuntime"],
            resources: [.copy("Resources")],
            cSettings: [.headerSearchPath("../../vendor/sherpa-onnx.xcframework/ios-arm64/Headers")],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreML"),
                .linkedFramework("WebKit"),
                .linkedFramework("UIKit")
            ]
        )
    ]
)
