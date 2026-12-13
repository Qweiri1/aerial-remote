import Foundation
#if canImport(ActivityKit)
import ActivityKit

// 灵动岛实时活动的生命周期管理。
//
// 机制：
//   - 网页加载成功（遥控会话就绪）→ 启动/收编活动；
//   - App 活着 → 每 45s 心跳续期（staleDate 顺延 90s），
//     静音音频流（RemoteViewController 占住的 .playback 会话）让 App 在后台
//     保持运行，遥控不中断，灵动岛内容才一直为真；
//   - 轮询发现电视服务断了 / 页面加载失败 → 立即移除活动。
//
// 系统限制（没有 APNs 推送通道，绕不开）：
//   用户在多任务里把 App 划掉（进程死亡）时，系统不会自动移除灵动岛内容，
//   会留下一个静止的"幽灵"。缓解：下次打开 App 时收编更新为新鲜内容
//   （轻点幽灵 = 重新拉起遥控器）；彻底移除可长按灵动岛点关闭。
@available(iOS 16.2, *)
final class ActivityManager {
    static let shared = ActivityManager()

    private var heartbeatTimer: Timer?
    private(set) var isActive = false

    private static func content(_ subtitle: String) -> ActivityContent<RemoteActivityAttributes.ContentState> {
        ActivityContent(
            state: RemoteActivityAttributes.ContentState(subtitle: subtitle),
            staleDate: Date().addingTimeInterval(90))
    }

    /// 启动（或收编已有的）实时活动。幂等：会话已在跑就只刷新内容。
    ///
    /// 收编只认 activityState == .active 的活动 —— end() 的移除是异步的，
    /// 刚被撤下的活动还会短暂留在 activities 列表里，不检查状态就会收编
    /// 一个正在死掉的活动，灵动岛跟着一起消失（「上滑不出现」的真凶之一）。
    func start() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let content = Self.content("运行中")
        let all = Activity<RemoteActivityAttributes>.activities
        if let live = all.first(where: { $0.activityState == .active }) {
            let c = content
            Task { await live.update(c) }
            for ghost in all where ghost.id != live.id {
                Task { await ghost.end(nil, dismissalPolicy: .immediate) }   // 清掉多余残留
            }
        } else {
            for ghost in all {
                Task { await ghost.end(nil, dismissalPolicy: .immediate) }
            }
            _ = try? Activity.request(attributes: RemoteActivityAttributes(),
                                      content: content,
                                      pushType: nil)
        }
        isActive = true
        startHeartbeat()
    }

    /// 会话结束 / 连接断开：立刻从灵动岛和锁屏移除。
    func end() {
        guard isActive else { return }
        isActive = false
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        let c = Self.content("已断开")
        for a in Activity<RemoteActivityAttributes>.activities {
            Task { await a.end(c, dismissalPolicy: .immediate) }
        }
    }

    /// 心跳：把 staleDate 顺延 90s。App 被划掉后心跳停止，内容随即视为过期。
    func heartbeat() {
        guard isActive else { return }
        let content = Self.content("运行中")
        for a in Activity<RemoteActivityAttributes>.activities {
            Task { await a.update(content) }
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            self?.heartbeat()
        }
    }
}
#endif
