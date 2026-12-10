import SmartTubeIOSCore
import SwiftUI

// MARK: - ChannelListView
//
// Displays the list of channels the authenticated user subscribes to.
// Shown when the "Channels" chip is selected in the Home chip bar.
// Mirrors the Android ChannelsBrowseFragment channel row layout.

struct ChannelListView: View {
    let channels: [Channel]
    /// Search text of the name filter. HomeView owns it, so it survives a reload that swaps this list
    /// for a spinner and a trip to a channel page and back.
    @Binding var query: String
    let changingIDs: Set<String>
    let onSelect: (Channel) -> Void
    let onUnsubscribe: (Channel) async -> Void
    let onRefresh: () async -> Void
    @State private var pendingRemoval: Channel?
    @State private var confirmUnsubscribe = false
    #if os(tvOS)
    @FocusState private var focusedChannelId: String?
    #endif

    var body: some View {
        #if os(tvOS)
        VStack(spacing: VFSpace.s16) {
            ChannelSearchField(query: $query)
                .focusSection()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleChannels) { channel in
                        row(channel)
                        Divider()
                            .padding(.leading, VFSpace.s48 + VFSpace.s24)
                    }
                }
            }
            .overlay {
                if visibleChannels.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .accessibilityIdentifier(AccessibilityID.subscriptionSearchEmpty)
                }
            }
            .focusSection()
        }
        .confirmationDialog("Unsubscribe?", isPresented: $confirmUnsubscribe, titleVisibility: .visible) {
            confirmationButtons
        } message: {
            Text(pendingRemoval?.title ?? "")
        }
        #else
        VStack(spacing: 0) {
            ChannelSearchField(query: $query)
            channelList
        }
        #endif
    }

    private var visibleChannels: [Channel] {
        ChannelSearchFilter.filter(channels, query: query)
    }

    #if !os(tvOS)
    private var channelList: some View {
        List(visibleChannels) { channel in
            row(channel)
                .listRowInsets(EdgeInsets(top: 0, leading: VFSpace.s16, bottom: 0, trailing: VFSpace.s16))
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button {
                        requestRemoval(channel)
                    } label: {
                        Label("Unsubscribe", systemImage: AppSymbol.personCircleMinus)
                    }
                    .tint(VFColor.destructiveFill)
                    .disabled(changingIDs.contains(channel.id))
                }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
        .overlay {
            if visibleChannels.isEmpty {
                ContentUnavailableView.search(text: query)
                    .accessibilityIdentifier(AccessibilityID.subscriptionSearchEmpty)
            }
        }
        .refreshable { await onRefresh() }
        .accessibilityIdentifier(AccessibilityID.subscriptionList)
        .confirmationDialog("Unsubscribe?", isPresented: $confirmUnsubscribe, titleVisibility: .visible) {
            confirmationButtons
        } message: {
            Text(pendingRemoval?.title ?? "")
        }
    }
    #endif

    private func row(_ channel: Channel) -> some View {
        HStack(spacing: VFSpace.s12) {
            Button {
                onSelect(channel)
            } label: {
                ChannelListRow(channel: channel)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(changingIDs.contains(channel.id))
            .accessibilityIdentifier(AccessibilityID.subscriptionRow(channel.id))
            #if os(tvOS)
            .focused($focusedChannelId, equals: channel.id)
            #endif
            Button {
                requestRemoval(channel)
            } label: {
                Label("Unsubscribe", systemImage: AppSymbol.personCircleMinus)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: VFTarget.touch, minHeight: VFTarget.touch)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
            .disabled(changingIDs.contains(channel.id))
            .accessibilityLabel(Text("Unsubscribe from \(channel.title)"))
            .accessibilityIdentifier(AccessibilityID.subscriptionRemove(channel.id))
        }
    }

    private func requestRemoval(_ channel: Channel) {
        pendingRemoval = channel
        confirmUnsubscribe = true
    }

    @ViewBuilder
    private var confirmationButtons: some View {
        Button("Unsubscribe", role: .destructive) {
            if let channel = pendingRemoval { Task { await onUnsubscribe(channel) } }
        }
        .accessibilityIdentifier(AccessibilityID.subscriptionConfirm)
        Button("Cancel", role: .cancel) { pendingRemoval = nil }
            .accessibilityIdentifier(AccessibilityID.subscriptionCancel)
    }
}

// MARK: - ChannelSearchField

/// The name filter above the Channels list. An inline field rather than `.searchable`: Home hides its
/// navigation bar and the app's Search tab already owns the system search field. On tvOS it is the plain
/// focusable field (Select opens the system keyboard, which also clears it).
private struct ChannelSearchField: View {
    @Binding var query: String

    var body: some View {
        #if os(tvOS)
        field
        #else
        HStack(spacing: VFSpace.s8) {
            Image(systemName: AppSymbol.search)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            field
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Label {
                        Text("Clear search", bundle: .module)
                    } icon: {
                        Image(systemName: AppSymbol.xmarkCircle)
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: VFTarget.touch, minHeight: VFTarget.touch)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(AccessibilityID.subscriptionSearchClear)
            }
        }
        .frame(minHeight: VFTarget.touch)
        .padding(.leading, VFSpace.s12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: VFRadius.small, style: .continuous))
        .padding(.horizontal, VFSpace.s16)
        .padding(.vertical, VFSpace.s8)
        #endif
    }

    private var field: some View {
        TextField(text: $query, prompt: Text("Search channels", bundle: .module)) {
            Text("Search channels", bundle: .module)
        }
        .autocorrectionDisabled()
        .submitLabel(.search)
        .accessibilityIdentifier(AccessibilityID.subscriptionSearchField)
    }
}

// MARK: - ChannelListRow

private struct ChannelListRow: View {
    let channel: Channel

    var body: some View {
        HStack(spacing: VFSpace.s12) {
            avatar
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.title.isEmpty ? "Unknown channel" : channel.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let count = channel.subscriberCount {
                    Text(count)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Image(systemName: AppSymbol.chevronRight)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, VFSpace.s12)
    }

    @ViewBuilder
    private var avatar: some View {
        if let url = channel.thumbnailURL {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let img):
                    img.resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipShape(Circle())
                default:
                    avatarPlaceholder
                }
            }
            .frame(width: 48, height: 48)
        } else {
            avatarPlaceholder
        }
    }

    private var avatarPlaceholder: some View {
        Circle()
            .fill(Color.secondary.opacity(0.2))
            .frame(width: 48, height: 48)
            .overlay(
                Image(systemName: AppSymbol.personCircle)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            )
    }
}
