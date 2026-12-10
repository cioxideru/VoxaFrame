import Foundation

// MARK: - ChannelSearchFilter
//
// The text filter of the Channels list: a channel matches when its name contains the query,
// ignoring case and diacritics ("cafe" finds "Café"). A blank query keeps every channel.

public enum ChannelSearchFilter {
    public static func filter(_ channels: [Channel], query: String) -> [Channel] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return channels }
        return channels.filter {
            $0.title.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}
