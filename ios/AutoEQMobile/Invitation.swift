import Foundation

enum MobileError: LocalizedError {
    case invalidCode, invalidReply, expired, missingSamples, untrustedComputer, unreachable, timeout
    var errorDescription: String? {
        switch self {
        case .invalidCode: "请扫描 AutoEQ 1.20 或更高版本生成的局域网二维码。"
        case .invalidReply: "电脑返回的数据无效，请重新配对。"
        case .untrustedComputer: "电脑证书与二维码不匹配，已拒绝连接。请核对电脑并扫描当前二维码。"
        case .unreachable: "无法连接电脑。请检查 AutoEQ 的本地网络权限、两端的 Wi-Fi 和电脑防火墙。"
        case .timeout: "电脑连接超时。请确认电脑的「连接手机」窗口仍然打开，再检查防火墙和本地网络权限。"
        case .expired: "配对已过期，请在电脑上重新生成二维码。"
        case .missingSamples: "录音中断或丢帧，请重新测量。"
        }
    }
}

struct Invitation {
    let baseURL: URL
    let token: String
    let fingerprint: Data

    init(_ raw: String) throws {
        try self.init(raw, loopbackOnly: false)
    }

    #if DEBUG && targetEnvironment(simulator)
    // Only the simulator test host connects to a Python listener on its Mac.
    init(simulatorLoopback raw: String) throws {
        try self.init(raw, loopbackOnly: true)
    }
    #endif

    private init(_ raw: String, loopbackOnly: Bool) throws {
        // Match the literal QR format before doing any URL normalization.
        guard raw.utf8.count < 180, raw.hasPrefix("https://"),
              let split = raw.range(of: "/#") else { throw MobileError.invalidCode }
        let origin = String(raw[..<split.lowerBound])
        let parts = origin.dropFirst(8).split(separator: ":", omittingEmptySubsequences: false)
        let secret = raw[split.upperBound...].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let port = UInt16(parts[1]), port > 0, String(port) == parts[1],
              secret.count == 2, Self.validID(String(secret[0]), length: 43), secret[1].utf8.count == 64,
              secret[1].utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { throw MobileError.invalidCode }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4, octets.map({ String($0) }).joined(separator: ".") == parts[0],
              let url = URL(string: origin) else { throw MobileError.invalidCode }
        let isPrivate = octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 192 && octets[1] == 168)
        guard loopbackOnly ? (octets == [127, 0, 0, 1]) : isPrivate else { throw MobileError.invalidCode }
        var pin = Data()
        var rest = secret[1]
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else { throw MobileError.invalidCode }
            pin.append(byte)
            rest = rest.dropFirst(2)
        }
        baseURL = url
        token = String(secret[0])
        fingerprint = pin
    }

    static func validID(_ id: String, length: Int) -> Bool {
        id.utf8.count == length && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
