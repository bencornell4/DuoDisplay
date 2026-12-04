import AppKit
import CryptoKit
import Security

/// "Check for Updates" in the window: asks GitHub for the latest release, and if it is newer,
/// downloads the zip, checks that it is signed by the same Developer ID team as the running app,
/// swaps it in place of this app and restarts.
///
/// Only release builds (Developer ID signed) update themselves. Own builds and installs in a
/// folder this user can't write to get a "Download" button that opens the release page instead.
final class Updater: ObservableObject {
    static let shared = Updater()

    /// GitHub repository whose releases are checked. A fork's build sets `DDUpdateRepository` in
    /// Info.plist (build.sh: UPDATE_REPO=owner/repo) so it updates from the fork's releases.
    static let repository: String = {
        let custom = Bundle.main.object(forInfoDictionaryKey: "DDUpdateRepository") as? String ?? ""
        return custom.contains("/") ? custom : "LB26121/DuoDisplay"
    }()

    struct Release: Equatable {
        let version: String
        let pageURL: URL
        let zipURL: URL?
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, progress: Double)
        case installing(Release)
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"

    /// Developer ID team of the running app; nil for local and ad-hoc builds.
    private let teamID = Updater.ownTeamID()
    /// SHA-1 of the leaf certificate for builds signed with a stable self-signed certificate
    /// (build.sh "DuoDisplay Local Signing"); nil for Developer ID and ad-hoc builds.
    private let pinnedCertificate = Updater.ownTeamID() == nil ? Updater.ownLeafCertificateSHA1() : nil
    private var download: URLSessionDownloadTask?
    private var progressObservation: NSKeyValueObservation?

    /// Code requirement an update must satisfy: same team (Developer ID) or the very same
    /// certificate (self-signed fork builds); always the same bundle ID. nil: can't self-update.
    private var updateRequirement: String? {
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        if let teamID {
            return """
                anchor apple generic and identifier "\(bundleID)" \
                and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
                and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
                and certificate leaf[subject.OU] = "\(teamID)"
                """
        }
        if let pinnedCertificate {
            return "identifier \"\(bundleID)\" and certificate leaf = H\"\(pinnedCertificate)\""
        }
        return nil
    }

