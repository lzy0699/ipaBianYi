import Foundation
import CryptoKit

enum TSSError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let m) = self { return m }
        return nil
    }
}

enum TSS {
    // MARK: 设备相关
    /// A6 及更早（IMG3，使用 @APTicket）
    static func isLegacyIMG3(cpid: Int) -> Bool { (0x8900..<0x8960).contains(cpid) }

    /// 由 generator 推导 ApNonce（按 generator 的小端 8 字节做哈希）：
    /// A7–A9X → SHA1（20 字节）；A10–A11 → SHA384 前 32 字节；
    /// A12 及以上有 nonce entangling，ApNonce 与设备 UID 绑定，无法推导，返回 nil。
    static func nonce(fromGenerator g: UInt64, cpid: Int) -> Data? {
        var le = g.littleEndian
        let bytes = withUnsafeBytes(of: &le) { Data($0) }
        switch cpid {
        case 0x8960, 0x7000, 0x7001, 0x8000, 0x8001, 0x8003:
            return Data(Insecure.SHA1.hash(data: bytes))
        case 0x8010, 0x8011, 0x8015:
            return Data(SHA384.hash(data: bytes).prefix(32))
        default:
            return nil
        }
    }

    // MARK: 构造请求
    static func buildRequest(manifest: [String: Any], device: DeviceInfo, ecid: UInt64, apNonce: Data?) throws -> Data {
        guard let identities = manifest["BuildIdentities"] as? [[String: Any]] else {
            throw TSSError.message("BuildManifest 缺少 BuildIdentities")
        }
        let board = device.boardconfig.lowercased()
        let matches = identities.filter {
            (($0["Info"] as? [String: Any])?["DeviceClass"] as? String)?.lowercased() == board
        }
        guard let identity = matches.first(where: {
            (($0["Info"] as? [String: Any])?["RestoreBehavior"] as? String) == "Erase"
        }) ?? matches.first else {
            throw TSSError.message("该固件不支持 \(device.boardconfig)")
        }

        let legacy = isLegacyIMG3(cpid: device.cpid)
        let chipID = uint(identity["ApChipID"]) ?? UInt64(device.cpid)
        let boardID = uint(identity["ApBoardID"]) ?? UInt64(device.bdid)
        let secDomain = uint(identity["ApSecurityDomain"]) ?? 1
        guard let uniqueBuildID = identity["UniqueBuildID"] as? Data else {
            throw TSSError.message("缺少 UniqueBuildID")
        }

        var req: [String: Any] = [
            "@HostPlatformInfo": "mac",
            "@VersionInfo": "libauthinstall-850.0.2",
            "@UUID": UUID().uuidString.uppercased(),
            "ApECID": NSNumber(value: ecid),
            "ApChipID": NSNumber(value: chipID),
            "ApBoardID": NSNumber(value: boardID),
            "ApSecurityDomain": NSNumber(value: secDomain),
            "ApProductionMode": true,
            "ApSecurityMode": true,
            "UniqueBuildID": uniqueBuildID,
        ]

        let components = identity["Manifest"] as? [String: Any] ?? [:]
        if legacy {
            req["@APTicket"] = true
        } else {
            req["@ApImg4Ticket"] = true
            if let n = apNonce { req["ApNonce"] = n }
            // 与 iOS 17+ 真实请求一致：键名是 SepNonce（不是 ApSepNonce）
            if components["SEP"] != nil { req["SepNonce"] = Data(count: 20) }
            // 从 BuildIdentity 顶层复制的标签
            for k in ["Ap,OSLongVersion", "PearlCertificationRootPub"] {
                if let v = identity[k] { req[k] = v }
            }
        }

        for (key, value) in components {
            guard var entry = value as? [String: Any] else { continue }
            if key == "BasebandFirmware" || key == "Diags" { continue }
            guard let info = entry["Info"] as? [String: Any] else { continue }
            if let ftab = info["IsFTAB"] as? NSNumber, ftab.boolValue { continue }
            let rules = info["RestoreRequestRules"] as? [[String: Any]]
            let trusted = (entry["Trusted"] as? NSNumber)?.boolValue ?? false
            if rules == nil && !trusted { continue }
            if key == "OS" && legacy { continue }
            if let rules = rules { applyRules(rules, to: &entry, img4: !legacy) }
            entry.removeValue(forKey: "Info")
            if !legacy && entry["Digest"] == nil { entry["Digest"] = Data() }  // ftap/ftsp/rfta/rfts
            req[key] = entry
        }

        return try PropertyListSerialization.data(fromPropertyList: req, format: .xml, options: 0)
    }

