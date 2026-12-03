import AppKit
import CDKit
import SwiftUI

@main
struct CDPlayerApp: App {
    @NSApplicationDelegateAdaptor(PlayerAppDelegate.self) private var appDelegate

    var body: some Scene {
        // Only carries the menu commands. SwiftUI opens the first scene at launch
        // once a Window scene exists, so suppress this placeholder's empty window.
        Settings { EmptyView() }
            .defaultLaunchBehavior(.suppressed)
            .commands {
                PlayerCommands(
                    player: appDelegate.player, transparency: appDelegate.transparency,
                    appearance: appDelegate.appearance
                )
            }
        Window("Playback Extensions", id: "playback-extensions") {
            PlaybackExtensionsView(manager: appDelegate.extensionManager)
        }
    }
}
