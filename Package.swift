// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VoiceQuestions",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "voice-questions", targets: ["VoiceQuestionsCLI"]),
        .executable(name: "VoiceQuestions", targets: ["VoiceQuestionsApp"]),
        .library(name: "VoiceQuestionsCore", targets: ["VoiceQuestionsCore"]),
    ],
    targets: [
        .target(name: "VoiceQuestionsCore"),
        .executableTarget(
            name: "VoiceQuestionsCLI",
            dependencies: ["VoiceQuestionsCore"]
        ),
        .executableTarget(
            name: "VoiceQuestionsApp",
            dependencies: ["VoiceQuestionsCore"]
        ),
        .executableTarget(
            name: "VoiceQuestionsTestRunner",
            dependencies: ["VoiceQuestionsCore"],
            path: "Tests/VoiceQuestionsTestRunner"
        ),
    ]
)
