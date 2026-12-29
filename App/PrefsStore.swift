import Foundation
import UIKit

enum PrefValue: Sendable {
    case bool(Bool)
    case int(Int)
    case intArray([Int])
    case strings([String: String])
}

struct PrefToggleDef: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let keys: [String]
    let on: PrefValue
    let risky: Bool

    init(title: String, detail: String, keys: [String], on: PrefValue, risky: Bool = false) {
        self.id = keys.joined(separator: "+")
        self.title = title
        self.detail = detail
        self.keys = keys
        self.on = on
        self.risky = risky
    }
}

struct PrefGroupDef: Identifiable, Sendable {
    let id: String
    let title: String
    let toggles: [PrefToggleDef]
}

struct PrefFileDef: Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let icon: String
    let path: String
    let rootKey: String?
    let risky: Bool
    let groups: [PrefGroupDef]

    var allToggles: [PrefToggleDef] { groups.flatMap(\.toggles) }
}

enum PrefFiles {
    private static let managed = "/private/var/Managed Preferences/mobile/"

    private static func boolToggle(_ key: String, _ title: String, _ detail: String,
                                   risky: Bool = false) -> PrefToggleDef {
        PrefToggleDef(title: title, detail: detail, keys: [key], on: .bool(true), risky: risky)
    }

    private static func boolOffToggle(_ key: String, _ title: String, _ detail: String,
                                      risky: Bool = false) -> PrefToggleDef {
        PrefToggleDef(title: title, detail: detail, keys: [key], on: .bool(false), risky: risky)
    }

    private static func intToggle(_ keys: [String], _ title: String, _ detail: String,
                                  risky: Bool = false) -> PrefToggleDef {
        PrefToggleDef(title: title, detail: detail, keys: keys, on: .int(1), risky: risky)
    }

