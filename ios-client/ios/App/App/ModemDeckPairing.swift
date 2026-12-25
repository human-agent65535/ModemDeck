import AVFoundation
import SwiftUI
import UIKit

struct ModemDeckPairingView: View {
    @ObservedObject var session: ModemDeckSessionController

    @State private var showingScanner = false
    @State private var showingManualEntry = false
    @State private var manualPayload = ""
    @State private var cameraError = ""

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 28) {
                    Spacer(minLength: 24)

                    ZStack {
                        RoundedRectangle.modemDeck(ModemDeckRadius.xLarge)
                            .fill(Color.modemDeckTint.opacity(0.12))
                            .frame(width: ModemDeckLayout.pairingGlyphSize, height: ModemDeckLayout.pairingGlyphSize)
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 45, weight: .medium))
                            .foregroundColor(.modemDeckTint)
                    }

                    VStack(spacing: 10) {
                        Text(session.text("连接 ModemDeck", "Connect to ModemDeck"))
                            .font(.largeTitle.bold())
                            .multilineTextAlignment(.center)
                        Text(session.text(
                            "在 Web 设置中打开“配对”，然后扫描二维码。",
                            "Open Pairing in Web settings, then scan the QR code."
                        ))
                            .font(.body)
                            .foregroundColor(.mdMuted)
                            .multilineTextAlignment(.center)
                    }

                    VStack(spacing: 14) {
                        Button {
                            requestCameraAndOpenScanner()
                        } label: {
                            Label(
                                session.text("扫描二维码", "Scan QR Code"),
                                systemImage: "qrcode.viewfinder"
                            )
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.compactRowHeight)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.modemDeckTint)
                        .disabled(session.pairingInProgress)

                        Button(session.text("粘贴配对码", "Paste Pairing Code")) {
                            showingManualEntry.toggle()
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)

                        if showingManualEntry {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(session.text(
                                    "在网页的“配对”里点“复制配对码”，再粘贴到这里",
                                    "Tap Copy pairing code under Pairing on the Web, then paste it here"
                                ))
                                    .font(.footnote)
                                    .foregroundColor(.mdMuted)
                                TextEditor(text: $manualPayload)
                                    .font(.system(.footnote, design: .monospaced))
                                    .scrollContentBackground(.hidden)
                                    .frame(minHeight: 130)
                                    .padding(ModemDeckSpacing.xs)
                                    .background(Color.mdSurface)
                                    .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
                                    .overlay(RoundedRectangle.modemDeck(ModemDeckRadius.medium).stroke(Color.mdBorder, lineWidth: ModemDeckStroke.regular))

                                Button(session.text("连接", "Connect")) {
                                    Task { await session.pair(using: manualPayload) }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.modemDeckTint)
                                .disabled(
                                    manualPayload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                        session.pairingInProgress
                                )
                            }
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }

                    if session.pairingInProgress {
                        ProgressView(session.text("正在验证配对…", "Verifying pairing…"))
                    }

                    if !session.errorMessage.isEmpty {
                        Label(session.errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundColor(.mdDanger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color.mdDangerSoft)
                            .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
                    }

                    Spacer(minLength: 24)
                }
                .frame(maxWidth: 520)
                .padding(.horizontal, ModemDeckSpacing.xl)
                .frame(maxWidth: .infinity)
            }
            .background(Color.mdBackground.ignoresSafeArea())
            .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
        .fullScreenCover(isPresented: $showingScanner) {
            ModemDeckQRScannerRepresentable { result in
                showingScanner = false
                switch result {
                case .value(let payload):
                    Task { await session.pair(using: payload) }
                case .cancelled:
                    break
                case .failed(let error):
                    cameraError = error.localizedDescription
                }
            }
            .ignoresSafeArea()
        }
        .alert(
            session.text("无法使用相机", "Camera Unavailable"),
            isPresented: Binding(
                get: { !cameraError.isEmpty },
                set: { if !$0 { cameraError = "" } }
            )
        ) {
            Button(session.text("打开设置", "Open Settings")) {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
            Button(session.text("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(cameraError)
        }
    }

    private func requestCameraAndOpenScanner() {
        let deniedMessage = session.text(
            "请在系统设置中允许 ModemDeck 使用相机。",
            "Allow ModemDeck to use the camera in Settings."
        )
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            showingScanner = true
        case .notDetermined:
            // AVFoundation calls this on an arbitrary queue and the SDK block is not @Sendable.
            AVCaptureDevice.requestAccess(for: .video) { @Sendable granted in
                DispatchQueue.main.async {
                    if granted {
                        showingScanner = true
                    } else {
                        cameraError = deniedMessage
                    }
                }
            }
        default:
            cameraError = deniedMessage
        }
    }
}

private struct ModemDeckQRScannerRepresentable: UIViewControllerRepresentable {
    let completion: (ModemDeckQRScanResult) -> Void

    func makeUIViewController(context: Context) -> ModemDeckQRScannerViewController {
        let controller = ModemDeckQRScannerViewController()
        controller.completion = completion
        return controller
    }

    func updateUIViewController(
        _ uiViewController: ModemDeckQRScannerViewController,
        context: Context
    ) {}
}
