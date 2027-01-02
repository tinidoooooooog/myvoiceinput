import UIKit

extension RecordingEngine {
    /// 主 App 的引擎：待命、App 內錄音和動作按鈕。
    static let shared: RecordingEngine = {
        let engine = RecordingEngine(role: .app)
        engine.isInBackground = { UIApplication.shared.applicationState == .background }
        engine.keepAwake = {
            final class Holder { var task = UIBackgroundTaskIdentifier.invalid }
            let holder = Holder()
            func end() {
                UIApplication.shared.endBackgroundTask(holder.task)
                holder.task = .invalid
            }
            holder.task = UIApplication.shared.beginBackgroundTask { end() }
            return { end() }
        }
        return engine
    }()
}