    static let global = PrefFileDef(
        id: "global",
        title: "Liquid Glass & Global UI",
        subtitle: "SpringBoard and system-wide preferences. Reboot to apply.",
        icon: "square.on.square.intersection.dashed",
        path: managed + ".GlobalPreferences.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "liquid-glass", title: "Liquid Glass", toggles: [
                boolToggle("SolariumForceFallback", "Enable Solarium fallback",
                           "Gives Liquid Glass elements a gray background instead."),
                boolToggle("com.apple.SwiftUI.DisableSolarium", "Disable Liquid Glass",
                           "Returns to the iOS 18 look. Control Center and some sheets show visual bugs."),
                boolToggle("SBDisableSpecularEverywhereUsingLSSAssertion", "Disable specular motion",
                           "Turns off the moving highlight on Liquid Glass controls."),
                boolToggle("SolariumDisableOuterRefraction", "Disable outer refraction",
                           "Stops the glass edge refraction effect."),
                boolToggle("com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck", "Ignore app build check",
                           "Lets apps built before iOS 26 keep the Liquid Glass appearance."),
                boolToggle("SBDisallowGlassTime", "Disable glass on Lock Screen clock",
                           "Uses a plain clock instead of Liquid Glass."),
                boolToggle("SBDisableGlassDock", "Disable glass on Dock",
                           "Uses an opaque Dock background."),
                boolOffToggle("SolariumAllowHDR", "Disable Solarium HDR",
                              "Turns off HDR highlights in Liquid Glass elements.")
            ]),
            PrefGroupDef(id: "home", title: "Home Screen", toggles: [
                boolToggle("SBIconVisibility", "Show hidden icons",
                           "Shows hidden apps on the Home Screen. If nothing changes, reboot the device.")
            ]),
            PrefGroupDef(id: "status", title: "Status Bar & Input", toggles: [
                boolToggle("UIStatusBarShowBuildVersion", "Show build version",
                           "Displays the iOS build number in the status bar."),
                boolToggle("NSForceRightToLeftWritingDirection", "Force RTL layout",
                           "Forces a right-to-left system layout."),
                boolToggle("NSForceLeftToRightWritingDirection", "Force LTR layout",
                           "Forces a left-to-right system layout."),
                boolToggle("GesturesEnabled", "Keyboard character flick",
                           "Enables the keyboard character flick gesture."),
                boolToggle("SBDisableClockIconSecondsHand", "Hide Clock seconds hand",
                           "Hides the seconds hand on the Clock app icon."),
                boolToggle("SBHardwareButtonHintDropletsAlwaysVisibleInSnapshots",
                           "Hardware button hints in snapshots",
                           "Keeps the hardware-button hint droplets visible in snapshots."),
                boolToggle("MetalForceHudEnabled", "Metal HUD",
                           "Shows Metal performance HUD in graphics apps.")
            ]),
            PrefGroupDef(id: "diagnostics", title: "Diagnostics", toggles: [
                boolToggle("iMessageDiagnosticsEnabled", "iMessage diagnostics", "Adds Messages diagnostic logging."),
                boolToggle("IDSDiagnosticsEnabled", "IDS diagnostics", "Adds iMessage service diagnostic logging."),
                boolToggle("VCDiagnosticsEnabled", "FaceTime diagnostics", "Adds FaceTime diagnostic logging."),
                boolToggle("AccessoryDeveloperEnabled", "Accessory developer mode", "Shows accessory developer options.")
            ])
        ]
    )

    static let springBoard = PrefFileDef(
        id: "springboard",
        title: "SpringBoard",
        subtitle: "SpringBoard-only switches kept in com.apple.springboard.plist.",
        icon: "house",
        path: managed + "com.apple.springboard.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "springboard", title: "SpringBoard", toggles: [
                boolToggle("SBSuppressDynamicIslandCompletely", "Hide Dynamic Island",
                           "Suppresses the Dynamic Island cutout completely."),
                boolToggle("SBShowAuthenticationEngineeringUI", "Authentication debug line",
                           "Shows the Face ID / Touch ID engineering UI."),
                boolToggle("SBNeverBreadcrumb", "Disable Breadcrumbs",
                           "Removes the back-to-app breadcrumb button."),
                boolToggle("SBDontLockAfterCrash", "Don't lock after respring",
                           "Skips the passcode screen after a crash or respring."),
                boolToggle("SBHideLowPowerAlerts", "Disable low battery alerts",
                           "Hides the Low Power Mode alerts."),
                boolToggle("SBAlwaysShowSystemApertureInSnapshots", "Dynamic Island in screenshots",
                           "Always includes the Dynamic Island in screenshots."),
                boolToggle("SBShowSupervisionTextOnLockScreen", "Supervision text on Lock Screen",
                           "Shows \"Supervised\" text on the Lock Screen when supervision is active."),
                boolToggle("SBDontDimOrLockOnAC", "Don't dim or lock on power",
                           "Skips auto-dim and auto-lock while connected to power."),
                boolToggle("SBHideACPower", "Hide AC power indicator",
                           "Hides the charging indicator in the status bar."),
                boolToggle("SBExtendedDisplayOverrideSupportForAirPlayAndDontFileRadars",
                           "Extended display support",
                           "Allows extended-display mode with AirPlay and skips related radars.")
            ])
        ]
    )

    static let pasteboard = PrefFileDef(
        id: "pasteboard",
        title: "Pasteboard",
        subtitle: "Paste sounds and notification behaviour.",
        icon: "doc.on.clipboard",
        path: managed + "com.apple.Pasteboard.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "pasteboard", title: "Pasteboard", toggles: [
                boolToggle("PlaySoundOnPaste", "Play sound on paste", "Plays a sound when text is pasted."),
                boolToggle("AnnounceAllPastes", "System paste notifications",
                           "Shows the system paste notification for every paste.")
            ])
        ]
    )

    static let appStore = PrefFileDef(
        id: "appstore",
        title: "App Store",
        subtitle: "Hidden App Store debug switches.",
        icon: "bag",
        path: managed + "com.apple.AppStore.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "appstore", title: "Debug", toggles: [
                boolToggle("debugGestureEnabled", "App Store debug gesture",
                           "Enables the App Store debug gesture menu.")
            ])
        ]
    )

    static let notes = PrefFileDef(
        id: "notes",
        title: "Notes",
        subtitle: "Hidden Notes debug switches.",
        icon: "note.text",
        path: managed + "com.apple.mobilenotes.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "notes", title: "Debug", toggles: [
                boolToggle("DebugModeEnabled", "Notes debug mode", "Enables the Notes debug menu.")
            ])
        ]
    )

    static let backboardd = PrefFileDef(
        id: "backboardd",
        title: "BackBoard",
        subtitle: "Touch and input debugging.",
        icon: "hand.point.up.left",
        path: managed + "com.apple.backboardd.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "backboardd", title: "Debug", toggles: [
                boolToggle("BKDigitizerVisualizeTouches", "Show touches",
                           "Draws a marker wherever the screen is touched."),
                boolToggle("BKHideAppleLogoOnLaunch", "Hide Apple logo on boot",
                           "Hides the Apple logo while booting.")
            ])
        ]
    )

    static let coreMotion = PrefFileDef(
        id: "coremotion",
        title: "CoreMotion",
        subtitle: "Wake-gesture feedback switch in com.apple.CoreMotion.plist.",
        icon: "gyroscope",
        path: managed + "com.apple.CoreMotion.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "coremotion", title: "Wake Gesture", toggles: [
                boolToggle("EnableWakeGestureHaptic", "Wake-gesture haptic",
                           "Plays a haptic tap when the wake gesture is recognized.")
            ])
        ]
    )

    static let sharingd = PrefFileDef(
        id: "sharingd",
        title: "AirDrop & Sharing",
        subtitle: "Sharing behaviour switches in com.apple.sharingd.plist.",
        icon: "square.and.arrow.up",
        path: managed + "com.apple.sharingd.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "sharingd", title: "AirDrop", toggles: [
                boolToggle("OverrideTimeLimitEveryoneMode", "Everyone mode time limit override",
                           "Removes the 10-minute time limit for AirDrop's Everyone mode.")
            ])
        ]
    )

    static let controlCenter = PrefFileDef(
        id: "controlcenter",
        title: "Control Center",
        subtitle: "Control Center layout and debugging switches in com.apple.control-center.plist.",
        icon: "switch.2",
        path: managed + "com.apple.control-center.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "cc-ui", title: "Control Center", toggles: [
                boolToggle("CCUIEnableExpandedStatusBar", "Expanded status bar",
                           "Shows expanded status bar metadata inside Control Center."),
                boolToggle("CCUIEnableConnectivityDebug", "Connectivity debug view",
                           "Enables extra diagnostic info in the connectivity module.")
            ])
        ]
    )

    static let safari = PrefFileDef(
        id: "safari",
        title: "Safari Developer",
        subtitle: "Web Inspector and internal switches in com.apple.mobilesafari.plist.",
        icon: "safari",
        path: managed + "com.apple.mobilesafari.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "safari-dev", title: "Developer", toggles: [
                boolToggle("WebKitDeveloperExtrasEnabledPreferenceKey", "WebKit developer extras",
                           "Enables WebKit inspector and developer extras in Safari."),
                boolToggle("DebugMenuEnabled", "Safari debug menu",
                           "Exposes Safari's internal debug menu where supported."),
                boolToggle("EnableTabOverviewDebug", "Tab overview debug overlay",
                           "Shows layout diagnostics in the tab switcher.")
            ])
        ]
    )

    static let camera = PrefFileDef(
        id: "camera",
        title: "Camera",
        subtitle: "Composition and capture switches in com.apple.camera.plist.",
        icon: "camera",
        path: managed + "com.apple.camera.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "camera-ui", title: "Capture & Grid", toggles: [
                boolToggle("CAMUserPreferenceShowGridOverlay", "Always show composition grid",
                           "Turns on the rule-of-thirds grid overlay in Camera."),
                boolToggle("CAMUserPreferenceShowHorizonLevelView", "Show horizon level",
                           "Displays the level indicator when framing photos."),
                boolToggle("CAMUserPreferenceEnableSuperWideAutoMacro", "Macro control toggle",
                           "Exposes manual macro switching controls on supported lenses.")
            ])
        ]
    )

    static let uiKit = PrefFileDef(
        id: "uikit",
        title: "UIKit & Debugging",
        subtitle: "System-wide UIKit diagnostics in com.apple.UIKit.plist.",
        icon: "rectangle.3.group",
        path: managed + "com.apple.UIKit.plist",
        rootKey: nil,
        risky: false,
        groups: [
            PrefGroupDef(id: "uikit-debug", title: "UIKit", toggles: [
                boolToggle("UIViewShowAlignmentRects", "Show alignment rectangles",
                           "Draws alignment boxes around UIKit views for layout inspection."),
                boolToggle("UIKeyboardShowPredictionBar", "Force predictive text bar",
                           "Keeps the keyboard predictive bar visible across apps.")
            ])
        ]
    )

    static let mobileGestalt = PrefFileDef(
        id: "gestalt",
        title: "MobileGestalt",
        subtitle: "Device capabilities stored in the MobileGestalt cache. Risky: back up before applying and reboot after.",
        icon: "iphone.gen3",
        path: "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist",
        rootKey: "CacheExtra",
        risky: true,
        groups: [
            PrefGroupDef(id: "device", title: "Device Features", toggles: [
                intToggle(["YlEtTtHlNesRBMal1CqRaA"], "Dynamic Island",
                          "Enables Dynamic Island on devices that hide it."),
                intToggle(["j8/Omm6s1lsmTDFsXjsBfA", "2OOJf1VhaM7NxfRok3HbWQ"], "Always On Display",
                          "Enables Always On Display capability."),
                intToggle(["ykpu7qyhqFweVMKtxNylWA"], "AOD Vibrancy", "Enables AOD vibrancy."),
                intToggle(["37NVydb//GP/GrhuTN+exg"], "Charge Limit", "Enables the 80% charge limit feature."),
                intToggle(["QHxt+hGLaBPbQJbXiUJX3w"], "Boot Chime", "Plays the startup chime."),
                intToggle(["SAGvsp6O6kAQ4fEfDJpC4Q"], "Liquid Glass LPM", "Enables the Liquid Glass Low Power Mode effect."),
                intToggle(["CwvKxM2cEogD3p+HYgaW0Q", "oOV1jhJbdV3AddkcCg0AEA"], "Camera Control",
                          "Enables Camera Control capability."),
                intToggle(["cT44WE1EohiwRzhsZ8xEsw"], "Action Button", "Enables the Action Button."),
                intToggle(["HCzWusHQwZDea6nNhaKndw"], "Crash Detection", "Enables crash detection."),
                intToggle(["6IejgN+1Fmu5/QrZFOIeNw"], "Pulse Width Modulation", "Enables PWM dimming."),
                intToggle(["yZf3GTRMGTuwSV/lD7Cagw"], "Tap to Wake", "Enables tap-to-wake on home-button devices.")
            ]),
            PrefGroupDef(id: "eligibility", title: "Eligibility", toggles: [
                intToggle(["XYlJKKkj2hztRP1NWWnhlw"], "Security Research Device UI",
                          "Shows the Security Research Device UI."),
                PrefToggleDef(title: "Disable region restrictions",
                              detail: "Reports the device region as US / LL/A so region-gated features unlock.",
                              keys: ["h63QSdBCiT/z0WU6rdQv6Q", "zHeENZu+wbg7PUprwNwBWg"],
                              on: .strings(["h63QSdBCiT/z0WU6rdQv6Q": "US",
                                            "zHeENZu+wbg7PUprwNwBWg": "LL/A"])),
                intToggle(["A62OafQ85EJAiiqKn4agtg"], "Apple Intelligence",
                          "Enables Apple Intelligence eligibility."),
                PrefToggleDef(title: "Allow installing iPadOS apps",
                              detail: "Lets an iPhone install iPadOS apps.",
                              keys: ["9MZ5AdH43csAUajl/dU+IQ"], on: .intArray([1, 2])),
                intToggle(["yhHcB0iH0d1XzPO/CFd3ow"], "Apple Pencil settings",
                          "Shows Apple Pencil settings."),
                intToggle(["qeaj75wk3HF4DwQ8qbIi7g"], "Stage Manager",
                          "Enables Stage Manager on iPad."),
                PrefToggleDef(title: "Disable wallpaper parallax",
                              detail: "Sets UIParallaxCapability to 0 so the Home Screen wallpaper stops shifting with motion.",
                              keys: ["UIParallaxCapability"], on: .int(0))
            ]),
            PrefGroupDef(id: "internal", title: "Internal", toggles: [
                intToggle(["LBJfwOEzExRxzlAnSuI7eg"], "Internal storage", "Shows internal storage settings."),
                intToggle(["Oji6HRoPi7rH7HPdWVakuw"], "Internal settings bundle",
                          "Shows the internal Settings bundle."),
                intToggle(["EqrsVvjcYDdxHBiQmGhAWw"], "Metal HUD in all apps",
                          "Force-enables the Metal HUD in every app.")
            ])
        ]
    )

    static let all: [PrefFileDef] = [
        global, springBoard, pasteboard, appStore, notes, backboardd, coreMotion, sharingd,
        controlCenter, safari, camera, uiKit, mobileGestalt
    ]

    static let byID: [String: PrefFileDef] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    /// Files shown together in the SpringBoard & UI section of the Mods list.
    static let uiFiles: [PrefFileDef] = [
        global, springBoard, pasteboard, appStore, notes, backboardd, coreMotion, sharingd,
        controlCenter, safari, camera, uiKit
    ]
}

