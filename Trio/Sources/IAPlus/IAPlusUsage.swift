import Foundation
import SwiftUI

// Trio IA+ : compteur d'utilisation de l'IA et barre de quota dans les réglages
// Les API ne donnent pas le quota restant : l'app compte ses propres appels face à une limite réglable.

enum IAQuotaPeriod: String, CaseIterable, Identifiable {
    case day, week, month
    var id: String { rawValue }
    var label: String { self == .day ? "jour" : self == .week ? "semaine" : "mois" }
}

enum IAUsage {
    private static let d = UserDefaults.standard

    /// Limite par défaut connue pour l'offre gratuite, 0 = pas de limite fixe (offre payante ou locale)
    static func defaultLimit(_ p: CarbAIProvider) -> Int {
        switch p {
        case .gemini: return 20 // offre gratuite Gemini Flash, à vérifier dans AI Studio (Google l'a déjà changée)
        default: return 0
        }
    }

    static func period(_ p: CarbAIProvider) -> IAQuotaPeriod {
        IAQuotaPeriod(rawValue: d.string(forKey: "iaplus.quotaPeriod.\(p.rawValue)") ?? "") ?? .day
    }

    static func setPeriod(_ v: IAQuotaPeriod, _ p: CarbAIProvider) { d.set(v.rawValue, forKey: "iaplus.quotaPeriod.\(p.rawValue)") }

    static func limit(_ p: CarbAIProvider) -> Int {
        d.object(forKey: "iaplus.quotaLimit.\(p.rawValue)") as? Int ?? defaultLimit(p)
    }

    static func setLimit(_ v: Int, _ p: CarbAIProvider) { d.set(v, forKey: "iaplus.quotaLimit.\(p.rawValue)") }

    /// Clé de la période en cours. Gemini remet son compteur à minuit heure du Pacifique.
    static func periodKey(_ p: CarbAIProvider, at date: Date = Date()) -> String {
        var cal = Calendar(identifier: .gregorian)
        if p == .gemini, let tz = TimeZone(identifier: "America/Los_Angeles") { cal.timeZone = tz }
        let c = cal.dateComponents([.year, .month, .day, .weekOfYear, .yearForWeekOfYear], from: date)
        switch period(p) {
        case .day: return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
        case .week: return "\(c.yearForWeekOfYear ?? 0)-W\(c.weekOfYear ?? 0)"
        case .month: return "\(c.year ?? 0)-\(c.month ?? 0)"
        }
    }

    static func used(_ p: CarbAIProvider) -> Int {
        guard d.string(forKey: "iaplus.usageKey.\(p.rawValue)") == periodKey(p) else { return 0 }
        return d.integer(forKey: "iaplus.usageCount.\(p.rawValue)")
    }

    /// Un appel réussi
    static func record(_ p: CarbAIProvider) {
        let k = periodKey(p)
        let n = d.string(forKey: "iaplus.usageKey.\(p.rawValue)") == k ? d.integer(forKey: "iaplus.usageCount.\(p.rawValue)") : 0
        d.set(k, forKey: "iaplus.usageKey.\(p.rawValue)")
        d.set(n + 1, forKey: "iaplus.usageCount.\(p.rawValue)")
        Foundation.NotificationCenter.default.post(name: .iaUsageChanged, object: nil)
    }

    /// Le fournisseur a répondu « quota épuisé » (erreur 429) : la barre passe pleine jusqu'à la période suivante
    static func markExhausted(_ p: CarbAIProvider) {
        let lim = limit(p)
        guard lim > 0 else { return }
        d.set(periodKey(p), forKey: "iaplus.usageKey.\(p.rawValue)")
        d.set(max(lim, used(p)), forKey: "iaplus.usageCount.\(p.rawValue)")
        Foundation.NotificationCenter.default.post(name: .iaUsageChanged, object: nil)
    }

