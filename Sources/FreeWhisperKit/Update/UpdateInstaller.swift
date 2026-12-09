import Foundation
import Security

public enum UpdateInstallError: LocalizedError {
    case developmentBuild
    case translocated
    case notWritable(String)
    case download(String)
    case unzip
    case noAppInArchive
    case wrongBundle(String)
    case notNewer(ReleaseVersion)
    case signature(OSStatus)
    case relaunch(String)

    public var errorDescription: String? {
        switch self {
        case .developmentBuild:
            "This is a development build. Update it with `git pull && make run`."
        case .translocated:
            "macOS is running FreeWhisper from a temporary location. Move it to Applications, open it from there, and try again."
        case .notWritable(let dir):
            "FreeWhisper can't replace itself in \(dir). Download the update and drag it to Applications instead."
        case .download(let reason):
            "The download failed: \(reason)"
        case .unzip:
            "The downloaded archive couldn't be unpacked."
        case .noAppInArchive:
            "The downloaded archive doesn't contain FreeWhisper.app."
        case .wrongBundle(let id):
            "The download is a different app (\(id)). Nothing was installed."
        case .notNewer(let v):
            "The download is version \(v), which isn't newer than this one. Nothing was installed."
        case .signature(let status):
            "The download isn't signed by FreeWhisper's developer (error \(status)). Nothing was installed."
        case .relaunch(let reason):
            "Couldn't start the installer: \(reason)"
        }
    }
}

/// Replaces the running app with a downloaded release, then relaunches it.
///
/// The download is trusted for exactly one reason: its code signature satisfies
/// the running app's own designated requirement — same bundle identifier, same
/// Developer ID team. Not because of the host it came from, the URL, or a
/// checksum fetched from that same host. That is also what keeps every privacy
/// permission working across the update: TCC keys its grants on the designated
/// requirement, so a bundle that satisfies it *is*, to macOS, the same app.
public enum UpdateInstaller {

    // MARK: Preconditions

