import Foundation

#if canImport(ActivityKit)
import ActivityKit

// 灵动岛实时活动的数据模型：主 App 和小组件扩展各编一份。
// 静态数据（结构体本体）＝遥控器身份；动态数据（ContentState）＝会话状态文案。
@available(iOS 16.1, *)
public struct RemoteActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var subtitle: String
        public init(subtitle: String) { self.subtitle = subtitle }
    }
    public init() {}
}
#endif
