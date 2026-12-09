import FreeWhisperKit
import KeyboardShortcuts
import SwiftUI

struct SettingsView: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        TabView {
            GeneralSettings(coordinator: coordinator)
                .tabItem { Label("General", systemImage: "gearshape") }
            DetectionSettingsView(coordinator: coordinator)
                .tabItem { Label("Detection", systemImage: "sensor") }
            DictationSettings(controller: coordinator.dictation)
                .tabItem { Label("Dictation", systemImage: "mic") }
            ScreenshotSettings(controller: coordinator.screenshots)
                .tabItem { Label("Screenshots", systemImage: "photo") }
            IntelligenceSettingsView()
                .tabItem { Label("Intelligence", systemImage: "sparkles") }
        }
        .frame(width: 560, height: 560)
    }
}

private struct GeneralSettings: View {
    @Bindable var coordinator: AppCoordinator
    @State private var launchAtLogin = LaunchAtLogin.isEnabled

    var body: some View {
        Form {
            Section("Permissions") {
                PermissionsView(model: coordinator.permissions)
            }
            Section {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, value in
                        if !LaunchAtLogin.set(value) {
                            // macOS can park the request pending approval; put
                            // the toggle back rather than lying about the state.
                            launchAtLogin = LaunchAtLogin.isEnabled
                            if LaunchAtLogin.needsApproval {
                                LaunchAtLogin.openLoginItemsSettings()
                            }
                        }
                    }
            } footer: {
                Text("Start FreeWhisper at login, so calls are detected without opening it first.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Section("Updates") {
                UpdateRow(model: coordinator.updates)
            }
        }
        .formStyle(.grouped)
        .task {
            await coordinator.refreshPermissions()
            launchAtLogin = LaunchAtLogin.isEnabled
        }
    }
}

private struct DetectionSettingsView: View {
    @Bindable var coordinator: AppCoordinator
    @AppStorage(SettingsKeys.autoStartCountdown) private var countdown = 5
    @AppStorage(SettingsKeys.silenceStopMinutes) private var silenceStopMinutes = 2

    private var minimumMinutes: Int {
        Int(AutoRecordPolicy.minimumKeptDuration / 60)
    }

