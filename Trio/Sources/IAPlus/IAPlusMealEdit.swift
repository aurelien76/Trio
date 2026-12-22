import Foundation
import SwiftUI

// Trio IA+ : détail des repas estimés par IA, pour corriger une portion après coup depuis l'historique
// (par exemple 1/2 muffin devenu 1 muffin) et recalculer glucides, lipides et protéines.

struct IAMealLogEntry: Codable {
    struct Line: Codable {
        let item: CarbAIResult.Item
        var mode: String
        var value: Double
    }

    let at: Date
    var lines: [Line]
}

enum IAMealLog {
    private static let key = "iaplus.mealLog"

    static var all: [IAMealLogEntry] {
        get {
            guard let d = UserDefaults.standard.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([IAMealLogEntry].self, from: d)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(Array(newValue.suffix(60))), forKey: key) }
    }

    static func add(items: [(CarbAIResult.Item, IAPortion)]) {
        guard !items.isEmpty else { return }
        all = all + [IAMealLogEntry(at: Date(), lines: items.map { .init(item: $0.0, mode: $0.1.mode.rawValue, value: $0.1.value) })]
    }

    /// Repas IA le plus proche de l'heure de l'entrée de glucides (pré-remplissage fait au plus 2 h avant ou 30 min après)
    static func match(_ date: Date) -> IAMealLogEntry? {
        all.filter { $0.at.timeIntervalSince(date) < 30 * 60 && date.timeIntervalSince($0.at) < 2 * 3600 }
            .min { abs($0.at.timeIntervalSince(date)) < abs($1.at.timeIntervalSince(date)) }
    }

    static func update(_ e: IAMealLogEntry) {
        var a = all
        if let i = a.firstIndex(where: { abs($0.at.timeIntervalSince(e.at)) < 1 }) { a[i] = e; all = a }
    }
}

/// Section ajoutée à l'éditeur de repas de Trio : portions de chaque aliment, totaux recalculés
struct IAMealEditSection: View {
    let date: Date
    @Binding var carbs: Decimal
    @Binding var fat: Decimal
    @Binding var protein: Decimal
    @Binding var note: String
    let withFatProtein: Bool
    @State private var entry: IAMealLogEntry?

    var body: some View {
        Group {
            if let e = entry {
                Section {
                    ForEach(Array(e.lines.enumerated()), id: \.offset) { i, l in
                        let p = IAPortion(mode: IAPortionMode(rawValue: l.mode) ?? .pct, value: l.value)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(l.item.name).font(.subheadline)
                                Spacer()
                                Text(IAMealCalc.macros(l.item, p).text).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                            HStack {
                                Text(label(l.item, p)).font(.callout).bold()
                                Spacer()
                                Stepper("", onIncrement: { change(i, up: true) }, onDecrement: { change(i, up: false) })
                                    .labelsHidden()
                            }
                        }
                    }
                    let t = total(e)
                    HStack {
                        Text("Nouveau total").bold()
                        Spacer()
                        Text(t.text).bold().monospacedDigit()
                    }
                } header: { Text("Repas par IA") } footer: {
                    Text("Change la quantité mangée : glucides\(withFatProtein ? ", lipides et protéines" : "") et note sont mis à jour ci-dessus. Appuie ensuite sur le bouton d'enregistrement de Trio.")
                }
            }
        }
        .onAppear { entry = IAMealLog.match(date) }
    }

    private func label(_ it: CarbAIResult.Item, _ p: IAPortion) -> String {
        switch p.mode {
        case .units: return "\(IAMealCalc.unitsText(p.value)) \(it.unit_name ?? "unité(s)")"
        case .grams: return "\(Int(p.value)) g"
        case .pack: return "\(Int(p.value)) % du paquet"
        case .pct: return "\(Int(p.value)) % de la portion vue"
        }
    }

    private func total(_ e: IAMealLogEntry) -> IAMacros {
        e.lines.reduce(IAMacros()) { acc, l in
            acc + IAMealCalc.macros(l.item, IAPortion(mode: IAPortionMode(rawValue: l.mode) ?? .pct, value: l.value))
        }
    }

    private func change(_ i: Int, up: Bool) {
        guard var e = entry, i < e.lines.count else { return }
        let mode = IAPortionMode(rawValue: e.lines[i].mode) ?? .pct
        let v = e.lines[i].value
        switch mode {
        case .units: e.lines[i].value = IAMealCalc.nextUnits(v, up: up)
        case .grams: e.lines[i].value = max(0, v + (up ? 10 : -10))
        case .pack, .pct: e.lines[i].value = min(mode == .pct ? 150 : 100, max(0, v + (up ? 10 : -10)))
        }
        entry = e
        IAMealLog.update(e)
        let t = total(e)
        carbs = Decimal(Int(t.c.rounded()))
        if withFatProtein {
            fat = Decimal(Int(t.f.rounded()))
            protein = Decimal(Int(t.p.rounded()))
        }
        // Note : liste des aliments avec leurs nouvelles quantités (limite de Trio : 25 caractères)
        let names = e.lines.map { l in
            let p = IAPortion(mode: IAPortionMode(rawValue: l.mode) ?? .pct, value: l.value)
            let q = IAMealCalc.portionText(l.item, p)
            return q.isEmpty ? l.item.name : "\(q) \(l.item.name)"
        }.joined(separator: ", ")
        note = String(names.prefix(25))
    }
}
