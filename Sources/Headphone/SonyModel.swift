import Foundation

/// Sony 的认证型号、蓝牙名称和协议返回的市场型号可能不同。原始标识仍保留给配件匹配。
enum SonyModel {
    static let xm5 = "WF-1000XM5"
    private static let aliases = [
        "YY2963": xm5, "YY2954": "WH-1000XM5",
        "YY2985": "WF-1000XM6", "YY2984": "WH-1000XM6"
    ]

    static func name(_ candidates: String...) -> String {
        let inputs = candidates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for input in inputs {
            let key = input.uppercased().filter { $0.isLetter || $0.isNumber }
            if let known = aliases[key] { return known }
            for series in ["WF", "WH", "WI", "MDR"] {
                let prefix = series + "1000X"
                if let start = key.range(of: prefix) {
                    let suffix = key[start.upperBound...]
                    if suffix.isEmpty { return "\(series)-1000X" }
                    if suffix.first == "M", let generation = suffix.dropFirst().first, generation.isNumber {
                        return "\(series)-1000XM\(generation)"
                    }
                }
            }
        }
        return inputs.first { !$0.uppercased().hasPrefix("YY") && $0 != "Sony 耳机" } ?? inputs.first ?? "Sony 耳机"
    }

    static func isEarbud(_ model: String) -> Bool {
        model.uppercased().hasPrefix("WF-") || model.lowercased().contains("linkbuds")
    }
}

extension MDRBatteryState {
    /// 只在左右分离的电量报文中把 0 当作离线。单体头戴和充电盒仍允许显示 0%。
    var hasEarbudReport: Bool { leftLevel != nil || rightLevel != nil }
    var connectedLeft: Int? { leftLevel.flatMap { (1...100).contains($0) ? $0 : nil } }
    var connectedRight: Int? { rightLevel.flatMap { (1...100).contains($0) ? $0 : nil } }

    mutating func apply(_ update: MDRBatteryState) {
        if update.hasEarbudReport {
            // 成对替换，摘下一只后必须清除上一次读到的值。
            singleLevel = nil
            leftLevel = update.leftLevel
            rightLevel = update.rightLevel
            leftCharging = update.leftCharging
            rightCharging = update.rightCharging
        } else if let single = update.singleLevel, !hasEarbudReport {
            singleLevel = single
            singleCharging = update.singleCharging
        }
        if let value = update.caseLevel {
            caseLevel = value <= 100 ? value : nil
            caseCharging = update.caseCharging
        }
    }
}
