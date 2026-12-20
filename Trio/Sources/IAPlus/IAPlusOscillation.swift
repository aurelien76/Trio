import Charts
import Foundation
import SwiftUI

// Trio IA+ : analyse du « pompage » (oscillations de la glycémie en yo-yo) et leviers pour le calmer

struct IAOscEpisode: Identifiable {
    let id = UUID()
    let start: Date
    let end: Date
    let swings: Int
    let amplitude: Double // médiane des écarts pic/creux (mg/dL)
    let periodMin: Double // médiane du temps entre deux pics
    let siteDay: Int? // jour du site (1 = premier jour)
    let meal: Bool
    let smbTotal: Double
    let smbCount: Int
    let maxSMB: Double
    let zeroTempShare: Double // part du temps à débit 0 posé par la boucle
    let loopRatio: Double? // insuline délivrée ÷ basal programmé
    let lows: Int
    let highs: Int
    let autosens: Double?
    let glucose: [IAGlucose]
    let smbs: [IABolus]

    var detail: String {
        var t = String(format: "%@, %.1f h : %d oscillations de %.0f mg/dL en médiane, période %.0f min",
                       IAFormat.dayTime.string(from: start), end.timeIntervalSince(start) / 3600, swings, amplitude, periodMin)
        if let d = siteDay { t += ", site jour \(d)" }
        t += String(format: ", %d SMB (%.2f U, max %.2f U), débit à 0 %.0f %% du temps", smbCount, smbTotal, maxSMB, zeroTempShare * 100)
        if let r = loopRatio { t += String(format: ", boucle %.0f %% du basal", r * 100) }
        if meal { t += ", après un repas" }
        if lows > 0 { t += ", \(lows) passage(s) sous 70" }
        return t
    }
}

struct IAOscSiteDay: Identifiable {
    let day: Int
    let episodes: Int
    let hours: Double
    var id: Int { day }
    var perDay: Double { hours > 0 ? Double(episodes) / hours * 24 : 0 }
}

struct IAOscReport {
    let days: Int
    let episodes: [IAOscEpisode]
    let bySiteDay: [IAOscSiteDay]
    let byHour: [Int]
    let diagnosis: [String]
    let levers: [String]
    let current: String
    let prefs: String
}

enum IAOscillation {
    /// Extrêmes successifs (méthode en zigzag) avec un écart minimal entre un pic et un creux
    static func extrema(_ g: [IAGlucose], threshold: Double) -> [IAGlucose] {
        guard g.count > 6 else { return [] }
        // lissage sur 15 min
        let s: [IAGlucose] = g.indices.map { i in
            let w = g[max(0, i - 1) ... min(g.count - 1, i + 1)].map(\.value)
            return IAGlucose(date: g[i].date, value: w.reduce(0, +) / Double(w.count))
        }
        var out: [IAGlucose] = []
        var cand = s[0]
        var dir = 0 // 1 montée, -1 descente
        for x in s.dropFirst() {
            if x.date.timeIntervalSince(cand.date) > 3 * 3600, dir == 0 { cand = x; continue }
            if dir >= 0 {
                if x.value > cand.value { cand = x; dir = 1 }
                else if cand.value - x.value >= threshold { out.append(cand); cand = x; dir = -1 }
            } else {
                if x.value < cand.value { cand = x }
                else if x.value - cand.value >= threshold { out.append(cand); cand = x; dir = 1 }
            }
        }
        return out
    }

