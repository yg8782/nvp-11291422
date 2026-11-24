import SwiftUI
import UIKit

/// 锁屏：口令 + 生物识别，错误多次会拖慢
///
/// 第一次装好、还没设过口令时，这里显示的是「设一个」而不是「请输入」——
/// 以前那句出厂默认口令已经去掉了：谁都知道的口令等于没有锁。
struct LockScreenView: View {
    @ObservedObject var security = VaultSecurity.shared

    @State private var input = ""
    @State private var wrong = false
    @State private var shake: CGFloat = 0
    @State private var wrongCount = 0
    @State private var busy = false
    @FocusState private var focused: Bool

    // 首次设口令用
    @State private var newPin = ""
    @State private var newPin2 = ""
    @State private var setupMsg: String?

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                VStack(spacing: 8) {
                    Text("夜匣")
                        .font(.system(size: 46, weight: .black))
                        .foregroundColor(Theme.text)
                    Text("NIGHT VAULT")
                        .font(.system(size: 12, weight: .heavy))
                        .tracking(5)
                        .foregroundColor(Theme.gold.opacity(0.85))
                }

                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 26, weight: .light))
                    .foregroundColor(Theme.gold.opacity(0.7))
                    .padding(.top, 6)

                if security.needsPINSetup {
                    setupBlock
                } else {
                    unlockBlock
                }

                Spacer()

                Text("自己看的东西，自己收着")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim.opacity(0.55))
                    .padding(.bottom, 30)
            }
        }
        .onAppear {
            focused = true
            if !security.needsPINSetup, security.bioEnabled, security.canUseBiometrics {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { biometric() }
            }
        }
    }

    // MARK: - 首次设口令

    private var setupBlock: some View {
        VStack(spacing: 12) {
            Text("先设一个只有你知道的口令")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.text)
            Text("以后每次打开都要输。忘了只能重装 App，别设完就忘。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.8))
                .multilineTextAlignment(.center)

            pinField("新口令（至少 4 位，建议 6 位）", text: $newPin)
            pinField("再输一次", text: $newPin2)

            Button(action: setupPIN) {
                HStack(spacing: 8) {
                    if busy { ProgressView().tint(.black).scaleEffect(0.8) }
                    Text("设定并进入")
                        .font(.system(size: 16, weight: .bold))
                }
                .foregroundColor(.black)
                .frame(width: 300)
                .padding(.vertical, 13)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.gold))
            }
            .buttonStyle(.plain)
            .disabled(busy)

            if let m = setupMsg {
                Text(m)
                    .font(.system(size: 12.5))
                    .foregroundColor(.red.opacity(0.85))
            }

            if security.canUseBiometrics {
                Text("设好后会自动开启 \(security.biometricName)，不想用可以在设置里关")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim.opacity(0.65))
                    .padding(.top, 2)
            }
        }
    }

    private func pinField(_ tip: String, text: Binding<String>) -> some View {
        SecureField(tip, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 17, weight: .semibold))
            .foregroundColor(Theme.text)
            .multilineTextAlignment(.center)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .keyboardType(.numberPad)
            .padding(.vertical, 14)
            .padding(.horizontal, 18)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.07)))
            .overlay(
                RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
            .frame(width: 300)
    }

    private func setupPIN() {
        guard !busy else { return }
        let a = newPin.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = newPin2.trimmingCharacters(in: .whitespacesAndNewlines)
        guard a.count >= 4 else { setupMsg = "至少 4 位"; return }
        guard a == b else { setupMsg = "两次输入不一样"; return }
        setupMsg = nil
        busy = true
        // PBKDF2 十几万轮，别攥在主线程上转圈
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = VaultSecurity.shared.setPIN(a)
            DispatchQueue.main.async {
                busy = false
                guard ok else {
                    setupMsg = "没设上，换个口令再试"
                    return
                }
                security.pinEnabled = true
                if security.canUseBiometrics {
                    security.bioEnabled = true
                }
                security.unlock()
                Defaults.unlocked = true
                newPin = ""
                newPin2 = ""
            }
        }
    }

    // MARK: - 验证

    private var unlockBlock: some View {
        VStack(spacing: 12) {
            SecureField("口令", text: $input)
                .textFieldStyle(.plain)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(Theme.text)
                .multilineTextAlignment(.center)
                .focused($focused)
                .submitLabel(.go)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .onSubmit(attempt)
                .padding(.vertical, 14)
                .padding(.horizontal, 18)
                .background(
                    RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(wrong ? Color.red.opacity(0.75)
                                      : Color.white.opacity(0.08), lineWidth: 1)
                )
                .frame(width: 300)
                .offset(x: shake)

            Button(action: attempt) {
                HStack(spacing: 8) {
                    if busy { ProgressView().tint(.black).scaleEffect(0.8) }
                    Text("进入")
                        .font(.system(size: 16, weight: .bold))
                }
                .foregroundColor(.black)
                .frame(width: 300)
                .padding(.vertical, 13)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.gold))
            }
            .buttonStyle(.plain)
            .disabled(busy)

            if security.bioEnabled && security.canUseBiometrics {
                Button { biometric() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "touchid")
                            .font(.system(size: 15, weight: .semibold))
                        Text("用 \(security.biometricName) 解锁")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundColor(Theme.gold)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            }

            if wrong {
                Text(wrongCount >= 3 ? "口令不对 · 再试一次" : "口令不对")
                    .font(.system(size: 13))
                    .foregroundColor(.red.opacity(0.85))
            }
        }
    }

    private func attempt() {
        let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = VaultSecurity.shared.verify(code)
            DispatchQueue.main.async {
                busy = false
                if ok {
                    wrong = false
                    input = ""
                    security.unlock()
                    Defaults.unlocked = true
                    return
                }
                wrongCount += 1
                wrong = true
                wobble()
                input = ""
                // 连错三次，每次多等一会儿（现场防手滑，也压一压离线试的节奏）
                if wrongCount >= 3 {
                    busy = true
                    let wait = min(8.0, Double(wrongCount - 2) * 1.5)
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { busy = false }
                }
            }
        }
    }

    private func biometric() {
        guard !busy else { return }
        busy = true
        security.unlockWithBiometrics { ok in
            busy = false
            if ok {
                wrong = false
                Defaults.unlocked = true
            }
        }
    }

    private func wobble() {
        withAnimation(.default) { shake = 10 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.default) { shake = -8 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            withAnimation(.default) { shake = 0 }
        }
    }
}
