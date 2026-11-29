import Foundation

/// 再生面ごとの収集要求をまとめる。要求の切り替えは MainActor で扱う。
@MainActor
final class PlaybackStatsCollection {
    private var sources: Set<UUID> = []
    private var pendingStop: Task<Void, Never>?
    private(set) var isEnabled = false

    func setEnabled(_ enabled: Bool, source: UUID, onChange: @escaping @MainActor (Bool) -> Void) {
        if enabled {
            sources.insert(source)
            pendingStop?.cancel()
            pendingStop = nil
            guard !isEnabled else { return }
            isEnabled = true
            onChange(true)
            return
        }

        guard sources.remove(source) != nil, sources.isEmpty else { return }
        // 全画面から埋め込みに戻るときは一時的に空になる。次の MainActor の周回まで待つ。
        pendingStop = Task { [weak self] in
            guard !Task.isCancelled, let self, sources.isEmpty else { return }
            pendingStop = nil
            isEnabled = false
            onChange(false)
        }
    }
}