    static func episodes(_ ds: IADataset, from: Date, to: Date) -> [IAOscEpisode] {
        let g = ds.glucose(from: from, to: to)
        let ex = extrema(g, threshold: 30)
        var groups: [[IAGlucose]] = []
        var cur: [IAGlucose] = []
        for e in ex {
            if let l = cur.last, e.date.timeIntervalSince(l.date) > 2.5 * 3600 {
                if cur.count >= 4 { groups.append(cur) }
                cur = []
            }
            cur.append(e)
        }
        if cur.count >= 4 { groups.append(cur) }

        return groups.map { grp -> IAOscEpisode in
            let a = grp.first!.date, b = grp.last!.date
            var swings: [Double] = []
            for i in 1 ..< grp.count { swings.append(abs(grp[i].value - grp[i - 1].value)) }
            let peaks = grp.enumerated().filter { i, x in
                (i == 0 || x.value > grp[i - 1].value) && (i == grp.count - 1 || x.value > grp[i + 1].value)
            }.map(\.element.date)
            var periods: [Double] = []
            for i in 1 ..< max(1, peaks.count) where peaks.count > 1 { periods.append(peaks[i].timeIntervalSince(peaks[i - 1]) / 60) }
            let site = ds.siteChanges.last(where: { $0 <= a })
            let siteDay = site.map { Int(a.timeIntervalSince($0) / 86400) + 1 }
            let smbs = ds.boluses(from: a.addingTimeInterval(-30 * 60), to: b).filter(\.smb)
            let loops = ds.loops(from: a, to: b).filter(\.enacted)
            let zero = loops.isEmpty ? 0 : Double(loops.filter { ($0.rate ?? 1) <= 0.05 }.count) / Double(loops.count)
            let gg = ds.glucose(from: a, to: b)
            return IAOscEpisode(
                start: a, end: b, swings: grp.count - 1,
                amplitude: IARobust.median(swings) ?? 0, periodMin: IARobust.median(periods) ?? 0,
                siteDay: siteDay,
                meal: !ds.carbs(from: a.addingTimeInterval(-2 * 3600), to: b).isEmpty,
                smbTotal: smbs.reduce(0) { $0 + $1.units }, smbCount: smbs.count, maxSMB: smbs.map(\.units).max() ?? 0,
                zeroTempShare: zero, loopRatio: IASiteWear.ratio(ds, a, b),
                lows: gg.filter { $0.value < 70 }.count / 3, highs: gg.filter { $0.value > 180 }.count / 3,
                autosens: IARobust.median(ds.loops(from: a, to: b).compactMap(\.sens)),
                glucose: ds.glucose(from: a.addingTimeInterval(-3600), to: b.addingTimeInterval(3600)),
                smbs: smbs
            )
        }
    }

