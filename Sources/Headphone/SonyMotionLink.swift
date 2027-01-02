import CoreBluetooth
import Foundation

/// 仅接受完整型号或认证代号，拒绝其他人自定义名称中的型号子串。
struct TrackerDiscovery {
    private(set) var matched = Set<UUID>()
    private(set) var connectable = Set<UUID>()
    var unique: UUID? {
        guard matched.count == 1, let id = matched.first, connectable.contains(id) else { return nil }
        return id
    }

    static func matchesXM5(local: String?, cached: String?) -> Bool {
        func key(_ raw: String) -> String {
            var value = raw.uppercased().filter { $0.isLetter || $0.isNumber }
            if value.hasPrefix("LE") { value.removeFirst(2) }
            if value.hasPrefix("SONY") { value.removeFirst(4) }
            return value
        }
        let keys = [local, cached].compactMap { $0 }.map(key).filter { !$0.isEmpty }
        return !keys.isEmpty && keys.allSatisfy { $0 == "WF1000XM5" || $0 == "YY2963" }
    }

    mutating func observe(id: UUID, local: String?, cached: String?, canConnect: Bool) {
        guard Self.matchesXM5(local: local, cached: cached) else { return }
        matched.insert(id)
        if canConnect { connectable.insert(id) }
    }
}

/// 只记住本次运行中，成功读到服务的最后一副耳机。禁止按型号跨音频路由复用。
struct TrackerRecall {
    private var route = ""
    private var id: UUID?

    mutating func remember(route: String, id: UUID, services: [String]) {
        guard !route.isEmpty, !services.isEmpty else { return }
        self.route = route
        self.id = id
    }

    func identifier(for route: String) -> UUID? {
        guard !route.isEmpty, route == self.route else { return nil }
        return id
    }

    func accepts(route: String, id: UUID, name: String?) -> Bool {
        guard identifier(for: route) == id else { return false }
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        var discovery = TrackerDiscovery()
        discovery.observe(id: id, local: nil, cached: name, canConnect: true)
        return discovery.unique == id
    }
}

/// 按服务实例隔离 Report Map、引用和身份。相同的 UUID 不能跨服务配对。
@MainActor
private final class ReportService {
    let service: CBService
    let primary: Bool
    var enumerated = false
    var reportMap: CBCharacteristic?
    var map = Data()
    var layouts = [TrackerLayout]()
    var expectedReferences = 0
    var references = [Data: [CBCharacteristic]]()
    var markers = [TrackerLayout: Data]()
    var requested = Set<UInt8>()
    init(_ service: CBService, primary: Bool) {
        self.service = service
        self.primary = primary
    }
    func unique(_ id: UInt8, type: UInt8) -> CBCharacteristic? {
        guard let list = references[Data([id,type])], list.count == 1 else { return nil }
        return list.first
    }
}

