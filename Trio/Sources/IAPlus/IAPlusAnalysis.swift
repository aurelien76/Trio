import Charts
import Foundation
import SwiftUI

// Trio IA+ : analyse des réglages (basal, ratio, ISF), mémoire des repas, usure du site
// Le calcul est fait par le code. L'IA ne sert qu'à commenter. Rien n'est jamais modifié dans Trio.

struct IABasalHour: Codable, Identifiable {
    let hour: Int
    let current: Double
    let estimated: Double?
    let suggested: Double?
    let samples: Int
    let reason: String
    var id: Int { hour }
}

struct IASlotResult: Codable, Identifiable {
    let name: String
    let startHour: Int
    let endHour: Int
    let current: Double
    let estimated: Double?
    let suggested: Double?
    let samples: Int
    let reason: String
    var id: String { name }
}

struct IAPoint: Codable, Identifiable {
    let date: Date
    let value: Double
    var id: Date { date }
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
    let loopRatio: Double // insuline délivrée / programmée, hors bolus repas
    let samples: Int
    var id: Int { day }
}

struct IAAnalysisResult: Codable {
    let date: Date
    let days: Int
    let maxPct: Int
    let basal: [IABasalHour]
    let cr: [IASlotResult]
    let isf: [IASlotResult]
    let crPoints: [IAPoint] // ratio estimé par repas (heure du jour en minutes stockée dans value via date)
    let isfPoints: [IAPoint]
    let meals: [IAMealOutcome]
    let siteDays: [IASiteDay]
    let siteCycles: Int
    let warnings: [String]

