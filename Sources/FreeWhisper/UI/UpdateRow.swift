import FreeWhisperKit
import SwiftUI

/// The update control, shared by the menu bar panel and Settings → General.
struct UpdateRow: View {
    let model: UpdateModel
    /// The panel is narrow and small-type; Settings has room for a sentence.
    var compact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: compact ? 11 : 13))
                    .foregroundStyle(titleColor)
                if let detail {
                    Text(detail)
                        .font(.system(size: compact ? 10 : 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .downloading(_, let fraction) = model.state {
                    if let fraction {
                        ProgressView(value: fraction).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
            }
            Spacer(minLength: 4)
            actions
                .controlSize(compact ? .small : .regular)
                .font(.system(size: compact ? 11 : 13))
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch model.state {
        case .idle, .upToDate, .justUpdated:
            Button("Check for Updates") { model.check() }
        case .checking, .relaunching:
            ProgressView().controlSize(.small)
        case .available(let release):
            Button("Install & Relaunch") { model.install(release) }
                .buttonStyle(.borderedProminent)
        case .downloading:
            Button("Cancel") { model.cancel() }
        case .failed(_, let release):
            HStack(spacing: 6) {
                if let release {
                    Button("Download Page") { model.openReleasePage(release) }
                    Button("Retry") { model.install(release) }
                } else {
                    Button("Retry") { model.check() }
                }
            }
        }
    }

    private var version: String {
        model.currentVersion.map { "Version \($0)" } ?? "Development build"
    }

    private var title: String {
        switch model.state {
        case .idle: version
        case .checking: "Checking for updates…"
        case .upToDate: "FreeWhisper is up to date"
        case .available(let r): "Version \(r.version) is available"
        case .downloading(let r, let f):
            f.map { "Downloading \(r.version)… \(Int($0 * 100))%" } ?? "Downloading \(r.version)…"
        case .relaunching(let v): "Installing \(v)…"
        case .justUpdated(let v): "Updated to \(v)"
        case .failed(let message, _): message
        }
    }

    private var titleColor: Color {
        if case .failed = model.state { return .orange }
        return .primary
    }

    private var detail: String? {
        switch model.state {
        case .idle where !compact:
            "Checks GitHub only when you press the button."
        case .upToDate:
            version
        case .available(let r):
            r.zipSize.map { "You have \(model.currentVersion?.description ?? "?"). \(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)) download; permissions and recordings are kept." }
        default:
            nil
        }
    }
}
