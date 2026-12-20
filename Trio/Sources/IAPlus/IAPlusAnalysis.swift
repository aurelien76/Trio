import Charts
import Foundation
import HealthKit
import SwiftUI

// Trio IA+ : analyse des réglages (basal, ratio, ISF) et mémoire des repas
// Le calcul est fait par le code, de façon répétable : mêmes données, même résultat.
// L'IA ne sert qu'à commenter. Rien n'est jamais modifié dans Trio.

// MARK: - Modèle de résultat

/// Une mesure élémentaire (une heure à jeun, un repas, une correction), avec son calcul détaillé
struct IASample: Codable, Identifiable {
    var id = UUID()
    let date: Date
    let value: Double
    let detail: String
    var kept: Bool = true
}

/// Résultat pour un réglage (une heure de basal, un créneau de ratio ou d'ISF)
struct IAParam: Codable, Identifiable {
    let kind: String // basal, cr, isf
    let label: String
    let startHour: Int
    let endHour: Int
    let current: Double
    let n: Int // mesures retenues
    let outliers: Int
    let median: Double?
    let q1: Double?
    let q3: Double?
    let firstHalf: Double?
    let secondHalf: Double?
    let weekday: Double?
    let weekend: Double?
    let confidence: String // haute, moyenne, faible, insuffisante
    let suggested: Double?
    let reason: String
    let samples: [IASample]
    var id: String { kind + label }

    var unit: String { kind == "basal" ? "U/h" : kind == "cr" ? "g/U" : "mg/dL/U" }
    func fmt(_ v: Double) -> String {
        kind == "basal" ? String(format: "%.2f", v) : kind == "cr" ? String(format: "%.1f", v) : String(format: "%.0f", v)
    }
}

struct IAMealOutcome: Codable, Identifiable {
    let date: Date
    let carbs: Double
    let note: String
    let bg0: Double
    let peak: Double
    let bg3h: Double?
    let minAfter: Double
    let bolus: Double
    var id: Date { date }
}

struct IASiteDay: Codable, Identifiable {
    let day: Int
    let meanBG: Double
    let loopRatio: Double // insuline délivrée / programmée, hors bolus manuels
    let samples: Int
    var id: Int { day }
}

/// Pourcentage de bolus recommandé du calculateur (réglage Trio « Recommended Bolus Percentage »)
struct IABolusFactorResult: Codable {
    let current: Double // 0-1
    let n: Int
    let hypoRate: Double // part des repas suivis d'une glycémie < 70 dans les 4 h
    let highRate: Double // part des repas avec un pic > 180
    let loopShare: Double // part médiane de l'insuline repas ajoutée par la boucle (SMB et temporaires) sur 3 h
    let medianRise: Double
    let confidence: String
    let suggested: Double?
    let reason: String
    let samples: [IASample]
}

/// Durée d'action de l'insuline (DIA) estimée sur les corrections isolées
struct IADIAResult: Codable {
    let current: Double?
    let curve: String?
    let peak: Double?
    let n: Int
    let medianT95: Double? // heures pour atteindre 95 % de la baisse
    let estimated: Double?
    let confidence: String
    let suggested: Double?
    let reason: String
    let samples: [IASample]
}

struct IAAnalysisResult: Codable {
    let date: Date
    let days: Int
    let maxPct: Int
    let context: [String]
    let basal: [IAParam]
    let cr: [IAParam]
    let isf: [IAParam]
    let exclusions: [String: [String: Int]] // type -> raison -> nombre
    let meals: [IAMealOutcome]
    let siteDays: [IASiteDay]
    let siteCycles: Int
    let warnings: [String]
    var bolusFactor: IABolusFactorResult?
    var dia: IADIAResult?

    /// Résumé compact envoyé aux autres outils IA (dose, questions, bilan)
    var summary: String {
        var t = ["Analyse des réglages du \(IAFormat.dayTime.string(from: date)) sur \(days) jours (écart max \(maxPct) %, méthode déterministe)."]
        t += context
        let b = basal.filter { $0.suggested != nil }
        t.append(b.isEmpty ? "Basal : pas de changement proposé." :
            "Basal proposé : " + b.map { "\($0.label) \($0.fmt($0.current))→\($0.fmt($0.suggested!)) U/h (confiance \($0.confidence), \($0.n) h)" }
            .joined(separator: ", "))
        for p in cr + isf {
            let name = p.kind == "cr" ? "Ratio" : "ISF"
            if let s = p.suggested {
                t.append("\(name) \(p.label) : \(p.fmt(p.current))→\(p.fmt(s)) \(p.unit), mesuré \(p.fmt(p.median ?? 0)) sur \(p.n), confiance \(p.confidence)")
            } else {
                t.append("\(name) \(p.label) : \(p.reason)")
            }
        }
        if let b = bolusFactor {
            t.append(String(format: "Bolus recommandé : réglé %.0f %%", b.current * 100) + (b.suggested.map { String(format: ", proposé %.0f %%", $0 * 100) } ?? "") + " (\(b.reason))")
        }
        if let d = dia {
            t.append("DIA : réglée " + (d.current.map { String(format: "%.1f h", $0) } ?? "?") + (d.suggested.map { String(format: ", proposée %.1f h", $0) } ?? "") + " (\(d.reason))")
        }
        if !siteDays.isEmpty {
            t.append("Usure du site : " + siteDays.map { String(format: "J%d boucle %.0f %% moy %.0f", $0.day, $0.loopRatio * 100, $0.meanBG) }
                .joined(separator: ", "))
        }
        return t.joined(separator: "\n")
    }
}

// MARK: - Réglages et stockage

enum IAAnalysisSettings {
    private static let d = UserDefaults.standard
    static var auto: Bool {
        get { d.object(forKey: "iaplus.auto") as? Bool ?? true }
        set { d.set(newValue, forKey: "iaplus.auto") }
    }

    static var days: Int {
        get { let v = d.integer(forKey: "iaplus.days"); return v == 0 ? 30 : v }
        set { d.set(newValue, forKey: "iaplus.days") }
    }

    static var maxPct: Int {
        get { let v = d.integer(forKey: "iaplus.maxPct"); return v == 0 ? 10 : v }
        set { d.set(newValue, forKey: "iaplus.maxPct") }
    }

    private static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("iaplus_analysis.json")
    }

    private static var cache: IAAnalysisResult?

    static func reload() { cache = nil }

    static var last: IAAnalysisResult? {
        get {
            if let c = cache { return c }
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .secondsSince1970
            cache = try? dec.decode(IAAnalysisResult.self, from: data)
            return cache
        }
        set {
            cache = newValue
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .secondsSince1970
            if let v = newValue, let data = try? enc.encode(v) { try? data.write(to: fileURL, options: .atomic) }
        }
    }
}

// MARK: - Statistiques robustes

