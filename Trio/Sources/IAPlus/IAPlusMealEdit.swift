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

    /// Repas IA correspondant à l'entrée de glucides : même total de glucides (± 2 g) dans les 12 h autour,
    /// sinon le plus proche dans les 4 h (l'heure du repas peut avoir été avancée ou reculée)
    static func match(_ date: Date, carbs: Double? = nil) -> IAMealLogEntry? {
        let near = all.filter { abs($0.at.timeIntervalSince(date)) < 12 * 3600 }
        func dist(_ e: IAMealLogEntry) -> Double { abs(e.at.timeIntervalSince(date)) }
        if let c = carbs, c > 0,
           let m = near.filter({ abs(total($0) - c) <= 2 }).min(by: { dist($0) < dist($1) }) { return m }
        return near.filter { dist($0) < 4 * 3600 }.min { dist($0) < dist($1) }
    }

    static func total(_ e: IAMealLogEntry) -> Double {
        e.lines.reduce(0.0) { $0 + IAMealCalc.macros($1.item, IAPortion(mode: IAPortionMode(rawValue: $1.mode) ?? .pct, value: $1.value)).c }
    }

    static func update(_ e: IAMealLogEntry) {
        var a = all
        if let i = a.firstIndex(where: { abs($0.at.timeIntervalSince(e.at)) < 1 }) { a[i] = e; all = a }
    }
}

/// Calibration des estimations photo/texte : l'IA surestime ou sous-estime souvent la portion vue.
/// Auto : médiane du rapport « portion retenue / portion estimée par l'IA » sur les 10 derniers repas
/// (corrections faites avant de valider ou après coup dans l'historique). Manuel : valeur fixée par l'utilisateur.
/// Ne touche que les aliments estimés à vue (pas les étiquettes ni les poids saisis).
enum IAPhotoCalib {
    private static let d = UserDefaults.standard
    static var auto: Bool {
        get { d.object(forKey: "iaplus.calib.auto") as? Bool ?? true }
        set { d.set(newValue, forKey: "iaplus.calib.auto") }
    }
    static var manual: Double {
        get { d.object(forKey: "iaplus.calib.manual") as? Double ?? 1 }
        set { d.set(min(1.5, max(0.3, newValue)), forKey: "iaplus.calib.manual") }
    }
    static var enabled: Bool {
        get { d.object(forKey: "iaplus.calib.on") as? Bool ?? true }
        set { d.set(newValue, forKey: "iaplus.calib.on") }
    }

    /// Rapport retenu / estimé IA d'un repas, sur les glucides des aliments estimés à vue
    static func ratio(_ e: IAMealLogEntry) -> Double? {
        var est = 0.0, kept = 0.0
        for l in e.lines where l.mode == IAPortionMode.pct.rawValue && !l.item.hasPer100 {
            let c = l.item.carbs_g ?? 0
            guard c > 0 else { continue }
            // c est déjà multiplié par la calibration utilisée : on revient à l'estimation brute de l'IA
            let raw = c / max(0.1, l.item.calib ?? 1)
            est += raw * min(100, max(0, l.item.eaten_pct ?? 100)) / 100
            kept += c * l.value / 100
        }
        return est >= 5 ? kept / est : nil
    }

    static var samples: [Double] { IAMealLog.all.suffix(10).compactMap { ratio($0) } }

    static var learned: Double? {
        let s = samples.sorted()
        guard s.count >= 3 else { return nil }
        let m = s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        return min(1.5, max(0.3, m))
    }

    /// Facteur appliqué à la portion proposée par l'IA
    static var factor: Double {
        guard enabled else { return 1 }
        return auto ? (learned ?? 1) : manual
    }

    static var label: String {
        let f = String(format: "×%.2f", factor).replacingOccurrences(of: ".", with: ",")
        if !enabled { return "Calibration désactivée" }
        if auto { return learned == nil ? "Calibration auto : pas encore assez de repas (\(samples.count)/3)" : "Calibration auto \(f) (sur \(samples.count) repas)" }
        return "Calibration manuelle \(f)"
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

    init(date: Date, carbs: Binding<Decimal>, fat: Binding<Decimal>, protein: Binding<Decimal>, note: Binding<String>, withFatProtein: Bool, storedCarbs: Double = 0) {
        self.date = date
        _carbs = carbs
        _fat = fat
        _protein = protein
        _note = note
        self.withFatProtein = withFatProtein
        _entry = State(initialValue: IAMealLog.match(date, carbs: storedCarbs > 0 ? storedCarbs : NSDecimalNumber(decimal: carbs.wrappedValue).doubleValue))
    }
    @State private var ratio: Double = 1
    @State private var base: (c: Decimal, f: Decimal, p: Decimal)?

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
            if entry == nil, carbs > 0 || fat > 0 || protein > 0 {
                // Repas sans détail IA (saisi avant cette version ou à la main) : quantité relative à la saisie d'origine
                Section {
                    HStack {
                        Text("Quantité mangée").font(.subheadline)
                        Spacer()
                        Text("× \(IAMealCalc.unitsText(ratio))").font(.callout).bold().monospacedDigit()
                        Stepper("", onIncrement: { scale(up: true) }, onDecrement: { scale(up: false) }).labelsHidden()
                    }
                } header: { Text("Ajuster la quantité") } footer: {
                    Text("× 2 = deux fois la quantité saisie au départ (par exemple 1/2 → 1). Glucides\(withFatProtein ? ", lipides et protéines" : "") recalculés ci-dessus, puis enregistre.")
                }
            }
        }
        .onAppear {
            if entry == nil { entry = IAMealLog.match(date, carbs: NSDecimalNumber(decimal: carbs).doubleValue) }
        }
    }

    private func scale(up: Bool) {
        if base == nil { base = (carbs, fat, protein) }
        guard let b = base else { return }
        var r = IAMealCalc.nextUnits(ratio, up: up)
        if r <= 0 { r = 0.25 }
        ratio = r
        func m(_ v: Decimal) -> Decimal { Decimal(Int((NSDecimalNumber(decimal: v).doubleValue * r).rounded())) }
        carbs = m(b.c)
        if withFatProtein { fat = m(b.f); protein = m(b.p) }
        // Corrige aussi la quantité écrite dans la note (ex. « 0 unité » ou « 1/2 unité »)
        if let rg = note.range(of: #"\d+( \d/\d)?|\d/\d"#, options: .regularExpression), r != 1 {
            let old = note[rg]
            let parts = old.split(separator: " ")
            var v = 0.0
            for x in parts {
                let f = x.split(separator: "/")
                v += f.count == 2 ? (Double(f[0]) ?? 0) / max(1, Double(f[1]) ?? 1) : (Double(x) ?? 0)
            }
            if v > 0 { note = String(note.replacingCharacters(in: rg, with: IAMealCalc.unitsText(v * r)).prefix(25)) }
        }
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
