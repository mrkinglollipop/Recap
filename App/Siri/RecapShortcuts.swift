import AppIntents

struct RecapShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ReadDayRecapIntent(),
            phrases: ["Read today's \(.applicationName)", "What happened today in \(.applicationName)"],
            shortTitle: "Read Day Recap",
            systemImageName: "text.alignleft"
        )
        AppShortcut(
            intent: KeyDetailsForDayIntent(),
            phrases: ["What were the key details today in \(.applicationName)", "Key details in \(.applicationName)"],
            shortTitle: "Key Details",
            systemImageName: "star"
        )
        // Key Details uses one of the ten shortcut slots; Follow-ups for Day stays available in Shortcuts.
        AppShortcut(
            intent: FollowUpsIntent(),
            phrases: ["What did I promise \(\.$person) in \(.applicationName)", "Follow-ups for \(\.$person) in \(.applicationName)"],
            shortTitle: "Follow-ups for Person",
            systemImageName: "text.bubble"
        )
        AppShortcut(
            intent: AskRecapIntent(),
            phrases: ["Ask \(.applicationName)", "Ask \(.applicationName) a question"],
            shortTitle: "Question",
            systemImageName: "text.bubble"
        )
        AppShortcut(
            intent: PauseRecordingIntent(),
            phrases: ["Pause \(.applicationName)", "Stop recording in \(.applicationName)"],
            shortTitle: "Pause Recording",
            systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: ResumeRecordingIntent(),
            phrases: ["Resume \(.applicationName)", "Start recording in \(.applicationName)"],
            shortTitle: "Resume Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: OpenPersonIntent(),
            phrases: ["Open \(\.$target) in \(.applicationName)"],
            shortTitle: "Open Person",
            systemImageName: "person"
        )
        AppShortcut(
            intent: OpenTopicIntent(),
            phrases: ["Open \(\.$target) in \(.applicationName)"],
            shortTitle: "Open Topic",
            systemImageName: "text.bubble"
        )
    }
}
