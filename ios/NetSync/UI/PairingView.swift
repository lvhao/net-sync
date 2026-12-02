import SwiftUI

struct PairingView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showPaste = false
    @State private var pasteText = ""
    @State private var localError: String?
    @State private var handling = false

    var body: some View {
        ZStack(alignment: .bottom) {
            ScannerView(onCode: handle)
                .ignoresSafeArea()

            scanFrame
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                Spacer()
                VStack(spacing: 12) {
                    Text("扫描电脑上的二维码")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("在 Mac 上打开「内网同步」，\n用这里的相机扫左侧面板的二维码。")
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.78))
                    Button("粘贴配对链接") { showPaste = true }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 11)
                        .background(.white.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.28), lineWidth: 1))
                        .padding(.top, 4)
                }
                .padding(.horizontal, 28)
                .padding(.top, 34)
                .padding(.bottom, 44)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                   startPoint: .top, endPoint: .bottom)
                )
            }

            if handling || model.pairingBusy {
                Color.black.opacity(0.35).ignoresSafeArea()
                ProgressView("正在连接电脑…")
                    .tint(.white)
                    .foregroundStyle(.white)
                    .padding(22)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .sheet(isPresented: $showPaste) {
            pasteSheet
        }
        .alert("无法配对", isPresented: Binding(
            get: { localError != nil },
            set: { if !$0 { localError = nil } }
        )) {
            Button("好", role: .cancel) { localError = nil }
        } message: {
            Text(localError ?? "")
        }
    }

    private var scanFrame: some View {
        GeometryReader { geo in
            let side = min(geo.size.width * 0.68, 250)
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.white.opacity(0.9), lineWidth: 1.5)
                .frame(width: side, height: side)
                .position(x: geo.size.width / 2, y: geo.size.height * 0.36)
        }
    }

    private var pasteSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("粘贴电脑上的配对链接，例如 http://…/pair?token=…。\n开启跨网直连后，链接里还会带一个 tc 参数。")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .lineSpacing(3)
                TextEditor(text: $pasteText)
                    .font(.system(size: 13, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .frame(minHeight: 150)
                    .background(Theme.cardSoft, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Theme.line, lineWidth: 1)
                    )
                Spacer()
            }
            .padding(20)
            .background(Theme.paper)
            .navigationTitle("粘贴配对链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showPaste = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("连接") { connectPasted() }
                        .disabled(pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func handle(_ code: String) {
        guard !handling else { return }
        do {
            guard let input = try PairingParser.decode(code) else {
                localError = "这个二维码不是 NetSync 配对码"
                return
            }
            handling = true
            Task {
                await model.pair(input)
                handling = false
            }
        } catch {
            localError = error.localizedDescription
        }
    }

    private func connectPasted() {
        let text = pasteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        do {
            guard let input = try PairingParser.decode(text) else {
                localError = "无法识别这段配对链接"
                return
            }
            showPaste = false
            handling = true
            Task {
                await model.pair(input)
                handling = false
            }
        } catch {
            localError = error.localizedDescription
        }
    }
}
