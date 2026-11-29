import Foundation

/// Cleans raw transcript text for review and export. `DictationTranscriber`
/// appends dictation-command markup (a literal `{⏎}` block) and stray
/// separators to attributed finals; nothing of that belongs in the reviewed
/// answer text.
public enum TranscriptCleaner {
    public static func clean(_ raw: String) -> String {
        let withoutMarkup = raw
            .replacingOccurrences(of: "{", with: " ")
            .replacingOccurrences(of: "}", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        // Collapse runs of whitespace and trim edges.
        let collapsed = withoutMarkup
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        return collapsed.joined(separator: " ")
    }
}

/// Decides which input device a session should use this launch. The stored
/// uid wins while such a device is present; otherwise the system default wins;
/// with no marked default the first listed device is used. Pure so it can be
/// tested.
public func resolveDeviceUID(
    stored: String?, availableDevices: [(uid: String, name: String, isDefault: Bool)]
) -> (uid: String, name: String, isDefault: Bool)? {
    if !availableDevices.isEmpty {
        if let stored, let match = availableDevices.first(where: { $0.uid == stored }) {
            return match
        }
        return availableDevices.first(where: { $0.isDefault }) ?? availableDevices.first
    }
    return nil
}
