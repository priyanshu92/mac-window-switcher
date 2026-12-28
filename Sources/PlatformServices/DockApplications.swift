import AppKit
import Darwin

struct DockApplications: Sendable {
    struct Instance: Sendable {
        let bundleURL: URL
        let processIdentifier: pid_t
        let launchDate: Date?
    }

    private let instances: [String: [Instance]]

    init(_ instances: [Instance]) {
        self.instances = Dictionary(grouping: instances) { $0.bundleURL.resolvingSymlinksInPath().path }
    }

    static func current() -> Self {
        Self(NSWorkspace.shared.runningApplications.compactMap { app in
            guard
                app.activationPolicy == .regular, !app.isTerminated,
                app.processIdentifier > 0, let url = app.bundleURL
            else { return nil }
            return Instance(
                bundleURL: url.standardizedFileURL,
                processIdentifier: app.processIdentifier,
                launchDate: app.launchDate ?? processStartDate(app.processIdentifier)
            )
        })
    }

    // Browsers started directly by automation can bypass Launch Services and have no launchDate.
    // https://developer.apple.com/documentation/appkit/nsrunningapplication/launchdate
    private static func processStartDate(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let seconds = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
        return Date(timeIntervalSince1970: seconds)
    }

    func targets(for icons: [URL?]) -> [DockApplicationTarget?] {
        // Dock and NSWorkspace can disagree on trailing slashes or use a symlink.
        let slots = Dictionary(grouping: icons.indices) { icons[$0]?.resolvingSymlinksInPath().path }
        var targets = [DockApplicationTarget?](repeating: nil, count: icons.count)
        for (path, indices) in slots {
            guard let path, let candidates = instances[path], candidates.count == indices.count else {
                continue
            }

            // Dock owns the AX elements. New instances normally append in launch order,
            // but there is no way to detect a manual reorder of identical icons.
            let dates = candidates.compactMap(\.launchDate)
            guard candidates.count == 1 || Set(dates).count == candidates.count else { continue }
            let ordered = candidates.sorted {
                ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast)
            }
            for (index, app) in zip(indices, ordered) {
                guard let url = icons[index] else { continue }
                targets[index] = DockApplicationTarget(bundleURL: url, processIdentifier: app.processIdentifier)
            }
        }
        return targets
    }
}