    static func run(days: Int) async -> IAOscReport {
        let ds = await IAData.load(days: days)
        let fs = BaseFileStorage()
        let pr = await fs.retrieveAsync(OpenAPS.Settings.preferences, as: Preferences.self)
        let eps = episodes(ds, from: ds.from, to: ds.to)
        let cal = Calendar.current

        // Taux par jour de site, ramené au temps réellement passé sur chaque jour de site
        var hoursPerDay = [Int: Double]()
        var t = ds.from
        while t < ds.to {
            if let s = ds.siteChanges.last(where: { $0 <= t }) {
                let d = min(6, Int(t.timeIntervalSince(s) / 86400) + 1)
                hoursPerDay[d, default: 0] += 1
            }
            t = t.addingTimeInterval(3600)
        }
        let bySite = hoursPerDay.keys.sorted().map { d in
            IAOscSiteDay(day: d, episodes: eps.filter { min(6, $0.siteDay ?? 0) == d }.count, hours: hoursPerDay[d] ?? 0)
        }
        var byHour = [Int](repeating: 0, count: 24)
        for e in eps { byHour[cal.component(.hour, from: e.start)] += 1 }

        // Diagnostic déterministe
        var diag: [String] = []
        let n = eps.count
        diag.append("\(n) épisode(s) de pompage sur \(days) jours (au moins 3 oscillations de 30 mg/dL ou plus, espacées de moins de 2 h 30).")
        let early = bySite.filter { $0.day <= 2 }, late = bySite.filter { $0.day >= 3 }
        let rEarly = early.reduce(0) { $0 + $1.hours } > 0 ? Double(early.reduce(0) { $0 + $1.episodes }) / early.reduce(0) { $0 + $1.hours } * 24 : 0
        let rLate = late.reduce(0) { $0 + $1.hours } > 0 ? Double(late.reduce(0) { $0 + $1.episodes }) / late.reduce(0) { $0 + $1.hours } * 24 : 0
        let wear = n >= 3 && rLate >= max(0.2, 2 * rEarly)
        if !bySite.isEmpty {
            diag.append(String(format: "Fréquence : %.2f épisode par jour les 2 premiers jours du site, %.2f à partir du 3e jour.", rEarly, rLate))
        }
        if wear { diag.append("Le pompage est nettement lié à l'usure du site : l'insuline passe moins bien et de façon irrégulière, la boucle empile des SMB qui agissent en retard, puis coupe le basal, et ça repart.") }
        let mealShare = n > 0 ? Double(eps.filter(\.meal).count) / Double(n) : 0
        if n > 0 { diag.append(String(format: "%.0f %% des épisodes commencent dans les 2 h après un repas.", mealShare * 100)) }
        let zero = IARobust.median(eps.map(\.zeroTempShare)) ?? 0
        let smbPer = IARobust.median(eps.map(\.smbTotal)) ?? 0
        if n > 0 {
            diag.append(String(format: "Pendant un épisode, la boucle met le débit à 0 en médiane %.0f %% du temps et envoie %.2f U de SMB : c'est le signe d'une alternance « trop d'insuline puis rien ».", zero * 100, smbPer))
        }
        let night = eps.filter { cal.component(.hour, from: $0.start) < 6 && $0.smbCount == 0 }.count
        if night >= 2 { diag.append("\(night) épisode(s) de nuit sans SMB : penser aussi à un capteur comprimé (on dort dessus) plutôt qu'à la boucle.") }

        // Leviers, du plus simple au plus fort, avec les réglages actuels
        var lev: [String] = []
        var prefs = "Réglages lus : "
        if let p = pr {
            let smbMin = NSDecimalNumber(decimal: p.maxSMBBasalMinutes).intValue
            let uamMin = NSDecimalNumber(decimal: p.maxUAMSMBBasalMinutes).intValue
            let ratio = NSDecimalNumber(decimal: p.smbDeliveryRatio).doubleValue
            let interval = NSDecimalNumber(decimal: p.smbInterval).intValue
            prefs += "SMB max \(smbMin) min de basal, UAM max \(uamMin) min, ratio de livraison SMB \(Int(ratio * 100)) %, intervalle SMB \(interval) min, UAM \(p.enableUAM ? "activé" : "désactivé")."
            if wear { lev.append("1. Changer le site dès que possible : c'est la vraie cause, tout le reste n'est qu'un pansement.") }
            lev.append("\(lev.count + 1). En attendant, une cible temporaire plus haute (par exemple 130 mg/dL pendant quelques heures) : la boucle envoie des SMB plus petits et coupe moins brutalement.")
            lev.append("\(lev.count + 1). Un ajustement (override) dans Trio, à 100 %, avec SMB limités à \(max(10, smbMin / 2)) min et UAM à \(max(10, uamMin / 2)) min au lieu de \(smbMin) et \(uamMin) : on garde la boucle mais on casse l'empilement. Si ça pompe encore, l'option « Désactiver les SMB » de l'ajustement.")
            if ratio > 0.3 { lev.append("\(lev.count + 1). Si le phénomène revient même avec un site neuf : baisser le ratio de livraison SMB de \(Int(ratio * 100)) % à \(Int(max(0.3, ratio - 0.1) * 100)) %, et passer l'intervalle SMB de \(interval) à 5 min (réglages permanents, à changer un seul à la fois).") }
            if mealShare >= 0.6 { lev.append("\(lev.count + 1). Comme le pompage suit surtout les repas, vérifier aussi le ratio et le pourcentage de bolus dans « Analyse des réglages » : un bolus trop fort suivi de SMB donne le même yo-yo.") }
        } else {
            prefs += "introuvables."
        }

        // En ce moment
        let now = Date()
        let live = episodes(ds, from: now.addingTimeInterval(-6 * 3600), to: now)
        var current = live.isEmpty ? "Pas de pompage détecté sur les 6 dernières heures." :
            "Pompage en cours : \(live.last!.swings) oscillations de \(Int(live.last!.amplitude)) mg/dL depuis \(IAFormat.dayTime.string(from: live.last!.start))."
        if let s = ds.siteChanges.last { current += " Site posé il y a \(Int(now.timeIntervalSince(s) / 3600)) h." }

        return IAOscReport(days: days, episodes: eps, bySiteDay: bySite, byHour: byHour, diagnosis: diag, levers: lev,
                           current: current, prefs: prefs)
    }
}

struct IAOscillationView: View {
    @State private var days = 90
    @State private var report: IAOscReport?
    @State private var loading = false
    @State private var aiText: String?
    @State private var aiLoading = false