// MARK: - Plist operations

enum PrefsOps {
    static func root(from container: NSMutableDictionary, rootKey: String?) -> NSMutableDictionary? {
        guard let rootKey else { return container }
        return container[rootKey] as? NSMutableDictionary
    }

    static func isOn(_ toggle: PrefToggleDef, in dict: NSDictionary) -> Bool {
        guard !toggle.keys.isEmpty else { return false }
        switch toggle.on {
        case .bool(let expected):
            return toggle.keys.allSatisfy { key in
                FileTools.boolValue(dict[key]) == expected
            }
        case .int(let expected):
            return toggle.keys.allSatisfy { key in
                (dict[key] as? NSNumber)?.intValue == expected
            }
        case .intArray(let expected):
            return toggle.keys.allSatisfy { key in
                (dict[key] as? [Int]) == expected
            }
        case .strings(let expected):
            return toggle.keys.allSatisfy { key in
                (dict[key] as? String) == expected[key]
            }
        }
    }

    static func apply(_ toggle: PrefToggleDef, on: Bool, to dict: NSMutableDictionary,
                      stockRoot: NSDictionary? = nil) {
        guard on else {
            for key in toggle.keys {
                if let stockRoot, let original = stockRoot[key] {
                    dict[key] = original
                } else {
                    dict.removeObject(forKey: key)
                }
            }
            return
        }
        switch toggle.on {
        case .bool(let value):
            for key in toggle.keys { dict[key] = value }
        case .int(let value):
            for key in toggle.keys { dict[key] = value }
        case .intArray(let value):
            for key in toggle.keys { dict[key] = value }
        case .strings(let values):
            for (key, value) in values { dict[key] = value }
        }
    }

