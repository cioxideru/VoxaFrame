import Foundation

// MARK: - Feed feedback notification names
//
// Posted by VideoCardView when the user selects a feed feedback action
// (Not Interested, Don't Like, Don't Recommend Channel).
// Defined here in SmartTubeIOSCore so ViewModels can observe without
// importing the SmartTubeIOS UI module.

public extension Notification.Name {
    /// Sent only after a subscription change succeeds; channel, subscribed and signedIn identify the change.
    static let subscriptionsDidChange = Notification.Name("com.smarttube.subscriptionsDidChange")
    /// Posted when a specific video should be removed from the current feed.
    /// userInfo key: "videoId" (String)
    static let hideVideoFromFeed = Notification.Name("com.smarttube.hideVideoFromFeed")
    /// Posted when all videos from a channel should be removed from the current feed.
    /// userInfo key: "channelId" (String)
    static let hideChannelFromFeed = Notification.Name("com.smarttube.hideChannelFromFeed")
    /// Posted by WatchLaterMembershipStore when this app adds or removes a Watch Later video,
    /// so an open Watch Later list updates without a refresh (#157).
    /// userInfo keys: "videoId" (String), "added" (Bool)
    static let watchLaterDidChange = Notification.Name("com.smarttube.watchLaterDidChange")
    /// Posted when a Watch Later list finished loading from YouTube (the Home tab or the playlist screen), so the
    /// opt-in Watch Later auto-download can look for new videos. No userInfo.
    static let watchLaterDidLoad = Notification.Name("com.smarttube.watchLaterDidLoad")
    /// Posted by InnerTubeAPI when its sign-in token is set or cleared, so work that waits for authenticated requests
    /// (the Watch Later auto-download) can retry. No userInfo.
    static let innerTubeAuthDidChange = Notification.Name("com.smarttube.innerTubeAuthDidChange")
    /// Posted by AuthService when the user switches to another channel (Brand Account) of the
    /// signed-in account, so signed-in screens reload under the new identity.
    static let activeChannelDidChange = Notification.Name("com.smarttube.activeChannelDidChange")
}
