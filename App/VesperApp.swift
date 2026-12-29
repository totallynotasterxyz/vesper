import SwiftUI

@main
struct VesperApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var access = AccessModel()
    @StateObject private var blacklist = BlacklistStore()
    @StateObject private var misdb = MisDBStore()
    @StateObject private var prefs = PrefsStore()
    @StateObject private var launchd = LaunchdStore()
    @StateObject private var appLimit = AppLimitStore()
    @StateObject private var passcodeTheme = PasscodeThemeStore()
    @StateObject private var cardOverwrite = CardOverwriteStore()
    @StateObject private var varClean = VarCleanStore()
    @StateObject private var systemTweaks = SystemTweaksStore()
    @StateObject private var daemonManager = DaemonManagerStore()
    @StateObject private var cacheCleaner = CacheCleanerStore()
    @StateObject private var deviceInfo = DeviceInfoStore()
    @StateObject private var backupBrowser = BackupBrowserStore()
    @StateObject private var appInspector = AppInspectorStore()
    @StateObject private var plistEditor = PlistEditorStore()
    @StateObject private var ringtoneManager = RingtoneManagerStore()
    @StateObject private var modPresets = ModPresetsStore()
    @StateObject private var pendingReboot = PendingRebootStore()
    @StateObject private var remoteProfile = RemoteProfileStore()
    @StateObject private var remoteCall = RemoteCallController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(access)
                .environmentObject(blacklist)
                .environmentObject(misdb)
                .environmentObject(prefs)
                .environmentObject(launchd)
                .environmentObject(appLimit)
                .environmentObject(passcodeTheme)
                .environmentObject(cardOverwrite)
                .environmentObject(varClean)
                .environmentObject(systemTweaks)
                .environmentObject(daemonManager)
                .environmentObject(cacheCleaner)
                .environmentObject(deviceInfo)
                .environmentObject(backupBrowser)
                .environmentObject(appInspector)
                .environmentObject(plistEditor)
                .environmentObject(ringtoneManager)
                .environmentObject(modPresets)
                .environmentObject(pendingReboot)
                .environmentObject(remoteProfile)
                .environmentObject(remoteCall)
                .onAppear {
                    remoteProfile.reloadCachedProfile()
                }
                .onChange(of: scenePhase) { _, phase in
                    // App-switcher force-quit can go inactive -> SIGKILL without
                    // a background callback; tear RemoteCall down as soon as we
                    // lose active state so SpringBoard/lease state cannot wedge.
                    if phase == .inactive || phase == .background {
                        remoteCall.suspendForBackground()
                    }
                }
        }
    }
}