enum IARobust {
    static func quantile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let x = Double(sorted.count - 1) * p
        let i = Int(x)
        let f = x - Double(i)
        return i + 1 < sorted.count ? sorted[i] + (sorted[i + 1] - sorted[i]) * f : sorted[i]
    }

    static func median(_ v: [Double]) -> Double? { v.isEmpty ? nil : quantile(v.sorted(), 0.5) }

    /// Évalue une série de mesures face au réglage actuel et décide d'une proposition prudente
    static func evaluate(
        kind: String, label: String, startHour: Int, endHour: Int, current: Double,
        samples input: [IASample], minN: Int, maxPct: Double, step: Double
    ) -> IAParam {
        var samples = input.sorted { $0.date < $1.date }
        // 1. Valeurs aberrantes (méthode de Tukey) écartées
        let all = samples.map(\.value).sorted()
        var outliers = 0
        if all.count >= 4 {
            let q1 = quantile(all, 0.25), q3 = quantile(all, 0.75), iqr = q3 - q1
            for i in samples.indices where samples[i].value < q1 - 1.5 * iqr || samples[i].value > q3 + 1.5 * iqr {
                samples[i].kept = false
                outliers += 1
            }
        }
        let kept = samples.filter(\.kept)
        let v = kept.map(\.value).sorted()
        let finalSamples = samples
        func make(_ conf: String, _ sug: Double?, _ reason: String, med: Double? = nil, q1: Double? = nil, q3: Double? = nil,
                  h1: Double? = nil, h2: Double? = nil, wd: Double? = nil, we: Double? = nil) -> IAParam
        {
            IAParam(kind: kind, label: label, startHour: startHour, endHour: endHour, current: current, n: kept.count,
                    outliers: outliers, median: med, q1: q1, q3: q3, firstHalf: h1, secondHalf: h2, weekday: wd, weekend: we,
                    confidence: conf, suggested: sug, reason: reason, samples: finalSamples)
        }
        guard current > 0 else { return make("insuffisante", nil, "Réglage actuel introuvable") }
        guard kept.count >= minN else {
            return make("insuffisante", nil, "\(kept.count) mesure(s) valable(s), il en faut au moins \(minN)")
        }
        let med = quantile(v, 0.5), q1 = quantile(v, 0.25), q3 = quantile(v, 0.75)
        // 2. Stabilité dans le temps : première moitié contre seconde moitié de la période
        let half = kept.count / 2
        let h1 = median(Array(kept.prefix(half)).map(\.value))
        let h2 = median(Array(kept.suffix(kept.count - half)).map(\.value))
        // 3. Semaine contre week-end
        let cal = Calendar.current
        let wd = median(kept.filter { !cal.isDateInWeekend($0.date) }.map(\.value))
        let we = median(kept.filter { cal.isDateInWeekend($0.date) }.map(\.value))
        let spread = (q3 - q1) / med
        var stab = 1.0
        if half >= 2, let a = h1, let b = h2 { stab = abs(a - b) / med }
        let conf: String
        if kept.count >= 2 * minN, spread < 0.3, stab < 0.1 { conf = "haute" }
        else if spread < 0.5, stab < 0.2 { conf = "moyenne" }
        else { conf = "faible" }
        let gap = med - current
        let pct = Int((gap / current * 100).rounded())
        func base(_ c: String, _ s: Double?, _ r: String) -> IAParam {
            make(c, s, r, med: med, q1: q1, q3: q3, h1: h1, h2: h2, wd: wd, we: we)
        }
        if abs(gap) / current < 0.05 { return base(conf, nil, "Réglage cohérent avec les mesures (écart \(pct) %)") }
        if conf == "faible" {
            return base(conf, nil, "Écart de \(pct) % mais mesures trop dispersées ou instables pour proposer sans risque")
        }
        // 4. Proposition : écart complet si confiance haute, moitié si moyenne, plafonnée à ±maxPct, arrondie au pas
        let move = conf == "haute" ? gap : gap / 2
        var target = min(max(current + move, current * (1 - maxPct)), current * (1 + maxPct))
        target = (target / step).rounded() * step
        if abs(target - current) < step / 2 { return base(conf, nil, "Écart trop faible après arrondi") }
        let capped = abs(current + move - target) > step ? ", plafonnée à ±\(Int(maxPct * 100)) %" : ""
        return base(conf, target, "Mesuré \(abs(pct)) % \(gap > 0 ? "au-dessus" : "en dessous"), proposition \(conf == "haute" ? "complète" : "à mi-chemin")\(capped)")
    }
}

// MARK: - Moteur d'analyse

enum IAAnalysisEngine {
    private static var running = false

    /// Lancement automatique silencieux, au plus toutes les 12 h
    static func runIfStale() {
        guard IAAnalysisSettings.auto, !running else { return }
        if let l = IAAnalysisSettings.last, Date().timeIntervalSince(l.date) < 12 * 3600 { return }
        running = true
        Task.detached(priority: .background) {
            let r = await run()
            await MainActor.run {
                IAAnalysisSettings.last = r
                running = false
            }
        }
    }

