import AppKit
import SwiftUI
import UISupport
import UserNotifications

struct NotificationSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var authorization: UNAuthorizationStatus?

    var body: some View {
        @Bindable var settings = model.settings
        let notifiesAtAll = settings.notifiesWhenAttentionNeeded || settings.notifiesWhenFinished || settings.notifiesWhenExited
        Form {
            if let note = authorizationNote {
                Section {
                    LabeledContent {
                        if authorization == .notDetermined {
                            Button("Allow Notifications…", action: requestAuthorization)
                        } else {
                            Button("Open System Settings…", action: openSystemSettings)
                        }
                    } label: {
                        Label {
                            Text(note.title)
                            Text(note.detail)
                        } icon: {
                            Image(systemName: "bell.slash.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }

            Section {
                Toggle(isOn: $settings.notifiesWhenAttentionNeeded) {
                    Text("An agent needs you")
                    Text("Allow, Deny or Reply right from the notification.")
                }
                Toggle("An agent finishes a turn or is stopped by an error", isOn: $settings.notifiesWhenFinished)
                Toggle("A session exits", isOn: $settings.notifiesWhenExited)
            } header: {
                Text("Notify Me When")
            } footer: {
                Text("Only for sessions you aren't looking at. Click a notification to open its session.")
            }

            Section {
                Toggle("Play sound", isOn: $settings.playsNotificationSound)
                Toggle(isOn: $settings.suppressesNotificationsWhileActive) {
                    Text("Hold back while Archipel is in front")
                    Text("You still see island markers and the Dock count.")
                }
                Toggle(isOn: $settings.holdsNotificationsWhileSharingScreen) {
                    Text("Hold back while sharing your screen")
                    Text("Delivered as one summary afterwards. Covers mirroring, Screen Sharing and Zoom, not browser sharing.")
                }
            }
            .disabled(!notifiesAtAll)

            Section {
                Toggle(isOn: $settings.showsDockBadge) {
                    Text("Show count on Dock icon")
                    Text("The number of sessions waiting for you.")
                }
                Toggle(isOn: $settings.bouncesDockForAttention) {
                    Text("Bounce Dock icon when an agent needs you")
                    Text("Once, and only while Archipel is in the background.")
                }
                .accessibilityIdentifier("settings.bouncesDock")
            }

            // Live Activities came to the Mac with macOS 27.3.
            if #available(macOS 27.3, *) {
                Section {
                    Toggle(isOn: $settings.liveActivityEnabled) {
                        Text("Show a Live Activity while agents are busy")
                        Text("Appears in the menu bar while agents are working, waiting for you, or have finished something you haven't seen, and disappears once they're done. Lets you allow or deny requests without switching apps. While it shows, it drops down with the news instead of a notification.")
                    }
                    .accessibilityIdentifier("settings.liveActivity.enabled")
                } header: {
                    Text("Live Activity")
                }
            }

            if authorizationNote == nil {
                Section {
                    LabeledContent("Banner style, Focus and more are set in System Settings.") {
                        Button("Open System Settings…", action: openSystemSettings)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        // The first answer comes just after the pane opens and is no change to show.
        .transaction(value: authorization == nil) { $0.animation = nil }
        .motion(Motion.disclosure, value: authorizationNote != nil)
        .formStyle(.grouped)
        .task { await refreshAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshAuthorization() }
        }
    }

    private var authorizationNote: (title: String, detail: String)? {
        switch authorization {
        case .denied: (String(localized: "Notifications are off"), String(localized: "Turned off for Archipel in System Settings, so nothing below shows a banner."))
        case .notDetermined: (String(localized: "Not allowed yet"), String(localized: "macOS hasn't asked yet whether Archipel may send notifications."))
        default: nil
        }
    }

    private func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// System Settings does not list an app that has never asked, so the dialog has to come from here.
    private func requestAuthorization() {
        Task {
            await model.notifier.requestAuthorization()
            await refreshAuthorization()
        }
    }

    private func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

#if DEBUG
#Preview("Notifications") {
    NotificationSettingsView()
        .environment(AppModel.preview())
        // The size the Settings window gives each pane.
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 540)
}

#Preview("All notifications off") {
    let model = AppModel.preview()
    model.settings.notifiesWhenAttentionNeeded = false
    model.settings.notifiesWhenFinished = false
    model.settings.notifiesWhenExited = false
    return NotificationSettingsView()
        .environment(model)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 540)
}
#endif
