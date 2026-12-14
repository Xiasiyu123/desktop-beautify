import Foundation
// 功能接口：后续桌面美化功能都实现这个协议，注册到 all 里即可，菜单自动出现。
protocol DesktopFeature {
    var id: String { get }
    var title: String { get }
    func run()
}
enum FeatureRegistry {
    static let all: [DesktopFeature] = [
        // 示例占位，后续功能加在这里
    ]
    static func run(id: String) { all.first { $0.id == id }?.run() }
}
