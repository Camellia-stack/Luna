import Darwin
import Foundation
import IDevice
import UIKit

// libplist 函数在 idevice 静态库里，但 idevice.h 没声明，这里手动声明链接。
@_silgen_name("plist_to_xml")
private func plist_to_xml(_ plist: UnsafeMutableRawPointer?,
                          _ xml: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                          _ length: UnsafeMutablePointer<UInt32>?) -> Int32

@_silgen_name("plist_free")
private func plist_free(_ plist: UnsafeMutableRawPointer?)

/// 设备连接层（1.5 正式版：classic 直连编排）。
///
/// 1.4 真机探针（iPhone 11 / iOS 26.7）三项全通：路线A 明文、路线A
/// StartSession、ff00led fe80:ff00::1 StartSession 加密会话都建成。
/// 旧 RPPairing 49152 隧道被系统拒绝本机来源（ConnectionReset），已删除。
///
/// 3.1 链路：路线A 优先 ::ffff:<en0 Wi-Fi / bridge100 热点 IPv4>:62078，
/// fe80:ff00::1 只兜底（纯蜂窝无热点时 ff00led 小包通、大文件写入卡死/
/// ConnectionReset，真机日志已证；SideKite 蜂窝下也是借热点 bridge100）。
/// composite classic 部分
/// StartSession -> heartbeat 保活 -> CoreDeviceProxy -> RSD 隧道
/// （core_device_proxy_new -> RSD 端口 -> create_tcp_adapter ->
/// adapter_connect -> rsd_handshake_new），每个服务端口同形状直连 socket。
/// 下游应用列表/安装/AFC/misagent 走 RSD，不变。
/// 每一步都记 DiagLog，工具页可复制原文。
enum DeviceService {

    private static let lockdowndPort: UInt16 = 62078

    // MARK: - 错误处理

    private static func check(_ err: UnsafeMutablePointer<IdeviceFfiError>?, step: String) throws {
        guard let err else { return }
        let message = err.pointee.message.map { String(cString: $0) } ?? "未知错误"
        let code = err.pointee.code
        idevice_error_free(err)
        DiagLog.fail(step, "code=\(code) \(message)")
        throw LunaError.device(code: Int(code), detail: message)
    }

    // MARK: - 配对文件

    // MARK: - 隧道会话

    private final class Tunnel {
        let adapter: OpaquePointer
        let handshake: OpaquePointer
        /// 实际走的路线（路线A Wi-Fi / 路线A 热点 / ff00led / 回环…），
        /// 缓存复用判断用：ff00led 缓存遇上 Wi-Fi/热点出现必须重建。
        var routeLabel = ""

        private var heartbeat: OpaquePointer?
        private let heartbeatQueue = DispatchQueue(label: "luna.heartbeat")
        private let stateLock = NSLock()
        private var heartbeatAlive = true
        private let heartbeatDone = DispatchSemaphore(value: 0)
        /// 首个 Polo 已回的信号：AFC 前等它，确认心跳会话真活着。
        /// 社区头号断因：走网络连 lockdownd 不答心跳，iOS 约 0.1 秒断服务连接。
        private let firstPolo = DispatchSemaphore(value: 0)
        private var firstPoloSent = false

        init(adapter: OpaquePointer, handshake: OpaquePointer, heartbeat: OpaquePointer?) {
            self.adapter = adapter
            self.handshake = handshake
            self.heartbeat = heartbeat
            if let heartbeat {
                heartbeatQueue.async { [weak self] in
                    defer { self?.heartbeatDone.signal() }
                    // interval 是等 marco 的秒数：设备约每 15 秒发一次 marco，
                    // 并在 new_interval 里告诉下一次间隔。1.7 改成等 5 秒是回归：
                    // marco 还没来就超时报错、心跳循环退出、不再回 polo，
                    // 设备随即关掉整条隧道，缓存复用时报 adapter closed。
                    // 正确做法：等 设备间隔 + 10 秒宽限，并采用设备回的新间隔。
                    var waitInterval: UInt64 = 15
                    while self?.isHeartbeatAlive == true {
                        var newInterval: UInt64 = 0
                        if let err = heartbeat_get_marco(heartbeat, waitInterval + 10, &newInterval) {
                            idevice_error_free(err)
                            break
                        }
                        if newInterval > 0 { waitInterval = newInterval }
                        if let err = heartbeat_send_polo(heartbeat) {
                            idevice_error_free(err)
                            break
                        }
                        if self?.firstPoloSent == false {
                            self?.firstPoloSent = true
                            self?.firstPolo.signal()
                        }
                    }
                }
            } else {
                heartbeatDone.signal()
            }
        }

        /// 3.4 适配 idevice v0.1.69 所有权：adapter/handshake 句柄非线程安全，
        /// *_connect_rsd 内部取 &mut。每个服务连接用克隆句柄，连接后即可释放
        /// 克隆（流自身保活 adapter），不再多条队列共用同一句柄并发 &mut。
        /// 3.5：clone 失败绝不回退原句柄——调用方无条件 defer free，
        /// 回退会释放隧道原句柄、缓存变野指针、deinit 再 free 一次。
        func clonedHandles() throws -> (adapter: OpaquePointer, handshake: OpaquePointer) {
            guard let clonedAdapter = adapter_clone(adapter) else {
                throw LunaError.message("克隆隧道句柄失败（adapter_clone 返回空），隧道判定失效")
            }
            guard let clonedHandshake = rsd_handshake_clone(handshake) else {
                adapter_free(clonedAdapter)
                throw LunaError.message("克隆隧道句柄失败（rsd_handshake_clone 返回空），隧道判定失效")
            }
            return (clonedAdapter, clonedHandshake)
        }

        /// 等首个 Polo（最多 seconds 秒）。无心跳（回环）直接返回 true。
        func waitForFirstPolo(seconds: Double) -> Bool {
            guard heartbeat != nil else { return true }
            if firstPoloSent { return true }
            return firstPolo.wait(timeout: .now() + seconds) == .success
        }

        private var isHeartbeatAlive: Bool {
            stateLock.lock(); defer { stateLock.unlock() }
            return heartbeatAlive
        }

        deinit {
            // 先停循环、等它退出，再释放句柄。
            // 旧版直接 heartbeat_client_free，循环还阻塞在 get_marco 里用已释放
            // 句柄（use-after-free），是切 tab 卡死/崩溃的头号嫌疑。
            stateLock.lock(); heartbeatAlive = false; stateLock.unlock()
            // 等 marco 最长可达 设备间隔+10 秒，不能在 deviceQueue 上干等那么久，
            // 也不能在循环还用句柄时 free（use-after-free）。
            // 给 3 秒宽限：循环已退出（隧道已死时通常如此）就正常释放；
            // 还没退出就故意泄漏这个 heartbeat 句柄，保命优先于省内存。
            if heartbeatDone.wait(timeout: .now() + 3) == .success {
                if let heartbeat { heartbeat_client_free(heartbeat) }
            }
            rsd_handshake_free(handshake)
            adapter_free(adapter)
        }
    }

    // MARK: - 串行队列 + 隧道单例复用

    /// 所有设备 FFI 只在这条串行队列上跑：防并发建连、防 FFI 重入、
    /// 主线程永不被同步 FFI 阻塞。公开入口都是 async，内部 sync 实现只在队列内调用。
    private static let deviceQueue = DispatchQueue(label: "luna.device", qos: .userInitiated)

