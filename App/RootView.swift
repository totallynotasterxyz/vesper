import SwiftUI

enum RootTab: Hashable {
    case access
    case mods
    case blacklist
}

/// Root shell: a native TabView so iOS 26 gives Vesper the real system
/// Liquid Glass tab bar, with a plain dark tab bar on older releases.
struct RootView: View {
    @EnvironmentObject private var access: AccessModel
    @State private var tab: RootTab = .access

    var body: some View {
        TabView(selection: $tab) {
            AccessTab()
                .tabItem { Label("Access", systemImage: "bolt.fill") }
                .tag(RootTab.access)

            ModsTab()
                .tabItem { Label("Mods", systemImage: "slider.horizontal.3") }
                .tag(RootTab.mods)

            BlacklistTab()
                .tabItem { Label("Blacklist", systemImage: "shield.lefthalf.filled") }
                .tag(RootTab.blacklist)
        }
        .tint(VColor.copper)
        .preferredColorScheme(.dark)
        .onChange(of: access.isReady) { _, ready in
            if ready {
                MisDBLocations.invalidateDiscoveryCache()
            }
        }
    }
}