    static func workouts(from: Date, to: Date) async -> [DateInterval] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        return await withCheckedContinuation { c in
            let q = HKSampleQuery(
                sampleType: .workoutType(),
                predicate: HKQuery.predicateForSamples(withStart: from, end: to),
                limit: 500, sortDescriptors: nil
            ) { _, s, _ in
                c.resume(returning: ((s as? [HKWorkout]) ?? []).map { DateInterval(start: $0.startDate, end: $0.endDate) })
            }
            InsulinAIHealth.store.execute(q)
        }
    }

    static func run(days: Int = IAAnalysisSettings.days, maxPct: Int = IAAnalysisSettings.maxPct) async -> IAAnalysisResult {
        let ds = await IAData.load(days: days)
        let sport = await workouts(from: ds.from, to: ds.to)
        let f = Double(maxPct) / 100
        let cal = Calendar.current
        var warnings: [String] = []
        var excl: [String: [String: Int]] = ["basal": [:], "cr": [:], "isf": [:]]
        func ex(_ k: String, _ r: String) { excl[k, default: [:]][r, default: 0] += 1 }
        let dt = IAFormat.dayTime

        let coverage = Double(ds.glucose.count) / Double(days * 288) * 100
        if coverage < 60 { warnings.append(String(format: "Capteur présent %.0f %% du temps seulement, résultats moins fiables.", coverage)) }
        if ds.profile.basal.isEmpty || ds.profile.cr.isEmpty || ds.profile.isf.isEmpty {
            warnings.append("Réglages Trio introuvables, analyse impossible.")
        }

        func inSport(_ a: Date, _ b: Date) -> Bool {
            sport.contains { $0.start.addingTimeInterval(-3600) < b && $0.end.addingTimeInterval(6 * 3600) > a }
        }
        func atypical(_ a: Date, _ b: Date) -> Double? {
            let s = ds.loops(from: a, to: b).compactMap(\.sens)
            guard let m = IARobust.median(s), m < 0.85 || m > 1.15 else { return nil }
            return m
        }

        // CONTEXTE de la période
        var context: [String] = []
        let stats = IAStats(ds.glucose, days: Double(days))
        context.append("Période : " + stats.text + ".")
        if let tdd = IARobust.median(ds.tdd.map(\.total).filter { $0 > 0 }) {
            let bol = IARobust.median(ds.tdd.map(\.bolus).filter { $0 > 0 }) ?? 0
            context.append(String(
                format: "Dose totale médiane %.1f U/jour (bolus et SMB %.0f %%). Repères classiques : ratio ≈ 500/dose totale = %.1f g/U, ISF ≈ 1800/dose totale = %.0f mg/dL/U.",
                tdd, bol / tdd * 100, 500 / tdd, 1800 / tdd
            ))
        }
        let sens = ds.loops.compactMap(\.sens).sorted()
        if let m = IARobust.median(sens) {
            context.append(String(format: "Autosens médian %.2f (10 %% des cas sous %.2f, 10 %% au-dessus de %.2f).", m,
                                  IARobust.quantile(sens, 0.1), IARobust.quantile(sens, 0.9)))
        }
        context.append("\(sport.count) séance(s) de sport connue(s) par Apple Santé, \(ds.siteChanges.count) changement(s) de site connu(s).")

        // BASAL : heures à jeun. Le besoin mesuré à l'heure h est attribué à l'heure h-1 (délai d'action de l'insuline)
        var basalSamples = [[IASample]](repeating: [], count: 24)
        var day = cal.startOfDay(for: ds.from)
        while day < ds.to {
            for h in 0 ..< 24 {
                guard let a = cal.date(byAdding: .hour, value: h, to: day) else { continue }
                let b = a.addingTimeInterval(3600)
                guard b < ds.to, a > ds.from else { continue }
                guard let sched = ds.profile.basal(at: a), sched > 0, let isf = ds.profile.isf(at: a) else { ex("basal", "réglages absents"); continue }
                if !ds.carbs(from: a.addingTimeInterval(-4 * 3600), to: b).isEmpty { ex("basal", "repas dans les 4 h"); continue }
                if ds.boluses(from: a.addingTimeInterval(-3 * 3600), to: b).contains(where: { !$0.smb }) { ex("basal", "bolus manuel dans les 3 h"); continue }
                let g = ds.glucose(from: a, to: b)
                guard g.count >= 9, let first = g.first, let last = g.last, last.date.timeIntervalSince(first.date) > 0.6 * 3600 else {
                    ex("basal", "capteur incomplet"); continue
                }
                if g.contains(where: { $0.value < 70 }) { ex("basal", "hypo dans l'heure"); continue }
                if inSport(a, b) { ex("basal", "sport"); continue }
                if let m = atypical(a, b) { ex("basal", String(format: "autosens atypique (%.2f)", m)); continue }
                let span = last.date.timeIntervalSince(first.date) / 3600
                let slope = (last.value - first.value) / span
                let smb = ds.boluses(from: a, to: b).filter(\.smb).reduce(0) { $0 + $1.units }
                let temp = ds.tempExcess(from: a, to: b)
                let need = sched + temp + smb + slope / isf
                guard need > 0 else { ex("basal", "besoin calculé négatif"); continue }
                let target = (h + 23) % 24
                let detail = String(
                    format: "%@ : glycémie %.0f→%.0f (%+.0f mg/dL/h), basal prog. %.2f, temporaires %+.2f, SMB %.2f, dérive %+.0f ÷ ISF %.0f = %+.2f → besoin %.2f U/h, attribué à %02dh",
                    dt.string(from: a), first.value, last.value, slope, sched, temp, smb, slope, isf, slope / isf, need, target
                )
                basalSamples[target].append(IASample(date: a, value: need, detail: detail))
            }
            day = cal.date(byAdding: .day, value: 1, to: day) ?? ds.to
        }
        let basal: [IAParam] = (0 ..< 24).map { h -> IAParam in
            let cur = IAProfile.value(ds.profile.basal, at: cal.date(bySettingHour: h, minute: 30, second: 0, of: Date())!) ?? 0
            return IARobust.evaluate(kind: "basal", label: String(format: "%02dh", h), startHour: h, endHour: (h + 1) % 24,
                                     current: cur, samples: basalSamples[h], minN: 5, maxPct: f, step: 0.05)
        }

        // RATIO par créneau : repas bien isolés, insuline réellement active sur 4 h
        let slots: [(String, Int, Int)] = [("matin", 5, 11), ("midi", 11, 16), ("soir", 16, 22), ("nuit", 22, 5)]
        func slotOf(_ d: Date) -> Int {
            let h = cal.component(.hour, from: d)
            return h >= 5 && h < 11 ? 0 : h >= 11 && h < 16 ? 1 : h >= 16 && h < 22 ? 2 : 3
        }
        var crSamples = [[IASample]](repeating: [], count: 4)
        var meals: [IAMealOutcome] = []
        for c in ds.carbs {
            let t0 = c.date, t4 = c.date.addingTimeInterval(4 * 3600)
            guard t4 < ds.to else { continue }
            let bolus = ds.boluses(from: t0.addingTimeInterval(-20 * 60), to: t0.addingTimeInterval(30 * 60)).filter { !$0.smb }
                .reduce(0) { $0 + $1.units }
            let after = ds.glucose(from: t0, to: t4)
            if let bg0 = ds.bg(at: t0), after.count >= 24 {
                meals.append(IAMealOutcome(date: t0, carbs: c.carbs, note: c.note, bg0: bg0,
                                           peak: after.map(\.value).max() ?? bg0,
                                           bg3h: ds.bg(at: t0.addingTimeInterval(3 * 3600), tolerance: 15),
                                           minAfter: after.map(\.value).min() ?? bg0, bolus: bolus))
            }
            if c.carbs < 10 { ex("cr", "moins de 10 g"); continue }
            if !ds.carbs(from: t0.addingTimeInterval(1), to: t4).isEmpty { ex("cr", "autre repas dans les 4 h"); continue }
            if bolus <= 0 { ex("cr", "pas de bolus repas"); continue }
            guard let bg0 = ds.bg(at: t0), let bg4 = ds.bg(at: t4, tolerance: 15), after.count >= 30, let isf = ds.profile.isf(at: t0) else {
                ex("cr", "capteur manquant"); continue
            }
            if after.contains(where: { $0.value < 65 }) { ex("cr", "hypo après le repas"); continue }
            if inSport(t0, t4) { ex("cr", "sport"); continue }
            if let m = atypical(t0, t4) { ex("cr", String(format: "autosens atypique (%.2f)", m)); continue }
            let smb = ds.boluses(from: t0.addingTimeInterval(30 * 60), to: t4).filter(\.smb).reduce(0) { $0 + $1.units }
            let iob0 = ds.iob(near: t0.addingTimeInterval(-10 * 60)) ?? 0
            let iob4 = ds.iob(near: t4) ?? 0
            let temp = ds.tempExcess(from: t0, to: t4)
            let insulin = bolus + smb + temp + iob0 - iob4
            let denom = (bg4 - bg0) + insulin * isf
            guard denom > 0 else { ex("cr", "insuline nette nulle"); continue }
            let est = c.carbs * isf / denom
            guard est >= 3, est <= 60 else { ex("cr", "résultat hors bornes (3-60 g/U)"); continue }
            let detail = String(
                format: "%@ %.0f g%@ : glycémie %.0f→%.0f en 4 h, insuline nette %.2f U (bolus %.2f + SMB %.2f + temporaires %+.2f + IOB %.2f→%.2f), ISF %.0f → ratio = %.0f × %.0f ÷ (%+.0f + %.2f × %.0f) = %.1f g/U",
                dt.string(from: t0), c.carbs, c.note.isEmpty ? "" : " (\(c.note))", bg0, bg4, insulin, bolus, smb, temp, iob0, iob4,
                isf, c.carbs, isf, bg4 - bg0, insulin, isf, est
            )
            crSamples[slotOf(t0)].append(IASample(date: t0, value: est, detail: detail))
        }

        // ISF par créneau : bolus de correction sans repas, glycémie de départ haute
        var isfSamples = [[IASample]](repeating: [], count: 4)
        for b in ds.boluses where !b.smb && !b.external && b.units >= 0.5 {
            let t0 = b.date, t4 = b.date.addingTimeInterval(4 * 3600)
            guard t4 < ds.to else { continue }
            if !ds.carbs(from: t0.addingTimeInterval(-3 * 3600), to: t4).isEmpty { ex("isf", "repas autour"); continue }
            guard let bg0 = ds.bg(at: t0), let bg4 = ds.bg(at: t4, tolerance: 15) else { ex("isf", "capteur manquant"); continue }
            if bg0 < 150 { ex("isf", "départ sous 150 mg/dL"); continue }
            if ds.boluses(from: t0.addingTimeInterval(60), to: t4).contains(where: { !$0.smb }) { ex("isf", "autre bolus manuel"); continue }
            if inSport(t0, t4) { ex("isf", "sport"); continue }
            if let m = atypical(t0, t4) { ex("isf", String(format: "autosens atypique (%.2f)", m)); continue }
            let smb = ds.boluses(from: t0.addingTimeInterval(60), to: t4).filter(\.smb).reduce(0) { $0 + $1.units }
            let iob0 = ds.iob(near: t0.addingTimeInterval(-10 * 60)) ?? 0
            let iob4 = ds.iob(near: t4) ?? 0
            let temp = ds.tempExcess(from: t0, to: t4)
            let insulin = b.units + smb + temp + iob0 - iob4
            guard insulin > 0.3 else { ex("isf", "insuline nette trop faible"); continue }
            let est = (bg0 - bg4) / insulin
            guard est >= 10, est <= 300 else { ex("isf", "résultat hors bornes (10-300)"); continue }
            let detail = String(
                format: "%@ : correction %.2f U, glycémie %.0f→%.0f en 4 h, insuline nette %.2f U (SMB %.2f + temporaires %+.2f + IOB %.2f→%.2f) → ISF = %.0f ÷ %.2f = %.0f mg/dL/U",
                dt.string(from: t0), b.units, bg0, bg4, insulin, smb, temp, iob0, iob4, bg0 - bg4, insulin, est
            )
            isfSamples[slotOf(t0)].append(IASample(date: t0, value: est, detail: detail))
        }

        func slotParams(_ kind: String, _ samples: [[IASample]], _ sched: [IAScheduleEntry], step: Double) -> [IAParam] {
            slots.enumerated().map { i, s -> IAParam in
                let midH = s.1 < s.2 ? (s.1 + s.2) / 2 : 2
                let cur = IAProfile.value(sched, at: cal.date(bySettingHour: midH, minute: 0, second: 0, of: Date())!) ?? 0
                return IARobust.evaluate(kind: kind, label: s.0, startHour: s.1, endHour: s.2, current: cur,
                                         samples: samples[i], minN: 4, maxPct: f, step: step)
            }
        }

        // POURCENTAGE DE BOLUS RECOMMANDÉ : comment se passent les repas bolusés, et quelle part la boucle ajoute
        var bfSamples: [IASample] = []
        var hypos = 0, highs = 0
        var shares: [Double] = [], rises: [Double] = []
        for c in ds.carbs where c.carbs >= 10 {
            let t0 = c.date, t3 = t0.addingTimeInterval(3 * 3600), t4 = t0.addingTimeInterval(4 * 3600)
            guard t4 < ds.to else { continue }
            let manual = ds.boluses(from: t0.addingTimeInterval(-20 * 60), to: t0.addingTimeInterval(30 * 60)).filter { !$0.smb }
                .reduce(0) { $0 + $1.units }
            guard manual > 0, ds.carbs(from: t0.addingTimeInterval(1), to: t3).isEmpty, !inSport(t0, t4),
                  let bg0 = ds.bg(at: t0) else { continue }
            let after = ds.glucose(from: t0, to: t4).map(\.value)
            guard after.count >= 30 else { continue }
            let smb = ds.boluses(from: t0.addingTimeInterval(30 * 60), to: t3).filter(\.smb).reduce(0) { $0 + $1.units }
            let temp = max(0, ds.tempExcess(from: t0, to: t3))
            let share = (smb + temp) / (manual + smb + temp)
            let peak = after.max() ?? bg0, low = after.min() ?? bg0
            if low < 70 { hypos += 1 }
            if peak > 180 { highs += 1 }
            shares.append(share)
            rises.append(peak - bg0)
            bfSamples.append(IASample(date: t0, value: share * 100, detail: String(
                format: "%@ %.0f g : bolus %.2f U, la boucle ajoute %.2f U (SMB %.2f + temporaires %.2f) soit %.0f %%, glycémie %.0f, pic %.0f, mini %.0f",
                dt.string(from: t0), c.carbs, manual, smb + temp, smb, temp, share * 100, bg0, peak, low
            ), kept: true))
        }
        var bolusFactor: IABolusFactorResult?
        if let cur = ds.profile.bolusFactor {
            let n = bfSamples.count
            let hr = n > 0 ? Double(hypos) / Double(n) : 0, hi = n > 0 ? Double(highs) / Double(n) : 0
            let share = IARobust.median(shares) ?? 0
            let conf = n >= 20 ? "haute" : n >= 8 ? "moyenne" : "insuffisante"
            var sug: Double?
            var reason: String
            if n < 8 {
                reason = "\(n) repas exploitable(s), il en faut au moins 8"
            } else if hr >= 0.15 {
                sug = max(0.5, cur - 0.1)
                reason = String(format: "%.0f %% des repas finissent en hypo : bolus un peu trop fort", hr * 100)
            } else if hi >= 0.4, share >= 0.25, hr < 0.05 {
                sug = min(1.0, cur + 0.1)
                reason = String(format: "%.0f %% des repas dépassent 180 et la boucle rattrape %.0f %% de l'insuline : bolus un peu trop faible", hi * 100, share * 100)
            } else {
                reason = String(format: "Équilibré : %.0f %% d'hypos, %.0f %% de pics > 180, la boucle ajoute %.0f %%", hr * 100, hi * 100, share * 100)
            }
            if let x = sug, abs(x - cur) < 0.01 { sug = nil }
            bolusFactor = IABolusFactorResult(current: cur, n: n, hypoRate: hr, highRate: hi, loopShare: share,
                                              medianRise: IARobust.median(rises) ?? 0, confidence: conf,
                                              suggested: sug, reason: reason, samples: bfSamples)
        }

        // DIA : temps pour atteindre 95 % de la baisse après une correction isolée sur 8 h
        var diaSamples: [IASample] = []
        for b in ds.boluses where !b.smb && !b.external && b.units >= 0.5 {
            let t0 = b.date, t8 = t0.addingTimeInterval(8 * 3600)
            guard t8 < ds.to, ds.carbs(from: t0.addingTimeInterval(-3 * 3600), to: t8).isEmpty, !inSport(t0, t8),
                  !ds.boluses(from: t0.addingTimeInterval(60), to: t8).contains(where: { !$0.smb }),
                  let bg0 = ds.bg(at: t0), bg0 > 150 else { continue }
            let g = ds.glucose(from: t0, to: t8)
            guard g.count >= 70 else { continue }
            // lissage sur 30 min pour ignorer le bruit du capteur
            var smooth: [(Double, Double)] = []
            for (i, x) in g.enumerated() {
                let w = g[max(0, i - 3) ... min(g.count - 1, i + 3)].map(\.value)
                smooth.append((x.date.timeIntervalSince(t0) / 3600, w.reduce(0, +) / Double(w.count)))
            }
            guard let minV = smooth.map(\.1).min(), bg0 - minV >= 40 else { continue }
            let target = bg0 - 0.95 * (bg0 - minV)
            guard let t95 = smooth.first(where: { $0.1 <= target })?.0, t95 > 1 else { continue }
            diaSamples.append(IASample(date: t0, value: t95, detail: String(
                format: "%@ : correction %.2f U, glycémie %.0f → mini %.0f, 95 %% de la baisse atteint en %.1f h",
                dt.string(from: t0), b.units, bg0, minV, t95
            )))
        }
        var diaRes: IADIAResult?
        do {
            let v = diaSamples.map(\.value)
            let n = v.count
            let med = IARobust.median(v)
            // Pour les courbes exponentielles d'oref, 95 % de l'effet est atteint vers 75 % de la DIA
            let est = med.map { min(10, max(5, ($0 / 0.75 * 2).rounded() / 2)) }
            let s = v.sorted()
            let spread = n >= 4 ? (IARobust.quantile(s, 0.75) - IARobust.quantile(s, 0.25)) / (med ?? 1) : 1
            let conf = n >= 10 && spread < 0.3 ? "haute" : n >= 6 && spread < 0.45 ? "moyenne" : n >= 6 ? "faible" : "insuffisante"
            var sug: Double?
            var reason: String
            if n < 6 { reason = "\(n) correction(s) isolée(s) sur 8 h, il en faut au moins 6" }
            else if conf == "faible" { reason = "Mesures trop dispersées pour proposer" }
            else if let e = est, let cur = ds.profile.dia, abs(e - cur) >= 1 {
                sug = cur + (e > cur ? 0.5 : -0.5) * (conf == "haute" ? 2 : 1)
                sug = min(10, max(5, sug!))
                reason = String(format: "Effet de l'insuline terminé en %.1f h (médiane), soit une DIA d'environ %.1f h", med ?? 0, e)
            } else { reason = String(format: "Cohérent : effet terminé en %.1f h (médiane)", med ?? 0) }
            diaRes = IADIAResult(current: ds.profile.dia, curve: ds.profile.curve, peak: ds.profile.peak, n: n, medianT95: med,
                                 estimated: est, confidence: conf, suggested: sug, reason: reason, samples: diaSamples)
        }

        // USURE DU SITE : besoin de la boucle jour 1, 2, 3, 4 après chaque changement
        let site = IASiteWear.compute(ds)
        if site.cycles < 3 { warnings.append("Moins de 3 changements de site connus. Note-les dans « Usure du site ».") }

        return IAAnalysisResult(
            date: Date(), days: days, maxPct: maxPct, context: context, basal: basal,
            cr: slotParams("cr", crSamples, ds.profile.cr, step: 0.5),
            isf: slotParams("isf", isfSamples, ds.profile.isf, step: 1),
            exclusions: excl, meals: Array(meals.suffix(400)),
            siteDays: site.days, siteCycles: site.cycles, warnings: warnings,
            bolusFactor: bolusFactor, dia: diaRes
        )
    }
}

