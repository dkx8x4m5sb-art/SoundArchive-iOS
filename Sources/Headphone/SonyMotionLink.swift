import CoreBluetooth
import Foundation
import simd

/// Android Head Tracker v1/v2，标准 16 位旋转向量、角速度与坐标系重置计数。
struct TrackerPacket {
    let pose: HeadPose
    let epoch: UInt8
    let velocity: SIMD3<Double>

    static func validMap(_ data: Data) -> Bool {
        let tags: [[UInt8]] = [[5,0x20],[0x0a,8,3],[0x85,1],[0x0a,0x44,5],
                               [0x0a,0x45,5],[0x0a,0x46,5],[0x16,1,0x80],[0x26,0xff,0x7f],
                               [0x75,16],[0x95,3]]
        return tags.allSatisfy { data.range(of: Data($0)) != nil }
    }

    init?(_ data: Data) {
        guard data.count == 13 else { return nil }
        let bytes = Array(data)
        func axis(_ i: Int) -> Double {
            let value = UInt16(bytes[i]) | (UInt16(bytes[i+1]) << 8)
            return Double(Int16(bitPattern: value)) * Double.pi / 32767
        }
        let v = SIMD3<Double>(axis(0),axis(2),axis(4))
        let angle = simd_length(v)
        guard angle <= Double.pi + 0.001 else { return nil }
        let q = simd_quatd(angle: angle, axis: angle > 0 ? v / angle : SIMD3<Double>(0,0,1))
        let nose = q.act(SIMD3<Double>(0,1,0))
        let right = q.act(SIMD3<Double>(1,0,0))
        let up = q.act(SIMD3<Double>(0,0,1))
        pose = HeadPose(yaw: atan2(nose.x,nose.y) * 180 / .pi,
                        pitch: asin(min(1,max(-1,nose.z))) * 180 / .pi,
                        roll: atan2(-right.z,up.z) * 180 / .pi)
        velocity = SIMD3<Double>(axis(6),axis(8),axis(10)) * (32 / Double.pi)
        epoch = bytes[12]
    }
}

/// 仅接受完整型号或认证代号，拒绝其他人自定义名称中的型号子串。
struct TrackerDiscovery {
    private(set) var matched = Set<UUID>()
    private(set) var connectable = Set<UUID>()
    var unique: UUID? {
        guard matched.count == 1, let id = matched.first, connectable.contains(id) else { return nil }
        return id
    }

    mutating func observe(id: UUID, local: String?, cached: String?, canConnect: Bool) {
        func key(_ raw: String) -> String {
            var value = raw.uppercased().filter { $0.isLetter || $0.isNumber }
            if value.hasPrefix("LE") { value.removeFirst(2) }
            if value.hasPrefix("SONY") { value.removeFirst(4) }
            return value
        }
        let keys = [local, cached].compactMap { $0 }.map(key).filter { !$0.isEmpty }
        guard !keys.isEmpty, keys.allSatisfy({ $0 == "WF1000XM5" || $0 == "YY2963" }) else { return }
        matched.insert(id)
        if canConnect { connectable.insert(id) }
    }
}

