import Charts
import CoreData
import Foundation
import SwiftUI
import UserNotifications

// Trio IA+ : usure du site, alerte unique par site, et démarrage des tâches de fond

enum IASiteAlertSettings {
    private static let d = UserDefaults.standard
    static var enabled: Bool {
        get { d.bool(forKey: "iaplus.siteAlert") }
        set { d.set(newValue, forKey: "iaplus.siteAlert") }
    }

    /// Hausse du besoin de la boucle, par rapport au 1er jour du site, qui déclenche l'alerte (en %)
    static var thresholdPct: Int {
        get { let v = d.integer(forKey: "iaplus.siteAlertPct"); return v == 0 ? 25 : v }
        set { d.set(newValue, forKey: "iaplus.siteAlertPct") }
    }

    static var alertedSite: Date? {
        get { (d.object(forKey: "iaplus.siteAlerted") as? Double).map { Date(timeIntervalSince1970: $0) } }
        set { d.set(newValue?.timeIntervalSince1970, forKey: "iaplus.siteAlerted") }
    }

    static var lastAlertText: String? {
        get { d.string(forKey: "iaplus.siteAlertText") }
        set { d.set(newValue, forKey: "iaplus.siteAlertText") }
    }

    static var lastCheckText: String? {
        get { d.string(forKey: "iaplus.siteCheckText") }
        set { d.set(newValue, forKey: "iaplus.siteCheckText") }
    }
}

enum IASiteWatch {
    private static var lastRun = Date.distantPast

    /// Vérifie l'état du site en cours et envoie au plus une alerte par site
    static func check(force: Bool = false) async -> String {
        guard IASiteAlertSettings.enabled || force else { return "Alerte désactivée." }
        if !force, Date().timeIntervalSince(lastRun) < 20 * 60 { return IASiteAlertSettings.lastCheckText ?? "" }
        lastRun = Date()
        let ds = await IAData.load(days: 6)
        guard let site = ds.siteChanges.last else {
            return save("Aucun changement de site connu. Note le dernier avec « J'ai changé mon site ».")
        }
        let age = Date().timeIntervalSince(site) / 3600
        let ageText = String(format: "Site posé le %@, il y a %.0f h (jour %d).", IAFormat.dayTime.string(from: site), age, Int(age / 24) + 1)
        guard age >= 36 else { return save(ageText + " Trop récent pour juger.") }
        guard let base = IASiteWear.ratio(ds, site.addingTimeInterval(2 * 3600), site.addingTimeInterval(26 * 3600)) else {
            return save(ageText + " Pas assez de données le 1er jour pour comparer.")
        }
        let now = Date()
        guard let recent = IASiteWear.ratio(ds, now.addingTimeInterval(-12 * 3600), now) else {
            return save(ageText + " Pas assez de données sur les 12 dernières heures.")
        }
        let g1 = ds.glucose(from: site.addingTimeInterval(2 * 3600), to: site.addingTimeInterval(26 * 3600)).map(\.value)
        let g12 = ds.glucose(from: now.addingTimeInterval(-12 * 3600), to: now).map(\.value)
        let bg1 = g1.isEmpty ? 0 : g1.reduce(0, +) / Double(g1.count)
        let bg12 = g12.isEmpty ? 0 : g12.reduce(0, +) / Double(g12.count)
        let rise = (recent / base - 1) * 100
        let typical = IAAnalysisSettings.last?.siteDays.first(where: { $0.day > 1 && $0.loopRatio > (IAAnalysisSettings.last?.siteDays.first?.loopRatio ?? 1) * 1.15 })
        let info = String(
            format: "%@ La boucle délivre %.0f %% du basal sur les 12 dernières heures, contre %.0f %% le 1er jour (%+.0f %%). Glycémie moyenne %.0f mg/dL contre %.0f le 1er jour.",
            ageText, recent * 100, base * 100, rise, bg12, bg1
        ) + (typical.map { " Habituellement ton site s'use à partir du jour \($0.day)." } ?? "")

        let worn = rise >= Double(IASiteAlertSettings.thresholdPct) && bg12 >= bg1 + 10
        if worn, IASiteAlertSettings.enabled, IASiteAlertSettings.alertedSite != site {
            IASiteAlertSettings.alertedSite = site
            IASiteAlertSettings.lastAlertText = "\(IAFormat.dayTime.string(from: now)) : \(info)"
            let c = UNMutableNotificationContent()
            c.title = "Site de perfusion probablement usé"
            c.body = String(format: "Jour %d : la boucle a besoin de %+.0f %% d'insuline par rapport au 1er jour, glycémie moyenne %.0f mg/dL sur 12 h. Pense à changer de site si rien d'autre ne l'explique.",
                            Int(age / 24) + 1, rise, bg12)
            c.sound = .default
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "iaplus.site", content: c, trigger: nil))
        }
        return save(info + (worn ? " Usure probable." : " Pas de signe net d'usure."))
    }

    private static func save(_ t: String) -> String {
        IASiteAlertSettings.lastCheckText = t
        return t
    }
}


