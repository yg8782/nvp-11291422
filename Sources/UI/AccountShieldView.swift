import SwiftUI
import UIKit

/// 账号防护面板：115 / MissAV 两个号一屏看完，
/// 谁在冷却、谁今天自动重登次数用完了、为什么被挡，都写清楚。
struct AccountShieldView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var shield = AccountShield.shared
    @State private var confirm: ConfirmKind?

    private enum ConfirmKind: Identifiable {
        case site(AccountShield.Site)
        case all

        var id: String {
            switch self {
            case .site(let s): return s.rawValue
            case .all:         return "all"
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        header
                        siteCards
                        rulesCard
                        eventsCard
                        wipeAllRow
                        Spacer(minLength: 26)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                }
            }
            .navigationTitle("账号防护")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundColor(Theme.gold)
                }
            }
            .alert(item: $confirm) { kind in
                switch kind {
                case .site(let site):
                    return Alert(title: Text("清掉 \(site.title) 的凭据？"),
                                 message: Text("这个号保存的密码和登录态会一起清掉，下次要重新登录。池里别的号不受影响。"),
                                 primaryButton: .destructive(Text("清掉")) { wipe(site) },
                                 secondaryButton: .cancel(Text("取消")))
                case .all:
                    return Alert(title: Text("清空两个号的全部凭据？"),
                                 message: Text("115 账号密码与登录态、MissAV 整个账号池都会被清掉。这一步不能撤销。"),
                                 primaryButton: .destructive(Text("全部清掉")) { wipeAll() },
                                 secondaryButton: .cancel(Text("取消")))
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { shield.refresh() }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Text("三个号，一套防护")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Theme.text)
                Spacer()
            }
            Text("失败退避、自动重登限次、凭据脱敏三件事对 115、MissAV 同时生效。")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .lineSpacing(3)

            Toggle(isOn: $shield.isOn) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("开启账号防护")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text("关掉只是不挡自动重登，密码和登录态照样不进明文")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.75))
                }
            }
            .tint(Theme.gold)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    // MARK: - 三个号

    private var siteCards: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("账号状态")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.dim.opacity(0.8))

            ForEach(AccountShield.Site.allCases) { site in
                siteCard(site)
            }
        }
    }

    private func siteCard(_ site: AccountShield.Site) -> some View {
        let snap = shield.snapshot(site)
        let level = shield.statusLevel(site)
        let left = shield.cooldownLeft(site)

        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 9) {
                Image(systemName: site.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.gold.opacity(0.9))
                    .frame(width: 22)
                Text(site.title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer()
                statusBadge(shield.statusText(site), level: level)
            }

            HStack(spacing: 8) {
                Text(shield.maskedAccount(site))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(Theme.text.opacity(0.9))
                    .lineLimit(1)
                Spacer()
                if site.capUnlimited {
                    Text("自动重登 · 不限次")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.8))
                } else {
                    Text("今日自动重登 \(min(shield.autoLoginsToday(site), site.dailyCap))/\(site.dailyCap)")
                        .font(.system(size: 11.5))
                        .foregroundColor(shield.autoLoginsLeft(site) <= 0 ? Color.orange.opacity(0.9) : Theme.dim.opacity(0.8))
                }
            }

            if !snap.lastError.isEmpty {
                Text("上次失败：\(snap.lastError)")
                    .font(.system(size: 11.5))
                    .foregroundColor(Color.orange.opacity(0.85))
                    .lineLimit(2)
            }

            if let ok = snap.lastSuccessAt {
                Text("上次成功：\(Self.timeText(ok))")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim.opacity(0.7))
            }

            HStack(spacing: 10) {
                if left > 0 || snap.failCount > 0 || shield.autoLoginsLeft(site) <= 0 {
                    Button {
                        shield.resetSite(site)
                    } label: {
                        Text("解除冷却 · 清零计数")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    confirm = .site(site)
                } label: {
                    Text("清掉这个号")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.red.opacity(0.85))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.red.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Spacer()
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    private func statusBadge(_ text: String, level: String) -> some View {
        let color: Color
        switch level {
        case "ok":    color = Color.green.opacity(0.85)
        case "warn":  color = Color.orange.opacity(0.9)
        case "block": color = Color.red.opacity(0.85)
        default:      color = Theme.dim.opacity(0.75)
        }
        return Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.13)))
    }

    // MARK: - 规则

    private var rulesCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("防护规则")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.dim.opacity(0.8))

            Toggle(isOn: $shield.failShield) {
                ruleRow(title: "失败退避",
                        detail: "连续登录失败按 2 分钟 → 10 分钟 → 30 分钟 → 2 小时往后压；密码不对或被风控直接压 6 小时（115）")
            }
            .tint(Theme.gold)

            Toggle(isOn: $shield.dailyCapOn) {
                ruleRow(title: "自动重登限次",
                        detail: "115 不设上限（它要的是打开就已登录）、MissAV 每天 6 次，用完就停，等你手动点，免得把号试进风控")
            }
            .tint(Theme.gold)

            Toggle(isOn: $shield.maskOn) {
                ruleRow(title: "账号脱敏",
                        detail: "界面上账号只显示前几位，密码只进钥匙串，不落明文文件")
            }
            .tint(Theme.gold)

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.gold.opacity(0.85))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("登录态加密")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text("三个号的会话串都是 AES-GCM 密文（密钥在这台设备的钥匙串里），偏好设置里翻不到明文；老版本留下的明文会在读到的那一次自动加密。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.78))
                        .lineSpacing(2)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    private func ruleRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(Theme.text)
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.78))
                .lineSpacing(2)
        }
    }

    // MARK: - 事件

    private var eventsCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("最近防护记录")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.dim.opacity(0.8))
                Spacer()
                if !shield.events.isEmpty {
                    Button("清空") { shield.clearEvents() }
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.8))
                        .buttonStyle(.plain)
                }
            }

            if shield.events.isEmpty {
                Text("还没有记录。被挡下来、冷却、解除冷却都会记在这里。")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim.opacity(0.65))
                    .lineSpacing(2)
            } else {
                ForEach(shield.events.prefix(10)) { e in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(eventColor(e.level))
                            .frame(width: 5, height: 5)
                            .padding(.top, 6)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(e.site) · \(e.text)")
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.text.opacity(0.88))
                                .lineSpacing(2)
                            Text(Self.timeText(e.at))
                                .font(.system(size: 10.5))
                                .foregroundColor(Theme.dim.opacity(0.6))
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    private func eventColor(_ level: String) -> Color {
        switch level {
        case "block": return Color.red.opacity(0.85)
        case "warn":  return Color.orange.opacity(0.9)
        default:      return Theme.gold.opacity(0.9)
        }
    }

    // MARK: - 清空

    private var wipeAllRow: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                confirm = .all
            } label: {
                HStack {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text("清空三个号的全部凭据")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                }
                .foregroundColor(.red.opacity(0.9))
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.red.opacity(0.08)))
            }
            .buttonStyle(.plain)

            Text("设备要借人、或者想彻底断掉登录态的时候用。清完三个号都要重新登录。出厂预置的那个 115 号是编在包里的，清掉之后登录页还能用「用回预置账号」恢复。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.7))
                .lineSpacing(2)
        }
    }

    // MARK: - 动作

    private func wipe(_ site: AccountShield.Site) {
        switch site {
        case .cloud115:
            Cloud115Account.shared.clear()
            Cloud115Session.shared.clear()
            Cloud115.shared.clearCookie()
        case .missav:
            MissAVAccountPool.shared.removeAll()
        }
        shield.resetSite(site)
        shield.log(site.title, "已清掉保存的凭据", level: "warn")
    }

    private func wipeAll() {
        for site in AccountShield.Site.allCases { wipe(site) }
        shield.log("两个号", "凭据全部清空", level: "warn")
    }

    // MARK: - 时间

    static func timeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "MM-dd HH:mm"
        return f.string(from: d)
    }
}