/// 常规路径只连接系统已连接配件。单独授权的前台搜索只读，禁止写入控制报告。
@MainActor
final class SonyMotionLink: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private var manager: CBCentralManager?
    private var device: CBPeripheral?
    private var input: CBCharacteristic?
    private var verifiedMap = false
    private var verifiedName = false
    private var subscribed = false
    private var allowStart = false
    private var control: CBCharacteristic?
    private var map = Data()
    private var marker = Data()
    private var startRequested = false
    private var restore: Data?
    private var stopping = false
    private var shutdown: Task<Void,Never>?
    private var pendingStart = false
    private var pendingRestore = false
    private var peak: Double = 0
    private(set) var latest: PoseSample?
    private(set) var status = "等待蓝牙"
    private(set) var services: [String] = []
    private(set) var frames = 0
    private var model = ""

    private var allowSearch = false
    private var searchTask: Task<Void, Never>?
    private var discovery = TrackerDiscovery()
    private var candidates: [UUID:CBPeripheral] = [:]
    private(set) var lookup = "等待系统查询"

    func start(_ name: String, activate: Bool, search: Bool) {
        allowSearch = search
        model = SonyModel.name(name)
        allowStart = activate && model == "WF-1000XM5"
        guard model.hasPrefix("WF-") || model.hasPrefix("WH-") else {
            status = "未识别 Sony 蓝牙输出型号"
            return
        }
        manager = CBCentralManager(delegate: self, queue: .main)
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        guard restore != nil, device?.state == .connected else { disconnect(); return }
        // 等待写入确认后再断开，保留短暂的强引用以便收到 Core Bluetooth 回调。
        shutdown = Task { @MainActor [self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            disconnect()
        }
        if !pendingStart { restoreControl() }
    }

    private func restoreControl() {
        guard let restore, let control, let device else { disconnect(); return }
        pendingRestore = true
        device.writeValue(restore, for: control, type: .withResponse)
    }

    private func disconnect() {
        searchTask?.cancel()
        searchTask = nil
        candidates.removeAll()
        if manager?.isScanning == true { manager?.stopScan() }
        shutdown?.cancel()
        shutdown = nil
        if let device {
            device.delegate = nil
            manager?.cancelPeripheralConnection(device)
        }
        manager?.delegate = nil
        manager = nil
        device = nil
        latest = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !stopping else { return }
        guard central.state == .poweredOn else {
            status = central.state == .unauthorized ? "蓝牙访问未授权" : "蓝牙尚未就绪"
            latest = nil
            return
        }
        guard device == nil, searchTask == nil else { return }
        let ids = ["1800","1801","180A","180F","1812","184E","1850","1844","1846","1853","FE2C"]
            .map { CBUUID(string: $0) }
        let connected = central.retrieveConnectedPeripherals(withServices: ids)
        let matches = connected.filter { SonyModel.name($0.name ?? "") == model }
        lookup = "已连接服务匹配 \(matches.count) 个"
        if matches.isEmpty && allowSearch && model == SonyModel.xm5 {
            allowStart = false
            status = "正在搜索 WF-1000XM5 广播"
            central.scanForPeripherals(withServices: nil, options: nil)
            searchTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.finishSearch()
            }
            return
        }
        guard matches.count == 1, let match = matches.first else {
            status = matches.isEmpty ? "未找到系统公开的同型号蓝牙服务" : "同型号配件不唯一，未连接"
            return
        }
        device = match
        status = "等待同型号配件连接"
        central.connect(match)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String:Any], rssi RSSI: NSNumber) {
        guard !stopping, searchTask != nil else { return }
        let id = peripheral.identifier
        discovery.observe(id: id, local: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
                          cached: peripheral.name,
                          canConnect: (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue == true)
        if discovery.connectable.contains(id) { candidates[id] = peripheral }
    }

    private func finishSearch() {
        searchTask = nil
        defer { candidates.removeAll() }
        guard !stopping, let manager, manager.state == .poweredOn else { return }
        manager.stopScan()
        lookup += " · 同型号广播 \(discovery.matched.count) 个 · 可连接 \(discovery.connectable.count) 个 · 只读"
        guard let id = discovery.unique, let match = candidates[id] else {
            if discovery.matched.isEmpty { status = "未发现名称明确匹配的 WF-1000XM5 广播" }
            else { status = discovery.matched.count > 1 ? "存在多个同型号广播，未连接" : "同型号广播不可连接" }
            return
        }
        device = match
        status = "等待同型号广播配件连接"
        manager.connect(match)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard device === peripheral else { return }
        peripheral.delegate = self
        status = "读取公开服务"
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        status = "无法连接低功耗蓝牙服务"
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard device === peripheral else { return }
        stopping = true
        disconnect()
        status = "蓝牙服务连接已断开"
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else { status = "蓝牙服务读取失败，请重新连接"; return }
        let list = peripheral.services ?? []
        services = list.map { $0.uuid.uuidString }.sorted()
        guard let hid = list.first(where: { $0.uuid == CBUUID(string:"1812") }) else {
            status = "未公开 HID 头追服务"
            return
        }
        status = "核对 HID 描述"
        peripheral.discoverCharacteristics([CBUUID(string:"2A4B"), CBUUID(string:"2A4D")], for: hid)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if c.uuid == CBUUID(string:"2A4B"), c.properties.contains(.read) { peripheral.readValue(for:c) }
            if c.uuid == CBUUID(string:"2A4D") { peripheral.discoverDescriptors(for:c) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        for d in characteristic.descriptors ?? [] where d.uuid == CBUUID(string:"2908") { peripheral.readValue(for:d) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        guard !stopping, error == nil, let info = descriptor.value as? Data, let c = descriptor.characteristic else { return }
        if info == Data([1,3]), c.properties.contains(.read), c.properties.contains(.write) {
            control = c
            requestStartIfReady()
        }
        if info == Data([1,1]), c.properties.contains(.notify) { input = c }
        if info == Data([2,3]), c.properties.contains(.read) { peripheral.readValue(for:c) }
        subscribe()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !stopping else { return }
        guard error == nil, let data = characteristic.value else {
            if characteristic === control { status = "读取传感器开关失败，未写入" }
            return
        }
        if characteristic === control {
            guard startRequested, restore == nil, frames == 0,
                  let next = TrackerControl.activation(map: map, description: marker, original: data) else {
                if frames == 0 { status = "控制布局不匹配或设备已在使用，保持只读" }
                return
            }
            restore = data
            pendingStart = true
            peripheral.writeValue(next, for: characteristic, type: .withResponse)
            status = "请求 100 Hz 姿态上报"
            return
        }
        if characteristic.uuid == CBUUID(string:"2A4B") { map = data; verifiedMap = TrackerPacket.validMap(data) }
        else if characteristic === input {
            guard subscribed, let packet = TrackerPacket(data) else { return }
            frames += 1
            latest = PoseSample(time: ProcessInfo.processInfo.systemUptime, pose: packet.pose, epoch: packet.epoch, yawRate: -packet.velocity.z * 180 / .pi)
            peak = max(peak, simd_length(packet.velocity) * 180 / .pi)
            status = "HID 姿态 \(frames) 帧 · 峰值 \(Int(peak))°/秒"
        } else if data.starts(with: "#AndroidHeadTracker#".utf8) { marker = data; verifiedName = true }
        subscribe()
    }

    private func subscribe() {
        guard !stopping, !subscribed, verifiedMap, verifiedName, let input, let device else { return }
        subscribed = true
        device.setNotifyValue(true, for: input)
        status = "头追描述匹配，等待通知确认"
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic === input, !stopping else { return }
        guard error == nil, characteristic.isNotifying else { status = "系统未允许订阅头追报告"; return }
        status = "已订阅，等待头追输入"
        requestStartIfReady()
    }

    private func requestStartIfReady() {
        guard !stopping, allowStart, !startRequested, frames == 0, verifiedMap, verifiedName,
              subscribed, input?.isNotifying == true, let control, let device else { return }
        startRequested = true
        device.readValue(for: control)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic === control else { return }
        if pendingRestore { disconnect(); return }
        guard pendingStart else { return }
        pendingStart = false
        if error != nil { restore = nil; status = "系统或耳机拒绝启动头追" }
        else if frames == 0 { status = "已确认启动请求，等待姿态帧" }
        if stopping { restoreControl() }
    }
}