    private static func applyRules(_ rules: [[String: Any]], to entry: inout [String: Any], img4: Bool) {
        for rule in rules {
            guard let cond = rule["Conditions"] as? [String: Any],
                  let actions = rule["Actions"] as? [String: Any] else { continue }
            var ok = true
            for (k, v) in cond {
                let expected = (v as? NSNumber)?.boolValue ?? false
                let actual: Bool?
                switch k {
                case "ApRawProductionMode", "ApCurrentProductionMode", "ApRawSecurityMode": actual = true
                case "ApRequiresImage4": actual = img4
                default: actual = nil
                }
                if actual != expected { ok = false; break }
            }
            guard ok else { continue }
            for (k, v) in actions {
                if !isBool(v), let n = v as? NSNumber, n.intValue == 255 {
                    entry.removeValue(forKey: k)
                } else {
                    entry[k] = v
                }
            }
        }
    }

    private static func isBool(_ v: Any) -> Bool { CFGetTypeID(v as AnyObject) == CFBooleanGetTypeID() }

    private static func uint(_ v: Any?) -> UInt64? {
        if let s = v as? String {
            let lower = s.lowercased()
            return lower.hasPrefix("0x") ? UInt64(lower.dropFirst(2), radix: 16) : UInt64(lower)
        }
        if let n = v as? NSNumber { return n.uint64Value }
        return nil
    }

    // MARK: 发送请求
    static func send(_ body: Data) async throws -> Data {
        let urls = ["https://gs.apple.com/TSS/controller?action=2",
                    "http://gs.apple.com/TSS/controller?action=2"]
        var lastError: Error = TSSError.message("无法连接 TSS 服务器")
        for u in urls {
            var req = URLRequest(url: URL(string: u)!)
            req.httpMethod = "POST"
            req.httpBody = body
            req.timeoutInterval = 30
            req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            req.setValue("InetURL/1.0", forHTTPHeaderField: "User-Agent")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                return data
            } catch { lastError = error }
        }
        throw lastError
    }

    // MARK: 解析响应 -> .shsh2
    static func makeBlob(response: Data, generator: String?) throws -> Data {
        let text = String(decoding: response, as: UTF8.self)
        guard let statusR = text.range(of: "STATUS=") else {
            throw TSSError.message("TSS 返回了无法识别的内容")
        }
        let afterStatus = text[statusR.upperBound...]
        let status = afterStatus.prefix(while: { $0 != "&" })
        var message = ""
        if let m = text.range(of: "MESSAGE=") {
            message = String(text[m.upperBound...].prefix(while: { $0 != "&" }))
        }
        guard status == "0" else {
            throw TSSError.message("TSS 拒绝请求（STATUS=\(status)）\(message)")
        }
        guard let r = text.range(of: "REQUEST_STRING=") else {
            throw TSSError.message("响应中没有 ticket")
        }
        let plistData = Data(text[r.upperBound...].utf8)
        guard var dict = try PropertyListSerialization.propertyList(
            from: plistData, options: [.mutableContainers], format: nil) as? [String: Any],
              dict["ApImg4Ticket"] != nil || dict["APTicket"] != nil else {
            throw TSSError.message("响应中没有 ApImg4Ticket/APTicket")
        }
        if let g = generator, !g.isEmpty { dict["generator"] = g }
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }
}