/// 常规路径只连接系统已连接配件。单独授权的前台搜索只读，禁止写入控制报告。
@MainActor
final class SonyMotionLink: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private var manager: CBCentralManager?
    private var device: CBPeripheral?
    private var input: CBCharacteristic?
    private var checks = [ObjectIdentifier: ReportService]()
    private var layout: TrackerLayout?
    private var failedChecks = 0
    private var notifications = 0
    private var rejected = 0
    private var numbered = 0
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

    private static var recall = TrackerRecall()
    private var route = ""
    private var recallTask: Task<Void, Never>?
    private var allowSearch = false
    private var searchTask: Task<Void, Never>?
    private var discovery = TrackerDiscovery()
    private var candidates: [UUID:CBPeripheral] = [:]
    private(set) var lookup = "等待系统查询"

    func start(_ name: String, route: String, activate: Bool, search: Bool) {
        self.route = route
        allowSearch = search
        model = SonyModel.name(name)
        allowStart = activate && model == SonyModel.xm5 && TrackerDiscovery.matchesXM5(local: name, cached: nil)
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
        recallTask?.cancel()
        recallTask = nil
        searchTask?.cancel()
        searchTask = nil
        candidates.removeAll()
        if manager?.isScanning == true { manager?.stopScan() }
        shutdown?.cancel()
        shutdown = nil
        if let device {
            if let input, input.isNotifying, device.state == .connected { device.setNotifyValue(false, for: input) }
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
        var serviceIDs = ["1800","1801","180A","180F","1812","184E","1850","1844","1846","1853","FE2C"]
        if allowSearch && model == SonyModel.xm5 {
            // 实测的 Sony 配件服务只作为系统查找条件，不凭 UUID 认定设备身份或写入。
            serviceIDs += TrackerServices.sony
        }
        let ids = serviceIDs.map { CBUUID(string: $0) }
        let connected = central.retrieveConnectedPeripherals(withServices: ids)
        let matches = connected.filter {
            if model == SonyModel.xm5 { return TrackerDiscovery.matchesXM5(local: nil, cached: $0.name) }
            return SonyModel.name($0.name ?? "") == model
        }
        lookup = "已连接服务匹配 \(matches.count) 个"
        if matches.isEmpty && allowSearch && model == SonyModel.xm5 {
            allowStart = false
            if let id = Self.recall.identifier(for: route) {
                if let known = central.retrievePeripherals(withIdentifiers: [id]).first,
                   Self.recall.accepts(route: route, id: known.identifier, name: known.name) {
                    device = known
                    lookup += " · 同一音频输出历史配件 · 只读"
                    status = "尝试重连上次读取过的配件"
                    recallTask = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        self?.fallbackSearch()
                    }
                    central.connect(known)
                    return
                }
                lookup += " · 历史配件不可用"
            } else { lookup += " · 无同一输出历史记录" }
            beginSearch()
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

    private func fallbackSearch() {
        guard recallTask != nil, !stopping else { return }
        recallTask?.cancel()
        recallTask = nil
        if let device { manager?.cancelPeripheralConnection(device) }
        device = nil
        lookup += " · 重连未成功"
        beginSearch()
    }

    private func beginSearch() {
        guard let manager, manager.state == .poweredOn, !stopping, allowSearch else { return }
        discovery = TrackerDiscovery()
        status = "正在搜索 WF-1000XM5 广播"
        manager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        searchTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.finishSearch()
        }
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
        guard device === peripheral, !stopping else { return }
        if recallTask != nil {
            recallTask?.cancel()
            recallTask = nil
            lookup += " · 历史配件重连成功"
        }
        peripheral.delegate = self
        status = "读取公开服务"
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard device === peripheral, !stopping else { return }
        if recallTask != nil { fallbackSearch(); return }
        status = "无法连接低功耗蓝牙服务"
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard device === peripheral else { return }
        stopping = true
        disconnect()
        status = "蓝牙服务连接已断开"
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard device === peripheral, !stopping else { return }
        guard error == nil else { status = "蓝牙服务读取失败，请重新连接"; return }
        let list = peripheral.services ?? []
        services = list.map { $0.uuid.uuidString }.sorted()
        if allowSearch && model == SonyModel.xm5 {
            Self.recall.remember(route: route, id: peripheral.identifier, services: services)
        }
        let hid = list.filter { $0.uuid.uuidString == TrackerServices.hid }
        status = hid.isEmpty ? "未公开主 HID 服务，检查标准报告" : "核对 HID 描述"
        // 服务的主从关系由固件决定。只在明确的 Sony 服务中查找标准报告和被包含的 HID。
        for service in list where TrackerServices.mayInspect(service.uuid.uuidString, xm5: model == SonyModel.xm5) {
            inspect(service, on: peripheral, primary: service.isPrimary)
            if hid.isEmpty && service.uuid.uuidString != TrackerServices.hid {
                peripheral.discoverIncludedServices([CBUUID(string: TrackerServices.hid)], for: service)
            }
        }
        updateSearchStatus()
    }

    private func inspect(_ service: CBService, on peripheral: CBPeripheral, primary: Bool) {
        let id = ObjectIdentifier(service)
        guard checks[id] == nil else { return }
        checks[id] = ReportService(service, primary: primary)
        peripheral.discoverCharacteristics(nil, for: service)
    }

    var reportSummary: String {
        let found = checks.values.filter { $0.reportMap != nil }.count
        let complete = checks.values.filter(\.enumerated).count
        let nested = checks.values.filter { !$0.primary }.count
        let errors = failedChecks > 0 ? " · 读取错误 \(failedChecks)" : ""
        return "报告检查 · 已查 \(complete)/\(checks.count) 个服务 · 包含的 HID \(nested) 个 · 报告表 \(found) 个" + errors +
            "\nHID · 通知 \(notifications) · 有效 \(frames) · 格式不符 \(rejected) · 带编号 \(numbered)"
    }

    private func updateSearchStatus() {
        guard !subscribed, !stopping, checks.values.allSatisfy(\.enumerated) else { return }
        if !checks.values.contains(where: { $0.reportMap != nil }) {
            status = failedChecks > 0 ? "未读到头追报告表，部分服务查询失败" : "未公开标准头追报告表"
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverIncludedServicesFor service: CBService, error: Error?) {
        guard device === peripheral, !stopping, checks[ObjectIdentifier(service)] != nil else { return }
        if error != nil { failedChecks += 1; updateSearchStatus(); return }
        for hid in service.includedServices ?? [] where hid.uuid.uuidString == TrackerServices.hid {
            inspect(hid, on: peripheral, primary: false)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard device === peripheral, !stopping, let check = checks[ObjectIdentifier(service)] else { return }
        check.enumerated = true
        defer { updateSearchStatus() }
        guard error == nil else { failedChecks += 1; return }
        let characteristics = service.characteristics ?? []
        let maps = characteristics.filter { $0.uuid.uuidString == "2A4B" && $0.properties.contains(.read) }
        let reports = characteristics.filter { $0.uuid.uuidString == "2A4D" }
        guard maps.count == 1, let reportMap = maps.first, reports.count >= 2 else { return }
        check.reportMap = reportMap
        check.expectedReferences = reports.count
        if !subscribed { status = "核对头追报告表与编号" }
        peripheral.readValue(for: reportMap)
        for report in reports { peripheral.discoverDescriptors(for: report) }
    }

    private func check(for characteristic: CBCharacteristic) -> ReportService? {
        guard let service = characteristic.service else { return nil }
        return checks[ObjectIdentifier(service)]
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        guard device === peripheral, !stopping, let service = check(for: characteristic) else { return }
        let refs = characteristic.descriptors?.filter { $0.uuid.uuidString == "2908" } ?? []
        guard error == nil, refs.count == 1, let ref = refs.first else {
            failedChecks += 1
            service.expectedReferences -= 1
            resolve(service)
            return
        }
        peripheral.readValue(for: ref)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        guard device === peripheral, !stopping, descriptor.uuid.uuidString == "2908",
              let c = descriptor.characteristic, let service = check(for: c) else { return }
        defer { resolve(service) }
        service.expectedReferences -= 1
        guard error == nil, let ref = descriptor.value as? Data, ref.count == 2 else { failedChecks += 1; return }
        service.references[ref, default: []].append(c)
    }

    private func resolve(_ service: ReportService) {
        guard !stopping, !subscribed, service.expectedReferences == 0, let device else { return }
        for candidate in service.layouts {
            guard let report = service.unique(candidate.inputID, type: 1), report.properties.contains(.notify),
                  let identity = service.unique(candidate.identityID, type: 3), identity.properties.contains(.read) else { continue }
            if let value = service.markers[candidate] {
                layout = candidate
                input = report
                marker = value
                map = service.map
                if failedChecks == 0, TrackerServices.mayActivate(candidate, primary: service.primary,
                    uuid: service.service.uuid.uuidString, requested: allowStart),
                   let feature = service.unique(1, type: 3),
                   feature.properties.contains(.read), feature.properties.contains(.write) {
                    control = feature
                }
                subscribed = true
                device.setNotifyValue(true, for: report)
                status = "头追描述匹配，等待通知确认"
                return
            }
            if service.requested.insert(candidate.identityID).inserted { device.readValue(for: identity) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard device === peripheral, !stopping, let service = check(for: characteristic) else { return }
        guard error == nil, let data = characteristic.value else {
            failedChecks += 1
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
            status = "请求耳机按描述符支持的最短间隔上报"
            return
        }
        if characteristic === service.reportMap {
            service.map = data
            service.layouts = TrackerLayout.parse(data)
            if !subscribed && service.layouts.isEmpty { status = "已读到报告表，未匹配支持的头追布局" }
            resolve(service)
        } else if characteristic === input {
            guard subscribed, let layout else { return }
            notifications += 1
            guard let payload = layout.payload(data), let packet = TrackerPacket(payload) else {
                rejected += 1
                if frames == 0 { status = "收到 HID 通知，头追报告格式不符" }
                return
            }
            if data.count == 14 { numbered += 1 }
            frames += 1
            latest = PoseSample(time: ProcessInfo.processInfo.systemUptime, pose: packet.pose, epoch: packet.epoch,
                                yawRate: packet.yawRate)
            peak = max(peak, abs(packet.yawRate ?? 0))
            status = "HID 姿态 \(frames) 帧" + (peak > 0 ? " · 水平峰值 \(Int(peak))°/秒" : " · 旋转向量")
        } else {
            for candidate in service.layouts where service.unique(candidate.identityID, type: 3) === characteristic {
                if let value = candidate.marker(data) {
                    service.markers[candidate] = value
                } else if !subscribed {
                    status = "头追协议标识未通过核对"
                }
            }
            resolve(service)
        }
    }


    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard device === peripheral, characteristic === input, !stopping else { return }
        guard error == nil, characteristic.isNotifying else { status = "系统未允许订阅头追报告"; return }
        status = "已订阅，等待头追输入"
        requestStartIfReady()
    }

    private func requestStartIfReady() {
        guard !stopping, allowStart, !startRequested, frames == 0, layout != nil,
              subscribed, input?.isNotifying == true, let control, let device else { return }
        startRequested = true
        device.readValue(for: control)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard device === peripheral, characteristic === control else { return }
        if pendingRestore { disconnect(); return }
        guard pendingStart else { return }
        pendingStart = false
        if error != nil { restore = nil; status = "系统或耳机拒绝启动头追" }
        else if frames == 0 { status = "已确认启动请求，等待姿态帧" }
        if stopping { restoreControl() }
    }
}
