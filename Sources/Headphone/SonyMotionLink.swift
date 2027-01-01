import CoreBluetooth
import Foundation
import simd

/// Android Head Tracker v1/v2，标准 16 位旋转向量、角速度与坐标系重置计数。
struct TrackerPacket {
    let pose: HeadPose
    let epoch: UInt8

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
        epoch = bytes[12]
    }
}

/// 只检查当前型号的已连接配件，不扫描附近设备，不写入传感器控制寄存器。
@MainActor
final class SonyMotionLink: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private var manager: CBCentralManager?
    private var device: CBPeripheral?
    private var input: CBCharacteristic?
    private var verifiedMap = false
    private var verifiedName = false
    private var subscribed = false
    private(set) var latest: PoseSample?
    private(set) var status = "等待蓝牙"
    private(set) var services: [String] = []
    private(set) var frames = 0
    private var model = ""

    func start(_ name: String) {
        model = SonyModel.name(name)
        guard model.hasPrefix("WF-") || model.hasPrefix("WH-") else {
            status = "未识别 Sony 蓝牙输出型号"
            return
        }
        manager = CBCentralManager(delegate: self, queue: .main)
    }

    func stop() {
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
        guard central.state == .poweredOn else {
            status = central.state == .unauthorized ? "蓝牙访问未授权" : "蓝牙尚未就绪"
            latest = nil
            return
        }
        let ids = ["180A","180F","1812","184E","1850","1844"].map { CBUUID(string: $0) }
        let matches = central.retrieveConnectedPeripherals(withServices: ids).filter {
            SonyModel.name($0.name ?? "") == model
        }
        guard matches.count == 1, let match = matches.first else {
            status = matches.isEmpty ? "未找到系统公开的同型号蓝牙服务" : "同型号配件不唯一，未连接"
            return
        }
        device = match
        status = "等待同型号配件连接"
        central.connect(match)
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
        latest = nil
        status = "蓝牙服务连接已断开"
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let list = peripheral.services ?? []
        services = list.map { $0.uuid.uuidString }.sorted()
        guard error == nil, let hid = list.first(where: { $0.uuid == CBUUID(string:"1812") }) else {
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
        guard let info = descriptor.value as? Data, let c = descriptor.characteristic else { return }
        if info == Data([1,1]), c.properties.contains(.notify) { input = c }
        if info == Data([2,3]), c.properties.contains(.read) { peripheral.readValue(for:c) }
        subscribe()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        if characteristic.uuid == CBUUID(string:"2A4B") { verifiedMap = TrackerPacket.validMap(data) }
        else if characteristic === input {
            guard subscribed, let packet = TrackerPacket(data) else { return }
            frames += 1
            latest = PoseSample(time: ProcessInfo.processInfo.systemUptime, pose: packet.pose, epoch: packet.epoch)
            status = "HID 姿态 \(frames) 帧"
        } else if data.starts(with: "#AndroidHeadTracker#".utf8) { verifiedName = true }
        subscribe()
    }

    private func subscribe() {
        guard !subscribed, verifiedMap, verifiedName, let input, let device else { return }
        subscribed = true
        device.setNotifyValue(true, for: input)
        status = "头追描述匹配，等待输入报告"
    }
}
