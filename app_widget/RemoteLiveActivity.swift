import WidgetKit
import SwiftUI
import ActivityKit

// ============================================================
//  灵动岛实时活动：遥控会话期间常驻
//
//  - 回到主屏幕 / 锁屏时，灵动岛挂着「遥控器 · 运行中」
//  - 轻点任意形态 → aerialremote://open 拉起遥控器 App
//  - 会话结束（连接断开 / App 划掉后重开收编）由主 App 侧 ActivityManager 驱动
// ============================================================

private let islandAccent = Color(red: 0.20, green: 0.92, blue: 0.55)

/// 锁屏横幅（也用于横屏灵动岛展开、StandBy 等场景的基底）
struct RemoteLockScreenView: View {
    var subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "appletvremote.gen1")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(islandAccent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Aerial 遥控器")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }
            Spacer(minLength: 0)
            Text("轻点返回")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
        }
        .padding(.horizontal, 4)
    }
}

struct RemoteLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RemoteActivityAttributes.self) { context in
            RemoteLockScreenView(subtitle: context.state.subtitle)
                .activityBackgroundTint(Color(red: 0.07, green: 0.07, blue: 0.09))
                .widgetURL(URL(string: "aerialremote://open"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "appletvremote.gen1")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(islandAccent)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Aerial 遥控器")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(context.state.subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("轻点返回")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.45))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text("滑动＝触控板 · 轻点＝确定 · 音量键调电视音量")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                        .widgetURL(URL(string: "aerialremote://open"))
                }
            } compactLeading: {
                Image(systemName: "appletvremote.gen1")
                    .foregroundStyle(islandAccent)
            } compactTrailing: {
                Text(context.state.subtitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(islandAccent)
            } minimal: {
                Image(systemName: "appletvremote.gen1")
                    .foregroundStyle(islandAccent)
            }
            .widgetURL(URL(string: "aerialremote://open"))
            .keylineTint(islandAccent)
        }
    }
}