// MARK: - Jauge de santé du site (100 % = neuf, 0 % = usé)

struct IASiteGaugeResult: Codable {
    let score: Int?
    let site: Date?
    let source: String
    let ageH: Double
    let lifeH: Double
    let needRise: Double? // hausse du besoin de la boucle sur 12 h par rapport au 1er jour
    let cvRecent: Double?
    let cvDay1: Double?
    let computedAt: Date
    let lines: [String]
}

extension Notification.Name {
    static let iaSiteGaugeChanged = Notification.Name("iaplus.siteGaugeChanged")
}

enum IASiteGauge {
    private static let key = "iaplus.siteGauge"
    private static var running = false

    static var last: IASiteGaugeResult? {
        get {
            guard let d = UserDefaults.standard.data(forKey: key) else { return nil }
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .secondsSince1970
            return try? dec.decode(IASiteGaugeResult.self, from: d)
        }
        set {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .secondsSince1970
            UserDefaults.standard.set(try? enc.encode(newValue), forKey: key)
            Foundation.NotificationCenter.default.post(name: .iaSiteGaugeChanged, object: nil)
        }
    }

    /// Dernier amorçage ou changement de site enregistré par la pompe (lecture rapide)
    static func latestPumpSite() async -> Date? {
        let ctx = CoreDataStack.shared.newTaskContext()
        return await ctx.perform {
            let r = PumpEventStored.fetchRequest()
            r.predicate = NSPredicate(format: "type IN %@ AND timestamp > %@", Array(IASiteMarkers.pumpTypes),
                                      Date().addingTimeInterval(-10 * 86400) as NSDate)
            r.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
            r.fetchLimit = 1
            return (try? ctx.fetch(r))?.first?.timestamp
        }
    }

    /// Recalcule 4 fois par jour (toutes les 6 h), ou tout de suite si un nouveau site est détecté
    static func refreshIfStale() {
        guard !running else { return }
        Task.detached(priority: .background) {
            let pump = await latestPumpSite()
            let manual = IASiteMarkers.dates.last
            let newest = [pump, manual].compactMap { $0 }.max()
            if let l = last, Date().timeIntervalSince(l.computedAt) < 6 * 3600 {
                var sameSite = true
                if let n = newest {
                    if let ls = l.site { sameSite = n.timeIntervalSince(ls) < 6 * 3600 } else { sameSite = false }
                }
                if sameSite { return }
            }
            _ = await refresh()
        }
    }