    /// Résumé compact envoyé aux autres outils IA (dose, questions)
    var summary: String {
        var t = ["Analyse des réglages du \(IAFormat.dayTime.string(from: date)) sur \(days) jours (écart max \(maxPct) %)."]
        let b = basal.filter { $0.suggested != nil }
        t.append(b.isEmpty ? "Basal : pas de changement proposé." :
            "Basal proposé : " + b.map { String(format: "%02dh %.2f→%.2f U/h", $0.hour, $0.current, $0.suggested!) }.joined(separator: ", "))
        for s in cr {
            t.append(s.suggested != nil ? String(format: "Ratio %@ : %.1f→%.1f g/U (%d repas)", s.name, s.current, s.suggested!, s.samples)
                : "Ratio \(s.name) : \(s.reason)")
        }
        for s in isf {
            t.append(s.suggested != nil ? String(format: "ISF %@ : %.0f→%.0f mg/dL/U (%d corrections)", s.name, s.current, s.suggested!, s.samples)
                : "ISF \(s.name) : \(s.reason)")
        }
        if !siteDays.isEmpty {
            t.append("Usure du site : " + siteDays.map { String(format: "J%d boucle %.0f %% moy %.0f", $0.day, $0.loopRatio * 100, $0.meanBG) }.joined(separator: ", "))
        }
        return t.joined(separator: "\n")
    }
}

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

    static var last: IAAnalysisResult? {
        get {
            guard let data = d.data(forKey: "iaplus.lastResult") else { return nil }
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .secondsSince1970
            return try? dec.decode(IAAnalysisResult.self, from: data)
        }
        set {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .secondsSince1970
            d.set(try? enc.encode(newValue), forKey: "iaplus.lastResult")
        }
    }
}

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

    static func run(days: Int = IAAnalysisSettings.days, maxPct: Int = IAAnalysisSettings.maxPct) async -> IAAnalysisResult {
        let ds = await IAData.load(days: days)
        let f = Double(maxPct) / 100
        var warnings: [String] = []
        if ds.glucose.count < days * 288 / 2 { warnings.append("Capteur peu couvert sur la période, résultats moins fiables.") }
        if ds.profile.basal.isEmpty || ds.profile.cr.isEmpty || ds.profile.isf.isEmpty {
            warnings.append("Réglages Trio introuvables, analyse impossible.")
        }

        func clamp(_ est: Double, _ cur: Double) -> Double? {
            guard cur > 0 else { return nil }
            let lim = min(max(est, cur * (1 - f)), cur * (1 + f))
            return abs(lim - cur) / cur < 0.04 ? nil : lim
        }

        let cal = Calendar.current

        // BASAL par heure, sur les périodes à jeun
        var basal: [IABasalHour] = []
        var hourNeeds = [[Double]](repeating: [], count: 24)
        var day = cal.startOfDay(for: ds.from)
        while day < ds.to {
            for h in 0 ..< 24 {
                guard let a = cal.date(byAdding: .hour, value: h, to: day) else { continue }
                let b = a.addingTimeInterval(3600)
                guard b < ds.to else { continue }
                if !ds.carbs(from: a.addingTimeInterval(-4 * 3600), to: b).isEmpty { continue }
                if ds.boluses(from: a.addingTimeInterval(-3 * 3600), to: b).contains(where: { !$0.smb }) { continue }
                let g = ds.glucose(from: a, to: b)
                guard g.count >= 9, let first = g.first, let last = g.last else { continue }
                let span = last.date.timeIntervalSince(first.date) / 3600
                guard span > 0.6, let sched = ds.profile.basal(at: a), sched > 0, let isf = ds.profile.isf(at: a) else { continue }
                let slope = (last.value - first.value) / span // mg/dL par heure
                if g.contains(where: { $0.value < 70 }) { continue }
                let smb = ds.boluses(from: a, to: b).filter(\.smb).reduce(0) { $0 + $1.units }
                let delivered = sched + ds.tempExcess(from: a, to: b) + smb
                let need = delivered + slope / isf
                if need > 0 { hourNeeds[h].append(need) }
            }
            day = cal.date(byAdding: .day, value: 1, to: day) ?? ds.to
        }
        for h in 0 ..< 24 {
            let cur = IAProfile.value(ds.profile.basal, at: cal.date(bySettingHour: h, minute: 30, second: 0, of: Date())!) ?? 0
            let v = hourNeeds[h].sorted()
            if v.count < 5 {
                basal.append(IABasalHour(hour: h, current: cur, estimated: nil, suggested: nil, samples: v.count,
                                         reason: "\(v.count) heure(s) à jeun exploitable(s), il en faut 5"))
            } else {
                let med = v[v.count / 2]
                let sug = clamp(med, cur)
                basal.append(IABasalHour(hour: h, current: cur, estimated: med, suggested: sug, samples: v.count,
                                         reason: sug == nil ? "Réglage cohérent" : "Écart constaté sur \(v.count) heures à jeun"))
            }
        }

        // RATIO par créneau, et ISF par correction
        let slots: [(String, Int, Int)] = [("matin", 5, 11), ("midi", 11, 16), ("soir", 16, 22), ("nuit", 22, 29)]
        func slotOf(_ d: Date) -> Int {
            let h = cal.component(.hour, from: d)
            return h >= 5 && h < 11 ? 0 : h >= 11 && h < 16 ? 1 : h >= 16 && h < 22 ? 2 : 3
        }
        var crEst = [[Double]](repeating: [], count: 4)
        var crPoints: [IAPoint] = []
        var meals: [IAMealOutcome] = []
        for c in ds.carbs where c.carbs >= 10 {
            let t0 = c.date, t4 = c.date.addingTimeInterval(4 * 3600)
            guard t4 < ds.to, let bg0 = ds.bg(at: t0), let isf = ds.profile.isf(at: t0) else { continue }
            let others = ds.carbs(from: t0.addingTimeInterval(1), to: t4)
            let bolus = ds.boluses(from: t0.addingTimeInterval(-20 * 60), to: t0.addingTimeInterval(30 * 60)).filter { !$0.smb }
                .reduce(0) { $0 + $1.units }
            let after = ds.glucose(from: t0, to: t0.addingTimeInterval(4 * 3600))
            if after.count >= 24 {
                meals.append(IAMealOutcome(
                    date: t0, carbs: c.carbs, note: c.note, bg0: bg0,
                    peak: after.map(\.value).max() ?? bg0,
                    bg3h: ds.bg(at: t0.addingTimeInterval(3 * 3600), tolerance: 15),
                    minAfter: after.map(\.value).min() ?? bg0, bolus: bolus
                ))
            }
            guard others.isEmpty, bolus > 0, let bg4 = ds.bg(at: t4, tolerance: 15) else { continue }
            if after.contains(where: { $0.value < 60 }) { continue }
            let smb = ds.boluses(from: t0.addingTimeInterval(30 * 60), to: t4).filter(\.smb).reduce(0) { $0 + $1.units }
            let iob0 = ds.iob(near: t0.addingTimeInterval(-10 * 60)) ?? 0
            let iob4 = ds.iob(near: t4) ?? 0
            let insulin = bolus + smb + ds.tempExcess(from: t0, to: t4) + iob0 - iob4
            let denom = (bg4 - bg0) + insulin * isf
            guard denom > 0 else { continue }
            let est = c.carbs * isf / denom
            guard est >= 3, est <= 60 else { continue }
            crEst[slotOf(t0)].append(est)
            crPoints.append(IAPoint(date: t0, value: est))
        }
        var isfEst = [[Double]](repeating: [], count: 4)
        var isfPoints: [IAPoint] = []
        for b in ds.boluses where !b.smb && !b.external && b.units >= 0.5 {
            let t0 = b.date, t4 = b.date.addingTimeInterval(4 * 3600)
            guard t4 < ds.to, ds.carbs(from: t0.addingTimeInterval(-3 * 3600), to: t4).isEmpty,
                  let bg0 = ds.bg(at: t0), bg0 > 150, let bg4 = ds.bg(at: t4, tolerance: 15) else { continue }
            if ds.boluses(from: t0.addingTimeInterval(60), to: t4).contains(where: { !$0.smb }) { continue }
            let smb = ds.boluses(from: t0.addingTimeInterval(60), to: t4).filter(\.smb).reduce(0) { $0 + $1.units }
            let iob0 = ds.iob(near: t0.addingTimeInterval(-10 * 60)) ?? 0
            let iob4 = ds.iob(near: t4) ?? 0
            let insulin = b.units + smb + ds.tempExcess(from: t0, to: t4) + iob0 - iob4
            guard insulin > 0.3 else { continue }
            let est = (bg0 - bg4) / insulin
            guard est >= 10, est <= 300 else { continue }
            isfEst[slotOf(t0)].append(est)
            isfPoints.append(IAPoint(date: t0, value: est))
        }

        func slotResults(_ est: [[Double]], schedule: [IAScheduleEntry], minN: Int, what: String) -> [IASlotResult] {
            slots.enumerated().map { i, s -> IASlotResult in
                let mid = cal.date(bySettingHour: (s.1 + s.2) / 2 % 24, minute: 0, second: 0, of: Date())!
                let cur = IAProfile.value(schedule, at: mid) ?? 0
                let v = est[i].sorted()
                guard v.count >= minN else {
                    return IASlotResult(name: s.0, startHour: s.1, endHour: s.2 % 24, current: cur, estimated: nil, suggested: nil,
                                        samples: v.count, reason: "\(v.count) \(what) exploitable(s), il en faut \(minN)")
                }
                let med = v[v.count / 2]
                let sug = clamp(med, cur)
                return IASlotResult(name: s.0, startHour: s.1, endHour: s.2 % 24, current: cur, estimated: med, suggested: sug,
                                    samples: v.count, reason: sug == nil ? "Réglage cohérent" : "Écart constaté sur \(v.count) \(what)")
            }
        }

        // USURE DU SITE : jour 1, 2, 3, 4 après chaque changement
        var siteDays: [IASiteDay] = []
        var cycles = 0
        if ds.siteChanges.count >= 2 {
            var perDay = [Int: (bg: [Double], ratio: [Double])]()
            for (i, start) in ds.siteChanges.enumerated() {
                let end = i + 1 < ds.siteChanges.count ? ds.siteChanges[i + 1] : ds.to
                guard end.timeIntervalSince(start) > 36 * 3600 else { continue }
                cycles += 1
                var d = 1
                var a = start
                while a < end, d <= 4 {
                    let b = min(end, a.addingTimeInterval(86400))
                    let g = ds.glucose(from: a, to: b).map(\.value)
                    var sched = 0.0
                    var t = a
                    while t < b { sched += (ds.profile.basal(at: t) ?? 0) / 12; t = t.addingTimeInterval(300) }
                    let smb = ds.boluses(from: a, to: b).filter(\.smb).reduce(0) { $0 + $1.units }
                    let deliv = sched + ds.tempExcess(from: a, to: b) + smb
                    if g.count > 144, sched > 0 {
                        perDay[d, default: ([], [])].bg.append(g.reduce(0, +) / Double(g.count))
                        perDay[d, default: ([], [])].ratio.append(deliv / sched)
                    }
                    a = b
                    d += 1
                }
            }
            siteDays = perDay.keys.sorted().compactMap { k -> IASiteDay? in
                let v = perDay[k]!
                guard v.bg.count >= 2 else { return nil }
                return IASiteDay(day: k, meanBG: v.bg.reduce(0, +) / Double(v.bg.count),
                                 loopRatio: v.ratio.reduce(0, +) / Double(v.ratio.count), samples: v.bg.count)
            }
        }
        if cycles < 3 { warnings.append("Moins de 3 changements de site connus. Note-les avec le bouton « J'ai changé mon site ».") }

        return IAAnalysisResult(
            date: Date(), days: days, maxPct: maxPct, basal: basal,
            cr: slotResults(crEst, schedule: ds.profile.cr, minN: 4, what: "repas"),
            isf: slotResults(isfEst, schedule: ds.profile.isf, minN: 4, what: "corrections"),
            crPoints: crPoints, isfPoints: isfPoints, meals: meals.suffix(300).map { $0 },
            siteDays: siteDays, siteCycles: cycles, warnings: warnings
        )
    }
}

