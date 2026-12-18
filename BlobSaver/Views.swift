import SwiftUI

struct RootView: View {
    @StateObject private var vm = BlobViewModel()

    var body: some View {
        TabView {
            SaveView()
                .tabItem { Label("保存", systemImage: "arrow.down.doc") }
            SavedView()
                .tabItem { Label("已保存", systemImage: "folder") }
        }
        .environmentObject(vm)
        .task { await vm.loadDevices() }
    }
}

// MARK: - 保存页
struct SaveView: View {
    @EnvironmentObject var vm: BlobViewModel

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("设备")) {
                    NavigationLink(destination: DevicePickerView()) {
                        HStack {
                            Text("型号")
                            Spacer()
                            Text(vm.device?.name ?? (vm.devices.isEmpty ? "加载中…" : "请选择"))
                                .foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                    if let d = vm.device {
                        Text("\(d.identifier) · \(d.boardconfig)")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    TextField("ECID", text: $vm.ecidText)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Picker("ECID 格式", selection: $vm.ecidIsHex) {
                        Text("十六进制").tag(true)
                        Text("十进制").tag(false)
                    }
                    .pickerStyle(.segmented)
                }

                Section(header: Text("可选"),
                        footer: Text("A7–A11 设备会按 Generator 自动推导 ApNonce；A12 及以上设备的 ApNonce 与设备绑定，必须手动填写真实 ApNonce。清空 Generator 与 ApNonce 则不绑定 nonce。")) {
                    TextField("Generator（0x + 16 位）", text: $vm.generator)
                        .autocapitalization(.none).disableAutocorrection(true)
                    TextField("ApNonce（十六进制，可留空）", text: $vm.apNonceText)
                        .autocapitalization(.none).disableAutocorrection(true)
                }

                Section(header: Text("正在签名的固件"),
                        footer: Text("所选版本都会各保存一份 .shsh2。")) {
                    if vm.loadingFirmwares { ProgressView() }
                    if let e = vm.firmwareError { Text(e).foregroundColor(.red).font(.footnote) }
                    if vm.device == nil { Text("先选择设备").foregroundColor(.secondary) }
                    ForEach(vm.firmwares) { fw in
                        Button { vm.toggle(fw) } label: {
                            HStack {
                                Text("iOS \(fw.version)  (\(fw.buildid))")
                                Spacer()
                                if vm.selected.contains(fw.id) {
                                    Image(systemName: "checkmark").foregroundColor(.accentColor)
                                }
                            }
                        }
                        .foregroundColor(.primary)
                    }
                }

                Section {
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                        Task { await vm.saveBlobs() }
                    } label: {
                        HStack {
                            Spacer()
                            if vm.isRunning { ProgressView().padding(.trailing, 6) }
                            Text(vm.isRunning ? "保存中…" : "保存 SHSH Blobs").bold()
                            Spacer()
                        }
                    }
                    .disabled(vm.isRunning || vm.device == nil || vm.selected.isEmpty)
                }

                if !vm.log.isEmpty {
                    Section(header: Text("日志")) {
                        ForEach(Array(vm.log.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.footnote, design: .monospaced))
                        }
                    }
                }
            }
            .navigationTitle("BlobSaver")
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - 设备选择
struct DevicePickerView: View {
    @EnvironmentObject var vm: BlobViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [DeviceInfo] {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return vm.devices }
        return vm.devices.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.identifier.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            Section {
                TextField("筛选，如 iPhone 12 或 iPhone13,2", text: $query)
                    .autocapitalization(.none).disableAutocorrection(true)
            }
            if let e = vm.devicesError {
                Section {
                    Text(e).foregroundColor(.red).font(.footnote)
                    Button("重试") { Task { await vm.loadDevices() } }
                }
            }
            ForEach(filtered) { d in
                Button {
                    vm.device = d
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name)
                            Text("\(d.identifier) · \(d.boardconfig)")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        if vm.device == d { Image(systemName: "checkmark").foregroundColor(.accentColor) }
                    }
                }
                .foregroundColor(.primary)
            }
        }
        .navigationTitle("选择设备")
    }
}

// MARK: - 已保存
struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct SavedView: View {
    @EnvironmentObject var vm: BlobViewModel
    @State private var shareItem: ShareItem?

    var body: some View {
        NavigationView {
            List {
                if vm.savedFiles.isEmpty {
                    Text("还没有保存的 blobs").foregroundColor(.secondary)
                }
                ForEach(vm.savedFiles, id: \.self) { url in
                    HStack {
                        Text(url.lastPathComponent)
                            .font(.system(.footnote, design: .monospaced))
                        Spacer()
                        Button { shareItem = ShareItem(url: url) } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .onDelete { offsets in
                    offsets.map { vm.savedFiles[$0] }.forEach(vm.delete)
                }
                Section(footer: Text("文件位于「文件」App → 我的 iPhone → BlobSaver → Blobs。")) { EmptyView() }
            }
            .navigationTitle("已保存")
            .onAppear { vm.refreshSaved() }
            .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
        }
        .navigationViewStyle(.stack)
    }
}