enum IASiteWear {
    /// Besoin de la boucle (délivré ÷ programmé) et glycémie moyenne, jour par jour depuis chaque changement de site
    static func compute(_ ds: IADataset) -> (days: [IASiteDay], cycles: Int) {
        guard ds.siteChanges.count >= 2 else { return ([], 0) }
        var cycles = 0
        var perDay = [Int: (bg: [Double], ratio: [Double])]()
        for (i, start) in ds.siteChanges.enumerated() {
            let end = i + 1 < ds.siteChanges.count ? ds.siteChanges[i + 1] : ds.to
            guard end.timeIntervalSince(start) > 36 * 3600 else { continue }
            cycles += 1
            var d = 1
            var a = start
            while a < end, d <= 4 {
                let b = min(end, a.addingTimeInterval(86400))
                if let r = ratio(ds, a, b) {
                    let g = ds.glucose(from: a, to: b).map(\.value)
                    perDay[d, default: ([], [])].bg.append(g.reduce(0, +) / Double(g.count))
                    perDay[d, default: ([], [])].ratio.append(r)
                }
                a = b
                d += 1
            }
        }
        let days = perDay.keys.sorted().compactMap { k -> IASiteDay? in
            let v = perDay[k]!
            guard v.bg.count >= 2 else { return nil }
            return IASiteDay(day: k, meanBG: IARobust.median(v.bg) ?? 0, loopRatio: IARobust.median(v.ratio) ?? 1, samples: v.bg.count)
        }
        return (days, cycles)
    }