    var body: some View {
        List {
            Section {
                Picker("Période", selection: $days) {
                    ForEach([14, 30, 60, 90], id: \.self) { Text("\($0) jours").tag($0) }
                }
                .onChange(of: days) { Task { await load() } }
                if loading { HStack { ProgressView(); Text("Analyse en cours…").font(.caption) } }
            } footer: {
                Text("Le « pompage » est un yo-yo de la glycémie : la boucle envoie des SMB, la glycémie chute, le basal est coupé, elle remonte, et ainsi de suite.")
            }

            if let r = report {
                Section("En ce moment") { Text(r.current).font(.callout) }

                Section("Ce que montrent tes données") {
                    ForEach(r.diagnosis, id: \.self) { Text($0).font(.caption) }
                }

                if !r.levers.isEmpty {
                    Section {
                        ForEach(r.levers, id: \.self) { Text($0).font(.caption) }
                        Text(r.prefs).font(.caption2).foregroundStyle(.secondary)
                    } header: { Text("Sur quoi jouer") } footer: {
                        Text("Les leviers temporaires (cible, ajustement) se retirent dès le site changé. Ne change qu'un réglage permanent à la fois.")
                    }
                }

                if !r.bySiteDay.isEmpty {
                    Section("Pompage selon l'âge du site") {
                        Chart(r.bySiteDay) { d in
                            BarMark(x: .value("Jour", d.day >= 6 ? "J6+" : "J\(d.day)"), y: .value("Épisodes par jour", d.perDay))
                                .foregroundStyle(d.day >= 3 ? Color.orange : Color.blue)
                        }
                        .frame(height: 160)
                        Text("Nombre d'épisodes par jour passé sur chaque jour du site.").font(.caption2).foregroundStyle(.secondary)
                    }
                }

                Section("Heures où ça pompe") {
                    Chart {
                        ForEach(0 ..< 24, id: \.self) { h in
                            BarMark(x: .value("Heure", h), y: .value("Épisodes", r.byHour[h]))
                        }
                    }
                    .frame(height: 130)
                }

                Section {
                    Button {
                        Task { await explain(r) }
                    } label: { HStack { Label("Explication par l'IA", systemImage: "sparkles"); Spacer(); if aiLoading { ProgressView() } } }
                        .disabled(aiLoading || !CarbAISettings.isReady)
                    if let aiText { Text(aiText).font(.footnote).textSelection(.enabled) }
                }

                Section("Épisodes (\(r.episodes.count))") {
                    ForEach(r.episodes.reversed()) { e in
                        NavigationLink(destination: IAOscEpisodeView(e: e)) { Text(e.detail).font(.caption) }
                    }
                }
            }
        }
        .navigationTitle("Pompage")
        .task { if report == nil { await load() } }
    }

    private func load() async {
        loading = true
        report = await IAOscillation.run(days: days)
        loading = false
    }

    private func explain(_ r: IAOscReport) async {
        aiLoading = true
        defer { aiLoading = false }
        let sample = r.episodes.suffix(15).map(\.detail).joined(separator: "\n")
        do {
            aiText = try await CarbAIService.chat(
                system: IAPrompts.diabetesSystem,
                messages: [(role: "user", text: """
                Ma glycémie « pompe » (oscillations en yo-yo), souvent quand mon site de perfusion est usé. Voici l'analyse de mes \(r.days) derniers jours. \
                Explique en 8 à 12 phrases pourquoi ça arrive chez moi d'après ces données, et sur quoi jouer temporairement le temps de changer le site, \
                en t'appuyant sur mes réglages actuels. Pas d'autres valeurs que des petits pas prudents.
                \(r.diagnosis.joined(separator: "\n"))
                \(r.prefs)
                Leviers calculés : \(r.levers.joined(separator: " "))
                Derniers épisodes :
                \(sample)
                """)],
                maxTokens: 1200
            )
        } catch {
            aiText = error.localizedDescription
        }
    }
}

struct IAOscEpisodeView: View {
    let e: IAOscEpisode

    var body: some View {
        List {
            Section {
                Chart {
                    RectangleMark(xStart: .value("Début", e.start), xEnd: .value("Fin", e.end),
                                  yStart: .value("Bas", 40.0), yEnd: .value("Haut", 300.0))
                        .foregroundStyle(Color.orange.opacity(0.08))
                    ForEach(e.glucose, id: \.date) { g in
                        LineMark(x: .value("Heure", g.date), y: .value("mg/dL", g.value))
                    }
                    ForEach(e.smbs, id: \.date) { b in
                        PointMark(x: .value("Heure", b.date), y: .value("mg/dL", 60.0))
                            .symbolSize(b.units * 400 + 20)
                            .foregroundStyle(.blue)
                    }
                    RuleMark(y: .value("Bas", 70)).foregroundStyle(.red.opacity(0.4))
                    RuleMark(y: .value("Haut", 180)).foregroundStyle(.orange.opacity(0.4))
                }
                .frame(height: 240)
                Text("Courbe de glycémie. Points bleus en bas : SMB (taille selon la dose). Zone orange : l'épisode.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Section("Détail") { Text(e.detail).font(.caption) }
        }
        .navigationTitle("Épisode")
    }
}
