import SwiftUI

@main
struct M3U8GrabApp: App {
    init() {
        // iOS 15 的 List 仍由 UITableView 提供；清掉不透明底色，Liquid Glass 场景才能透出环境光。
        UITableView.appearance().backgroundColor = .clear
        UITableViewCell.appearance().backgroundColor = .clear
        UICollectionView.appearance().backgroundColor = .clear
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(nil)
        }
    }
}