    var body: some View {
        Form {
            // Off / ask / record is one decision, so it is one control. As
            // separate switches — detection on General, auto-record here — they
            // could contradict each other, and the "how long to ask" picker sat
            // disabled, describing a panel that would never appear.
            Section {
                Picker("When a call starts", selection: $coordinator.detectionMode) {
                    ForEach(DetectionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)

                if coordinator.detectionMode == .record {
                    // A row, not footer text: the one sentence on this tab that
                    // is a duty rather than a description.
                    Label("Make sure everyone on the call knows it's being recorded.", systemImage: "person.2.wave.2")
                        .font(.system(size: 12))
                }

                if coordinator.detectionMode == .ask {
                    Picker("Close the panel after", selection: $countdown) {
                        Text("5 seconds").tag(5)
                        Text("10 seconds").tag(10)
                        Text("30 seconds").tag(30)
                        Text("Never").tag(0)
                    }
                }
            } footer: {
                Text(footer)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            // Not inside the detection section: it applies to every recording,
            // including ones started by hand with detection off.
            Section {
                Picker("Stop recording after", selection: $silenceStopMinutes) {
                    Text("2 minutes of silence").tag(2)
                    Text("5 minutes of silence").tag(5)
                    Text("10 minutes of silence").tag(10)
                    Text("Never").tag(0)
                }
            } footer: {
                Text("Catches a call that ended without the app letting go of the microphone, or a recording you started by hand and forgot. It is then transcribed like any other.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            // Hidden with detection off: dimmed, it still read as a live
            // setting that did nothing.
            if coordinator.detectionMode != .off {
                Section {
                    LabeledContent("Apps", value: names(browsers: false))
                    LabeledContent("Browsers", value: names(browsers: true))
                } header: {
                    Text("Watched apps")
                } footer: {
                    Text("A call is detected when one of these starts using your microphone. Sound playing on its own — a chime, music — never counts.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var footer: String {
        switch coordinator.detectionMode {
        case .off:
            "Calls aren't detected. Record from the menu bar by hand."
        case .ask:
            "A panel near the menu bar asks first. Unanswered, nothing is recorded; \"Not now\" skips the rest of that call."
        case .record:
            "Recording starts with the call and stops when it ends. Anything under \(minimumMinutes) minutes is deleted."
        }
    }

    /// One name per app: some apps are watched under more than one bundle ID,
    /// and listing "Webex" twice reads as a bug.
    private func names(browsers: Bool) -> String {
        var seen = Set<String>()
        return KnownApps.defaults
            .filter { ($0.kind == .browser) == browsers }
            .map(\.displayName)
            .filter { seen.insert($0).inserted }
            .joined(separator: ", ")
    }
}


private struct DictationSettings: View {
    @Bindable var controller: DictationController
    @State private var mode: DictationMode = .pushToTalk
    @State private var chordEnabled = true

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $chordEnabled) {
                    HStack(spacing: 6) {
                        Text("Hold ⌘⎋ to dictate")
                        if chordEnabled && !controller.chordIsActive {
                            Text("needs Accessibility")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                        }
                    }
                }
            } header: {
                Text("Voice to text")
            } footer: {
                Text("Hold Command and Escape, speak, then let go — the text is typed into whatever app you're in. Keeping either key down keeps it recording, so you don't have to hold the pair perfectly still. The model it uses is set in Settings → Intelligence, and the recording is deleted straight after.\n\nTo throw one away, press Escape or click the ✕ on the indicator: nothing is typed and the recording is deleted. Escape is the chord's own key, so during a ⌘⎋ hold let go first — or just use the ✕.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Section {
                KeyboardShortcuts.Recorder("Extra shortcut", name: .dictate)
                Picker("Behaviour", selection: $mode) {
                    ForEach(DictationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .disabled(controller.customShortcut == nil)
            } header: {
                Text("Extra shortcut")
            } footer: {
                Text(controller.customShortcut == nil
                    ? "Optional. ⌘⎋ works without one; add a shortcut here if you'd rather use something else, or want a press-to-start-press-to-stop option for longer dictation."
                    : "Applies to the shortcut above. ⌘⎋ is always hold-to-talk.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if controller.hasNoTrigger {
                Section {
                    Label(
                        "Dictation has no way to be triggered. Turn on ⌘⎋ above, grant Accessibility, or set a shortcut.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                }
            }

            Section {
                LabeledContent("Accessibility") {
                    HStack(spacing: 6) {
                        Image(systemName: isTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(isTrusted ? .green : .orange)
                        if !isTrusted {
                            Button("Grant") {
                                Permissions.requestAccessibility()
                                Permissions.openSettings(for: .accessibility)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } footer: {
                Text("Required both to detect ⌘⎋ and to type the result into other apps.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Check it works") {
                    // Keyed off `isBusy` rather than `.idle`: a `.cancelled` or
                    // `.failed` label lingers for a second or two after the run
                    // is over, and disabling the button through that — while
                    // labelling it "Listening…" — would be a lie in both halves.
                    Button(controller.state.isBusy ? "Listening…" : "Test dictation") {
                        controller.runSelfTest()
                    }
                    .disabled(controller.state.isBusy)
                }
            } footer: {
                Text("Records for four seconds and types the result, skipping the hotkey entirely. If this works but ⌘⎋ doesn't, the problem is the trigger and not the microphone or the model.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            mode = controller.mode
            chordEnabled = controller.chordEnabled
        }
        .onChange(of: mode) { _, newValue in controller.mode = newValue }
        .onChange(of: chordEnabled) { _, newValue in controller.chordEnabled = newValue }
    }

    private var isTrusted: Bool {
        Permissions.accessibilityState().isAuthorized
    }
}

private struct ScreenshotSettings: View {
    let controller: ScreenshotController

    @AppStorage(SettingsKeys.screenshotAllDisplays) private var allDisplays = true
    /// Re-read on appear rather than observed: the grant happens in System
    /// Settings, out of the app's sight.
    @State private var permission = Permissions.screenRecordingState()

    var body: some View {
        Form {
            Section {
                KeyboardShortcuts.Recorder("Shortcut", name: .meetingScreenshot)
                Picker("Capture", selection: $allDisplays) {
                    Text("All displays").tag(true)
                    Text("Display with the pointer").tag(false)
                }
                .pickerStyle(.radioGroup)
            } header: {
                Text("Screenshot")
            } footer: {
                Text("Captures only while a meeting is recording, and files the image into that meeting at the second it was taken. Press it outside a recording and nothing happens.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Screen Recording") {
                    HStack(spacing: 6) {
                        Image(systemName: permission.isAuthorized ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(permission.isAuthorized ? .green : .orange)
                        if !permission.isAuthorized {
                            Button("Grant") {
                                Permissions.requestScreenRecording()
                                permission = Permissions.screenRecordingState()
                                if !permission.isAuthorized {
                                    Permissions.openSettings(for: .screenRecording)
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } footer: {
                // Worth stating plainly: without it, captures come back as
                // black frames and the feature looks broken rather than
                // half-configured.
                Text("macOS only applies this grant to a fresh launch — quit and reopen FreeWhisper after allowing it.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if let result = controller.lastResult {
                Section("Last screenshot") {
                    Text(result)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { permission = Permissions.screenRecordingState() }
    }
}
