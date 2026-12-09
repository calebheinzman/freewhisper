import AppKit
import FreeWhisperKit
import Observation

/// "Check for Updates" and "Install and Relaunch".
///
/// Manual only: nothing here runs until someone presses the button. SECURITY.md
/// promises no update pinger, and a menu bar app that contacts GitHub on every
/// launch would be one.
@Observable
@MainActor
final class UpdateModel {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(AvailableRelease)
        case downloading(AvailableRelease, fraction: Double?)
        case relaunching(ReleaseVersion)
        /// Set on the first launch after a successful update.
        case justUpdated(ReleaseVersion)
        case failed(String, release: AvailableRelease?)
    }

    private(set) var state: State = .idle

    /// Why installing right now would be a bad idea — a recording in progress —
    /// or nil if it's fine. Supplied by the coordinator, which owns that state.
    @ObservationIgnored var installBlocker: () -> String? = { nil }
    @ObservationIgnored private var work: Task<Void, Never>?

    let currentVersion = UpdateInstaller.currentVersion

    init() {
        resolvePendingUpdate()
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .relaunching: true
        default: false
        }
    }

    func check() {
        guard !isBusy else { return }
        state = .checking
        work = Task {
            do {
                let latest = try await UpdateChecker.fetchLatest()
                if let currentVersion, latest.version <= currentVersion {
                    state = .upToDate
                } else {
                    state = .available(latest)
                }
                Log.app.notice("update check: latest \(latest.version.description, privacy: .public), running \(self.currentVersion?.description ?? "?", privacy: .public)")
            } catch {
                state = .failed(error.localizedDescription, release: nil)
            }
        }
    }

    func install(_ release: AvailableRelease) {
        guard !isBusy else { return }
        if let reason = installBlocker() {
            state = .failed(reason, release: release)
            return
        }
        if let blocker = UpdateInstaller.blocker() {
            state = .failed(blocker.localizedDescription, release: release)
            return
        }
        state = .downloading(release, fraction: nil)
        work = Task {
            do {
                let staged = try await UpdateInstaller.prepare(release) { fraction in
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading(let r, _) = self.state else { return }
                        self.state = .downloading(r, fraction: fraction)
                    }
                }
                // Re-checked after the download: a call may have started meanwhile.
                if let reason = installBlocker() {
                    try? FileManager.default.removeItem(at: staged.deletingLastPathComponent().deletingLastPathComponent())
                    state = .failed(reason, release: release)
                    return
                }
                UserDefaults.standard.set(release.version.description, forKey: SettingsKeys.pendingUpdateVersion)
                try UpdateInstaller.relaunch(installing: staged)
                state = .relaunching(release.version)
                NSApplication.shared.terminate(nil)
            } catch is CancellationError {
                state = .available(release)
            } catch {
                UserDefaults.standard.removeObject(forKey: SettingsKeys.pendingUpdateVersion)
                Log.app.error("update install failed: \(error.localizedDescription, privacy: .public)")
                state = .failed(error.localizedDescription, release: release)
            }
        }
    }

    func cancel() {
        work?.cancel()
    }

    func openReleasePage(_ release: AvailableRelease?) {
        let url = release?.pageURL
            ?? URL(string: "https://github.com/\(UpdateChecker.repository)/releases/latest")!
        NSWorkspace.shared.open(url)
    }

    /// The swap happens after this process has exited, so whether it worked is
    /// only knowable from the next launch: compare what we are with what we
    /// were about to become.
    private func resolvePendingUpdate() {
        let defaults = UserDefaults.standard
        guard let raw = defaults.string(forKey: SettingsKeys.pendingUpdateVersion) else { return }
        defaults.removeObject(forKey: SettingsKeys.pendingUpdateVersion)
        guard let target = ReleaseVersion(raw), let currentVersion else { return }
        if currentVersion >= target {
            state = .justUpdated(currentVersion)
        } else {
            state = .failed("The update to \(target) couldn't replace the app, so this is still \(currentVersion). Download it and drag it to Applications instead.", release: nil)
        }
    }
}
