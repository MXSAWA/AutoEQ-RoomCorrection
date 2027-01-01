import SwiftUI

/// Installation information only. Tuning and playback belong to the receiver.
@main
struct AutoEQInstallerApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    Section {
                        Label("此组件只负责安装媒体输出扩展。", systemImage: "shippingbox")
                        Text("安装后，打开「AutoEQ 接收端」继续设置。授权和实际连接状态请在系统输出列表及接收端确认。")
                            .foregroundStyle(.secondary)
                    }
                    Section("检查安装") {
                        Text("1. 连接已调音的蓝牙音箱，在接收端开启系统音频接收。")
                        Text("2. 打开控制中心的音频输出列表，查看是否出现 AutoEQ。")
                        Text("3. 如果没有出现，请检查安装版本、团队授权和签名。普通版可以单独使用。")
                    }
                }
                .navigationTitle("AutoEQ 输出组件")
            }
        }
    }
}
