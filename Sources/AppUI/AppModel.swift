import Foundation
import Core

/// Holds the one and only queue, so that SwiftUI re-creating `RootScenes` never recreates it,
/// and files that arrive from the Dock before the scenes exist are not lost.
@MainActor
enum AppModel {
    private(set) static var queue: JobQueue?
    private static var pendingURLs: [URL] = []

    static func configure(_ deps: AppDependencies) -> JobQueue {
        if let queue { return queue }
        let q = JobQueue(deps: deps)
        queue = q
        if !pendingURLs.isEmpty {
            let urls = pendingURLs
            pendingURLs = []
            q.add(urls)
        }
        return q
    }

    /// Files dropped on the Dock icon / "Open With".
    static func open(_ urls: [URL]) {
        if let queue { queue.add(urls) } else { pendingURLs.append(contentsOf: urls) }
    }
}
