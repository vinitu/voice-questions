import Darwin
import Foundation

let usage = """
Usage: voice-questions [--help | --version]

Voice Questions provides a native macOS window for answering an agent's questions.
This starter build supports help and version output.
"""

switch Array(CommandLine.arguments.dropFirst()) {
case [], ["--help"], ["-h"]:
    print(usage)
case ["--version"]:
    print("voice-questions 0.1.0")
default:
    let message = "Unknown arguments.\n\n\(usage)\n"
    FileHandle.standardError.write(Data(message.utf8))
    exit(EX_USAGE)
}
