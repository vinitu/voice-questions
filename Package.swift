// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VoiceQuestions",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "voice-questions", targets: ["VoiceQuestionsCLI"]),
        .executable(name: "VoiceQuestions", targets: ["VoiceQuestionsApp"]),
    ],
    targets: [
        .executableTarget(name: "VoiceQuestionsCLI"),
        .executableTarget(name: "VoiceQuestionsApp"),
    ]
)