    @discardableResult static func refresh() async -> IASiteGaugeResult {
        running = true
        defer { running = false }
        let ds = await IAData.load(days: 8)
        let now = Date()
        let lifeH: Double = {
            if let sd = IAAnalysisSettings.last?.siteDays, let d1 = sd.first?.loopRatio,
               let worn = sd.first(where: { $0.day > 1 && $0.loopRatio > d1 * 1.15 })
            {
                return Double(worn.day - 1) * 24
            }
            return 72
        }()
        guard let site = ds.siteChanges.last else {
            let r = IASiteGaugeResult(score: nil, site: nil, source: "inconnu", ageH: 0, lifeH: lifeH, needRise: nil, cvRecent: nil,
                                      cvDay1: nil, computedAt: now, lines: ["Aucun changement de site connu sur 8 jours."])
            last = r
            return r
        }
        let fromPump = ds.pumpSiteChanges.contains { abs($0.timeIntervalSince(site)) < 6 * 3600 }
        let source = fromPump ? "amorçage de canule par la pompe" : "noté à la main"
        let ageH = now.timeIntervalSince(site) / 3600
        func cv(_ a: Date, _ b: Date) -> Double? {
            let v = ds.glucose(from: a, to: b).map(\.value)
            guard v.count > 36 else { return nil }
            let m = v.reduce(0, +) / Double(v.count)
            return sqrt(v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)) / m * 100
        }
        var lines = ["Site posé le \(IAFormat.dayTime.string(from: site)) (\(source)), il y a \(Int(ageH)) h."]
        if let pp = ds.pumpSiteChanges.last {
            let h = Int(now.timeIntervalSince(pp) / 3600)
            lines.append("Âge de la canule selon la pompe (dernier amorçage) : \(h / 24) j \(h % 24) h.")
        } else {
            lines.append("Aucun amorçage de canule vu dans l'historique de la pompe sur 8 jours.")
        }
        let ageScore = 1 - min(1, max(0, (ageH - 24) / max(24, lifeH)))
        lines.append(String(format: "Âge : %.0f %% (durée de vie habituelle %.0f h).", ageScore * 100, lifeH))
        var needScore = ageScore, stabScore = 1.0
        var rise: Double?, cvR: Double?, cv1: Double?
        if ageH >= 30,
           let base = IASiteWear.ratio(ds, site.addingTimeInterval(2 * 3600), site.addingTimeInterval(26 * 3600)),
           let recent = IASiteWear.ratio(ds, now.addingTimeInterval(-12 * 3600), now)
        {
            rise = recent / base - 1
            needScore = 1 - min(1, max(0, rise! / 0.4))
            lines.append(String(format: "Absorption : %.0f %% (la boucle délivre %.0f %% du basal sur 12 h contre %.0f %% le 1er jour).",
                                needScore * 100, recent * 100, base * 100))
        } else {
            lines.append(ageH < 30 ? "Absorption : pas encore comparable au 1er jour." : "Absorption : pas assez de données, l'âge est utilisé à la place.")
        }
        if ageH >= 30, let a = cv(site.addingTimeInterval(2 * 3600), site.addingTimeInterval(26 * 3600)),
           let b = cv(now.addingTimeInterval(-12 * 3600), now)
        {
            cv1 = a
            cvR = b
            stabScore = 1 - min(1, max(0, (b - a) / 15))
            lines.append(String(format: "Stabilité : %.0f %% (variabilité %.0f %% sur 12 h contre %.0f %% le 1er jour).", stabScore * 100, b, a))
        }
        let score = ageH < 6 ? 100 : Int((100 * (0.4 * ageScore + 0.4 * needScore + 0.2 * stabScore)).rounded())
        lines.append("Calcul : 40 % âge + 40 % absorption + 20 % stabilité = \(score) %.")
        let r = IASiteGaugeResult(score: score, site: site, source: source, ageH: ageH, lifeH: lifeH, needRise: rise, cvRecent: cvR,
                                  cvDay1: cv1, computedAt: now, lines: lines)
        last = r
        return r
    }

    static func color(_ score: Int?) -> Color {
        guard let s = score else { return .secondary }
        return s >= 60 ? .green : s >= 30 ? .orange : .red
    }
}

/// Petit indicateur sous la pile, sur l'écran d'accueil. Un appui ouvre « Usure du site ».
struct IASiteGaugeBadge: View {
    @State private var result = IASiteGauge.last
    @State private var show = false

