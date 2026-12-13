import WidgetKit
import SwiftUI
import ActivityKit

// ============================================================
//  灵动岛实时活动：遥控会话期间常驻
//
//  黑白配色：左遥控器图标、右电视图标，中间对称，不写状态文字。
//  轻点任意形态 → aerialremote://open 拉起遥控器 App
// ============================================================

private let islandWhite = Color.white

/// 锁屏横幅（也用于横屏灵动岛展开、StandBy 等场景的基底）
struct RemoteLockScreenView: View {
    var subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "appletvremote.gen1")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(islandWhite)
            VStack(alignment: .leading, spacing: 2) {
                Text("Aerial 遥控器")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(islandWhite)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(islandWhite.opacity(0.55))
            }
            Spacer(minLength: 0)
            Image(systemName: "tv.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(islandWhite)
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
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(islandWhite)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .center, spacing: 2) {
                        Text("Aerial 遥控器")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(islandWhite)
                        Text(context.state.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(islandWhite.opacity(0.5))
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: "tv.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(islandWhite)
                }
            } compactLeading: {
                Image(systemName: "appletvremote.gen1")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(islandWhite)
            } compactTrailing: {
                Image(systemName: "tv.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(islandWhite)
            } minimal: {
                Image(systemName: "appletvremote.gen1")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(islandWhite)
            }
            .widgetURL(URL(string: "aerialremote://open"))
            .keylineTint(islandWhite)
        }
    }
}