// MARK: - Écrans

struct IAAnalysisView: View {
    @State private var result = IAAnalysisSettings.last
    @State private var running = false
    @State private var auto = IAAnalysisSettings.auto
    @State private var days = IAAnalysisSettings.days
    @State private var maxPct = IAAnalysisSettings.maxPct
    @State private var aiText: String?
    @State private var aiLoading = false
    @State private var units: GlucoseUnits = .mgdL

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
            } footer: {
                Text("L'analyse tourne toute seule au plus toutes les 12 h, sans notification. Elle ne modifie jamais tes réglages, elle propose seulement.")
            }

            if let r = result {
                Section {
                    Text("Dernière analyse \(IAFormat.dayTime.string(from: r.date)) sur \(r.days) jours").font(.footnote)
                    ForEach(r.warnings, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) }
                }

                Section("Débit basal par heure") {
                    Chart {
                        ForEach(r.basal) { b in
                            BarMark(x: .value("Heure", b.hour), y: .value("U/h", b.current))
                                .foregroundStyle(Color.gray.opacity(0.4))
                            if let s = b.suggested {
                                PointMark(x: .value("Heure", b.hour), y: .value("U/h", s))
                                    .foregroundStyle(s > b.current ? Color.orange : Color.blue)
                            }
                        }
                    }
                    .chartXAxis { AxisMarks(values: [0, 3, 6, 9, 12, 15, 18, 21]) }
                    .frame(height: 180)
                    Text("Gris : réglage actuel. Point : proposition (orange plus, bleu moins).").font(.caption).foregroundStyle(.secondary)
                    let changes = r.basal.filter { $0.suggested != nil }
                    if changes.isEmpty {
                        Text("Aucun changement proposé.").font(.footnote)
                    }
                    ForEach(changes) { b in
                        HStack {
                            Text(String(format: "%02dh", b.hour)).monospacedDigit()
                            Spacer()
                            Text(String(format: "%.2f → %.2f U/h", b.current, b.suggested!)).bold()
                            Text("(\(b.samples) h)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    DisclosureGroup("Détail par heure") {
                        ForEach(r.basal) { b in
                            VStack(alignment: .leading) {
                                Text(String(format: "%02dh  actuel %.2f", b.hour, b.current) + (b.estimated.map { String(format: ", besoin mesuré %.2f", $0) } ?? ""))
                                    .font(.caption)
                                Text(b.reason).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Ratio glucides (g/U)") {
                    if !r.crPoints.isEmpty {
                        Chart(r.crPoints) { p in
                            PointMark(x: .value("Heure", minuteOfDay(p.date) / 60), y: .value("g/U", p.value))
                        }
                        .chartXScale(domain: 0.0 ... 24.0)
                        .frame(height: 160)
                        Text("Chaque point est le ratio mesuré sur un repas bien saisi.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(r.cr) { s in slotRow(s, unit: "g/U", fmt: "%.1f") }
                }

                Section("Sensibilité (ISF)") {
                    if !r.isfPoints.isEmpty {
                        Chart(r.isfPoints) { p in
                            PointMark(x: .value("Heure", minuteOfDay(p.date) / 60), y: .value("mg/dL/U", p.value))
                        }
                        .chartXScale(domain: 0.0 ... 24.0)
                        .frame(height: 160)
                    }
                    ForEach(r.isf) { s in slotRow(s, unit: "mg/dL/U", fmt: "%.0f") }
                }

                Section {
                    Button {
                        Task { await explain(r) }
                    } label: {
                        HStack { Label("Explication par l'IA", systemImage: "sparkles"); Spacer(); if aiLoading { ProgressView() } }
                    }
                    .disabled(aiLoading || !CarbAISettings.isReady)
                    if let aiText { Text(aiText).font(.footnote) }
                } footer: {
                    Text("Avant de changer un réglage, change une seule chose à la fois et observe quelques jours. En cas de doute, demande à ton diabétologue.")
                }
            } else {
                Section { Text("Pas encore d'analyse. Appuie sur « Relancer l'analyse maintenant ».") }
            }
        }
        .navigationTitle("Analyse des réglages")
    }

    private func minuteOfDay(_ d: Date) -> Double {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return Double((c.hour ?? 0) * 60 + (c.minute ?? 0))
    }

    @ViewBuilder private func slotRow(_ s: IASlotResult, unit: String, fmt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("\(s.name.capitalized) (\(s.startHour)h-\(s.endHour)h)")
                Spacer()
                if let sug = s.suggested {
                    Text(String(format: "\(fmt) → \(fmt) \(unit)", s.current, sug)).bold()
                } else {
                    Text(String(format: "\(fmt) \(unit)", s.current)).foregroundStyle(.secondary)
                }
            }
            Text(s.reason + (s.estimated.map { String(format: ", mesuré \(fmt)", $0) } ?? "")).font(.caption).foregroundStyle(.secondary)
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
        do {
            aiText = try await CarbAIService.chat(
                system: IAPrompts.diabetesSystem,
                messages: [(role: "user", text: """
                Voici le résultat de l'analyse automatique de mes réglages Trio. Explique en français simple, en 6 à 10 phrases, \
                ce que montrent ces résultats, quelles propositions sont les plus solides, et par laquelle commencer. \
                Ne propose pas d'autres valeurs que celles calculées.
                \(r.summary)
                Alertes : \(r.warnings.joined(separator: " "))
                """)],
                maxTokens: 900
            )
        } catch {
            aiText = error.localizedDescription
        }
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
                            let name = grp.name
                            let list = grp.list
                            let rise = list.map { $0.peak - $0.bg0 }.reduce(0, +) / Double(list.count)
                            let carbs = list.map(\.carbs).reduce(0, +) / Double(list.count)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name.capitalized).bold()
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

struct IASiteView: View {
    @State private var markers = IASiteMarkers.dates
    @State private var result = IAAnalysisSettings.last
    @State private var pick = Date()

    var body: some View {
        Form {
            Section {
                Button {
                    IASiteMarkers.add()
                    markers = IASiteMarkers.dates
                } label: { Label("J'ai changé mon site maintenant", systemImage: "bandage") }
                DatePicker("Ou à cette date", selection: $pick, in: ...Date())
                Button("Ajouter cette date") {
                    IASiteMarkers.add(pick)
                    markers = IASiteMarkers.dates
                }
            } footer: {
                Text("Trio repère aussi les amorçages de la pompe. Les dates notées ici complètent quand le changement n'est pas détecté.")
            }

            if let r = result, !r.siteDays.isEmpty {
                Section("Effet de l'âge du site") {
                    Chart(r.siteDays) { d in
                        BarMark(x: .value("Jour", "J\(d.day)"), y: .value("Besoin", d.loopRatio * 100))
                            .foregroundStyle(d.loopRatio > 1.15 ? Color.orange : Color.blue)
                    }
                    .frame(height: 160)
                    ForEach(r.siteDays) { d in
                        Text(String(format: "Jour %d : la boucle délivre %.0f %% du basal, glycémie moyenne %.0f mg/dL (%d sites)",
                                    d.day, d.loopRatio * 100, d.meanBG, d.samples))
                            .font(.caption)
                    }
                    Text("Si le besoin grimpe nettement les derniers jours, le site s'use et absorbe moins bien.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Section { Text("Pas assez de changements de site connus pour l'instant (il en faut au moins 3).").font(.footnote) }
            }

            if !markers.isEmpty {
                Section("Changements notés à la main") {
                    ForEach(markers.reversed(), id: \.self) { d in Text(IAFormat.dayTime.string(from: d)) }
                        .onDelete { idx in
                            let rev = Array(markers.reversed())
                            for i in idx { IASiteMarkers.remove(rev[i]) }
                            markers = IASiteMarkers.dates
                        }
                }
            }
        }
        .navigationTitle("Usure du site")
    }
}