    static func resetCount(_ p: CarbAIProvider) {
        d.removeObject(forKey: "iaplus.usageCount.\(p.rawValue)")
        Foundation.NotificationCenter.default.post(name: .iaUsageChanged, object: nil)
    }
}

extension Notification.Name {
    static let iaUsageChanged = Notification.Name("iaplus.usageChanged")
}

/// Barre pleine largeur affichée dans le menu Réglages de Trio
struct IAQuotaBar: View {
    @State private var tick = 0

    var body: some View {
        let p = CarbAISettings.provider
        let ready = CarbAISettings.isReady
        let used = IAUsage.used(p)
        let lim = IAUsage.limit(p)
        let per = IAUsage.period(p)
        let model = CarbAISettings.model(p)
        NavigationLink(destination: CarbAISettingsView()) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("IA", systemImage: "sparkles").font(.headline)
                    Spacer()
                    if !ready {
                        Text("Pas d'IA configurée").foregroundStyle(.secondary)
                    } else if p == .ollama {
                        Text("IA locale, illimitée").foregroundStyle(.secondary)
                    } else if lim > 0 {
                        Text("\(used) / \(lim) par \(per.label)")
                            .monospacedDigit()
                            .foregroundStyle(Double(used) / Double(lim) >= 0.9 ? .red : .primary)
                    } else {
                        Text("\(used) appel\(used > 1 ? "s" : "") " + (per == .day ? "aujourd'hui" : per == .week ? "cette semaine" : "ce mois"))
                            .foregroundStyle(.secondary)
                    }
                }
                if ready, p != .ollama, lim > 0 {
                    ProgressView(value: min(1, Double(used) / Double(lim)))
                        .tint(Double(used) / Double(lim) >= 0.9 ? .red : Double(used) / Double(lim) >= 0.7 ? .orange : .green)
                }
                Text(ready ? "\(p.label) · \(model)" : "Configure une IA dans Trio IA+")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.vertical, 4)
            .id(tick)
        }
        .onReceive(Foundation.NotificationCenter.default.publisher(for: .iaUsageChanged)) { _ in tick += 1 }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
        .onAppear { tick += 1 }
    }
}

/// Réglage du quota, affiché dans « Réglages IA »
struct IAQuotaSettingsSection: View {
    let provider: CarbAIProvider
    @State private var limit = 0
    @State private var period: IAQuotaPeriod = .day
    @State private var used = 0

    var body: some View {
        Section {
            if provider == .ollama {
                Text("IA locale, pas de quota.").font(.footnote)
            } else {
                Picker("Période du quota", selection: $period) {
                    ForEach(IAQuotaPeriod.allCases) { Text("Par \($0.label)").tag($0) }
                }
                .onChange(of: period) { IAUsage.setPeriod(period, provider); used = IAUsage.used(provider) }
                Stepper(limit == 0 ? "Pas de limite fixe" : "Limite : \(limit) appels", value: $limit, in: 0 ... 5000, step: limit < 50 ? 5 : 50)
                    .onChange(of: limit) { IAUsage.setLimit(limit, provider) }
                HStack {
                    Text("Utilisés sur la période")
                    Spacer()
                    Text("\(used)").monospacedDigit()
                }
                Button("Remettre le compteur à zéro") { IAUsage.resetCount(provider); used = 0 }
            }
        } header: { Text("Quota") } footer: {
            Text(provider == .gemini
                ? "Offre gratuite Gemini : la limite par jour dépend du modèle et Google la modifie parfois. Vérifie la tienne dans AI Studio, page Rate limit, et ajuste ici. Le compteur repart à minuit heure du Pacifique (9 h à Paris)."
                : "Offre payante : pas de limite fixe, la barre affiche juste le nombre d'appels. Tu peux fixer ta propre limite.")
        }
        .onAppear { load() }
        .onChange(of: provider) { load() }
    }

    private func load() {
        limit = IAUsage.limit(provider)
        period = IAUsage.period(provider)
        used = IAUsage.used(provider)
    }
}
