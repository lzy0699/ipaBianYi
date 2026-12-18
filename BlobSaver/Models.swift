import Foundation

struct DeviceInfo: Identifiable, Hashable, Decodable {
    let name: String
    let identifier: String
    let boardconfig: String
    let cpid: Int
    let bdid: Int
    var id: String { identifier + "|" + boardconfig }
}

struct FirmwareInfo: Identifiable, Hashable, Decodable {
    let identifier: String
    let version: String
    let buildid: String
    let url: String
    let signed: Bool
    var id: String { buildid }
}

private struct DeviceFirmwares: Decodable { let firmwares: [FirmwareInfo] }

enum IPSWMe {
    static func devices() async throws -> [DeviceInfo] {
        let url = URL(string: "https://api.ipsw.me/v4/devices")!
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode([DeviceInfo].self, from: data)
    }

    /// 返回当前仍在签名的固件（新版本在前）
    static func signedFirmwares(identifier: String) async throws -> [FirmwareInfo] {
        guard let url = URL(string: "https://api.ipsw.me/v4/device/\(identifier)?type=ipsw") else {
            throw URLError(.badURL)
        }
        let (data, _) = try await URLSession.shared.data(from: url)
        let list = try JSONDecoder().decode(DeviceFirmwares.self, from: data).firmwares
        return list.filter { $0.signed }.sorted {
            $0.version.compare($1.version, options: .numeric) == .orderedDescending
        }
    }
}