    /// 3.0 可放弃安装控制：同步 FFI 卡死杀不掉，只能放弃等待、释放 UI。
    /// 代次 token：取消/超时后旧代次结果一律丢弃并记日志。
    /// 3.5 设备门（deviceGateOwner）：任一设备操作（列表/UDID/诊断/卸载/
    /// 安装）进门前原子占门，底层 worker 真正返回才放门。被放弃的卡死
    /// 调用没返回前门一直占着，后续操作立即报错，不排队陪葬、不并发碰
    /// 同一条隧道。旧 abandonedBusy 只在放弃后置位、检查与入队之间有
    /// 竞态（列表先入队、安装后卡死持锁，列表无限等锁），已删除。
    final class InstallControl {
        let generation: Int
        private let lock = NSLock()
        private var _cancelled = false
        private var _step = "准备安装"
        private var _lastProgress = Date()
        init(generation: Int) { self.generation = generation }
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
        var step: String { lock.lock(); defer { lock.unlock() }; return _step }
        var secondsSinceProgress: TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return Date().timeIntervalSince(_lastProgress)
        }
        func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
        func markStep(_ name: String) {
            lock.lock(); _step = name; _lastProgress = Date(); lock.unlock()
        }
        func markProgress() { lock.lock(); _lastProgress = Date(); lock.unlock() }
    }

    private static let stateLock = NSLock()
    private static var generationCounter = 0
    /// 当前占门的设备操作名；nil = 空闲。只在 stateLock 下读写。
    private static var deviceGateOwner: String?
    private(set) static var currentInstall: InstallControl?

    /// 原子占门：成功返回 true；已有操作在跑（含被放弃但底层还没返回的
    /// 卡死调用）返回 false，调用方立即报错，绝不排队。
    private static func acquireDeviceGate(_ owner: String) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard deviceGateOwner == nil else { return false }
        deviceGateOwner = owner
        return true
    }

    private static func releaseDeviceGate(_ owner: String) {
        stateLock.lock()
        if deviceGateOwner == owner { deviceGateOwner = nil }
        stateLock.unlock()
    }

    private static func deviceGateBusyError() -> LunaError {
        stateLock.lock(); let owner = deviceGateOwner; stateLock.unlock()
        return LunaError.message("设备连接正忙（\(owner ?? "未知操作") 还没结束，卡死的底层调用可能还没返回）。等一会儿再试，还不行就重启 Luna。日志在工具页。")
    }

    static func cancelCurrentInstall() {
        stateLock.lock(); let control = currentInstall; stateLock.unlock()
        control?.cancel()
        DiagLog.step("用户取消安装", "代次 \(control?.generation ?? -1)，底层同步调用无法强杀，结果将丢弃")
    }

    private static func onDeviceQueue<T>(owner: String = "设备操作",
                                         _ work: @escaping () throws -> T) async throws -> T {
        guard acquireDeviceGate(owner) else { throw deviceGateBusyError() }
        return try await withCheckedThrowingContinuation { cont in
            deviceQueue.async {
                let result = Result { try work() }
                // worker 真正返回才放门；放门在 resume 前，调用方拿到结果
                // 立刻发起下一个设备操作也不会被自己误拦。
                releaseDeviceGate(owner)
                cont.resume(with: result)
            }
        }
    }

    /// 同步 FFI 步骤打点：开始/结束都落盘，卡死时日志最后一行就是卡点。
    private static func stepped<T>(_ name: String, control: InstallControl?,
                                   _ body: () throws -> T) throws -> T {
        control?.markStep(name)
        DiagLog.step("▶ 开始", name)
        let started = Date()
        do {
            let value = try body()
            DiagLog.ok("◀ 完成 \(name)", String(format: "%.1f 秒", Date().timeIntervalSince(started)))
            control?.markProgress()
            return value
        } catch {
            DiagLog.fail("◀ 失败 \(name)", error.localizedDescription)
            throw error
        }
    }

    private static var cachedTunnel: Tunnel?
    private static var cachedTunnelMethod: ConnectionMethod?

    /// 3.4：隧道使用串行锁。安装跑独立队列、列表/诊断跑 deviceQueue，
    /// 两边曾可同时用同一隧道、甚至一边 invalidate 释放句柄另一边还在用
    /// （use-after-free，表现为界面卡死）。所有隧道使用段持锁。
    /// 3.5：设备门已保证同一时刻只有一个设备操作，锁只作第二道防线；
    /// 拿锁带 10 秒超时，卡死调用持锁不放时报错退出，绝不无限排队。
    private static let tunnelLock = NSLock()

    private static func acquireTunnelLock(timeout: TimeInterval = 10) throws {
        guard tunnelLock.lock(before: Date().addingTimeInterval(timeout)) else {
            throw LunaError.message("隧道被上一个卡死的操作占着（\(Int(timeout)) 秒没拿到锁）。重启 Luna 后再试，日志在工具页。")
        }
    }

    /// 隧道单例：建一次复用，tab 切换/重复刷新不重建。
    /// 只能在 deviceQueue 上调用。
    private static func sharedTunnel() throws -> Tunnel {
        // 连接方式在设置页换过，旧隧道作废重建
        if let cachedTunnel, cachedTunnelMethod == ConnectionMethod.current {
            // 3.1：缓存是 ff00led 兜底路线、现在 Wi-Fi/热点已出现（如刚开
            // 个人热点），必须重建走路线A，不然大文件写入照样卡死。
            let state = NetworkState.current()
            if cachedTunnel.routeLabel == "ff00led",
               state.wifiAddress != nil || state.hotspotAddress != nil {
                DiagLog.step("缓存隧道是 ff00led，Wi-Fi/热点已出现，重建走路线A")
            } else {
                return cachedTunnel
            }
        }
        invalidateTunnel()
        // 建连单飞：所有设备 FFI 只在串行 deviceQueue 上跑，天然同一时刻
        // 只建一条隧道（AltLoad 教训：重叠建连双双卡死）。
        // 最多 3 轮、总预算 45 秒，轮间查预算（阻塞 FFI 本身靠 socket
        // 5 秒 connect 超时兜底），超预算就报错不死等。
        let deadline = Date().addingTimeInterval(45)
        var tunnel: Tunnel?
        var lastError: Error?
        for round in 1...3 {
            do { tunnel = try makeTunnel(); break }
            catch {
                lastError = error
                DiagLog.fail("建连第 \(round) 轮", error.localizedDescription)
                if Date() > deadline { break }
            }
        }
        guard let tunnel else {
            throw lastError ?? LunaError.message("建连失败")
        }
        cachedTunnel = tunnel
        cachedTunnelMethod = ConnectionMethod.current
        return tunnel
    }

    /// 出错时丢弃缓存隧道，下次重建。只能在 deviceQueue 上调用。
    private static func invalidateTunnel() {
        cachedTunnel = nil
        cachedTunnelMethod = nil
    }

    /// 用缓存隧道执行操作；失败就丢弃缓存、重建隧道、自动重试一次。
    /// 缓存隧道可能已被设备关掉（心跳断、闲置超时），复用时报 adapter closed，
    /// 不能把这种可恢复错误直接弹给用户。只能在 deviceQueue 上调用。
    private static func withTunnel<T>(_ operation: (Tunnel) throws -> T) throws -> T {
        try acquireTunnelLock(); defer { tunnelLock.unlock() }
        do {
            return try operation(try sharedTunnel())
        } catch {
            DiagLog.step("隧道失效，自动重建重试一次", error.localizedDescription)
            invalidateTunnel()
            do {
                return try operation(try sharedTunnel())
            } catch {
                invalidateTunnel()
                throw error
            }
        }
    }

    private static func makeAddress(text: String, port: UInt16) -> sockaddr_in6? {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        guard inet_pton(AF_INET6, text, &address.sin6_addr) == 1 else { return nil }
        if text.hasPrefix("fe80") {
            address.sin6_scope_id = if_nametoindex("lo0")
        }
        return address
    }

    private static func loadPairingData() throws -> Data {
        guard let data = PairingStore.loadData() else {
            throw LunaError.message("还没导入配对文件，先去设置页导入")
        }
        return data
    }

    /// 诊断用：报告配对文件里有哪些键（只报键名，不报内容）。
    static func pairingKeysDescription() -> String {
        guard let data = PairingStore.loadData(),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any] else {
            return "配对文件无法解析"
        }
        let classic = ["HostID", "SystemBUID", "HostCertificate", "RootCertificate"].filter { dict[$0] != nil }
        let rp = ["public_key", "private_key", "identifier", "alt_irk"].filter { dict[$0] != nil }
        return "classic 键 \(classic.count)/4，RP 键 \(rp.count)/4（\(rp.joined(separator: ","))）"
    }

    // MARK: - classic 直连编排

    private static func loadClassicPairing() throws -> OpaquePointer {
        let data = try loadPairingData()
        var pairing: OpaquePointer?
        try data.withUnsafeBytes { raw in
            try check(idevice_pairing_file_from_bytes(
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                UInt(data.count), &pairing), step: "解析 classic 配对文件")
        }
        guard let pairing else {
            throw LunaError.message("配对文件 classic 部分解析为空，重新用 iLoader 导出 composite 文件再导入")
        }
        return pairing
    }

    /// 同形状直连 socket 交 idevice，得到 IdeviceHandle（库内部 dup fd）。
    private static func makeIdevice(addressText: String, port: UInt16) throws -> OpaquePointer {
        let fd = try directSocket(addressText: addressText, port: port)
        defer { close(fd) }
        var handle: OpaquePointer?
        try check(idevice_from_fd(fd, "Luna", &handle), step: "idevice_from_fd \(addressText):\(port)")
        guard let handle else { throw LunaError.message("创建设备连接失败") }
        return handle
    }

    /// 建 lockdownd 会话并 StartSession（TLS），调用方负责 lockdownd_client_free。
    private static func makeLockdownd(addressText: String, pairing: OpaquePointer) throws -> OpaquePointer {
        let handle = try makeIdevice(addressText: addressText, port: lockdowndPort)
        var client: OpaquePointer?
        do {
            try check(lockdownd_new(handle, &client), step: "lockdownd_new \(addressText)")
        } catch {
            idevice_free(handle)
            throw error
        }
        guard let client else { throw LunaError.message("创建 lockdownd 会话失败") }
        do {
            try check(lockdownd_start_session(client, pairing), step: "StartSession \(addressText)")
        } catch {
            lockdownd_client_free(client)
            throw error
        }
        return client
    }

    /// lockdownd 会话里 start_service 拿端口，同形状直连过去，需 SSL 则升级 TLS。
    /// 返回的 handle 交给各服务 *_new 消费，或 idevice_free。
    private static func connectService(addressText: String, name: String, pairing: OpaquePointer) throws -> OpaquePointer {
        let lockdownd = try makeLockdownd(addressText: addressText, pairing: pairing)
        defer { lockdownd_client_free(lockdownd) }
        var port: UInt16 = 0
        var ssl = false
        try check(lockdownd_start_service(lockdownd, name, &port, &ssl), step: "start_service \(name)")
        guard port != 0 else { throw LunaError.message("设备没给 \(name) 服务分配端口") }
        DiagLog.ok("服务端口", "\(name) -> \(port)，SSL \(ssl ? "是" : "否")")
        let handle = try makeIdevice(addressText: addressText, port: port)
        if ssl {
            do {
                try check(idevice_start_session(handle, pairing, false), step: "服务 TLS \(name)")
            } catch {
                idevice_free(handle)
                throw error
            }
        }
        return handle
    }

    /// 单地址全程：StartSession -> heartbeat -> CoreDeviceProxy -> RSD。
    private static func makeTunnelVia(addressText: String, label: String, pairing: OpaquePointer) throws -> Tunnel {
        DiagLog.step("建 classic 隧道", "\(label) \(addressText):\(lockdowndPort)")

        // heartbeat 保活（失败不致命）
        var heartbeat: OpaquePointer?
        do {
            let hbHandle = try connectService(addressText: addressText,
                                              name: "com.apple.mobile.heartbeat", pairing: pairing)
            do {
                try check(heartbeat_new(hbHandle, &heartbeat), step: "heartbeat_new")
                DiagLog.ok("heartbeat 保活")
            } catch {
                idevice_free(hbHandle)
                throw error
            }
        } catch {
            DiagLog.step("heartbeat 失败（不致命，继续）", error.localizedDescription)
            heartbeat = nil
        }

        do {
            let proxyHandle = try connectService(
                addressText: addressText,
                name: "com.apple.internal.devicecompute.CoreDeviceProxy", pairing: pairing)
            var proxy: OpaquePointer?
            do {
                try check(core_device_proxy_new(proxyHandle, &proxy), step: "core_device_proxy_new")
            } catch {
                idevice_free(proxyHandle)
                throw error
            }
            guard let proxy else { throw LunaError.message("CoreDeviceProxy 返回空句柄") }

            var rsdPort: UInt16 = 0
            try check(core_device_proxy_get_server_rsd_port(proxy, &rsdPort), step: "取 RSD 端口")
            DiagLog.ok("CoreDeviceProxy 隧道", "RSD 端口 \(rsdPort)")

            var adapter: OpaquePointer?
            try check(core_device_proxy_create_tcp_adapter(proxy, &adapter), step: "create_tcp_adapter")
            // create_tcp_adapter 后 proxy 不可再用，adapter 接管
            guard let adapter else { throw LunaError.message("TCP adapter 返回空句柄") }

            var stream: OpaquePointer?
            do {
                try check(adapter_connect(adapter, rsdPort, &stream), step: "adapter_connect RSD")
            } catch {
                adapter_free(adapter)
                throw error
            }
            guard let stream else {
                adapter_free(adapter)
                throw LunaError.message("adapter_connect 返回空流")
            }
            var handshake: OpaquePointer?
            do {
                try check(rsd_handshake_new(stream, &handshake), step: "rsd_handshake_new")
            } catch {
                adapter_free(adapter)
                throw error
            }
            guard let handshake else {
                adapter_free(adapter)
                throw LunaError.message("RSD handshake 返回空句柄")
            }
            DiagLog.ok("RSD 隧道建立", label)
            DiagLog.ok("实际路线", label)
            let tunnel = Tunnel(adapter: adapter, handshake: handshake, heartbeat: heartbeat)
            tunnel.routeLabel = label
            return tunnel
        } catch {
            if let heartbeat { heartbeat_client_free(heartbeat) }
            throw error
        }
    }

    /// 回环链路：10.7.0.1:49152 RPPairing 隧道（SideStore 同款）。
    /// 对应 VPN（WireGuard/小火箭/ClashMi/LocalDevVPN）把 10.7.0.1 流量
    /// 在手机内部绕回来，remotepairingd 才接受；没开回环会连接失败。
    /// 用 composite 配对文件的 RP 部分 pair-verify。
    private static func makeLoopbackTunnel(method: ConnectionMethod) throws -> Tunnel {
        DiagLog.step("建回环隧道", "\(method.title) 10.7.0.1:49152")
        let data = try loadPairingData()
        var pairing: OpaquePointer?
        try data.withUnsafeBytes { raw in
            try check(rp_pairing_file_from_bytes(
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                UInt(data.count), &pairing), step: "解析 RP 配对文件")
        }
        guard let pairing else {
            throw LunaError.message("配对文件 RP 部分解析为空，重新用 iLoader 导出 composite 文件再导入")
        }
        defer { rp_pairing_file_free(pairing) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(49152).bigEndian
        guard inet_pton(AF_INET, "10.7.0.1", &address.sin_addr) == 1 else {
            throw LunaError.message("回环地址无效")
        }
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?
        do {
            try withUnsafePointer(to: &address) { pointer in
                try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                    try check(tunnel_create_rppairing(
                        sockAddr, socklen_t(MemoryLayout<sockaddr_in>.size),
                        "Luna", pairing, nil, nil, &adapter, &handshake),
                        step: "RPPairing 回环隧道 \(method.title)")
                }
            }
        } catch {
            throw LunaError.message("回环隧道连不上：确认\(method.title)已打开再试。\(method.usage)（\(error.localizedDescription)）")
        }
        guard let adapter, let handshake else {
            if let adapter { adapter_free(adapter) }
            throw LunaError.message("回环隧道返回空句柄，确认回环 VPN 已打开再试")
        }
        DiagLog.ok("RSD 隧道建立", "回环 \(method.title)")
        // 回环隧道不需要 classic heartbeat 保活
        let tunnel = Tunnel(adapter: adapter, handshake: handshake, heartbeat: nil)
        tunnel.routeLabel = "回环 \(method.title)"
        return tunnel
    }

    /// 正式链路：按设置页连接方式分流。3.1 直连路线A 优先
    /// （en0 Wi-Fi → bridge100 热点），ff00led 只兜底；
    /// 回环方式走 10.7.0.1:49152 RPPairing。
    private static func makeTunnel() throws -> Tunnel {
        let method = ConnectionMethod.current
        if method.isLoopback {
            return try makeLoopbackTunnel(method: method)
        }
        let pairing = try loadClassicPairing()
        defer { idevice_pairing_file_free(pairing) }

        let state = NetworkState.current()
        var candidates: [(String, String)] = []
        if let wifi = state.wifiAddress { candidates.append(("::ffff:\(wifi)", "路线A Wi-Fi")) }
        if let hotspot = state.hotspotAddress { candidates.append(("::ffff:\(hotspot)", "路线A 热点")) }
        candidates.append(("fe80:ff00::1", "ff00led"))
        DiagLog.step("直连候选顺序", candidates.map(\.1).joined(separator: " → "))

        var lastError: Error?
        for (addressText, label) in candidates {
            do {
                return try makeTunnelVia(addressText: addressText, label: label, pairing: pairing)
            } catch {
                DiagLog.fail("隧道 \(label)", error.localizedDescription)
                lastError = error
            }
        }
        let hint = "直连都失败，开 Wi-Fi 或个人热点后重试；还不行把诊断日志发回来"
        if let lastError {
            throw LunaError.message("\(hint)（\(lastError.localizedDescription)）")
        }
        throw LunaError.message(hint)
    }

    // MARK: - plist 转换

    private static func plistToObject(_ plist: UnsafeMutableRawPointer?) -> Any? {
        guard let plist else { return nil }
        var xml: UnsafeMutablePointer<CChar>?
        var length: UInt32 = 0
        guard plist_to_xml(plist, &xml, &length) == 0, let xml else { return nil }
        let data = Data(bytes: xml, count: Int(length))
        free(xml)
        return try? PropertyListSerialization.propertyList(from: data, format: nil)
    }

    // MARK: - 设备信息 / 连接诊断

    static func deviceUDID() async throws -> String {
        try await onDeviceQueue(owner: "读取 UDID") {
            DiagLog.reset("读取 UDID")
            return try withTunnel { try udid(tunnel: $0) }
        }
    }

    private static func udid(tunnel: Tunnel) throws -> String {
        var client: OpaquePointer?
        let handles = try tunnel.clonedHandles()
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        try check(lockdownd_connect_rsd(handles.adapter, handles.handshake, &client), step: "RSD lockdownd 连接")
        guard let client else { throw LunaError.message("创建 lockdownd 会话失败") }
        defer { lockdownd_client_free(client) }
        var plist: UnsafeMutableRawPointer?
        try check(lockdownd_get_value(client, "UniqueDeviceID", nil, &plist), step: "读 UniqueDeviceID")
        defer { plist_free(plist) }
        guard let udid = plistToObject(plist) as? String else {
            throw LunaError.message("没读到设备 UDID")
        }
        DiagLog.ok("设备 UDID", udid)
        return udid
    }

    /// 设备名（设置里改的那个名字，如「Li 的 iPhone」），lockdownd DeviceName。
    static func deviceName() async throws -> String {
        try await onDeviceQueue(owner: "读取设备名") {
            return try withTunnel { try deviceName(tunnel: $0) }
        }
    }

    private static func deviceName(tunnel: Tunnel) throws -> String {
        var client: OpaquePointer?
        let handles = try tunnel.clonedHandles()
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        try check(lockdownd_connect_rsd(handles.adapter, handles.handshake, &client), step: "RSD lockdownd 连接")
        guard let client else { throw LunaError.message("创建 lockdownd 会话失败") }
        defer { lockdownd_client_free(client) }
        var plist: UnsafeMutableRawPointer?
        try check(lockdownd_get_value(client, "DeviceName", nil, &plist), step: "读 DeviceName")
        defer { plist_free(plist) }
        guard let name = plistToObject(plist) as? String, !name.isEmpty else {
            throw LunaError.message("没读到设备名")
        }
        DiagLog.ok("设备名", name)
        return name
    }

    /// 工具页分步诊断：每一步单独记日志，断在哪一步一目了然。
    static func runDiagnostics() async -> String {
        guard acquireDeviceGate("连接诊断") else {
            DiagLog.fail("连接诊断", deviceGateBusyError().localizedDescription)
            return DiagLog.text
        }
        return await withCheckedContinuation { cont in
            deviceQueue.async {
                let text = runDiagnosticsSync()
                releaseDeviceGate("连接诊断")
                cont.resume(returning: text)
            }
        }
    }

    private static func runDiagnosticsSync() -> String {
        DiagLog.reset("连接诊断")
        DiagLog.step("配对文件", pairingKeysDescription())
        let state = NetworkState.current()
        DiagLog.step("连接方式", ConnectionMethod.current.title)
        DiagLog.step("网络状态", "Wi-Fi \(state.wifiAddress ?? "无")，热点 \(state.hotspotAddress ?? "无")，蜂窝 \(state.hasCellular ? "有" : "无")，VPN \(state.hasVPN ? "有" : "无")")

        // 1.4 探针：验证 classic 直连路线在 iOS 26.7 上通不通。
        // a) 路线 A 形状明文 QueryType；b) 路线 A 完整 StartSession TLS（决定性）；
        // c) ff00led 形状 StartSession。每项独立报告。
        let localIP = state.wifiAddress ?? state.hotspotAddress
        if let localIP {
            let source = state.wifiAddress != nil ? "en0 Wi-Fi" : "bridge 热点"
            do {
                let type = try queryTypeProbe(addressText: "::ffff:\(localIP)")
                DiagLog.ok("探针a 路线A明文应答", "\(source) \(localIP) -> \(type)")
            } catch {
                DiagLog.fail("探针a 路线A明文应答", "\(source) \(localIP)：\(error.localizedDescription)")
            }
            do {
                let udid = try startSessionProbe(addressText: "::ffff:\(localIP)", label: "探针b 路线A StartSession")
                DiagLog.ok("探针b 路线A StartSession", "加密会话建成，UDID \(udid)")
            } catch {
                DiagLog.fail("探针b 路线A StartSession", error.localizedDescription)
            }
        } else {
            DiagLog.step("探针a/b 路线A", "跳过：无 Wi-Fi 也无热点地址（开 Wi-Fi 或个人热点再跑）")
        }
        do {
            let udid = try startSessionProbe(addressText: "fe80:ff00::1", label: "探针c ff00led StartSession")
            DiagLog.ok("探针c ff00led StartSession", "加密会话建成，UDID \(udid)")
        } catch {
            DiagLog.fail("探针c ff00led StartSession", error.localizedDescription)
        }

        do {
            let apps = try withTunnel { tunnel -> [InstalledApp] in
                _ = try udid(tunnel: tunnel)
                return try listApps(tunnel: tunnel)
            }
            DiagLog.ok("正式链路诊断完成", "隧道通，应用列表 \(apps.count) 个，链路全通")
        } catch {
            DiagLog.fail("诊断中断", error.localizedDescription)
        }
        return DiagLog.text
    }

    /// 直连 lockdownd 的 socket 形状（原理参考 ldprobe/3uFPSync 公开说明，独立实现）：
    /// AF_INET6 双栈（IPV6_V6ONLY=0）+ IPV6_BOUND_IF=lo0（connect 前设），
    /// 目标 ::ffff:<本机 IPv4>:62078、scope_id=0；fe80 目标则 scope_id=lo0。
    /// 返回已 connect 的 fd，调用方负责 close（交给 idevice_from_fd 后也可 close，库内部 dup）。
    private static func directSocket(addressText: String, port: UInt16) throws -> Int32 {
        guard var address = makeAddress(text: addressText, port: port) else {
            throw LunaError.message("地址无效 \(addressText)")
        }
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LunaError.message("建不了 socket：\(String(cString: strerror(errno)))") }
        var enabled: Int32 = 1
        var disabled: Int32 = 0
        var loopbackIndex = if_nametoindex("lo0")
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &disabled, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loopbackIndex, socklen_t(MemoryLayout<UInt32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // 3.5：非阻塞 connect + poll 5 秒硬超时。旧版阻塞 connect 不受
        // SO_RCVTIMEO/SNDTIMEO 约束，地址不可达时能挂到系统 TCP 超时
        // （分钟级），45 秒建连预算是假的。连上后恢复阻塞再交 idevice。
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS else {
                let code = errno
                close(fd)
                throw LunaError.message("connect \(addressText):\(port) 失败：\(String(cString: strerror(code)))（\(code)）")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let polled = poll(&pfd, 1, 5000)
            guard polled > 0 else {
                close(fd)
                throw LunaError.message("connect \(addressText):\(port) 超时（5 秒无应答）")
            }
            var sockError: Int32 = 0
            var sockErrorLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockError, &sockErrorLen)
            guard sockError == 0 else {
                close(fd)
                throw LunaError.message("connect \(addressText):\(port) 失败：\(String(cString: strerror(sockError)))（\(sockError)）")
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }

    /// 明文 QueryType 探针，只测地址形状能不能过沙盒、lockdownd 应不应答。
    private static func queryTypeProbe(addressText: String) throws -> String {
        let fd = try directSocket(addressText: addressText, port: lockdowndPort)
        defer { close(fd) }
        let body = try PropertyListSerialization.data(
            fromPropertyList: ["Label": "Luna", "Request": "QueryType"], format: .xml, options: 0)
        var message = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        message.append(body)
        try sendAll(message, on: fd)
        let header = try receiveAll(4, on: fd)
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= 65536 else { throw LunaError.message("应答长度异常 \(length)") }
        let reply = try PropertyListSerialization.propertyList(from: receiveAll(length, on: fd), format: nil)
        guard let type = (reply as? [String: Any])?["Type"] as? String else {
            throw LunaError.message("应答不是 lockdownd")
        }
        return type
    }

    /// 完整 StartSession 探针：直连 socket 交 idevice，用 composite 的 classic 部分
    /// 建加密会话，再读一次 UDID 验证会话可用。成功返回 UDID。
    private static func startSessionProbe(addressText: String, label: String) throws -> String {
        let pairing = try loadClassicPairing()
        defer { idevice_pairing_file_free(pairing) }
        let client = try makeLockdownd(addressText: addressText, pairing: pairing)
        defer { lockdownd_client_free(client) }
        var plist: UnsafeMutableRawPointer?
        try check(lockdownd_get_value(client, "UniqueDeviceID", nil, &plist), step: "\(label) 会话内读 UDID")
        defer { plist_free(plist) }
        guard let udid = plistToObject(plist) as? String else {
            throw LunaError.message("会话建成了但没读到 UDID")
        }
        return udid
    }

    private static func sendAll(_ data: Data, on fd: Int32) throws {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!.advanced(by: sent), data.count - sent, 0)
            }
            guard n > 0 else { throw LunaError.message("发送失败") }
            sent += n
        }
    }

    private static func receiveAll(_ length: Int, on fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(length, 65536))
        while data.count < length {
            let n = recv(fd, &buffer, min(buffer.count, length - data.count), 0)
            guard n > 0 else { throw LunaError.message("接收失败（连接被关）") }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    // MARK: - 应用列表 + 描述文件到期

    static func listInstalledApps() async throws -> [InstalledApp] {
        try await onDeviceQueue(owner: "读取应用列表") {
            DiagLog.reset("读取应用列表")
            return try withTunnel { try listApps(tunnel: $0) }
        }
    }

    private static func listApps(tunnel: Tunnel) throws -> [InstalledApp] {
        var client: OpaquePointer?
        let handles = try tunnel.clonedHandles()
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        try check(installation_proxy_connect_rsd(handles.adapter, handles.handshake, &client),
                  step: "RSD installation_proxy 连接")
        guard let client else { throw LunaError.message("创建 installation_proxy 失败") }
        defer { installation_proxy_client_free(client) }

        var result: UnsafeMutableRawPointer?
        var count = 0
        try check(installation_proxy_get_apps(client, "User", nil, 0, &result, &count),
                  step: "installation_proxy 列应用")
        defer { if let result { idevice_plist_array_free(result.assumingMemoryBound(to: UnsafeMutableRawPointer?.self), UInt(count)) } }

        var apps: [InstalledApp] = []
        if let result {
            let array = result.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            for i in 0..<count {
                guard let dict = plistToObject(array[i]) as? [String: Any],
                      let bundleID = dict["CFBundleIdentifier"] as? String else { continue }
                let name = (dict["CFBundleDisplayName"] as? String)
                    ?? (dict["CFBundleName"] as? String) ?? bundleID
                let version = (dict["CFBundleShortVersionString"] as? String) ?? ""
                var app = InstalledApp(bundleID: bundleID, name: name, version: version)
                let usage = (dict["DynamicDiskUsage"] as? NSNumber)?.int64Value
                    ?? (dict["StaticDiskUsage"] as? NSNumber)?.int64Value
                if let usage, usage > 0 { app.sizeBytes = usage }
                apps.append(app)
            }
        }
        DiagLog.ok("应用列表", "\(apps.count) 个")

        let profiles = (try? profileDates(tunnel: tunnel)) ?? [:]
        for i in apps.indices {
            let hit = profiles[apps[i].bundleID]
                ?? profiles.first { apps[i].bundleID.hasPrefix($0.key) }?.value
            apps[i].profileExpiration = hit?.expiration
            apps[i].profileCreation = hit?.creation
        }
        // Luna 自己的到期日取「手机已装描述文件」与「包内嵌
        // 描述文件」两者较晚者。只换描述文件续签把新证装进系统
        // 描述文件库，不改包内嵌的那张旧证；旧版无条件用内嵌旧证
        // 覆盖，续签后仍显示旧日期（剩 5 天不变，Li 12-30 遇到）。
        if let own = ownProfileDates(),
           let idx = apps.firstIndex(where: { $0.bundleID == Bundle.main.bundleIdentifier }),
           apps[idx].profileExpiration == nil || own.expiration > apps[idx].profileExpiration! {
            apps[idx].profileExpiration = own.expiration
            apps[idx].profileCreation = own.creation
        }
        // 只给自签应用取图标（主页只列 Luna 管理的，数量少）；失败不影响列表
        fetchIcons(tunnel: tunnel, apps: &apps)
        return apps.sorted { $0.name < $1.name }
    }

    /// icon service 取已装应用图标 PNG。非致命：连不上就全用占位。
    private static func fetchIcons(tunnel: Tunnel, apps: inout [InstalledApp]) {
        var handle: OpaquePointer?
        guard let handles = try? tunnel.clonedHandles() else {
            DiagLog.fail("icon service 连接", "克隆句柄失败，取不到图标，用占位")
            return
        }
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        guard icon_service_connect_rsd(handles.adapter, handles.handshake, &handle) == nil,
              let handle else {
            DiagLog.fail("icon service 连接", "取不到图标，用占位")
            return
        }
        defer { icon_service_free(handle) }
        var got = 0
        for i in apps.indices where apps[i].isSideloaded {
            var icon: UnsafeMutablePointer<AppIconC>?
            let err = icon_service_fetch_icon(handle, apps[i].bundleID, nil, 60, 60, 2, 0, &icon)
            if let err { idevice_error_free(err); continue }
            guard let icon else { continue }
            defer { icon_service_free_icon(icon) }
            if icon.pointee.is_placeholder == 0,
               let png = icon.pointee.png_data, icon.pointee.png_data_len > 0 {
                apps[i].iconData = Data(bytes: png, count: Int(icon.pointee.png_data_len))
                got += 1
            }
        }
        DiagLog.ok("应用图标", "\(got) 个")
    }

    private static func profileDates(tunnel: Tunnel) throws -> [String: (expiration: Date, creation: Date?)] {
        var client: OpaquePointer?
        let handles = try tunnel.clonedHandles()
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        try check(misagent_connect_rsd(handles.adapter, handles.handshake, &client),
                  step: "RSD misagent 连接")
        guard let client else { return [:] }
        defer { misagent_client_free(client) }

        var profiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
        var lens: UnsafeMutablePointer<Int>?
        var count: Int = 0
        try check(misagent_copy_all(client, &profiles, &lens, &count), step: "misagent CopyAll")
        defer { misagent_free_profiles(profiles, lens, count) }
        guard let profiles, let lens else { return [:] }

        var result: [String: (expiration: Date, creation: Date?)] = [:]
        for i in 0..<count {
            guard let pointer = profiles[i] else { continue }
            let data = Data(bytes: pointer, count: Int(lens[i]))
            guard let dict = parseMobileProvision(data),
                  let exp = dict["ExpirationDate"] as? Date,
                  let entitlements = dict["Entitlements"] as? [String: Any],
                  let appID = entitlements["application-identifier"] as? String else { continue }
            let bundleID = appID.split(separator: ".", maxSplits: 1).last.map(String.init) ?? appID
            if let existing = result[bundleID], existing.expiration > exp { continue }
            result[bundleID] = (expiration: exp, creation: dict["CreationDate"] as? Date)
        }
        DiagLog.ok("描述文件到期", "\(result.count) 份")
        return result
    }

    /// 1.2 只换描述文件续签：把新描述文件装进手机（misagent Install），
    /// 应用本体一个字节不动。重复装同一份无害，隧道重试整批重装也安全。
    static func installProfiles(_ datas: [Data]) async throws {
        try await onDeviceQueue(owner: "安装描述文件") {
            try withTunnel { tunnel in
                var client: OpaquePointer?
                let handles = try tunnel.clonedHandles()
                defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
                try check(misagent_connect_rsd(handles.adapter, handles.handshake, &client),
                          step: "RSD misagent 连接")
                guard let client else { throw LunaError.message("创建 misagent 失败") }
                defer { misagent_client_free(client) }
                for data in datas {
                    try data.withUnsafeBytes { raw in
                        try check(misagent_install(client,
                                                   raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                                   data.count),
                                  step: "misagent 安装描述文件")
                    }
                }
            }
            DiagLog.ok("描述文件已安装", "\(datas.count) 份")
        }
    }

    /// 读手机上某应用当前描述文件的原始数据（证书比对用），没有返回 nil。
    static func installedProfileData(bundleID: String) async throws -> Data? {
        try await onDeviceQueue(owner: "读取描述文件") {
            try withTunnel { tunnel -> Data? in
                var client: OpaquePointer?
                let handles = try tunnel.clonedHandles()
                defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
                try check(misagent_connect_rsd(handles.adapter, handles.handshake, &client),
                          step: "RSD misagent 连接")
                guard let client else { return nil }
                defer { misagent_client_free(client) }
                var profiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
                var lens: UnsafeMutablePointer<Int>?
                var count: Int = 0
                try check(misagent_copy_all(client, &profiles, &lens, &count),
                          step: "misagent CopyAll")
                defer { misagent_free_profiles(profiles, lens, count) }
                guard let profiles, let lens else { return nil }
                var best: (data: Data, exp: Date)?
                for i in 0..<count {
                    guard let pointer = profiles[i] else { continue }
                    let data = Data(bytes: pointer, count: Int(lens[i]))
                    guard let dict = parseMobileProvision(data),
                          let exp = dict["ExpirationDate"] as? Date,
                          let ent = dict["Entitlements"] as? [String: Any],
                          let appID = ent["application-identifier"] as? String else { continue }
                    let bid = appID.split(separator: ".", maxSplits: 1).last.map(String.init) ?? appID
                    guard bid == bundleID else { continue }
                    if best == nil || exp > best!.exp { best = (data, exp) }
                }
                return best?.data
            }
        }
    }

    private static func ownProfileDates() -> (expiration: Date, creation: Date?)? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let dict = parseMobileProvision(data),
              let exp = dict["ExpirationDate"] as? Date else { return nil }
        return (expiration: exp, creation: dict["CreationDate"] as? Date)
    }

    static func parseMobileProvision(_ data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return nil }
        let xml = data[start.lowerBound..<end.upperBound]
        return (try? PropertyListSerialization.propertyList(from: xml, format: nil)) as? [String: Any]
    }

    // MARK: - 安装 / 卸载 IPA

    /// progress 回报（阶段名, 总进度 0-1），浮层显示进度条。
    /// 安装入口（3.0）：专用可放弃队列 + 60 秒无进展硬超时 + 取消。
    /// 2.9 卡 60% 根源：进度 60% 是安装阶段起点，之后 AFC 连接/打开/
    /// 首片写/installation_proxy 任一同步 FFI 阻塞都停在 60%；
    /// chunk watchdog 只在写返回后检查，写本身卡死永远查不到；
    /// 且安装占着串行 deviceQueue，卡死后所有设备操作排队陪葬。
    /// 3.0：安装跑独立队列，看门狗 60 秒无进展就放弃等待、报错释放 UI，
    /// 代次 token 丢弃迟到结果；底层调用返回前设备层标记忙，后续操作
    /// 直接报错不排队。同步 FFI 本身杀不掉，这点日志里写明。
    static func installIPA(at ipaURL: URL, bundleID: String?,
                           progress: @escaping (String, Double) -> Void) async throws {
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
        defer { Task { @MainActor in UIApplication.shared.isIdleTimerDisabled = false } }
        // 3.5：重入守卫 + 设备门原子占门。已有安装/列表/诊断在跑（含被
        // 放弃但底层还没返回的卡死调用）直接报错，不覆盖 currentInstall、
        // 不并发碰隧道。
        stateLock.lock()
        if currentInstall != nil || deviceGateOwner != nil {
            stateLock.unlock()
            throw deviceGateBusyError()
        }
        deviceGateOwner = "安装 IPA"
        // 3.4：安装进行中标记落盘。强退/卡死后重启，AppState 启动时清掉
        // 并跳过自动读列表，避免一进门又撞上半死隧道装作卡死界面。
        UserDefaults.standard.set(true, forKey: "luna.installInProgress")
        generationCounter += 1
        let control = InstallControl(generation: generationCounter)
        currentInstall = control
        stateLock.unlock()
        DiagLog.reset("安装 IPA（代次 \(control.generation)）")

        let resumeLock = NSLock()
        var resumed = false
        var workerDone = false
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // 3.5：放弃只释放 UI，设备门仍由 worker 占着直到它真正返回
            // （见下方 queue.async 收尾），后续操作被门拦下立即报错。
            func resumeOnce(_ result: Result<Void, Error>, abandon: Bool) {
                resumeLock.lock()
                if resumed { resumeLock.unlock(); return }
                resumed = true
                resumeLock.unlock()
                cont.resume(with: result)
            }
            let queue = DispatchQueue(label: "luna.install.\(control.generation)", qos: .userInitiated)
            queue.async {
                let result = Result { try installIPASync(at: ipaURL, bundleID: bundleID,
                                                          progress: progress, control: control) }
                UserDefaults.standard.set(false, forKey: "luna.installInProgress")
                resumeLock.lock(); workerDone = true; let alreadyResumed = resumed; resumeLock.unlock()
                if alreadyResumed {
                    // 门还占着时先作废隧道，再放门，避免新操作撞上半死隧道。
                    DiagLog.step("迟到结果已丢弃", "代次 \(control.generation) 底层调用终于返回，界面早已释放")
                    invalidateTunnel()
                }
                stateLock.lock()
                if currentInstall === control { currentInstall = nil }
                stateLock.unlock()
                releaseDeviceGate("安装 IPA")
                if !alreadyResumed {
                    resumeOnce(result, abandon: false)
                }
            }
            Task {
                while true {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    resumeLock.lock(); let done = resumed; resumeLock.unlock()
                    if done { return }
                    if control.cancelled {
                        DiagLog.fail("安装已取消", "卡在「\(control.step)」，底层同步调用无法强杀，已放弃等待")
                        resumeOnce(.failure(LunaError.message("已取消安装。底层连接可能还在后台收尾，稍等再操作。")), abandon: true)
                        return
                    }
                    if control.secondsSinceProgress > 60 {
                        DiagLog.fail("安装硬超时", "60 秒无进展，卡在「\(control.step)」")
                        resumeOnce(.failure(LunaError.message("安装卡住了：60 秒无进展，卡在「\(control.step)」。已自动退出。换连接方式（设置页）或开 Wi-Fi 再试，完整日志在工具页可复制。")), abandon: true)
                        return
                    }
                }
            }
        }
    }

    /// 安装进度回调上下文（C 回调只能传裸指针，用类盒子桥接）。
    private final class InstallProgressBox {
        let progress: (String, Double) -> Void
        var lastPercent: UInt64 = 0
        var lastUpdate = Date()
        init(_ progress: @escaping (String, Double) -> Void) { self.progress = progress }
    }

    private static func installIPASync(at ipaURL: URL, bundleID: String?,
                                       progress: @escaping (String, Double) -> Void,
                                       control: InstallControl) throws {
        // 上传/连接阶段失败多半是缓存隧道死了：丢弃重建整条重试一次。
        // 已进入 installation_proxy 安装阶段就不重试（避免重复安装），只报错。
        var installStarted = false
        for attempt in 1...2 {
            do {
                try installOnce(at: ipaURL, bundleID: bundleID, progress: progress, control: control, installStarted: &installStarted)
                return
            } catch {
                DiagLog.fail("安装尝试 \(attempt)", error.localizedDescription)
                invalidateTunnel()
                if installStarted || attempt == 2 { throw error }
                DiagLog.step("隧道重建后重试安装")
            }
        }
    }

    private static func installOnce(at ipaURL: URL, bundleID: String?,
                                    progress: @escaping (String, Double) -> Void,
                                    control: InstallControl,
                                    installStarted: inout Bool) throws {
        // 3.4：整个安装尝试持隧道锁，与列表/诊断串行，防句柄并发释放。
        // 注意 withTunnel 内部也持同一把锁——这里不能再调 withTunnel，
        // 探活改走 udid(tunnel:) 直连共享隧道。
        // 3.5：拿锁带超时（设备门已串行，正常应立即拿到）。
        try acquireTunnelLock(); defer { tunnelLock.unlock() }
        let started = Date()
        func elapsed() -> String { String(format: "%.1f 秒", Date().timeIntervalSince(started)) }
        progress("连接手机…", 0)
        if control.cancelled { throw LunaError.message("已取消安装") }
        // 上传前先探活：缓存隧道死了就重建，避免传到一半才断。
        let tunnel = try stepped("取共享隧道", control: control) { try sharedTunnel() }
        _ = try stepped("隧道探活（读 UDID）", control: control) { try udid(tunnel: tunnel) }
        DiagLog.ok("隧道探活", elapsed())

        var afc: OpaquePointer?
        try stepped("AFC 连接", control: control) {
            let handles = try tunnel.clonedHandles()
            defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
            try check(afc_client_connect_rsd(handles.adapter, handles.handshake, &afc), step: "RSD AFC 连接")
        }
        guard let afc else { throw LunaError.message("创建 AFC 连接失败") }
        var afcClosed = false
        defer { if !afcClosed { afc_client_free(afc) } }
        DiagLog.ok("AFC 连接", elapsed())

        // AFC 前等首个 Polo：心跳会话没活过来就别传，整链重建重试。
        control.markStep("等心跳首个 Polo")
        DiagLog.step("▶ 开始", "等心跳首个 Polo（最多 20 秒）")
        if !tunnel.waitForFirstPolo(seconds: 20) {
            throw LunaError.message("心跳无应答，隧道判定失效，自动重建重试")
        }
        DiagLog.ok("心跳首个 Polo", elapsed())
        // ensure PublicStaging + 复验隧道：stat 不通说明隧道半死，
        // 立即抛错走整链重建，不等上传卡住才发现。
        try stepped("AFC 建 PublicStaging", control: control) {
            _ = afc_make_directory(afc, "PublicStaging")
        }
        var stagingInfo = AfcFileInfo()
        let stagingErr = try stepped("AFC 复验 PublicStaging", control: control) {
            afc_get_file_info(afc, "PublicStaging", &stagingInfo)
        }
        if let err = stagingErr {
            idevice_error_free(err)
            throw LunaError.message("AFC 复验 PublicStaging 失败，隧道判定失效，自动重建重试")
        }
        afc_file_info_free(&stagingInfo)
        DiagLog.ok("AFC 复验 PublicStaging", elapsed())
        let remoteName = "PublicStaging/\(ipaURL.lastPathComponent)"
        var file: OpaquePointer?
        try stepped("AFC 打开文件", control: control) {
            try check(afc_file_open(afc, remoteName, AfcWrOnly, &file), step: "AFC 打开文件")
        }
        let data = try Data(contentsOf: ipaURL)
        DiagLog.step("开始上传 IPA", "\(data.count) 字节")
        progress("上传到手机…", 0)
        // 小分片 + 分片间查截止时间：单次 afc_file_write 是阻塞 FFI 没法打断，
        // 但分片小能保证卡死最迟在下一片被发现并报错，不无限等。
        let chunkSize = 256 << 10 // 3.4：idevice v0.1.69 已修隧道 MSS（封顶 8192），分片恢复 256KB；8KB 探针已证对旧库无用
        // 全程总超时 5 分钟；单片写超 30 秒判定隧道卡死（全局 FFI 超时 15 秒
        // 一般先报错，这里是第二道保险），抛错后上层丢弃隧道重建重试一次。
        let uploadDeadline = Date().addingTimeInterval(300)
        var offset = 0
        var lastLoggedPercent = -1
        while offset < data.count {
            if control.cancelled { throw LunaError.message("已取消安装") }
            if Date() > uploadDeadline {
                throw LunaError.message("IPA 上传超过 5 分钟还没传完（已传 \(offset)/\(data.count) 字节），隧道可能卡死。换个连接方式（设置页）或开 Wi-Fi 后重试，诊断日志在工具页可复制。")
            }
            let chunk = data[offset..<min(offset + chunkSize, data.count)]
            let chunkStarted = Date()
            if offset == 0 {
                control.markStep("AFC 首片写入")
                DiagLog.step("▶ 开始", "AFC 首片写入（\(chunk.count) 字节）")
            }
            try chunk.withUnsafeBytes { raw in
                try check(afc_file_write(file, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), chunk.count),
                          step: "AFC 写文件（偏移 \(offset)）")
            }
            if Date().timeIntervalSince(chunkStarted) > 30 {
                throw LunaError.message("上传卡住超过 30 秒，隧道已判定卡死并自动重建重试；还失败就换连接方式（设置页）再试。")
            }
            if offset == 0 || (offset / chunkSize) % 8 == 0 {
                DiagLog.step("AFC 分片写入",
                             "偏移 \(offset)，\(chunk.count) 字节，\(Int(Date().timeIntervalSince(chunkStarted) * 1000)) ms")
            }
            if offset == 0 { DiagLog.ok("◀ 完成 AFC 首片写入") }
            offset += chunk.count
            control.markStep("上传 IPA（\(offset)/\(data.count) 字节）")
            let fraction = Double(offset) / Double(data.count)
            progress("上传到手机…", fraction * 0.8)
            let percent = Int(fraction * 100)
            if percent / 20 != lastLoggedPercent / 20 {
                lastLoggedPercent = percent
                DiagLog.step("上传进度", "\(percent)%（\(elapsed())）")
            }
        }
        try stepped("AFC 关文件", control: control) {
            try check(afc_file_close(file), step: "AFC 关文件")
        }
        DiagLog.ok("IPA 上传完成", "\(data.count) 字节，\(elapsed())")
        // AFC 关完再开 installation_proxy（社区共识顺序，避免服务连接互相干扰）
        afc_client_free(afc)
        afcClosed = true

        var inst: OpaquePointer?
        try stepped("installation_proxy 连接", control: control) {
            let handles = try tunnel.clonedHandles()
            defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
            try check(installation_proxy_connect_rsd(handles.adapter, handles.handshake, &inst),
                      step: "RSD installation_proxy 连接")
        }
        guard let inst else { throw LunaError.message("创建 installation_proxy 失败") }
        defer { installation_proxy_client_free(inst) }
        DiagLog.step("开始 installation_proxy 安装", elapsed())
        progress("安装到本机…", 0.8)
        installStarted = true
        // 带进度回调版：系统每推进一截回调百分比（0-100），映射到总进度 80-100%。
        // 回调里记日志，卡在哪一截、卡了多久，诊断页看得见。
        // 预置 CFBundleIdentifier（社区共识：installation_proxy 靠它对齐包）
        var options: UnsafeMutableRawPointer?
        if let bundleID {
            options = plist_new_dict()
            plist_dict_set_item(options, "CFBundleIdentifier", plist_new_string(bundleID))
        }
        defer { if let options { plist_free(options) } }
        let box = InstallProgressBox(progress)
        let context = Unmanaged.passRetained(box).toOpaque()
        defer { Unmanaged<InstallProgressBox>.fromOpaque(context).release() }
        control.markStep("installation_proxy 安装（等系统回调）")
        DiagLog.step("▶ 开始", "installation_proxy 安装（等系统回调）")
        try check(installation_proxy_install_with_callback(inst, remoteName, options, { percent, ctx in
            guard let ctx else { return }
            let box = Unmanaged<InstallProgressBox>.fromOpaque(ctx).takeUnretainedValue()
            box.lastPercent = percent
            box.lastUpdate = Date()
            DeviceService.currentInstall?.markStep("installation_proxy 安装（系统回调 \(percent)%）")
            DiagLog.step("安装进度回调", "\(percent)%")
            box.progress("安装到本机…", 0.8 + Double(min(percent, 100)) / 100 * 0.2)
        }, context), step: "installation_proxy 安装")
        DiagLog.ok("安装完成", "\(ipaURL.lastPathComponent)，总耗时 \(elapsed())")
        progress("安装完成", 1.0)
    }


    // MARK: - 停用保数据（5.2，自研实现）
    //
    // 原理：house_arrest vend_container 拿到目标应用容器的 AFC 通道，
    // 递归把 Documents/Library 下载进 Luna 沙盒，备份成功才允许卸载；
    // 激活装回后同一通道把文件写回。跳过 Library/Caches 和 tmp
    // （缓存类数据重建即可，备份了反而拖慢）。符号链接跳过不跟随。
    // 未真机验证：vend_container 对免费签名应用的可用范围以真机为准，
    // 失败时上层不会卸载，数据不会丢。

    static func backupAppData(bundleID: String, to localDir: URL) async throws -> (files: Int, bytes: Int64) {
        try await onDeviceQueue(owner: "备份应用数据") {
            try withTunnel { tunnel in
                DiagLog.reset("备份应用数据 \(bundleID)")
                let afc = try vendContainer(tunnel: tunnel, bundleID: bundleID)
                defer { afc_client_free(afc) }
                var files = 0
                var bytes: Int64 = 0
                var foundRoot = false
                for root in ["Documents", "Library"] {
                    var info = AfcFileInfo()
                    if let err = afc_get_file_info(afc, root, &info) {
                        idevice_error_free(err)
                        continue
                    }
                    afc_file_info_free(&info)
                    foundRoot = true
                    try downloadDir(afc: afc, remote: root,
                                    local: localDir.appendingPathComponent(root),
                                    files: &files, bytes: &bytes)
                }
                guard foundRoot else {
                    throw LunaError.message("读不到 \(bundleID) 的数据容器，已取消停用，应用未卸载")
                }
                DiagLog.ok("备份完成", "\(files) 个文件，\(bytes) 字节")
                return (files, bytes)
            }
        }
    }

    static func restoreAppData(bundleID: String, from localDir: URL) async throws {
        try await onDeviceQueue(owner: "恢复应用数据") {
            try withTunnel { tunnel in
                DiagLog.reset("恢复应用数据 \(bundleID)")
                let afc = try vendContainer(tunnel: tunnel, bundleID: bundleID)
                defer { afc_client_free(afc) }
                var files = 0
                try uploadDir(afc: afc, local: localDir, remote: "", files: &files)
                DiagLog.ok("恢复完成", "\(files) 个文件")
            }
        }
    }

    private static func vendContainer(tunnel: Tunnel, bundleID: String) throws -> OpaquePointer {
        var house: OpaquePointer?
        let handles = try tunnel.clonedHandles()
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        try check(house_arrest_client_connect_rsd(handles.adapter, handles.handshake, &house),
                  step: "RSD house_arrest 连接")
        guard let house else { throw LunaError.message("创建 house_arrest 失败") }
        defer { house_arrest_client_free(house) }
        var afc: OpaquePointer?
        try check(house_arrest_vend_container(house, bundleID, &afc),
                  step: "vend_container \(bundleID)")
        guard let afc else { throw LunaError.message("拿不到应用数据容器") }
        return afc
    }

    private static func downloadDir(afc: OpaquePointer, remote: String, local: URL,
                                    files: inout Int, bytes: inout Int64) throws {
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        var entries: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
        var count = 0
        try check(afc_list_directory(afc, remote, &entries, &count),
                  step: "AFC 列目录 \(remote)")
        // idevice.h 未声明 entries 的释放函数，小量泄漏换取不误 free
        guard let entries else { return }
        for i in 0..<count {
            guard let cName = entries[i] else { continue }
            let name = String(cString: cName)
            if name == "." || name == ".." { continue }
            let remotePath = "\(remote)/\(name)"
            if remotePath == "Library/Caches" || remotePath.hasPrefix("Library/Caches/") { continue }
            var info = AfcFileInfo()
            let err = afc_get_file_info(afc, remotePath, &info)
            if let err { idevice_error_free(err); continue }
            let kind = info.st_ifmt.map { String(cString: $0) } ?? ""
            let size = Int64(info.size)
            afc_file_info_free(&info)
            if kind == "S_IFDIR" {
                try downloadDir(afc: afc, remote: remotePath,
                                local: local.appendingPathComponent(name),
                                files: &files, bytes: &bytes)
            } else if kind == "S_IFREG" {
                try downloadFile(afc: afc, remote: remotePath,
                                 local: local.appendingPathComponent(name))
                files += 1
                bytes += size
            }
        }
    }

    private static func downloadFile(afc: OpaquePointer, remote: String, local: URL) throws {
        var file: OpaquePointer?
        try check(afc_file_open(afc, remote, AfcRdOnly, &file), step: "AFC 打开 \(remote)")
        defer { if let file { _ = afc_file_close(file) } }
        FileManager.default.createFile(atPath: local.path, contents: nil)
        let handle = try FileHandle(forWritingTo: local)
        defer { try? handle.close() }
        while true {
            var data: UnsafeMutablePointer<UInt8>?
            var read = 0
            try check(afc_file_read(file, &data, 256 << 10, &read), step: "AFC 读 \(remote)")
            if read == 0 { break }
            if let data {
                try handle.write(contentsOf: Data(bytes: data, count: read))
                afc_file_read_data_free(data, read)
            }
        }
    }

    private static func uploadDir(afc: OpaquePointer, local: URL, remote: String,
                                  files: inout Int) throws {
        let items = try FileManager.default.contentsOfDirectory(
            at: local, includingPropertiesForKeys: [.isDirectoryKey])
        for item in items {
            let remotePath = remote.isEmpty ? item.lastPathComponent
                                            : "\(remote)/\(item.lastPathComponent)"
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDir {
                _ = afc_make_directory(afc, remotePath)
                try uploadDir(afc: afc, local: item, remote: remotePath, files: &files)
            } else {
                var file: OpaquePointer?
                try check(afc_file_open(afc, remotePath, AfcWrOnly, &file),
                          step: "AFC 写打开 \(remotePath)")
                let data = try Data(contentsOf: item)
                var offset = 0
                while offset < data.count {
                    let chunk = data[offset..<min(offset + (256 << 10), data.count)]
                    try chunk.withUnsafeBytes { raw in
                        try check(afc_file_write(file, raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                                 chunk.count),
                                  step: "AFC 写 \(remotePath)")
                    }
                    offset += chunk.count
                }
                if let file { _ = afc_file_close(file) }
                files += 1
            }
        }
    }

    /// 5.8：卸载走 withTunnel 自动重试（旧版自己拿锁用缓存隧道，
    /// 隧道被设备关掉时直接报 adapter closed 甩给用户，应用还在桌面）。
    /// 重试前先核对应用是否已不在设备上：上次可能其实删掉了、只是
    /// 回复丢在断掉的隧道里，这时按成功处理，不再对不存在的应用
    /// 重复卸载报错。删除与停用保数据的卸载都走这里。
    static func uninstallApp(bundleID: String) async throws {
        try await onDeviceQueue(owner: "卸载应用") {
            DiagLog.reset("卸载应用")
            var attempt = 0
            try withTunnel { tunnel in
                attempt += 1
                _ = try udid(tunnel: tunnel)
                if attempt > 1 {
                    if let ids = try? installedBundleIDs(tunnel: tunnel),
                       !ids.contains(bundleID) {
                        DiagLog.ok("卸载核对", "重试前核对：\(bundleID) 已不在设备上，上次其实已删掉")
                        return
                    }
                    DiagLog.step("卸载重试", "隧道已重建，应用还在，重新卸载 \(bundleID)")
                }
                var inst: OpaquePointer?
                let handles = try tunnel.clonedHandles()
                defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
                try check(installation_proxy_connect_rsd(handles.adapter, handles.handshake, &inst),
                          step: "RSD installation_proxy 连接")
                guard let inst else { throw LunaError.message("创建 installation_proxy 失败") }
                defer { installation_proxy_client_free(inst) }
                try check(installation_proxy_uninstall(inst, bundleID, nil),
                          step: "installation_proxy 卸载")
            }
            DiagLog.ok("卸载完成", bundleID)
        }
    }

    /// 轻量列已装 bundleID（不取图标/描述文件），卸载重试核对用。
    private static func installedBundleIDs(tunnel: Tunnel) throws -> Set<String> {
        var client: OpaquePointer?
        let handles = try tunnel.clonedHandles()
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        try check(installation_proxy_connect_rsd(handles.adapter, handles.handshake, &client),
                  step: "RSD installation_proxy 连接（核对）")
        guard let client else { throw LunaError.message("创建 installation_proxy 失败") }
        defer { installation_proxy_client_free(client) }
        var result: UnsafeMutableRawPointer?
        var count = 0
        try check(installation_proxy_get_apps(client, "User", nil, 0, &result, &count),
                  step: "installation_proxy 列应用（核对）")
        defer { if let result { idevice_plist_array_free(result.assumingMemoryBound(to: UnsafeMutableRawPointer?.self), UInt(count)) } }
        var ids: Set<String> = []
        if let result {
            let array = result.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            for i in 0..<count {
                if let dict = plistToObject(array[i]) as? [String: Any],
                   let bundleID = dict["CFBundleIdentifier"] as? String {
                    ids.insert(bundleID)
                }
            }
        }
        return ids
    }
    // MARK: - 打开应用 / JIT（4.6）

    static func launchApp(bundleID: String) async throws {
        try await onDeviceQueue(owner: "打开应用") {
            try withTunnel { tunnel in _ = try launchApp(tunnel: tunnel, bundleID: bundleID) }
        }
    }

    private static func launchApp(tunnel: Tunnel, bundleID: String) throws -> UInt32 {
        var handle: OpaquePointer?
        let handles = try tunnel.clonedHandles()
        defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
        try check(app_service_connect_rsd(handles.adapter, handles.handshake, &handle),
                  step: "RSD app_service 连接")
        guard let handle else { throw LunaError.message("创建 app_service 失败") }
        defer { app_service_free(handle) }
        var response: UnsafeMutablePointer<LaunchResponseC>?
        try check(app_service_launch_app(handle, bundleID, nil, 0, 0, 0, nil, &response),
                  step: "启动 \(bundleID)")
        defer { if let response { app_service_free_launch_response(response) } }
        let pid = response?.pointee.pid ?? 0
        DiagLog.ok("启动应用", "\(bundleID) pid=\(pid)")
        return pid
    }

    // MARK: - DDI 自动下载挂载（4.8）

    /// DDI cryptex 五件套缓存目录（下载一次，重启后只需重新挂载不重下）。
    /// 来源 doronz88/DeveloperDiskImage（pymobiledevice3/StikDebug 同源），
    /// 该目录布局可直接当 Restore 目录喂 cryptex1_assets_load。
    private static var ddiDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("DDI-Cryptex", isDirectory: true)
    }
    private static let ddiFiles = ["BuildManifest.plist", "Image.dmg",
                                   "Image.dmg.trustcache", "Image.dmg.cryptex_info",
                                   "Image.dmg.root_hash"]
    private static let ddiBaseURL =
        "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Cryptex/"

    /// 缺哪个下哪个（Image.dmg 约 18MB，只下一次）。下载失败诚实报错。
    private static func ensureDDIDownloaded() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: ddiDirectory, withIntermediateDirectories: true)
        for name in ddiFiles {
            let dest = ddiDirectory.appendingPathComponent(name)
            if let size = (try? fm.attributesOfItem(atPath: dest.path))?[.size] as? Int, size > 0 {
                continue
            }
            guard let url = URL(string: ddiBaseURL + name) else { continue }
            DiagLog.step("下载 DDI", name)
            do {
                let (tmp, response) = try await URLSession.shared.download(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw LunaError.message("下载 DDI 文件 \(name) 失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)），检查网络后重试。")
                }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmp, to: dest)
            } catch let e as LunaError { throw e }
            catch {
                throw LunaError.message("下载 DDI 文件 \(name) 失败：\(error.localizedDescription)。检查网络后重试，或先用 Xcode 连一次手机挂载 DDI。")
            }
        }
        DiagLog.ok("DDI 文件齐", ddiDirectory.path)
    }

    /// 4.9 查 DDI：两种挂载都查。Xcode/image mounter 挂的 Personalized
    /// 镜像 cryptex 列表查不到，却占着 /System/Developer——4.8 只查
    /// cryptex，误报没挂再重复装，撞 File exists（真机已证）。
    private static func ensureDDIMounted(tunnel: Tunnel) throws {
        // 1. image mounter：LookupImage Personalized + CopyDevices 兜底
        func imageMounterMounted() -> Bool {
            var client: OpaquePointer?
            guard let handles = try? tunnel.clonedHandles() else { return false }
            defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
            if let err = image_mounter_connect_rsd(handles.adapter, handles.handshake, &client) {
                DiagLog.fail("查 DDI(image mounter 连接)", err.pointee.message.map { String(cString: $0) } ?? "")
                idevice_error_free(err); return false
            }
            guard let client else { return false }
            defer { image_mounter_free(client) }
            var sig: UnsafeMutablePointer<UInt8>?
            var sigLen: Int = 0
            if let err = image_mounter_lookup_image(client, "Personalized", &sig, &sigLen) {
                idevice_error_free(err)
            } else {
                if let sig { idevice_data_free(sig, UInt(sigLen)) }
                if sigLen > 0 { DiagLog.ok("DDI 已挂载", "image mounter Personalized"); return true }
            }
            var devices: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
            var count: Int = 0
            if let err = image_mounter_copy_devices(client, &devices, &count) {
                idevice_error_free(err); return false
            }
            defer { if let devices { idevice_plist_array_free(devices, UInt(count)) } }
            guard let devices, count > 0 else { return false }
            for i in 0..<count {
                if let dict = plistToObject(devices[i]) as? [String: Any],
                   (dict["DiskImageType"] as? String) == "Personalized" {
                    DiagLog.ok("DDI 已挂载", "image mounter CopyDevices Personalized")
                    return true
                }
            }
            return false
        }
        // 2. cryptex 已安装列表
        func cryptexInstalled() -> Bool {
            var installed: UnsafeMutablePointer<InstalledCryptexC>?
            guard let handles = try? tunnel.clonedHandles() else { return false }
            let err = cryptexd_installed_ddi(handles.adapter, handles.handshake, &installed)
            adapter_free(handles.adapter); rsd_handshake_free(handles.handshake)
            if let err {
                // 查出错 ≠ 没装，单独记日志，不吞（4.8 毛病）
                DiagLog.fail("查 DDI(cryptex)", err.pointee.message.map { String(cString: $0) } ?? "")
                idevice_error_free(err); return false
            }
            if let installed {
                DiagLog.ok("DDI cryptex 已装", installed.pointee.identifier.map { String(cString: $0) } ?? "")
                cryptexd_free_installed_cryptex(installed); return true
            }
            return false
        }
        let mounted = imageMounterMounted()
        let cryptex = cryptexInstalled()
        if mounted { return }  // 不管哪种方式挂的，已挂直接用，绝不重装
        if cryptex {
            // cryptex 装了但没挂：先卸再装，否则同样 EEXIST
            DiagLog.step("DDI cryptex 已装未挂，先卸载")
            var handle: OpaquePointer?
            let handles = try tunnel.clonedHandles()
            defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
            try check(cryptexd_connect_rsd(handles.adapter, handles.handshake, &handle), step: "RSD cryptexd 连接")
            guard let handle else { throw LunaError.message("创建 cryptexd 失败") }
            defer { cryptexd_free(handle) }
            try check(cryptexd_uninstall(handle, "com.apple.MobileAsset.DDI", nil), step: "卸载旧 DDI cryptex")
        }
        DiagLog.step("DDI 未挂载，自动挂载")
        var assets: OpaquePointer?
        try check(cryptex1_assets_load(ddiDirectory.path, &assets), step: "加载 DDI 文件")
        guard let assets else { throw LunaError.message("加载 DDI 文件失败") }
        defer { cryptex1_assets_free(assets) }
        var installed: UnsafeMutablePointer<InstalledCryptexC>?
        let handles = try tunnel.clonedHandles()
        let err = cryptexd_install_ddi(handles.adapter, handles.handshake, assets, &installed)
        adapter_free(handles.adapter); rsd_handshake_free(handles.handshake)
        if let err {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "未知错误"
            idevice_error_free(err)
            // 兜底：挂载点已存在 = 已挂载，继续 attach，不弹原始错误
            if msg.contains("File exists") || msg.contains("custom mount path") {
                DiagLog.ok("DDI 已挂载", "安装报已存在，按已挂载处理")
                return
            }
            DiagLog.fail("自动挂载 DDI", msg)
            throw LunaError.message("自动挂载 DDI 失败：\(msg)。可先用 Xcode 连一次手机挂载 DDI（重启前有效），再回来启用 JIT。")
        }
        if let installed { cryptexd_free_installed_cryptex(installed) }
        DiagLog.ok("DDI 自动挂载完成")
    }

    /// JIT 真启用（非 TXM 机型如 iPhone 11：attach 后 detach 即打上
    /// CS_DEBUGGED 标记，进程退出前有效）。流程：下载 DDI（缓存）→
    /// 没挂载自动 cryptex 挂载 → 启动目标拿 pid → debug_proxy vAttach → D detach。
    /// TXM 机型（A15+）光 attach 不够，5.2 加断点服务循环逐页授权（尽力而为，未真机验证）。
    static func enableJIT(bundleID: String) async throws {
        guard bundleID != Bundle.main.bundleIdentifier else {
            throw LunaError.message("Luna 不能给自己开 JIT")
        }
        try await ensureDDIDownloaded()
        try await onDeviceQueue(owner: "启用 JIT") {
            try withTunnel { tunnel in
                // 1. DDI 没挂载就自动挂（debugserver 依赖开发者磁盘镜像）
                try ensureDDIMounted(tunnel: tunnel)

                // 2. 启动目标应用拿 pid
                let pid = try launchApp(tunnel: tunnel, bundleID: bundleID)
                guard pid > 0 else { throw LunaError.message("启动应用没拿到进程号，JIT 失败") }

                // 3. debug_proxy attach + detach
                var proxy: OpaquePointer?
                let handles = try tunnel.clonedHandles()
                defer { adapter_free(handles.adapter); rsd_handshake_free(handles.handshake) }
                try check(debug_proxy_connect_rsd(handles.adapter, handles.handshake, &proxy),
                          step: "RSD debug_proxy 连接")
                guard let proxy else { throw LunaError.message("创建 debug_proxy 失败") }
                defer { debug_proxy_free(proxy) }

                func send(_ name: String, _ args: [String] = []) throws -> String {
                    // 5.2：把实际发送的命令整串落日志，wire 格式一眼可查
                    DiagLog.step("debugserver 发送", args.isEmpty ? name : "\(name) argv=\(args)")
                    let cArgs: [UnsafePointer<CChar>?] = args.map { UnsafePointer<CChar>(strdup($0)) }
                    defer { cArgs.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
                    guard let command = debugserver_command_new(name, cArgs, UInt(args.count)) else {
                        throw LunaError.message("创建 debugserver 命令失败：\(name)")
                    }
                    defer { debugserver_command_free(command) }
                    var response: UnsafeMutablePointer<CChar>?
                    try check(debug_proxy_send_command(proxy, command, &response),
                              step: "debugserver \(name)")
                    defer { if let response { idevice_string_free(response) } }
                    return response.map { String(cString: $0) } ?? ""
                }

                // 5.0 JIT 握手（StikDebug 顺序）：先 send_ack，再
                // QStartNoAckMode，然后才关 ack。旧版直接关 ack 跳过
                // 握手，包对不齐 vAttach 回复读成空，误报权限问题。
                try check(debug_proxy_send_ack(proxy), step: "debugserver 初始 ack")
                let noAckReply = try? send("QStartNoAckMode")
                DiagLog.step("QStartNoAckMode 回复", String((noAckReply ?? "").prefix(80)))
                debug_proxy_set_ack_mode(proxy, 0)
                // 5.2 病根修复：idevice 的 send_command 会把 argv 每项再
                // hex 编码一遍拼进包，旧版 vAttach+argv 实际发成
                // vAttach31323746（没分号、pid 二次编码），debugserver
                // 不认识回空包。整条命令拼成一个字符串、argv 传空。
                // QSetMaxPacketSize 同样发错且多余，删掉。
                let attachReply = try send("vAttach;\(String(pid, radix: 16, uppercase: true))")
                DiagLog.step("vAttach 回复", attachReply.isEmpty ? "(空)" : String(attachReply.prefix(200)))
                guard attachReply.hasPrefix("T") || attachReply.hasPrefix("S") else {
                    throw LunaError.message("attach 失败，debugserver 原始回复：\(attachReply.isEmpty ? "(空)" : String(attachReply.prefix(200)))。请保持应用前台后重试，详情见日志。")
                }
                if isTXMDevice() {
                    // 5.2 TXM 机型（尽力而为，未真机验证）：光 attach 不够，
                    // 应用会用 brk #0xf00d 向调试器请求准备可执行内存区，
                    // Luna 在这里服务断点循环（原理借鉴公开协议，自研实现）。
                    DiagLog.step("TXM 机型", "进入断点服务循环，等应用请求准备内存区")
                    try serveTXMBreakpoints(send: send)
                }
                // detach 发几次保可靠
                for _ in 0..<4 { _ = try? send("D") }
                DiagLog.ok("JIT 已启用", "\(bundleID) pid=\(pid)，关闭应用后失效")
            }
        }
    }

    /// TXM 判定（尽力而为）：iPhone14,*（A15）及以后、iPad14,5 及以后
    /// 按 TXM 处理；iPhone 11（iPhone12,1）等旧机型走 attach+detach。
    private static func isTXMDevice() -> Bool {
        var system = utsname()
        uname(&system)
        var machineTuple = system.machine
        let machineCapacity = MemoryLayout.size(ofValue: machineTuple)
        let machine = withUnsafePointer(to: &machineTuple) {
            $0.withMemoryRebound(to: CChar.self, capacity: machineCapacity) { String(cString: $0) }
        }
        DiagLog.step("设备型号标识", machine)
        func version(_ prefix: String) -> (Int, Int)? {
            guard machine.hasPrefix(prefix) else { return nil }
            let parts = machine.dropFirst(prefix.count).split(separator: ",")
            guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1])
            else { return nil }
            return (major, minor)
        }
        if let v = version("iPhone") { return v.0 >= 14 }
        if let v = version("iPad") { return v.0 > 14 || (v.0 == 14 && v.1 >= 5) }
        return false
    }

    /// TXM 断点服务循环（自研，协议原理公开）：continue 后应用在
    /// brk #0xf00d 处停下，x16 是命令号、x0/x1 是参数：
    /// x16=1 准备可执行区（x0=地址，0 表示请调试器分配；x1=长度），
    /// 逐 16KiB 页用 M 包写一字节授权，再把区地址写回 x0；
    /// x16=0 表示应用请求 detach，结束循环。未知断点跳过指令继续。
    /// 上限 200 次断点 / 90 秒，超时报错不断连瞎等。未真机验证。
    private static func serveTXMBreakpoints(send: (String, [String]) throws -> String) throws {
        func hexLE(_ value: UInt64) -> String {
            (0..<8).map { String(format: "%02x", UInt8((value >> UInt64($0 * 8)) & 0xff)) }.joined()
        }
        func parseRegs(_ reply: String) -> (thread: String, regs: [Int: UInt64]) {
            var thread = ""
            var regs: [Int: UInt64] = [:]
            for field in reply.dropFirst().split(separator: ";") {
                let pair = field.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let key = String(pair[0]), value = String(pair[1])
                if key == "thread" { thread = value; continue }
                guard let reg = Int(key, radix: 16) else { continue }
                var v: UInt64 = 0
                let bytes = Array(value)
                for i in stride(from: 0, to: bytes.count - 1, by: 2) {
                    if let byte = UInt8(String(bytes[i...i + 1]), radix: 16) {
                        v |= UInt64(byte) << UInt64((i / 2) * 8)
                    }
                }
                regs[reg] = v
            }
            return (thread, regs)
        }
        let deadline = Date().addingTimeInterval(90)
        for _ in 0..<200 {
            if Date() > deadline {
                throw LunaError.message("TXM JIT 等待应用请求超时（90 秒），保持应用前台重试")
            }
            let reply = try send("c", [])
            if reply.hasPrefix("W") || reply.hasPrefix("X") {
                throw LunaError.message("应用已退出，TXM JIT 失败")
            }
            guard reply.hasPrefix("T") || reply.hasPrefix("S") else {
                DiagLog.step("TXM stop 回复", String(reply.prefix(120)))
                continue
            }
            let (thread, regs) = parseRegs(reply)
            guard let pc = regs[0x20] else { continue }
            // 读 pc 处指令，确认是 brk #0xf00d
            let mem = try send("m\(String(pc, radix: 16)),4", [])
            var instr: UInt32 = 0
            let memBytes = Array(mem)
            for i in stride(from: 0, to: min(memBytes.count, 8) - 1, by: 2) {
                if let byte = UInt8(String(memBytes[i...i + 1]), radix: 16) {
                    instr |= UInt32(byte) << UInt32((i / 2) * 8)
                }
            }
            let imm = (instr >> 5) & 0xFFFF
            let isBRK = (instr & 0xFFE0001F) == 0xD4200000
            guard isBRK, imm == 0xF00D else {
                // 不是 JIT 请求断点：跳过这条指令继续
                _ = try? send("P20=\(hexLE(pc + 4));thread:\(thread);", [])
                continue
            }
            let command = regs[0x10] ?? 0
            DiagLog.step("TXM 断点请求", "x16=\(command) x0=\(regs[0] ?? 0) x1=\(regs[1] ?? 0)")
            if command == 0 {
                _ = try? send("P20=\(hexLE(pc + 4));thread:\(thread);", [])
                DiagLog.ok("TXM 应用请求 detach")
                return
            }
            guard command == 1, let length = regs[1], length > 0 else {
                _ = try? send("P20=\(hexLE(pc + 4));thread:\(thread);", [])
                continue
            }
            var address = regs[0] ?? 0
            if address == 0 {
                let alloc = try send("_M\(String(length, radix: 16)),rx", [])
                address = UInt64(alloc.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
                guard address != 0 else {
                    throw LunaError.message("TXM 分配可执行区失败，debugserver 回复：\(alloc)")
                }
            }
            // 逐 16KiB 页写一字节：调试器写入即授权该页可执行
            var page = address & ~UInt64(0x3FFF)
            let end = address + length
            while page < end {
                _ = try send("M\(String(page, radix: 16)),1:69", [])
                page += 0x4000
            }
            _ = try send("P0=\(hexLE(address));thread:\(thread);", [])
            _ = try send("P20=\(hexLE(pc + 4));thread:\(thread);", [])
            DiagLog.ok("TXM 内存区已准备", "地址 \(String(address, radix: 16)) 长度 \(length)")
        }
        throw LunaError.message("TXM JIT 断点次数超上限，已停止")
    }

}