    /// Insuline délivrée par la boucle (basal + temporaires + SMB) ÷ basal programmé, sur une période
    static func ratio(_ ds: IADataset, _ a: Date, _ b: Date) -> Double? {
        let g = ds.glucose(from: a, to: b)
        guard Double(g.count) > b.timeIntervalSince(a) / 300 * 0.5 else { return nil }
        var sched = 0.0
        var t = a
        while t < b { sched += (ds.profile.basal(at: t) ?? 0) / 12; t = t.addingTimeInterval(300) }
        guard sched > 0 else { return nil }
        let smb = ds.boluses(from: a, to: b).filter(\.smb).reduce(0) { $0 + $1.units }
        return (sched + ds.tempExcess(from: a, to: b) + smb) / sched
    }
}

// MARK: - Textes de méthode

enum IAMethod {
    static let general = """
    L'analyse lit tes données Trio (glycémies, repas, bolus, SMB, débits temporaires, IOB, autosens) et Apple Santé (sport). \
    Elle ne retient que les situations « propres » où l'effet d'un seul réglage est isolé, et en tire une mesure par situation. \
    Chaque réglage est jugé sur la médiane de ces mesures, après avoir écarté les valeurs aberrantes (méthode de Tukey). \
    La confiance dépend du nombre de mesures, de leur dispersion (écart entre 25 % et 75 %) et de leur stabilité (première moitié de la période \
    contre la seconde). Confiance haute : proposition complète. Moyenne : à mi-chemin. Faible ou insuffisante : aucune proposition. \
    Toute proposition est plafonnée à l'écart maximum choisi et arrondie au pas de réglage. Les mêmes données donnent toujours le même résultat.
    """
    static let basal = """
    Heures retenues : pas de repas dans les 4 h, pas de bolus manuel dans les 3 h, capteur complet, pas d'hypo, pas de sport (1 h avant à 6 h après), \
    autosens normal (0,85 à 1,15). Pour chaque heure, besoin réel = basal programmé + insuline ajoutée ou retirée par la boucle (temporaires et SMB) \
    + dérive de la glycémie ÷ ISF. Si la boucle ajoute toujours de l'insuline à 3 h, c'est que le basal est trop bas vers 2 h : le besoin mesuré \
    à l'heure h est donc attribué à l'heure précédente, à cause du délai d'action de l'insuline. Il faut au moins 5 heures valables par tranche.
    """
    static let cr = """
    Repas retenus : au moins 10 g, bolus fait entre 20 min avant et 30 min après, aucun autre repas pendant 4 h, capteur complet, \
    pas d'hypo, pas de sport, autosens normal. Insuline nette = bolus + SMB + temporaires + IOB au départ − IOB restant à 4 h. \
    Ratio mesuré = glucides × ISF ÷ (variation de glycémie sur 4 h + insuline nette × ISF). Il faut au moins 4 repas par créneau. \
    Le résultat dépend de l'ISF réglé : si l'ISF est faux, le ratio l'est aussi. Corrige donc d'abord le basal, puis l'ISF, puis le ratio.
    """
    static let bolus = """
    Repas retenus : au moins 10 g avec un bolus manuel (calculateur), sans autre repas pendant 3 h, sans sport. Pour chacun : part de l'insuline \
    ajoutée ensuite par la boucle (SMB et temporaires au-dessus du basal, sur 3 h), pic de glycémie et minimum sur 4 h. \
    Si plus de 15 % des repas finissent sous 70 : pourcentage trop fort, proposition −10 points. Si plus de 40 % dépassent 180, que la boucle \
    rattrape au moins 25 % de l'insuline et qu'il y a moins de 5 % d'hypos : proposition +10 points. Sinon le réglage est jugé équilibré. \
    Il faut au moins 8 repas. Ce réglage correspond au « pourcentage de bolus recommandé » du calculateur de Trio.
    """
    static let dia = """
    Corrections retenues : bolus manuel d'au moins 0,5 U, glycémie de départ au-dessus de 150, ni repas ni autre bolus manuel pendant 8 h, \
    sans sport, au moins 40 mg/dL de baisse. La courbe est lissée sur 30 min, puis on mesure le temps pour atteindre 95 % de la baisse totale. \
    Avec les courbes d'insuline d'oref, ce moment arrive vers 75 % de la durée d'action : DIA estimée = temps médian ÷ 0,75, \
    bornée entre 5 et 10 h. Les SMB et les temporaires de la boucle brouillent cette mesure : la proposition se limite à ±0,5 à 1 h \
    et seulement avec au moins 6 corrections cohérentes. Trio impose une DIA d'au moins 5 h.
    """
    static let isf = """
    Corrections retenues : bolus manuel d'au moins 0,5 U sans repas de 3 h avant à 4 h après, glycémie de départ au-dessus de 150 mg/dL, \
    pas d'autre bolus manuel, pas de sport, autosens normal. ISF mesuré = baisse de glycémie sur 4 h ÷ insuline nette (bolus + SMB + temporaires \
    + IOB au départ − IOB restant). Il faut au moins 4 corrections par créneau. Avec les SMB, les corrections manuelles sont rares : \
    une confiance insuffisante est normale.
    """
}

