import SwiftUI

struct ClaudeActivityList: View {
    @ObservedObject var feed: ClaudeFeedClient
    @State private var showAll = false
    var body: some View {
        Text("Claude activity").font(.headline).accessibilityAddTraits(.isHeader)
        if feed.activity.isEmpty { Text("Changes from Claude will appear here.").foregroundStyle(.recapQuiet) }
        ForEach(showAll ? feed.activity : Array(feed.activity.prefix(3))) { item in
            VStack(alignment:.leading,spacing:6) {
                Text(item.title).fixedSize(horizontal:false,vertical:true)
                Text(item.attribution).font(.caption).foregroundStyle(.recapQuiet)
                if let reason = item.undoReason { Text(reason).font(.caption).foregroundStyle(.recapQuiet) }
                if !item.undone && item.undoReason == nil {
                    Button { Task { await feed.undo(item) } } label: {
                        Text("Undo").frame(minWidth:44,minHeight:44)
                    }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Undo \(item.title)")
                        .accessibilityHint("Restores the value before this change and updates the copy in Claude")
                        .disabled(feed.busy)
                }
            }.accessibilityElement(children:.contain)
        }
        if feed.activity.count > 3 {
            Button(showAll ? "Show recent activity" : "Show all activity") { showAll.toggle() }
        }
        if let message = feed.message {
            Text(message).foregroundStyle(.recapQuiet)
            Button("Try receiving again") { Task { await feed.refresh() } }.disabled(feed.busy)
        }
    }
}

/// Observes MCP3's switch, while the account modifier still owns binding that session.
struct ClaudeFeedLifecycle: ViewModifier {
    @ObservedObject var uploader: MirrorUploader
    func body(content: Content) -> some View {
        content.task(id:uploader.enabled) {
            if uploader.enabled { _ = await ClaudeFeedRuntime.wake() }
            else { ClaudeFeedRuntime.shared?.cancel(); await ClaudeFeedRuntime.schedule() }
        }
    }
}