    var body: some View {
        Button { show = true } label: {
            HStack {
                Image(systemName: "bandage.fill")
                    .font(.callout)
                    .foregroundStyle(IASiteGauge.color(result?.score))
                Text(result?.score.map { "\($0) %" } ?? "Site ?")
                    .font(.callout).fontWeight(.bold).fontDesign(.rounded)
                    .foregroundStyle(.primary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Santé du site de perfusion"))
        .onReceive(Foundation.NotificationCenter.default.publisher(for: .iaSiteGaugeChanged)) { _ in result = IASiteGauge.last }
        .onAppear {
            result = IASiteGauge.last
            IASiteGauge.refreshIfStale()
        }
        .sheet(isPresented: $show) {
            NavigationStack {
                IASiteView()
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Fermer") { show = false } } }
            }
        }
    }
}

/// Démarrage : à chaque enregistrement de données par la boucle, au plus toutes les 20 min,
/// relance l'analyse si elle a plus de 12 h et vérifie l'usure du site si l'alerte est activée.
enum IAPlusBoot {
    private static var started = false
    private static var last = Date.distantPast
    private static var observer: NSObjectProtocol?

    static func start() {
        guard !started else { return }
        started = true
        observer = Foundation.NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave, object: nil, queue: .main
        ) { _ in
            guard Date().timeIntervalSince(last) > 20 * 60 else { return }
            last = Date()
            IAAnalysisEngine.runIfStale()
            IASiteGauge.refreshIfStale()
            if IASiteAlertSettings.enabled {
                Task.detached(priority: .background) { _ = await IASiteWatch.check() }
            }
        }
    }
}

struct IASiteView: View {
    @State private var markers = IASiteMarkers.dates
    @State private var result = IAAnalysisSettings.last
    @State private var pick = Date()
    @State private var alertOn = IASiteAlertSettings.enabled
    @State private var pct = IASiteAlertSettings.thresholdPct
    @State private var status = IASiteAlertSettings.lastCheckText
    @State private var checking = false

    @State private var gauge = IASiteGauge.last
    @State private var refreshing = false

    var body: some View {
        Form {
            Section {
                HStack {
                    Gauge(value: Double(gauge?.score ?? 0), in: 0 ... 100) {
                        Text("Site")
                    } currentValueLabel: {
                        Text(gauge?.score.map { "\($0)" } ?? "?")
                    }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(IASiteGauge.color(gauge?.score))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(gauge?.score.map { "Santé du site : \($0) %" } ?? "Santé du site inconnue").font(.headline)
                        Text("100 % = neuf, 0 % = usé ou instable").font(.caption).foregroundStyle(.secondary)
                        if let g = gauge { Text("Calculé le \(IAFormat.dayTime.string(from: g.computedAt))").font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                ForEach(gauge?.lines ?? [], id: \.self) { Text($0).font(.caption) }
                Button {
                    Task {
                        refreshing = true
                        gauge = await IASiteGauge.refresh()
                        refreshing = false
                    }
                } label: { HStack { Text("Recalculer maintenant"); Spacer(); if refreshing { ProgressView() } } }
            } header: { Text("Santé du site") } footer: {
                Text("Recalcul automatique 4 fois par jour, et dès qu'un amorçage de canule est fait depuis la pompe : c'est la même information que « Âge de la canule » dans les réglages de la pompe, donc les deux repartent à zéro ensemble. Le bouton « J'ai changé mon site » ne remet à 100 % que cette jauge : Trio ne peut pas modifier l'historique de la pompe.")
            }

            Section {
                Button {
                    IASiteMarkers.add()
                    markers = IASiteMarkers.dates
                    Task { gauge = await IASiteGauge.refresh() }
                } label: { Label("J'ai changé mon site maintenant (remise à 100 %)", systemImage: "bandage") }
                DatePicker("Ou à cette date", selection: $pick, in: ...Date())
                Button("Ajouter cette date") {
                    IASiteMarkers.add(pick)
                    markers = IASiteMarkers.dates
                    Task { gauge = await IASiteGauge.refresh() }
                }
            } footer: {
                Text("Trio voit les amorçages de canule et les changements de site faits depuis la pompe" + (gauge.map { ". Dernier site : \($0.source)" } ?? "") + ". Les dates notées ici complètent quand le changement n'est pas détecté.")
            }

            Section {
                Toggle("Alerte d'usure du site", isOn: $alertOn)
                    .onChange(of: alertOn) {
                        IASiteAlertSettings.enabled = alertOn
                        if alertOn {
                            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
                        }
                    }
                if alertOn {
                    Stepper("Déclenchement : besoin +\(pct) %", value: $pct, in: 10 ... 60, step: 5)
                        .onChange(of: pct) { IASiteAlertSettings.thresholdPct = pct }
                }
                Button {
                    Task {
                        checking = true
                        status = await IASiteWatch.check(force: true)
                        checking = false
                    }
                } label: { HStack { Text("Vérifier maintenant"); Spacer(); if checking { ProgressView() } } }
                if let status { Text(status).font(.caption) }
                if let a = IASiteAlertSettings.lastAlertText { Text("Dernière alerte, \(a)").font(.caption).foregroundStyle(.orange) }
            } header: { Text("Alerte") } footer: {
                Text("Une seule alerte par site, quand la boucle a besoin nettement plus d'insuline qu'au 1er jour du site et que la glycémie moyenne monte. Vérification en arrière-plan au plus toutes les 20 minutes.")
            }

            if let r = result, !r.siteDays.isEmpty {
                Section("Effet de l'âge du site (\(r.siteCycles) sites)") {
                    Chart(r.siteDays) { d in
                        BarMark(x: .value("Jour", "J\(d.day)"), y: .value("Besoin", d.loopRatio * 100))
                            .foregroundStyle(d.loopRatio > (r.siteDays.first?.loopRatio ?? 1) * 1.15 ? Color.orange : Color.blue)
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
                Section { Text("Pas assez de changements de site connus pour l'historique (il en faut au moins 3).").font(.footnote) }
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