// MARK: - Écrans

struct IASlotPoint: Identifiable {
    let label: String
    let sample: IASample
    var id: UUID { sample.id }
}

struct IAAnalysisView: View {
    @State private var result = IAAnalysisSettings.last
    @State private var running = false
    @State private var auto = IAAnalysisSettings.auto
    @State private var days = IAAnalysisSettings.days
    @State private var maxPct = IAAnalysisSettings.maxPct
    @State private var aiText: String?
    @State private var aiLoading = false

    var body: some View {
        Form {
            Section {
                Toggle("Analyse automatique", isOn: $auto).onChange(of: auto) { IAAnalysisSettings.auto = auto }
                Picker("Période analysée", selection: $days) {
                    ForEach([14, 30, 60, 90], id: \.self) { Text("\($0) jours").tag($0) }
                }.onChange(of: days) { IAAnalysisSettings.days = days }
                Stepper("Écart max proposé : ±\(maxPct) %", value: $maxPct, in: 5 ... 20, step: 5)
                    .onChange(of: maxPct) { IAAnalysisSettings.maxPct = maxPct }
                Button {
                    Task { await rerun() }
                } label: {
                    HStack { Text("Relancer l'analyse maintenant"); Spacer(); if running { ProgressView() } }
                }.disabled(running)
                DisclosureGroup("Comment ça marche") { Text(IAMethod.general).font(.caption) }
            } footer: {
                Text("L'analyse tourne toute seule au plus toutes les 12 h, sans notification. Elle ne modifie jamais tes réglages. Corrige dans l'ordre basal, puis ISF, puis ratio, une chose à la fois.")
            }

            if let r = result {
                Section("Période analysée") {
                    Text("Analyse du \(IAFormat.dayTime.string(from: r.date)) sur \(r.days) jours").font(.footnote)
                    ForEach(r.context, id: \.self) { Text($0).font(.caption) }
                    ForEach(r.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
                }

                Section {
                    basalChart(r.basal)
                    exclusionsView(r.exclusions["basal"] ?? [:], total: r.basal.map(\.n).reduce(0, +))
                    ForEach(r.basal) { p in paramRow(p) }
                    DisclosureGroup("Méthode") { Text(IAMethod.basal).font(.caption) }
                } header: { Text("Débit basal par heure") }

                Section {
                    slotChart(r.cr)
                    exclusionsView(r.exclusions["cr"] ?? [:], total: r.cr.map(\.n).reduce(0, +))
                    ForEach(r.cr) { p in paramRow(p) }
                    DisclosureGroup("Méthode") { Text(IAMethod.cr).font(.caption) }
                } header: { Text("Ratio glucides (g/U)") }

                Section {
                    slotChart(r.isf)
                    exclusionsView(r.exclusions["isf"] ?? [:], total: r.isf.map(\.n).reduce(0, +))
                    ForEach(r.isf) { p in paramRow(p) }
                    DisclosureGroup("Méthode") { Text(IAMethod.isf).font(.caption) }
                } header: { Text("Sensibilité (ISF, mg/dL/U)") }

                if let b = r.bolusFactor {
                    Section {
                        HStack {
                            Text("Réglé dans Trio")
                            Spacer()
                            if let sug = b.suggested {
                                Text(String(format: "%.0f %% → %.0f %%", b.current * 100, sug * 100)).bold()
                                    .foregroundStyle(sug > b.current ? .orange : .blue)
                            } else {
                                Text(String(format: "%.0f %%", b.current * 100)).foregroundStyle(.secondary)
                            }
                        }
                        HStack(spacing: 6) {
                            Text(b.confidence).font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                .background(IAConfidence.color(b.confidence).opacity(0.2), in: Capsule())
                            Text(b.reason).font(.caption2).foregroundStyle(.secondary)
                        }
                        if b.n > 0 {
                            Text(String(format: "%d repas : %.0f %% suivis d'une hypo, %.0f %% avec un pic > 180, hausse médiane +%.0f mg/dL, la boucle ajoute en médiane %.0f %% de l'insuline repas.",
                                        b.n, b.hypoRate * 100, b.highRate * 100, b.medianRise, b.loopShare * 100))
                                .font(.caption)
                            Chart(b.samples) { s in
                                PointMark(x: .value("Date", s.date), y: .value("Part boucle %", s.value))
                            }
                            .frame(height: 140)
                            Text("Chaque point : part de l'insuline du repas ajoutée par la boucle (%).").font(.caption2).foregroundStyle(.secondary)
                            DisclosureGroup("Détail des repas") {
                                ForEach(b.samples.reversed()) { s in Text(s.detail).font(.caption2) }
                            }.font(.caption)
                        }
                        DisclosureGroup("Méthode") { Text(IAMethod.bolus).font(.caption) }
                    } header: { Text("Pourcentage de bolus recommandé") }
                }

                if let d = r.dia {
                    Section {
                        HStack {
                            Text("DIA réglée")
                            Spacer()
                            if let sug = d.suggested, let cur = d.current {
                                Text(String(format: "%.1f h → %.1f h", cur, sug)).bold().foregroundStyle(.orange)
                            } else {
                                Text(d.current.map { String(format: "%.1f h", $0) } ?? "?").foregroundStyle(.secondary)
                            }
                        }
                        Text("Courbe \(d.curve ?? "?"), pic " + (d.peak.map { String(format: "%.0f min", $0) } ?? "?")).font(.caption)
                        HStack(spacing: 6) {
                            Text(d.confidence).font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                .background(IAConfidence.color(d.confidence).opacity(0.2), in: Capsule())
                            Text(d.reason).font(.caption2).foregroundStyle(.secondary)
                        }
                        if !d.samples.isEmpty {
                            Chart(d.samples) { s in
                                PointMark(x: .value("Date", s.date), y: .value("Heures", s.value))
                            }
                            .frame(height: 140)
                            Text("Chaque point : heures pour atteindre 95 % de la baisse après une correction.").font(.caption2).foregroundStyle(.secondary)
                            DisclosureGroup("Détail des corrections") {
                                ForEach(d.samples.reversed()) { s in Text(s.detail).font(.caption2) }
                            }.font(.caption)
                        }
                        DisclosureGroup("Méthode") { Text(IAMethod.dia).font(.caption) }
                    } header: { Text("Durée d'action de l'insuline (DIA)") }
                }

                Section {
                    Button {
                        Task { await explain(r) }
                    } label: {
                        HStack { Label("Explication par l'IA", systemImage: "sparkles"); Spacer(); if aiLoading { ProgressView() } }
                    }
                    .disabled(aiLoading || !CarbAISettings.isReady)
                    if let aiText { Text(aiText).font(.footnote).textSelection(.enabled) }
                } footer: {
                    Text("L'IA commente les chiffres calculés, elle ne les change pas. En cas de doute, parles-en à ton diabétologue.")
                }
            } else {
                Section { Text("Pas encore d'analyse. Appuie sur « Relancer l'analyse maintenant ».") }
            }
        }
        .navigationTitle("Analyse des réglages")
    }

    @ViewBuilder private func basalChart(_ ps: [IAParam]) -> some View {
        Chart {
            ForEach(ps) { b in
                LineMark(x: .value("Heure", b.startHour), y: .value("U/h", b.current))
                    .interpolationMethod(.stepEnd)
                    .foregroundStyle(Color.blue)
                if let q1 = b.q1, let q3 = b.q3 {
                    RuleMark(x: .value("Heure", b.startHour), yStart: .value("q1", q1), yEnd: .value("q3", q3))
                        .foregroundStyle(Color.gray.opacity(0.5))
                }
                if let m = b.median {
                    PointMark(x: .value("Heure", b.startHour), y: .value("U/h", m))
                        .foregroundStyle(Color.gray)
                        .symbolSize(20)
                }
                if let s = b.suggested {
                    PointMark(x: .value("Heure", b.startHour), y: .value("U/h", s))
                        .foregroundStyle(Color.orange)
                        .symbol(.diamond)
                }
            }
        }
        .chartXAxis { AxisMarks(values: [0, 3, 6, 9, 12, 15, 18, 21]) }
        .frame(height: 200)
        Text("Bleu : réglage actuel. Gris : besoin mesuré (point = médiane, trait = moitié centrale des mesures). Losange orange : proposition.")
            .font(.caption2).foregroundStyle(.secondary)
    }

    @ViewBuilder private func slotChart(_ ps: [IAParam]) -> some View {
        let pts = ps.flatMap { p in p.samples.map { IASlotPoint(label: p.label, sample: $0) } }
        if !pts.isEmpty {
            Chart {
                ForEach(pts) { pt in
                    PointMark(x: .value("Heure", hourOf(pt.sample.date)), y: .value("Valeur", pt.sample.value))
                        .foregroundStyle(by: .value("Créneau", pt.label))
                        .opacity(pt.sample.kept ? 1 : 0.3)
                }
                ForEach(ps) { p in
                    if p.current > 0 {
                        RuleMark(xStart: .value("Début", Double(p.startHour)),
                                 xEnd: .value("Fin", Double(p.endHour < p.startHour ? 24 : p.endHour)),
                                 y: .value("Actuel", p.current))
                            .foregroundStyle(.blue)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                    }
                }
            }
            .chartXScale(domain: 0.0 ... 24.0)
            .frame(height: 180)
            Text("Points : chaque mesure (pâle si écartée). Trait bleu : réglage actuel du créneau.").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func hourOf(_ d: Date) -> Double {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60
    }

    @ViewBuilder private func exclusionsView(_ e: [String: Int], total: Int) -> some View {
        if !e.isEmpty {
            let rows = e.sorted { $0.value > $1.value }.map { IAKeyCount(key: $0.key, count: $0.value) }
            DisclosureGroup("\(total) mesure(s) retenue(s), \(e.values.reduce(0, +)) situation(s) écartée(s)") {
                ForEach(rows) { r in
                    HStack { Text(r.key).font(.caption); Spacer(); Text("\(r.count)").font(.caption).monospacedDigit() }
                }
            }
            .font(.caption)
        }
    }

    private func paramRow(_ p: IAParam) -> some View {
        NavigationLink(destination: IAParamDetailView(p: p)) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(p.kind == "basal" ? p.label : "\(p.label.capitalized) (\(p.startHour)h-\(p.endHour)h)")
                    Spacer()
                    if let s = p.suggested {
                        Text("\(p.fmt(p.current)) → \(p.fmt(s))").bold().foregroundStyle(s > p.current ? .orange : .blue)
                    } else {
                        Text(p.fmt(p.current)).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    Text(p.confidence).font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                        .background(IAConfidence.color(p.confidence).opacity(0.2), in: Capsule())
                    Text(p.reason).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }

    private func rerun() async {
        running = true
        let r = await IAAnalysisEngine.run(days: days, maxPct: maxPct)
        IAAnalysisSettings.last = r
        result = r
        aiText = nil
        running = false
    }

    private func explain(_ r: IAAnalysisResult) async {
        aiLoading = true
        defer { aiLoading = false }
        let excl = r.exclusions.map { k, v in "\(k) : " + v.map { "\($0.key) \($0.value)" }.joined(separator: ", ") }.joined(separator: " | ")
        do {
            aiText = try await CarbAIService.chat(
                system: IAPrompts.diabetesSystem,
                messages: [(role: "user", text: """
                Voici l'analyse automatique et déterministe de mes réglages Trio. Explique en français, en 8 à 14 phrases : \
                ce que montrent les résultats, quelles propositions sont solides et pourquoi (nombre de mesures, confiance, stabilité, \
                semaine contre week-end), lesquelles ne le sont pas, les pièges possibles (ISF faux qui fausse le ratio, SMB, autosens), \
                et dans quel ordre agir. Ne propose aucune autre valeur que celles calculées.
                Méthode : \(IAMethod.general)
                \(r.summary)
                Situations écartées : \(excl)
                Alertes : \(r.warnings.joined(separator: " "))
                """)],
                maxTokens: 1400
            )
        } catch {
            aiText = error.localizedDescription
        }
    }
}

struct IAKeyCount: Identifiable {
    let key: String
    let count: Int
    var id: String { key }
}

enum IAConfidence {
    static func color(_ c: String) -> Color { c == "haute" ? .green : c == "moyenne" ? .yellow : c == "faible" ? .orange : .gray }
}

struct IAParamDetailView: View {
    let p: IAParam
    @State private var showExcluded = false

    var body: some View {
        List {
            Section("Résultat") {
                row("Réglage actuel", "\(p.fmt(p.current)) \(p.unit)")
                if let m = p.median { row("Médiane mesurée", "\(p.fmt(m)) \(p.unit)") }
                if let a = p.q1, let b = p.q3 { row("Moitié centrale (25-75 %)", "\(p.fmt(a)) à \(p.fmt(b))") }
                row("Mesures retenues", "\(p.n)")
                row("Valeurs aberrantes écartées", "\(p.outliers)")
                if let a = p.firstHalf, let b = p.secondHalf { row("1re moitié / 2de moitié", "\(p.fmt(a)) / \(p.fmt(b))") }
                if let a = p.weekday { row("En semaine", p.fmt(a)) }
                if let a = p.weekend { row("Le week-end", p.fmt(a)) }
                row("Confiance", p.confidence)
                if let s = p.suggested { row("Proposition", "\(p.fmt(s)) \(p.unit)") }
                Text(p.reason).font(.caption).foregroundStyle(.secondary)
            }
            if !p.samples.isEmpty {
                Section("Évolution des mesures") {
                    Chart {
                        ForEach(p.samples) { s in
                            PointMark(x: .value("Date", s.date), y: .value("Valeur", s.value))
                                .foregroundStyle(s.kept ? Color.accentColor : Color.gray.opacity(0.4))
                        }
                        RuleMark(y: .value("Actuel", p.current)).foregroundStyle(.blue).lineStyle(StrokeStyle(lineWidth: 2))
                        if let m = p.median { RuleMark(y: .value("Médiane", m)).foregroundStyle(.gray).lineStyle(StrokeStyle(dash: [4])) }
                        if let s = p.suggested { RuleMark(y: .value("Proposition", s)).foregroundStyle(.orange) }
                    }
                    .frame(height: 200)
                    Text("Bleu : réglage actuel. Pointillé : médiane. Orange : proposition.").font(.caption2).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Afficher aussi les mesures écartées", isOn: $showExcluded)
                    ForEach(p.samples.reversed().filter { showExcluded || $0.kept }) { s in
                        Text((s.kept ? "" : "Écartée (aberrante) · ") + s.detail)
                            .font(.caption)
                            .foregroundStyle(s.kept ? .primary : .secondary)
                    }
                } header: { Text("Détail de chaque mesure") }
            }
            Section("Méthode") {
                Text(p.kind == "basal" ? IAMethod.basal : p.kind == "cr" ? IAMethod.cr : IAMethod.isf).font(.caption)
            }
        }
        .navigationTitle(p.kind == "basal" ? "Basal \(p.label)" : p.kind == "cr" ? "Ratio \(p.label)" : "ISF \(p.label)")
    }

    private func row(_ a: String, _ b: String) -> some View {
        HStack { Text(a); Spacer(); Text(b).monospacedDigit() }
    }
}

struct IAMealMemoryView: View {
    @State private var result = IAAnalysisSettings.last

    private struct MealGroup: Identifiable {
        let name: String
        let list: [IAMealOutcome]
        var id: String { name }
    }

    private var groups: [MealGroup] {
        guard let r = result else { return [] }
        let g = Dictionary(grouping: r.meals.filter { !$0.note.trimmingCharacters(in: .whitespaces).isEmpty }) {
            $0.note.lowercased().trimmingCharacters(in: .whitespaces)
        }
        return g.filter { $0.value.count >= 2 }.sorted { $0.value.count > $1.value.count }.map { MealGroup(name: $0.key, list: $0.value) }
    }

    var body: some View {
        List {
            if let r = result {
                if !groups.isEmpty {
                    Section("Repas qui reviennent") {
                        ForEach(groups) { grp in
                            let list = grp.list
                            let rise = list.map { $0.peak - $0.bg0 }.reduce(0, +) / Double(list.count)
                            let carbs = list.map(\.carbs).reduce(0, +) / Double(list.count)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(grp.name.capitalized).bold()
                                Text(String(format: "%d fois, %.0f g en moyenne, pic +%.0f mg/dL", list.count, carbs, rise))
                                    .font(.caption)
                                    .foregroundStyle(rise > 80 ? .orange : .secondary)
                            }
                        }
                    }
                }
                Section {
                    ForEach(r.meals.reversed()) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(IAFormat.dayTime.string(from: m.date))
                                Text(m.note.isEmpty ? "Repas" : m.note).lineLimit(1)
                                Spacer()
                                Text(String(format: "%.0f g · %.1f U", m.carbs, m.bolus)).font(.caption)
                            }
                            Text(String(format: "Avant %.0f, pic %.0f, à 3 h %@, mini %.0f", m.bg0, m.peak,
                                        m.bg3h.map { String(format: "%.0f", $0) } ?? "?", m.minAfter))
                                .font(.caption)
                                .foregroundStyle(m.minAfter < 70 ? .red : m.peak - m.bg0 > 80 ? .orange : .secondary)
                        }
                    }
                } header: { Text("Tous les repas analysés") } footer: {
                    Text("Les repas saisis par photo gardent les noms des aliments en note, ce qui permet de les regrouper ici.")
                }
            } else {
                Text("Lance d'abord l'analyse des réglages.")
            }
        }
        .navigationTitle("Mémoire des repas")
    }
}
