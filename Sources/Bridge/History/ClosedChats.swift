import SwiftUI

/// A Claude chat whose tab was closed, with enough to pick it back up where it ran.
struct ClosedChat: Codable, Identifiable {
    var id = UUID()
    /// Tab name at the moment it was closed.
    var title: String
    /// The name the tab had been given by hand, if any; restored on resume.
    var customTitle: String?
    /// Folder Claude was running in. `claude --resume` only finds the session from there.
    var cwd: String?
    var closedAt: Date
    var claude: ClaudeResume

    /// Which Claude profile ran it: `claude`, or e.g. `claude-s2` for `CLAUDE_CONFIG_DIR=~/.claude-s2`.
    var profile: String {
        guard let dir = claude.configDir, !dir.isEmpty else { return "claude" }
        var name = (dir as NSString).lastPathComponent
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? "claude" : name
    }
}

/// Bridge's own list of closed chats, shared by every window. Removing an entry only forgets it here;
/// Claude's transcripts in `~/.claude*` are never touched.
@MainActor
@Observable
final class ClosedChatStore {
    static let shared = ClosedChatStore()
    private static let limit = 300
    private(set) var chats: [ClosedChat] = []

    private init() {
        if let data = try? Data(contentsOf: BridgePaths.closedChatsFile),
           let saved = try? JSONDecoder().decode([ClosedChat].self, from: data) {
            chats = saved
        }
    }

    /// Adds `chat` at the top, replacing any older entry for the same Claude session.
    func record(_ chat: ClosedChat) {
        if let id = chat.claude.sessionId {
            chats.removeAll { $0.claude.sessionId == id && $0.claude.configDir == chat.claude.configDir }
        }
        chats.insert(chat, at: 0)
        if chats.count > Self.limit { chats.removeLast(chats.count - Self.limit) }
        save()
    }

    func remove(_ id: UUID) {
        chats.removeAll { $0.id == id }
        save()
    }

    private func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(chats) { try? data.write(to: BridgePaths.closedChatsFile, options: .atomic) }
    }
}

struct HistoryPanel: View {
    static let width: CGFloat = 280
    var onResume: (ClosedChat) -> Void
    var onClose: () -> Void

    var body: some View {
        let chats = ClosedChatStore.shared.chats
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("History").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 22, height: 22)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Hide history")
            }
            .padding(.leading, 14).padding(.trailing, 8)
            .frame(height: 34)
            Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1)
            if chats.isEmpty {
                VStack(spacing: 6) {
                    Text("No closed chats yet").font(.system(size: 13, weight: .medium))
                    Text("When you close a tab that ran Claude, it lands here so you can pick it back up.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(chats) { chat in
                            HistoryRow(chat: chat, onResume: onResume)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .trailing) { Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1) }
    }
}

private struct HistoryRow: View {
    private static let ages: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    var chat: ClosedChat
    var onResume: (ClosedChat) -> Void
    @State private var hovering = false

    var body: some View {
        let folder = chat.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? ""
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(chat.title).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.tail)
                HStack(spacing: 6) {
                    Text(chat.profile).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                        .fixedSize()
                    Text(folder).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                }
                Text(Self.ages.localizedString(for: chat.closedAt, relativeTo: Date()))
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 2)
            if hovering {
                Button(action: { ClosedChatStore.shared.remove(chat.id) }) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 16, height: 16)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Remove from Bridge's history. The chat itself stays in Claude.")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering ? Color.primary.opacity(0.05) : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { onResume(chat) }
        .help("Resume in \(folder.isEmpty ? "its folder" : folder)")
        .contextMenu {
            Button("Resume Chat") { onResume(chat) }
            Button("Remove from History") { ClosedChatStore.shared.remove(chat.id) }
        }
    }
}
