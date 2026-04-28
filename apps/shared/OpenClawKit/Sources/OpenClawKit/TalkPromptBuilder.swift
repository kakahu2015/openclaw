public enum TalkPromptBuilder: Sendable {
    public static func build(
        transcript: String,
        interruptedAtSeconds: Double?,
        includeVoiceDirectiveHint: Bool = true
    ) -> String {
        transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