    /// Why this copy can't replace itself, or nil if it can.
    var selfUpdateBlocker: String? {
        guard updateRequirement != nil else {
            return "This is an own build, so it can’t update itself. Download the new version or rebuild it."
        }
        let parent = Bundle.main.bundleURL.deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: parent),
              FileManager.default.isWritableFile(atPath: Bundle.main.bundlePath) else {
            return "No permission to replace the app in “\(parent)”. Download the new version and replace it there."
        }
        return nil
    }

    // MARK: - Check

    func check() {
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        state = .checking
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DuoDisplay/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let result = Self.parseRelease(data: data, response: response, error: error)
            DispatchQueue.main.async { self?.finishCheck(result) }
        }.resume()
    }

    private func finishCheck(_ result: Result<Release, UpdateError>) {
        switch result {
        case .success(let release):
            state = Self.isVersion(release.version, newerThan: currentVersion) ? .available(release) : .upToDate
        case .failure(let error):
            state = .failed(error.message)
        }
    }

    private static func parseRelease(data: Data?, response: URLResponse?, error: Error?) -> Result<Release, UpdateError> {
        if let error {
            return .failure(UpdateError("Could not reach GitHub: \(error.localizedDescription)"))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return .failure(UpdateError("No release published yet.")) }
        if status == 403 || status == 429 { return .failure(UpdateError("GitHub is rate limiting requests. Try again later.")) }
        guard status == 200, let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else {
            return .failure(UpdateError("Unexpected answer from GitHub (HTTP \(status))."))
        }
        let assets = json["assets"] as? [[String: Any]] ?? []
        let zip = assets.first { asset in
            let name = asset["name"] as? String ?? ""
            return name.hasPrefix("DuoDisplay-") && name.hasSuffix(".zip")
        }
        let zipURL = (zip?["browser_download_url"] as? String).flatMap(URL.init(string:))
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return .success(Release(version: version, pageURL: page, zipURL: zipURL))
    }

    /// Numeric, part by part: 1.10 > 1.9, 1.0.1 > 1.0, 1.0 == 1.
    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - Install

    func openReleasePage() {
        let url: URL
        switch state {
        case .available(let r), .downloading(let r, _), .installing(let r): url = r.pageURL
        default: url = URL(string: "https://github.com/\(Self.repository)/releases/latest")!
        }
        NSWorkspace.shared.open(url)
    }

    /// Asks first: the restart briefly drops the connection to the other Mac.
    func confirmAndInstall() {
        guard case .available(let release) = state else { return }
        guard selfUpdateBlocker == nil, let zipURL = release.zipURL else {
            openReleasePage()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Update to DuoDisplay \(release.version)?"
        alert.informativeText = "DuoDisplay downloads the update and restarts. A running connection drops for a moment. Update the other Mac too, so both run the same version."
        alert.addButton(withTitle: "Update and Restart")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        startDownload(release, from: zipURL)
    }

    func cancelDownload() {
        guard case .downloading(let release, _) = state else { return }
        download?.cancel()
        download = nil
        progressObservation = nil
        state = .available(release)
    }

    private func startDownload(_ release: Release, from url: URL) {
        state = .downloading(release, progress: 0)
        var request = URLRequest(url: url)
        request.setValue("DuoDisplay/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.downloadTask(with: request) { [weak self] location, response, error in
            guard let self else { return }
            if let error = error as NSError?, error.code == NSURLErrorCancelled { return }
            // The file at `location` is deleted when this handler returns: move it first.
            let result: Result<URL, UpdateError>
            if let error {
                result = .failure(UpdateError("Download failed: \(error.localizedDescription)"))
            } else if let location, (response as? HTTPURLResponse)?.statusCode == 200 {
                result = Result { try self.keep(location) }.mapError { UpdateError("Download failed: \($0.localizedDescription)") }
            } else {
                result = .failure(UpdateError("Download failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))."))
            }
            DispatchQueue.main.async { self.finishDownload(release, result) }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = progress.fractionCompleted
            DispatchQueue.main.async {
                guard let self, case .downloading(let r, _) = self.state, r == release else { return }
                self.state = .downloading(r, progress: fraction)
            }
        }
        download = task
        task.resume()
    }

    private func keep(_ location: URL) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DuoDisplay-Update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zip = dir.appendingPathComponent("DuoDisplay.zip")
        try FileManager.default.moveItem(at: location, to: zip)
        return zip
    }

    private func finishDownload(_ release: Release, _ result: Result<URL, UpdateError>) {
        download = nil
        progressObservation = nil
        guard case .downloading(let current, _) = state, current == release else { return }   // cancelled
        switch result {
        case .failure(let error):
            state = .failed(error.message)
        case .success(let zip):
            state = .installing(release)
            let requirement = self.updateRequirement
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let outcome = Result { try Self.install(zip: zip, version: release.version, requirement: requirement) }
                try? FileManager.default.removeItem(at: zip.deletingLastPathComponent())
                DispatchQueue.main.async {
                    switch outcome {
                    case .success: Self.relaunch()
                    case .failure(let error):
                        self?.state = .failed((error as? UpdateError)?.message ?? error.localizedDescription)
                    }
                }
            }
        }
    }

    /// Unzips next to the app (same volume, so the swap is atomic), verifies the signature and
    /// version, then exchanges the bundles.
    private static func install(zip: URL, version: String, requirement: String?) throws {
        guard let requirement else { throw UpdateError("This build can’t update itself.") }
        let fm = FileManager.default
        let appURL = Bundle.main.bundleURL
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: appURL, create: true)
        defer { try? fm.removeItem(at: staging) }

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, staging.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw UpdateError("Could not unpack the update.") }

        let newApp = staging.appendingPathComponent("DuoDisplay.app")
        guard fm.fileExists(atPath: newApp.appendingPathComponent("Contents/Info.plist").path) else {
            throw UpdateError("The update doesn’t contain DuoDisplay.app.")
        }
        try verifySignature(of: newApp, requirement: requirement)

        let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist"))
        let newVersion = info?["CFBundleShortVersionString"] as? String ?? ""
        guard newVersion == version else {
            throw UpdateError("The download is version \(newVersion), expected \(version).")
        }

        // Exchange in place (keeps the path, so Dock, Login Items and permissions stay attached).
        // The old copy is deleted with the staging folder, not trashed: moving the app to the
        // Trash makes macOS uninstall its camera extension.
        let backup = staging.appendingPathComponent("Previous.app")
        try fm.moveItem(at: appURL, to: backup)
        do {
            try fm.moveItem(at: newApp, to: appURL)
        } catch {
            try? fm.moveItem(at: backup, to: appURL)   // put the old one back
            throw UpdateError("Could not replace the app: \(error.localizedDescription)")
        }
    }

    /// Valid, unmodified, and satisfying `requirement` (same team or same certificate, same bundle ID).
    private static func verifySignature(of app: URL, requirement text: String) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError("The update is not signed.")
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
            throw UpdateError("Could not check the signature.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else {
            throw UpdateError("The update’s signature doesn’t match this app (error \(status)). It was not installed.")
        }
    }

    /// Starts the new copy once this process has exited, then quits.
    private static func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$1\"",
                          String(pid), Bundle.main.bundlePath]
        do {
            try task.run()
        } catch {
            ddLog.error("Update installed, but relaunch failed: \(error.localizedDescription, privacy: .public)")
        }
        NSApp.terminate(nil)
    }

    /// SHA-1 (hex) of the running app's leaf signing certificate; nil if ad-hoc signed.
    private static func ownLeafCertificateSHA1() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return Insecure.SHA1.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    /// Team identifier from the running app's signature, if it is a Developer ID signature.
    private static func ownTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var requirement: SecRequirement?
        let developerID = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        guard SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(staticCode, [], requirement) == errSecSuccess else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

struct UpdateError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
