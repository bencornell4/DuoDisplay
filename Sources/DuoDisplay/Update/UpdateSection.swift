import SwiftUI

/// "Updates" section near the bottom of both mode windows: the installed version and a
/// "Check for Updates" button that turns into "Update and Restart" when GitHub has a newer release.
struct UpdateSection: View {
    @ObservedObject var updater: Updater = .shared

    var body: some View {
        Section {
            row
        } header: {
            Text("Updates")
        }
        .designAnimation(value: updater.state)
    }

    @ViewBuilder
    private var row: some View {
        let installed = "Version \(updater.currentVersion) (\(updater.currentBuild))"
        switch updater.state {
        case .idle:
            StatusRow(symbol: "arrow.down.circle.fill", color: .gray,
                      title: "DuoDisplay \(updater.currentVersion)",
                      detail: "Build \(updater.currentBuild) · updates from \(Updater.repository)") {
                Button("Check for Updates") { updater.check() }
            }

        case .checking:
            StatusRow(symbol: "arrow.down.circle.fill", color: .gray,
                      title: "Checking for updates…", detail: installed) {
                ProgressView().controlSize(.small)
            }

        case .upToDate:
            StatusRow(symbol: "checkmark.circle.fill", color: .green,
                      title: "DuoDisplay is up to date", detail: installed) {
                Button("Check Again") { updater.check() }
            }

        case .available(let release):
            let blocker = release.zipURL == nil ? "This release has no app download." : updater.selfUpdateBlocker
            StatusRow(symbol: "arrow.down.circle.fill", color: .blue,
                      title: "DuoDisplay \(release.version) is available",
                      detail: "You have \(updater.currentVersion). Update both Macs so they run the same version.",
                      warning: blocker) {
                HStack(spacing: 6) {
                    Button("What’s New") { updater.openReleasePage() }
                    if blocker == nil {
                        Button("Update and Restart") { updater.confirmAndInstall() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Download") { updater.openReleasePage() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

        case .downloading(let release, let progress):
            HStack(alignment: .center, spacing: 10) {
                SymbolTile(systemName: "arrow.down.circle.fill", color: .blue)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Downloading DuoDisplay \(release.version)…")
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .accessibilityValue("\(Int(progress * 100)) percent")
                }
                Spacer(minLength: 8)
                Button("Cancel") { updater.cancelDownload() }
                    .controlSize(.small)
            }

        case .installing(let release):
            StatusRow(symbol: "arrow.down.circle.fill", color: .blue,
                      title: "Installing DuoDisplay \(release.version)…",
                      detail: "DuoDisplay restarts in a moment.") {
                ProgressView().controlSize(.small)
            }

        case .failed(let message):
            StatusRow(symbol: "exclamationmark.triangle.fill", color: .orange,
                      title: "Update failed", detail: installed, warning: message) {
                HStack(spacing: 6) {
                    Button("Open Releases") { updater.openReleasePage() }
                    Button("Try Again") { updater.check() }
                }
            }
        }
    }
}
