import SwiftUI

@main
struct VesperApp: App {
    @StateObject private var access = AccessModel()
    @StateObject private var blacklist = BlacklistStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(access)
                .environmentObject(blacklist)
        }
    }
}
