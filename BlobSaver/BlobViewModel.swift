import Foundation
import SwiftUI

@MainActor
final class BlobViewModel: ObservableObject {
    @Published var devices: [DeviceInfo] = []
    @Published var devicesError: String?
    @Published var device: DeviceInfo? {
        didSet {
            guard device != oldValue else { return }
            firmwares = []
            selected = []
            UserDefaults.standard.set(device?.id, forKey: "device")
            if device != nil { Task { await loadFirmwares() } }
        }
    }
    @Published var ecidText = UserDefaults.standard.string(forKey: "ecid") ?? "" {
        didSet { UserDefaults.standard.set(ecidText, forKey: "ecid") }
    }
    @Published var ecidIsHex = UserDefaults.standard.object(forKey: "ecidHex") as? Bool ?? true {
        didSet { UserDefaults.standard.set(ecidIsHex, forKey: "ecidHex") }
    }
    @Published var generator = UserDefaults.standard.string(forKey: "generator") ?? "0x1111111111111111" {
        didSet { UserDefaults.standard.set(generator, forKey: "generator") }
    }
    @Published var apNonceText = UserDefaults.standard.string(forKey: "apnonce") ?? "" {
        didSet { UserDefaults.standard.set(apNonceText, forKey: "apnonce") }
    }
    @Published var firmwares: [FirmwareInfo] = []
    @Published var selected: Set<String> = []
    @Published var loadingFirmwares = false
    @Published var firmwareError: String?
    @Published var isRunning = false
    @Published var log: [String] = []
    @Published var savedFiles: [URL] = []

    private var manifestCache: [String: [String: Any]] = [:]

    // MARK: 目录
    static var blobsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Blobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: 设备 / 固件
    func loadDevices() async {
        guard devices.isEmpty else { return }
        devicesError = nil
        do {
            let all = try await IPSWMe.devices()
            devices = all
                .filter { $0.identifier.hasPrefix("iPhone") || $0.identifier.hasPrefix("iPad") || $0.identifier.hasPrefix("iPod") }
                .sorted { $0.identifier.localizedStandardCompare($1.identifier) == .orderedAscending }
            if device == nil, let saved = UserDefaults.standard.string(forKey: "device") {
                device = devices.first { $0.id == saved }
            }
        } catch {
            devicesError = "加载设备列表失败：\(error.localizedDescription)"
        }
        refreshSaved()
    }

    func loadFirmwares() async {
        guard let d = device else { return }
        loadingFirmwares = true
        firmwareError = nil
        defer { loadingFirmwares = false }
        do {
            let list = try await IPSWMe.signedFirmwares(identifier: d.identifier)
            guard d == device else { return }
            firmwares = list
            selected = Set(list.map { $0.id })
            if list.isEmpty { firmwareError = "没有找到仍在签名的固件" }
        } catch {
            firmwareError = "加载固件失败：\(error.localizedDescription)"
        }
    }

    func toggle(_ fw: FirmwareInfo) {
        if selected.contains(fw.id) { selected.remove(fw.id) } else { selected.insert(fw.id) }
    }

    // MARK: 输入解析
    private func parseECID() -> UInt64? {
        var t = ecidText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.hasPrefix("0x") { t.removeFirst(2) }
        guard !t.isEmpty, let v = UInt64(t, radix: ecidIsHex ? 16 : 10), v != 0 else { return nil }
        return v
    }

    private func parseGenerator() -> (text: String?, value: UInt64?)? {
        let g = generator.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if g.isEmpty { return (nil, nil) }
        guard g.hasPrefix("0x"), g.count == 18, let v = UInt64(g.dropFirst(2), radix: 16) else { return nil }
        return (g, v)
    }

    private func parseNonce(_ s: String) -> Data? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.hasPrefix("0x") { t.removeFirst(2) }
        guard t.count == 40 || t.count == 64 else { return nil }
        var data = Data()
        var idx = t.startIndex
        while idx < t.endIndex {
            let next = t.index(idx, offsetBy: 2)
            guard let b = UInt8(t[idx..<next], radix: 16) else { return nil }
            data.append(b)
            idx = next
        }
        return data
    }

    // MARK: 保存
    func saveBlobs() async {
        guard !isRunning else { return }
        log = []
        guard let device else { log = ["✗ 请先选择设备型号"]; return }
        guard let ecid = parseECID() else { log = ["✗ ECID 格式不正确"]; return }
        guard let gen = parseGenerator() else { log = ["✗ generator 必须是 0x + 16 位十六进制"]; return }

        var nonce: Data?
        let nonceInput = apNonceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nonceInput.isEmpty {
            guard let n = parseNonce(nonceInput) else { log = ["✗ ApNonce 必须是 40 或 64 位十六进制"]; return }
            nonce = n
        } else if let v = gen.value, !TSS.isLegacyIMG3(cpid: device.cpid) {
            guard let n = TSS.nonce(fromGenerator: v, cpid: device.cpid) else {
                log = ["✗ A12 及以上设备的 ApNonce 与设备绑定，无法由 generator 推导。请填写设备实际的 ApNonce（可用 blobsaver 桌面版读取），或清空 Generator 以保存不绑定 nonce 的 ticket。"]
                return
            }
            nonce = n
        }

        let targets = firmwares.filter { selected.contains($0.id) }
        guard !targets.isEmpty else { log = ["✗ 请至少选择一个固件版本"]; return }

        isRunning = true
        defer { isRunning = false; refreshSaved() }
        var ok = 0
        for fw in targets {
            do {
                try await saveOne(fw, device: device, ecid: ecid, nonce: nonce, generator: gen.text)
                ok += 1
            } catch {
                append("  ✗ \(error.localizedDescription)")
            }
        }
        append("完成：成功 \(ok) / \(targets.count)")
    }

    private func saveOne(_ fw: FirmwareInfo, device: DeviceInfo, ecid: UInt64,
                         nonce: Data?, generator: String?) async throws {
        append("→ \(fw.version) (\(fw.buildid))")
        let manifest: [String: Any]
        if let cached = manifestCache[fw.url] {
            manifest = cached
        } else {
            guard var url = URL(string: fw.url) else { throw URLError(.badURL) }
            if url.scheme == "http", var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                c.scheme = "https"
                url = c.url ?? url
            }
            append("  下载 BuildManifest.plist …")
            let data = try await PartialZip(url: url).extract("BuildManifest.plist")
            guard let m = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                throw TSSError.message("BuildManifest 格式无效")
            }
            manifestCache[fw.url] = m
            manifest = m
        }

        let body = try TSS.buildRequest(manifest: manifest, device: device, ecid: ecid, apNonce: nonce)
        append("  请求 TSS …")
        let response = try await TSS.send(body)
        let blob = try TSS.makeBlob(response: response, generator: generator)

        var name = "\(ecid)_\(device.identifier)_\(device.boardconfig)_\(fw.version)-\(fw.buildid)"
        if let n = nonce { name += "_" + n.map { String(format: "%02x", $0) }.joined() }
        name += ".shsh2"
        try blob.write(to: Self.blobsDirectory.appendingPathComponent(name), options: .atomic)
        append("  ✓ 已保存 \(name)")
    }

    private func append(_ s: String) { log.append(s) }

    // MARK: 已保存文件
    func refreshSaved() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.blobsDirectory, includingPropertiesForKeys: keys)) ?? []
        savedFiles = files.filter { $0.pathExtension.hasPrefix("shsh") }.sorted {
            let a = (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            return a > b
        }
    }

    func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        refreshSaved()
    }
}