    static func readValues(for def: PrefFileDef, container: NSMutableDictionary) -> [String: Bool] {
        let root = root(from: container, rootKey: def.rootKey)
        var values: [String: Bool] = [:]
        for toggle in def.allToggles {
            values[toggle.id] = root.map { isOn(toggle, in: $0) } ?? false
        }
        return values
    }
}

extension Notification.Name {
    static let vesperGlobalPrefsDidChange = Notification.Name("VesperGlobalPrefsDidChange")
    static let vesperBackupsDidChange = Notification.Name("VesperBackupsDidChange")
}

// MARK: - Store

struct PrefFileState: Equatable {
    var loaded = false
    var available = false
    var values: [String: Bool] = [:]
    var changed: Set<String> = []
    var backupExists = false
    var backupWasMissing = false
    var isBusy = false
    var message: String?
    var messageIsError = false
    var loadError: String?

    var dirty: Bool { !changed.isEmpty }
}

@MainActor
final class PrefsStore: ObservableObject {
    @Published private(set) var states: [String: PrefFileState] = [:]
    private var containers: [String: NSMutableDictionary] = [:]
    private var generations: [String: Int] = [:]

    nonisolated static func backupDirectory() -> URL {
        FileTools.backupFolder(for: "Prefs")
    }

    nonisolated static func backupURL(for def: PrefFileDef) -> URL {
        backupDirectory().appendingPathComponent("\(def.id).plist")
    }

