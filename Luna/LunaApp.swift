import SwiftUI

@main
struct LunaApp: App {
    @State private var state = AppState.shared

    // 2.9：不再设 idevice_set_global_timeout。查证它只管 TCP connect，
    // 对隧道建立后的 AFC 读写卡死不起作用，15 秒反而拖慢建连失败判定。
    // 超时自救在 DeviceService 层做（分片看门狗 + 整链重连）。

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(state)
                // 6.3 分享导入：文件 App 把 .ipa/.dylib 打开到 Luna
                .onOpenURL { url in
                    state.handleIncomingFile(url)
                }
        }
    }
}