    /// Why this copy can't update itself, or nil if it can.
    public static func blocker(for bundleURL: URL = Bundle.main.bundleURL) -> UpdateInstallError? {
        // A dev build is signed with an Apple Development certificate, whose
        // designated requirement no release satisfies — so the signature check
        // would reject every download. Say so up front instead.
        guard isDeveloperIDSigned() else { return .developmentBuild }

        // Opened straight from Downloads, Gatekeeper runs the app from a
        // randomized read-only mount. Replacing that replaces nothing.
        if bundleURL.path.contains("/AppTranslocation/") { return .translocated }

        let parent = bundleURL.deletingLastPathComponent()
        let fm = FileManager.default
        // Moving a directory to a new parent rewrites its `..`, so the bundle
        // itself must be writable as well as the folder it sits in.
        guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: bundleURL.path) else {
            return .notWritable(parent.path)
        }
        return nil
    }

    private static func isDeveloperIDSigned() -> Bool {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return false }
        // Apple's published requirement for Developer ID Application signing.
        let text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" as CFString
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(me, [], requirement) == errSecSuccess
    }

    // MARK: Download

    /// Downloads and verifies `release`, leaving the new app staged on the same
    /// volume as `bundleURL` so the final swap is a rename, not a copy.
    ///
    /// Returns the staged `.app`. Nothing about the installed app has changed
    /// when this returns, so any error here leaves the user exactly where they
    /// were.
    public static func prepare(
        _ release: AvailableRelease,
        replacing bundleURL: URL = Bundle.main.bundleURL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        let staging = try fm.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: bundleURL,
            create: true
        )
        do {
            let zip = staging.appendingPathComponent("update.zip")
            try await download(release.zipURL, to: zip, progress: progress)

            let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
            try unzip(zip, into: unpacked)
            try? fm.removeItem(at: zip)

            let app = unpacked.appendingPathComponent(bundleURL.lastPathComponent)
            guard fm.fileExists(atPath: app.appendingPathComponent("Contents/Info.plist").path) else {
                throw UpdateInstallError.noAppInArchive
            }
            try verify(candidate: app, release: release)
            return app
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    private static func download(_ url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let delegate = DownloadDelegate(destination: destination, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func unzip(_ zip: URL, into directory: URL) throws {
        // ditto, because it is what packed the archive (`make zip`) and the only
        // tool that round-trips everything a signed bundle seals.
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, directory.path]
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw UpdateInstallError.unzip }
    }

    // MARK: Verification

    static func verify(candidate app: URL, release: AvailableRelease) throws {
        // Read the plist directly: `Bundle(url:)` caches by path, and the path
        // inside a fresh staging directory is not worth trusting a cache for.
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plistURL) as? [String: Any] else {
            throw UpdateInstallError.noAppInArchive
        }
        let bundleID = info["CFBundleIdentifier"] as? String ?? "?"
        guard bundleID == Bundle.main.bundleIdentifier else { throw UpdateInstallError.wrongBundle(bundleID) }

        let shipped = (info["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init)
        guard let shipped, shipped == release.version else {
            throw UpdateInstallError.notNewer(shipped ?? ReleaseVersion(major: 0, minor: 0, patch: 0))
        }
        if let current = currentVersion, shipped <= current {
            throw UpdateInstallError.notNewer(shipped)
        }

        // The running process's requirement, taken from the kernel's view of
        // this process rather than from the bundle on disk, which is the very
        // thing about to be replaced.
        var me: SecCode?
        var myStatic: SecStaticCode?
        var requirement: SecRequirement?
        var status = SecCodeCopySelf([], &me)
        if status == errSecSuccess, let me { status = SecCodeCopyStaticCode(me, [], &myStatic) }
        if status == errSecSuccess, let myStatic { status = SecCodeCopyDesignatedRequirement(myStatic, [], &requirement) }
        guard status == errSecSuccess, let requirement else { throw UpdateInstallError.signature(status) }

        var candidate: SecStaticCode?
        status = SecStaticCodeCreateWithPath(app as CFURL, [], &candidate)
        guard status == errSecSuccess, let candidate else { throw UpdateInstallError.signature(status) }

        // Strict, every architecture, and every nested bundle (MLX's metallib
        // bundle is signed separately) — a tampered resource anywhere fails.
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        status = SecStaticCodeCheckValidity(candidate, flags, requirement)
        guard status == errSecSuccess else { throw UpdateInstallError.signature(status) }
    }

    public static var currentVersion: ReleaseVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap(ReleaseVersion.init)
    }

    // MARK: Swap

    /// Starts a small shell process that waits for this app to exit, moves the
    /// staged app into place, and opens it. The caller must quit right after.
    ///
    /// The swap happens after exit rather than now because the running app
    /// still reads from its bundle — Metal libraries, model resources — and a
    /// bundle swapped out underneath a live process can hand it half of each
    /// version. If either move fails the old app is put back and reopened, so
    /// the worst case is "nothing changed", never "no app".
    public static func relaunch(installing staged: URL, over bundleURL: URL = Bundle.main.bundleURL) throws {
        let script = #"""
        trap '' HUP
        pid="$1"; target="$2"; staged="$3"; staging="$4"
        n=0
        while /bin/kill -0 "$pid" 2>/dev/null; do
            n=$((n + 1))
            [ "$n" -gt 600 ] && exit 1
            /bin/sleep 0.1
        done
        backup="$staging/previous.app"
        if /bin/mv "$target" "$backup"; then
            if /bin/mv "$staged" "$target"; then
                /bin/rm -rf "$staging"
            else
                /bin/mv "$backup" "$target"
            fi
        fi
        /usr/bin/open "$target"
        """#
        // The staging directory is the parent of `unpacked/`, which holds the app.
        let staging = staged.deletingLastPathComponent().deletingLastPathComponent()

        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Paths go in as positional parameters, never spliced into the script.
        sh.arguments = ["-c", script, "freewhisper-update",
                        String(ProcessInfo.processInfo.processIdentifier),
                        bundleURL.path, staged.path, staging.path]
        sh.standardInput = FileHandle.nullDevice
        sh.standardOutput = FileHandle.nullDevice
        sh.standardError = FileHandle.nullDevice
        do {
            try sh.run()
        } catch {
            throw UpdateInstallError.relaunch(error.localizedDescription)
        }
        Log.app.notice("update: swap helper started (pid \(sh.processIdentifier, privacy: .public)) for \(bundleURL.path, privacy: .public)")
    }
}

/// Bridges a delegate-based download task, the only kind that reports
/// progress, to async/await. The delegate queue is serial, so `continuation`
/// is only touched from one thread at a time.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let destination: URL
    let progress: @Sendable (Double) -> Void
    var continuation: CheckedContinuation<Void, Error>?

    init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    private func finish(_ result: Result<Void, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted as soon as this returns, so it has to be
        // moved now rather than in the completion callback.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            finish(.failure(UpdateInstallError.download("HTTP \(status)")))
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(()))
        } catch {
            finish(.failure(UpdateInstallError.download(error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error is CancellationError ? error : UpdateInstallError.download(error.localizedDescription)))
        }
    }
}
