import SwiftUI

@main
struct VesperApp: App {
    @StateObject private var access = AccessModel()
    @StateObject private var blacklist = BlacklistStore()
    @StateObject private var misdb = MisDBStore()
    @StateObject private var prefs = PrefsStore()
    @StateObject private var launchd = LaunchdStore()
    @StateObject private var appLimit = AppLimitStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(access)
                .environmentObject(blacklist)
                .environmentObject(misdb)
                .environmentObject(prefs)
                .environmentObject(launchd)
                .environmentObject(appLimit)
        }
    }
}