    nonisolated static func missingMarkerURL(for def: PrefFileDef) -> URL {
        backupDirectory().appendingPathComponent("\(def.id).missing")
    }

    nonisolated static func isValidBackupPlist(at url: URL) -> Bool {
        guard let data = FileTools.readData(url.path), !data.isEmpty,
              (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) is NSDictionary else {
            return false
        }
        return true
    }

    private nonisolated static func loadOne(_ def: PrefFileDef) -> (state: PrefFileState, container: NSMutableDictionary?) {
        var st = PrefFileState()
        st.loaded = true
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: def.path)
        st.available = exists
        st.backupExists = isValidBackupPlist(at: backupURL(for: def))
        st.backupWasMissing = fm.fileExists(atPath: missingMarkerURL(for: def).path)

        let container: NSMutableDictionary
        if exists {
            guard let plist = FileTools.readMutablePlist(def.path) else {
                st.loadError = "Could not parse the plist at \(def.path)."
                return (st, nil)
            }
            container = plist.dict
        } else {
            container = NSMutableDictionary()
        }

        if def.rootKey != nil && PrefsOps.root(from: container, rootKey: def.rootKey) == nil {
            st.loadError = "The plist has no \(def.rootKey ?? "root") dictionary; refusing to edit it."
            return (st, nil)
        }
        st.values = PrefsOps.readValues(for: def, container: container)
        return (st, container)
    }

    func refresh() {
        let defs = PrefFiles.all
        var expectedGens: [String: Int] = [:]
        for def in defs {
            let next = (generations[def.id] ?? 0) + 1
            generations[def.id] = next
            expectedGens[def.id] = next
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var loaded: [String: (PrefFileState, NSMutableDictionary?)] = [:]
            for def in defs {
                let result = PrefsStore.loadOne(def)
                loaded[def.id] = (result.state, result.container)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for (id, item) in loaded {
                    guard self.generations[id] == expectedGens[id] else { continue }
                    if self.states[id]?.isBusy == true { continue }
                    // Preserve unsaved drafts while refreshing backup/availability metadata.
                    if let current = self.states[id], current.dirty {
                        var merged = current
                        merged.available = item.0.available
                        merged.backupExists = item.0.backupExists
                        merged.backupWasMissing = item.0.backupWasMissing
                        self.states[id] = merged
                        continue
                    }
                    self.states[id] = item.0
                    if let container = item.1 {
                        self.containers[id] = container
                    } else {
                        self.containers.removeValue(forKey: id)
                    }
                }
            }
        }
    }

    func refresh(fileID: String) {
        guard let def = PrefFiles.byID[fileID] else { return }
        let gen = (generations[fileID] ?? 0) + 1
        generations[fileID] = gen
        let existingMessage = states[fileID]?.message
        let existingMessageIsError = states[fileID]?.messageIsError ?? false
        DispatchQueue.global(qos: .userInitiated).async {
            let result = PrefsStore.loadOne(def)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generations[fileID] == gen else { return }
                if self.states[fileID]?.isBusy == true { return }
                if let current = self.states[fileID], current.dirty {
                    var merged = current
                    merged.available = result.state.available
                    merged.backupExists = result.state.backupExists
                    merged.backupWasMissing = result.state.backupWasMissing
                    self.states[fileID] = merged
                    return
                }
                var state = result.state
                if state.message == nil {
                    state.message = existingMessage
                    state.messageIsError = existingMessageIsError
                }
                self.states[fileID] = state
                if let container = result.container {
                    self.containers[fileID] = container
                } else {
                    self.containers.removeValue(forKey: fileID)
                }
            }
        }
    }

    func setDraft(fileID: String, toggleID: String, enabled: Bool) {
        guard let def = PrefFiles.byID[fileID],
              let toggle = def.allToggles.first(where: { $0.id == toggleID }),
              var state = states[fileID], state.loaded, !state.isBusy else { return }
        let original: Bool
        if let container = containers[fileID],
           let root = PrefsOps.root(from: container, rootKey: def.rootKey) {
            original = PrefsOps.isOn(toggle, in: root)
        } else {
            original = false
        }
        state.values[toggleID] = enabled
        if enabled == original {
            state.changed.remove(toggleID)
        } else {
            state.changed.insert(toggleID)
        }
        state.message = nil
        states[fileID] = state
    }

    func apply(fileID: String) {
        guard let def = PrefFiles.byID[fileID],
              var state = states[fileID],
              state.loaded, !state.isBusy else { return }
        guard state.dirty else { return }
        guard containers[fileID] != nil else {
            state.message = state.loadError ?? "Reload this file before editing."
            state.messageIsError = true
            states[fileID] = state
            return
        }

        generations[fileID] = (generations[fileID] ?? 0) + 1
        let changedIDs = state.changed
        let desired = state.values
        state.isBusy = true
        state.message = nil
        states[fileID] = state

        let target = def.path
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            func fail(_ message: String) {
                DispatchQueue.main.async { [weak self] in
                    self?.finishApply(fileID: fileID, def: def, working: nil,
                                      ok: false, message: message)
                }
            }

            // Single read so backup/rollback bytes and parsed dictionary never diverge.
            let existing = fm.fileExists(atPath: target)
            let liveData: Data?
            let working: NSMutableDictionary
            var originalFormat: PropertyListSerialization.PropertyListFormat = .binary
            if existing {
                guard let parsed = FileTools.readMutablePlistWithFormat(target) else {
                    fail("\(target) is empty, unreadable, or invalid; refusing to overwrite it.")
                    return
                }
                liveData = parsed.data
                working = parsed.dict
                originalFormat = parsed.format
            } else {
                liveData = nil
                working = NSMutableDictionary()
            }

            guard let root = PrefsOps.root(from: working, rootKey: def.rootKey) else {
                fail("The \(def.rootKey ?? "root") dictionary is missing; refusing to edit.")
                return
            }

            // Load stock backup root (or liveData if this is the first edit) so
            // MobileGestalt toggles turned OFF restore stock values instead of
            // deleting natively present keys from CacheExtra.
            let backupURL = PrefsStore.backupURL(for: def)
            let markerURL = PrefsStore.missingMarkerURL(for: def)
            var stockRoot: NSDictionary? = nil
            if def.rootKey != nil {
                let stockBytes = FileTools.readData(backupURL.path) ?? liveData
                if let stockBytes,
                   let parsedStock = try? PropertyListSerialization.propertyList(
                    from: stockBytes, options: [], format: nil
                   ) as? NSDictionary {
                    stockRoot = parsedStock[def.rootKey!] as? NSDictionary
                }
            }

            for toggle in def.allToggles where changedIDs.contains(toggle.id) {
                PrefsOps.apply(toggle, on: desired[toggle.id] ?? false, to: root, stockRoot: stockRoot)
            }
            if def.rootKey != nil && root.count == 0 {
                fail("Refusing to write an empty \(def.rootKey ?? "root") dictionary.")
                return
            }

            let newData: Data
            switch FileTools.serializePlist(working, format: originalFormat) {
            case .success(let data):
                newData = data
            case .failure(let error):
                fail(error)
                return
            }

            if let error = FileTools.ensureDirectory(PrefsStore.backupDirectory()) {
                fail("Could not create the backup folder: \(error)")
                return
            }

            let hasBackup = PrefsStore.isValidBackupPlist(at: backupURL) || fm.fileExists(atPath: markerURL.path)
            var createdMarkerThisRun = false
            if !hasBackup {
                if let liveData {
                    let error = FileTools.overwriteInPlace(path: backupURL.path, data: liveData,
                                                           createIfMissing: true, mode: 0o600)
                    if error != nil || FileTools.readData(backupURL.path) != liveData {
                        try? fm.removeItem(atPath: backupURL.path)
                        let reason = error ?? "read-back mismatch"
                        fail("Could not save the original plist (\(reason)); nothing was changed.")
                        return
                    }
                } else {
                    let markerData = Data("created by Vesper".utf8)
                    if let error = FileTools.overwriteInPlace(path: markerURL.path, data: markerData,
                                                              createIfMissing: true, mode: 0o600) {
                        try? fm.removeItem(atPath: markerURL.path)
                        fail("Could not record that \(target) was missing (\(error)); nothing was changed.")
                        return
                    }
                    guard FileTools.readData(markerURL.path) == markerData else {
                        try? fm.removeItem(atPath: markerURL.path)
                        fail("Could not verify the missing-file record; nothing was changed.")
                        return
                    }
                    createdMarkerThisRun = true
                }
            }

            if let error = FileTools.overwriteInPlace(path: target, data: newData,
                                                      createIfMissing: true, mode: 0o644) {
                let rolledBack = PrefsStore.rollback(target: target, original: liveData)
                if createdMarkerThisRun && rolledBack {
                    try? fm.removeItem(atPath: markerURL.path)
                }
                let note = rolledBack ? " Original restored." : ""
                fail("Write failed: \(error).\(note)")
                return
            }

            guard FileTools.readData(target) == newData else {
                let rolledBack = PrefsStore.rollback(target: target, original: liveData)
                if createdMarkerThisRun && rolledBack {
                    try? fm.removeItem(atPath: markerURL.path)
                }
                let note = rolledBack ? " Original restored." : " RESTORE FROM BACKUP."
                fail("Read-back did not match.\(note)")
                return
            }
            VesperNotify.flushCfprefsd()
            PendingChange.post(subsystem: def.title, kind: .reboot)
            NotificationCenter.default.post(name: .vesperBackupsDidChange, object: nil)
            if fileID == PrefFiles.global.id {
                NotificationCenter.default.post(name: .vesperGlobalPrefsDidChange, object: nil)
            }

            DispatchQueue.main.async { [weak self] in
                self?.finishApply(fileID: fileID, def: def, working: working,
                                  ok: true, message: "Applied. Reboot the device to load the new preferences.")
            }
        }
    }

    /// Synchronous, backup-verified batch write used by ModPresetsStore.
    nonisolated static func applyBatch(def: PrefFileDef, changes: [String: Bool]) -> (ok: Bool, message: String) {
        guard !changes.isEmpty else { return (true, "No changes for \(def.title).") }
        let fm = FileManager.default
        let target = def.path
        let existing = fm.fileExists(atPath: target)
        let liveData: Data?
        let working: NSMutableDictionary
        var originalFormat: PropertyListSerialization.PropertyListFormat = .binary
        if existing {
            guard let parsed = FileTools.readMutablePlistWithFormat(target) else {
                return (false, "\(def.title): plist is empty, unreadable, or invalid.")
            }
            liveData = parsed.data
            working = parsed.dict
            originalFormat = parsed.format
        } else {
            liveData = nil
            working = NSMutableDictionary()
        }
        guard let root = PrefsOps.root(from: working, rootKey: def.rootKey) else {
            return (false, "\(def.title): missing root dictionary.")
        }
        let backupURL = backupURL(for: def)
        let markerURL = missingMarkerURL(for: def)
        var stockRoot: NSDictionary? = nil
        if def.rootKey != nil {
            let stockBytes = FileTools.readData(backupURL.path) ?? liveData
            if let stockBytes,
               let parsedStock = try? PropertyListSerialization.propertyList(
                from: stockBytes, options: [], format: nil
               ) as? NSDictionary {
                stockRoot = parsedStock[def.rootKey!] as? NSDictionary
            }
        }
        var touched = 0
        for toggle in def.allToggles {
            guard let desired = changes[toggle.id] else { continue }
            PrefsOps.apply(toggle, on: desired, to: root, stockRoot: stockRoot)
            touched += 1
        }
        guard touched > 0 else { return (true, "No matching toggles in \(def.title).") }
        if def.rootKey != nil && root.count == 0 {
            return (false, "\(def.title): refusing to write empty root dictionary.")
        }
        let newData: Data
        switch FileTools.serializePlist(working, format: originalFormat) {
        case .success(let data): newData = data
        case .failure(let err): return (false, "\(def.title): \(err)")
        }
        if let err = FileTools.ensureDirectory(backupDirectory()) {
            return (false, "\(def.title): could not create backup dir (\(err))")
        }
        let hasBackup = isValidBackupPlist(at: backupURL) || fm.fileExists(atPath: markerURL.path)
        var createdMarker = false
        if !hasBackup {
            if let liveData {
                if FileTools.overwriteInPlace(path: backupURL.path, data: liveData, createIfMissing: true, mode: 0o600) != nil
                    || FileTools.readData(backupURL.path) != liveData {
                    try? fm.removeItem(atPath: backupURL.path)
                    return (false, "\(def.title): backup failed.")
                }
            } else {
                let markerData = Data("created by Vesper".utf8)
                if FileTools.overwriteInPlace(path: markerURL.path, data: markerData, createIfMissing: true, mode: 0o600) != nil {
                    try? fm.removeItem(atPath: markerURL.path)
                    return (false, "\(def.title): could not write missing marker.")
                }
                createdMarker = true
            }
        }
        if let err = FileTools.overwriteInPlace(path: target, data: newData, createIfMissing: true, mode: 0o644) {
            let rb = rollback(target: target, original: liveData)
            if createdMarker && rb { try? fm.removeItem(atPath: markerURL.path) }
            return (false, "\(def.title): write failed (\(err))")
        }
        guard FileTools.readData(target) == newData else {
            let rb = rollback(target: target, original: liveData)
            if createdMarker && rb { try? fm.removeItem(atPath: markerURL.path) }
            return (false, "\(def.title): read-back did not match.")
        }
        VesperNotify.flushCfprefsd()
        PendingChange.post(subsystem: def.title, kind: .reboot)
        NotificationCenter.default.post(name: .vesperBackupsDidChange, object: nil)
        if def.id == PrefFiles.global.id {
            NotificationCenter.default.post(name: .vesperGlobalPrefsDidChange, object: nil)
        }
        return (true, "\(def.title): applied \(touched) toggle(s).")
    }

    private nonisolated static func rollback(target: String, original: Data?) -> Bool {
        if let original {
            return FileTools.overwriteInPlace(path: target, data: original, createIfMissing: true, mode: 0o644) == nil
        }
        _ = FileTools.removeItem(atPath: target)
        return !FileManager.default.fileExists(atPath: target)
    }

    private func finishApply(fileID: String, def: PrefFileDef, working: NSMutableDictionary?,
                             ok: Bool, message: String) {
        guard var state = states[fileID] else { return }
        state.isBusy = false
        state.message = message
        state.messageIsError = !ok
        if ok, let working {
            containers[fileID] = working
            state.values = PrefsOps.readValues(for: def, container: working)
            state.changed.removeAll()
            state.available = true
            state.backupExists = PrefsStore.isValidBackupPlist(at: PrefsStore.backupURL(for: def))
            state.backupWasMissing = FileManager.default.fileExists(atPath: PrefsStore.missingMarkerURL(for: def).path)
        }
        states[fileID] = state
        UINotificationFeedbackGenerator().notificationOccurred(ok ? .success : .error)
    }

    func restore(fileID: String) {
        guard let def = PrefFiles.byID[fileID],
              var state = states[fileID], !state.isBusy else { return }
        generations[fileID] = (generations[fileID] ?? 0) + 1
        state.isBusy = true
        state.message = nil
        states[fileID] = state

        let target = def.path
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            let backupURL = PrefsStore.backupURL(for: def)
            let markerURL = PrefsStore.missingMarkerURL(for: def)
            var ok = false
            var message = ""

            var backupData: Data?
            if fm.fileExists(atPath: backupURL.path) {
                if let data = FileTools.readData(backupURL.path), !data.isEmpty,
                   (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) is NSDictionary {
                    backupData = data
                } else {
                    message = "The saved backup is empty or not a valid plist; nothing was changed."
                }
            }
            let hasMarker = fm.fileExists(atPath: markerURL.path)
            if message.isEmpty, let backupData {
                let existedBefore = fm.fileExists(atPath: target)
                let previous = existedBefore ? FileTools.readData(target) : nil
                if let error = FileTools.overwriteInPlace(path: target, data: backupData,
                                                          createIfMissing: true, mode: 0o644) {
                    if let previous {
                        let rolledBack = PrefsStore.rollback(target: target, original: previous)
                        message = "Restore failed: \(error).\(rolledBack ? " Previous file restored." : " Rollback also failed.")"
                    } else if !existedBefore {
                        _ = FileTools.removeItem(atPath: target)
                        message = "Restore failed: \(error)"
                    } else {
                        message = "Restore failed: \(error)"
                    }
                } else if FileTools.readData(target) != backupData {
                    if let previous {
                        let rolledBack = PrefsStore.rollback(target: target, original: previous)
                        message = rolledBack ? "Restore read-back did not verify; previous file put back."
                            : "Restore read-back did not verify and rollback failed."
                    } else {
                        message = "Restore read-back did not verify."
                    }
                } else {
                    ok = true
                    message = "Restored the original \(target) from Vesper's backup."
                    _ = FileTools.removeItem(atPath: markerURL.path)
                    VesperNotify.flushCfprefsd()
                    PendingChange.post(subsystem: def.title, kind: .reboot)
                    if fileID == PrefFiles.global.id {
                        NotificationCenter.default.post(name: .vesperGlobalPrefsDidChange, object: nil)
                    }
                }
            } else if message.isEmpty, hasMarker {
                if fm.fileExists(atPath: target) {
                    if let error = FileTools.removeItem(atPath: target) {
                        message = "Could not remove the created file: \(error)"
                    } else if fm.fileExists(atPath: target) {
                        message = "Could not remove the created file: it still exists."
                    } else {
                        ok = true
                        message = "Removed \(target) because it did not exist before Vesper created it."
                        _ = FileTools.removeItem(atPath: markerURL.path)
                        VesperNotify.flushCfprefsd()
                        if fileID == PrefFiles.global.id {
                            NotificationCenter.default.post(name: .vesperGlobalPrefsDidChange, object: nil)
                        }
                    }
                } else {
                    ok = true
                    message = "The file is already absent (it did not exist before Vesper)."
                    _ = FileTools.removeItem(atPath: markerURL.path)
                }
            } else if message.isEmpty {
                message = "There is no original backup for this file yet."
            }

            let reloaded = PrefsStore.loadOne(def)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var newState = reloaded.state
                newState.message = message
                newState.messageIsError = !ok
                self.states[fileID] = newState
                if let container = reloaded.container {
                    self.containers[fileID] = container
                } else {
                    self.containers.removeValue(forKey: fileID)
                }
                UINotificationFeedbackGenerator().notificationOccurred(ok ? .success : .error)
            }
        }
    }
}
