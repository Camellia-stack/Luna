import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SideSign

/// 证书管理：账号下全部证书随意删、新建、导入、导出。
/// 免费账号上限 2 张；带「本机」标记的是 Luna 本机持有私钥、能直接签名的那张。
struct CertificatesView: View {
    @Environment(AppState.self) private var state
    @State private var importingP12 = false
    @State private var p12Password = ""
    @State private var pendingP12: Data?
    @State private var exportPassword = ""
    @State private var exportedP12: URL?
    @State private var pendingDelete: X509Certificate?

    var body: some View {
        List {
            if !state.isLoggedIn {
                Section {
                    Label("先登录 Apple ID", systemImage: "person.crop.circle.badge.exclamationmark")
                    Text("去设置页登录后，这里会列出账号下全部证书，可随意删除、新建。导入 / 导出本机证书不用登录。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Section("账号证书（\(state.certificates.count)/2）") {
                    if state.isLoadingCertificates && state.certificates.isEmpty {
                        HStack { ProgressView(); Text("读取证书中…") }
                    } else if state.certificates.isEmpty {
                        Text("账号下还没有证书，点下面「新建证书」。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(state.certificates, id: \.serialNumber) { cert in
                        HStack(spacing: 12) {
                            Image(systemName: "rosette")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cert.machineName ?? cert.name)
                                    if isLocal(cert) {
                                        Text("本机")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Color.green.opacity(0.18), in: Capsule())
                                            .foregroundStyle(.green)
                                    }
                                }
                                Text("创建于 \(cert.creationDate.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(isLocal(cert) ? "本机持有私钥，可直接签名" : "本机没有私钥，签不了名")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) { pendingDelete = cert } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button {
                        Task { await state.createCertificate() }
                    } label: {
                        Label(state.certificates.count >= 2 ? "新建证书（名额已满，先删一张）" : "新建证书",
                              systemImage: "plus.circle")
                    }
                    .disabled(state.certificates.count >= 2 || state.isLoadingCertificates)
                    Button {
                        Task { await state.loadCertificates() }
                    } label: {
                        Label("刷新列表", systemImage: "arrow.clockwise")
                    }
                    .disabled(state.isLoadingCertificates)
                }
            }

            Section("导入 / 导出") {
                Button { importingP12 = true } label: {
                    Label("导入证书（.p12 / .bscert）", systemImage: "square.and.arrow.down")
                }
                HStack {
                    SecureField("导出密码", text: $exportPassword)
                    Button("导出 .p12") { exportCert() }
                        .disabled(exportPassword.isEmpty)
                }
                if let exportedP12 {
                    ShareLink(item: exportedP12) {
                        Label("分享导出的证书", systemImage: "square.and.arrow.up")
                    }
                }
                Text("导出的 .p12 可导入 BariStore / SideStore 互通。证书含私钥，别发给别人。导入的证书会成为本机证书。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Text("删除证书后，被它签的应用会立即失效（打不开），之后要用 Luna 重新签回来。删除不可恢复。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("证书管理")
        .navigationBarTitleDisplayMode(.inline)
        .padding(.bottom, 16)
        .task {
            if state.isLoggedIn { await state.loadCertificates() }
        }
        .refreshable {
            if state.isLoggedIn { await state.loadCertificates() }
        }
        .fileImporter(isPresented: $importingP12, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result {
                let scoped = url.startAccessingSecurityScopedResource()
                pendingP12 = try? Data(contentsOf: url)
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
        }
        .alert("删除这张证书？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("删除", role: .destructive) {
                if let cert = pendingDelete {
                    Task { await state.revokeCertificate(cert) }
                }
                pendingDelete = nil
            }
        } message: {
            Text(deleteWarning)
        }
        .alert("证书密码", isPresented: Binding(
            get: { pendingP12 != nil },
            set: { if !$0 { pendingP12 = nil } }
        )) {
            SecureField("导入密码（没有就留空）", text: $p12Password)
            Button("取消", role: .cancel) { pendingP12 = nil }
            Button("导入") {
                if let data = pendingP12 {
                    do {
                        try SigningService.importP12(data: data,
                                                     password: p12Password.isEmpty ? nil : p12Password)
                        state.errorMessage = nil
                        Task { await state.loadCertificates() }
                    } catch {
                        state.errorMessage = "导入失败：\(error.localizedDescription)"
                    }
                }
                pendingP12 = nil
                p12Password = ""
            }
        }
    }

    private func isLocal(_ cert: X509Certificate) -> Bool {
        guard let serial = SigningService.localCertificateSerial() else { return false }
        return serial.caseInsensitiveCompare(cert.serialNumber) == .orderedSame
    }

    private var deleteWarning: String {
        guard let cert = pendingDelete else { return "" }
        var text = "「\(cert.machineName ?? cert.name)」被删后，用它签的应用会立即失效，之后要用 Luna 重新签回来。删除不可恢复。"
        if isLocal(cert) {
            text += "\n这是本机证书，删除后本机私钥也会一并清除。"
        }
        return text
    }

    private func exportCert() {
        do {
            let data = try SigningService.exportP12(password: exportPassword)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Luna-certificate.p12")
            try data.write(to: url)
            exportedP12 = url
        } catch {
            state.errorMessage = error.localizedDescription
        }
    }
}
