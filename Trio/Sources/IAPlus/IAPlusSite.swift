import Charts
import CoreData
import Foundation
import SwiftUI
import UIKit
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
    let needRise: Double? // hausse du besoin de la boucle sur 12 h par rapport à la phase stable
    let cvRecent: Double?
    let cvDay1: Double?
    let computedAt: Date
    let lines: [String]
    // 3 phases : Démarrage, Stable, Usure
    var phase: String? = nil
    var startupH: Double? = nil
    var startupExcess: Double? = nil
    var wearSites: Int? = nil
    var remainingH: Double? = nil // durée de vie restante estimée
}

/// Démarrage habituel d'un site, appris sur les sites précédents
struct IASiteStartup {
    let hours: Double // durée de la phase de démarrage
    let excess: Double? // surplus d'insuline délivré par la boucle pendant ce démarrage
    let stableRatio: Double? // besoin habituel en phase stable (délivré / basal)
    let sites: Int
    var wearH: Double? = nil // début d'usure habituel (h après la pose), appris sur les sites passés
    var wearSites: Int = 0
}

extension Notification.Name {
    static let iaSiteGaugeChanged = Notification.Name("iaplus.siteGaugeChanged")
}

enum IASiteGauge {
    private static let key = "iaplus.siteGauge"
    private static var running = false
    static let defaultStartupH = 10.0
    private static var cachedStartup: (at: Date, value: IASiteStartup)?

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

    /// Recalcule 4 fois par jour (toutes les 6 h), ou tout de suite si un nouveau site est détecté.
    /// Pendant la phase de démarrage, recalcule toutes les 2 h pour suivre la fin du démarrage.
    static func refreshIfStale() {
        guard !running else { return }
        Task.detached(priority: .background) {
            let pump = await latestPumpSite()
            let manual = IASiteMarkers.dates.last
            let newest = [pump, manual].compactMap { $0 }.max()
            if let l = last, (l.phase != nil && l.remainingH != nil) || l.site == nil { // calcul d'une ancienne version : on refait tout de suite
                let period: Double = l.phase == "Démarrage" ? 2 * 3600 : 6 * 3600
                if Date().timeIntervalSince(l.computedAt) < period {
                    var sameSite = true
                    if let n = newest {
                        if let ls = l.site { sameSite = n.timeIntervalSince(ls) < 6 * 3600 } else { sameSite = false }
                    }
                    if sameSite { return }
                }
            }
            _ = await refresh()
        }
    }

    private static func median(_ v: [Double]) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Apprend le démarrage habituel : pour chaque site passé, besoin de la boucle par tranche de 2 h
    /// comparé à sa phase stable (16 h à 40 h). Le démarrage s'arrête quand le besoin médian revient
    /// à moins de 10 % au-dessus du stable et y reste.
    static func learnStartup(_ ds: IADataset, now: Date) -> IASiteStartup {
        let sites = ds.siteChanges.sorted()
        var bins = Array(repeating: [Double](), count: 9) // 0-2 h … 16-18 h
        var stables: [Double] = []
        var used = 0
        for (i, s) in sites.enumerated() {
            let next = i + 1 < sites.count ? sites[i + 1] : now
            guard next.timeIntervalSince(s) >= 40 * 3600,
                  let st = IASiteWear.ratio(ds, s.addingTimeInterval(16 * 3600), s.addingTimeInterval(40 * 3600)), st > 0
            else { continue }
            used += 1
            stables.append(st)
            for k in 0 ..< 9 {
                if let r = IASiteWear.ratio(ds, s.addingTimeInterval(Double(2 * k) * 3600), s.addingTimeInterval(Double(2 * k + 2) * 3600)) {
                    bins[k].append(r / st)
                }
            }
        }
        guard used >= 2 else {
            return IASiteStartup(hours: defaultStartupH, excess: nil, stableRatio: median(stables), sites: used)
        }
        let med = bins.map { median($0) }
        var endBin = 0
        for k in 0 ..< 9 {
            if let m = med[k], m > 1.10 { endBin = k + 1 }
        }
        let hours = min(16, max(2, Double(endBin * 2)))
        var ex: [Double] = []
        for (i, s) in sites.enumerated() {
            let next = i + 1 < sites.count ? sites[i + 1] : now
            guard next.timeIntervalSince(s) >= 40 * 3600,
                  let st = IASiteWear.ratio(ds, s.addingTimeInterval(16 * 3600), s.addingTimeInterval(40 * 3600)), st > 0,
                  let r = IASiteWear.ratio(ds, s, s.addingTimeInterval(hours * 3600))
            else { continue }
            ex.append(r / st - 1)
        }
        // Début d'usure : première fenêtre de 12 h (après 40 h) où le besoin dépasse de 15 % la phase stable du même site.
        // Un site changé avant toute dérive compte comme « au moins » sa durée : ignoré pour ne pas sous-estimer.
        var wear: [Double] = []
        for (i, s) in sites.enumerated() {
            let next = i + 1 < sites.count ? sites[i + 1] : now
            guard next.timeIntervalSince(s) >= 52 * 3600,
                  let st = IASiteWear.ratio(ds, s.addingTimeInterval(16 * 3600), s.addingTimeInterval(40 * 3600)), st > 0
            else { continue }
            var h = 40.0
            while s.addingTimeInterval((h + 12) * 3600) <= next {
                if let r = IASiteWear.ratio(ds, s.addingTimeInterval(h * 3600), s.addingTimeInterval((h + 12) * 3600)), r / st >= 1.15 {
                    wear.append(h + 6)
                    break
                }
                h += 6
            }
        }
        var res = IASiteStartup(hours: hours, excess: median(ex), stableRatio: median(stables), sites: used)
        if wear.count >= 2 {
            res.wearH = median(wear)
            res.wearSites = wear.count
        }
        return res
    }

    @discardableResult static func refresh() async -> IASiteGaugeResult {
        running = true
        defer { running = false }
        let now = Date()
        // Apprentissage du démarrage (30 jours) gardé 24 h ; le calcul courant ne lit que 8 jours
        let st: IASiteStartup
        if let c = cachedStartup, now.timeIntervalSince(c.at) < 24 * 3600 {
            st = c.value
        } else {
            st = learnStartup(await IAData.load(days: 30), now: now)
            cachedStartup = (now, st)
        }
        let ds = await IAData.load(days: 8)
        let lifeH: Double = {
            if let w = st.wearH { return w }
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
        if st.sites >= 2 {
            var t = String(format: "Démarrage habituel appris sur %d sites : %.0f h", st.sites, st.hours)
            if let e = st.excess { t += String(format: ", besoin %@%.0f %% par rapport à la phase stable", e >= 0 ? "+" : "", e * 100) }
            lines.append(t + ".")
        } else {
            lines.append(String(format: "Démarrage habituel : %.0f h par défaut (pas encore assez de sites complets pour l'apprendre).", st.hours))
        }
        if let w = st.wearH {
            lines.append(String(format: "Usure habituelle apprise sur %d sites : le besoin dérive vers %.0f h (%.1f jours) après la pose.", st.wearSites, w, w / 24))
        } else {
            lines.append(String(format: "Usure habituelle : %.0f h utilisées en attendant (pas encore 2 sites passés avec une dérive mesurée).", lifeH))
        }

        // Phase 1 : démarrage. Le surplus de besoin est normal, il n'est pas compté comme de l'usure.
        if ageH < st.hours {
            lines.append(String(format: "Phase 1, démarrage : encore environ %.0f h. Un besoin plus élevé est habituel, ce n'est pas de l'usure.",
                                max(0, st.hours - ageH)))
            if ageH >= 2, let now2 = IASiteWear.ratio(ds, site, now), let ref = st.stableRatio {
                lines.append(String(format: "Depuis la pose, la boucle délivre %.0f %% du basal, contre %.0f %% en phase stable habituelle.",
                                    now2 * 100, ref * 100))
            }
            lines.append("Calcul : site neuf, score 100 % pendant le démarrage.")
            let r = IASiteGaugeResult(score: 100, site: site, source: source, ageH: ageH, lifeH: lifeH, needRise: nil, cvRecent: nil,
                                      cvDay1: nil, computedAt: now, lines: lines, phase: "Démarrage", startupH: st.hours,
                                      startupExcess: st.excess, wearSites: st.wearH == nil ? nil : st.wearSites,
                                      remainingH: max(0, lifeH - ageH))
            last = r
            return r
        }

        // Phases 2 et 3 : référence prise juste après le démarrage (24 h), comparée aux 12 dernières heures
        let refStart = site.addingTimeInterval(st.hours * 3600)
        let refEnd = site.addingTimeInterval((st.hours + 24) * 3600)
        // Âge : 100 % à la fin du démarrage, 60 % au début d'usure habituel, 0 % à 1,5 fois cette durée
        let ageScore: Double = {
            let start = st.hours, wear = max(start + 12, lifeH)
            if ageH <= wear { return 1 - 0.4 * max(0, ageH - start) / (wear - start) }
            return max(0, 0.6 - 0.6 * (ageH - wear) / (0.5 * wear))
        }()
        lines.append(String(format: "Âge : %.0f %% (usure habituelle vers %.0f h, 60 %% à ce moment-là).", ageScore * 100, lifeH))
        var needScore = 1.0, stabScore = 1.0
        var rise: Double?, cvR: Double?, cv1: Double?
        // Absorption : 12 dernières heures comparées à la phase stable de ce site si elle est mesurée (24 h après le démarrage),
        // sinon à la phase stable habituelle de tes sites précédents.
        let ownBase = ageH >= st.hours + 24 ? IASiteWear.ratio(ds, refStart, refEnd) : nil
        let base = ownBase ?? st.stableRatio
        let from = max(refStart, now.addingTimeInterval(-12 * 3600))
        if ageH >= st.hours + 6, let base, base > 0, let recent = IASiteWear.ratio(ds, from, now) {
            rise = recent / base - 1
            needScore = 1 - min(1, max(0, rise! / 0.4))
            lines.append(String(format: "Absorption : %.0f %% (la boucle délivre %.0f %% du basal ces dernières heures contre %.0f %% %@).",
                                needScore * 100, recent * 100, base * 100,
                                ownBase != nil ? "juste après le démarrage" : "en phase stable sur tes sites précédents"))
        } else {
            lines.append("Absorption : pas encore assez de données depuis la fin du démarrage.")
        }
        if ageH >= st.hours + 24, let a = cv(refStart, refEnd), let b = cv(now.addingTimeInterval(-12 * 3600), now) {
            cv1 = a
            cvR = b
            stabScore = 1 - min(1, max(0, (b - a) / 15))
            lines.append(String(format: "Stabilité : %.0f %% (variabilité %.0f %% sur 12 h contre %.0f %% après le démarrage).", stabScore * 100, b, a))
        }
        let score = Int((100 * (0.4 * ageScore + 0.4 * needScore + 0.2 * stabScore)).rounded())
        // Durée de vie restante : jusqu'au début d'usure habituel, raccourcie si le besoin dérive plus vite que d'habitude
        let byAge = max(0, lifeH - ageH)
        var byDrift: Double?
        if let r = rise, r > 0.03, ageH > st.hours + 6 {
            let rate = r / (ageH - st.hours) // dérive par heure depuis la fin du démarrage
            byDrift = max(0, (0.15 - r) / rate)
        }
        let remaining = min(byAge, byDrift ?? .infinity)
        lines.append(String(format: "Durée de vie restante estimée : %@ (fin vers le %@), %@.",
                            IASiteGauge.fmt(remaining), IAFormat.dayTime.string(from: now.addingTimeInterval(remaining * 3600)),
                            byDrift.map { $0 < byAge ? String(format: "le besoin dérive plus vite que d'habitude (+%.0f %%)", (rise ?? 0) * 100) : "dérive dans la normale" }
                                ?? "selon ta durée habituelle, sans dérive notable"))
        let worn = (rise ?? 0) >= 0.15 || score < 60
        let phase = worn ? "Usure" : "Stable"
        lines.append(worn
            ? "Phase 3, usure : le besoin dérive par rapport à la phase stable."
            : "Phase 2, stable : pas de dérive notable.")
        lines.append("Calcul : 40 % âge + 40 % absorption + 20 % stabilité = \(score) %.")
        let r = IASiteGaugeResult(score: score, site: site, source: source, ageH: ageH, lifeH: lifeH, needRise: rise, cvRecent: cvR,
                                  cvDay1: cv1, computedAt: now, lines: lines, phase: phase, startupH: st.hours, startupExcess: st.excess,
                                  wearSites: st.wearH == nil ? nil : st.wearSites, remainingH: worn ? 0 : remaining)
        last = r
        return r
    }

    static func fmt(_ h: Double) -> String {
        h >= 24 ? String(format: "%.1f j", h / 24) : String(format: "%.0f h", h)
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
                Image(systemName: result?.phase == "Démarrage" ? "hourglass" : "bandage.fill")
                    .font(.callout)
                    .foregroundStyle(result?.phase == "Démarrage" ? Color.blue : IASiteGauge.color(result?.score))
                Text(result?.phase == "Démarrage" ? "Démarrage" : (result?.score.map { "\($0) %" } ?? "Site ?"))
                    .font(.callout).fontWeight(.bold).fontDesign(.rounded)
                    .foregroundStyle(.primary)
                if let r0 = result?.remainingH, let at = result?.computedAt, result?.site != nil {
                    let rem = max(0, r0 - Date().timeIntervalSince(at) / 3600)
                    Text(rem <= 0 ? "à changer" : IASiteGauge.fmt(rem))
                        .font(.caption).bold()
                        .foregroundStyle(rem <= 0 ? Color.red : Color.secondary)
                }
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
        IARileyBattery.start()
        observer = Foundation.NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave, object: nil, queue: .main
        ) { _ in
            guard Date().timeIntervalSince(last) > 20 * 60 else { return }
            last = Date()
            if IAPower.canRunHeavyWork { IAAnalysisEngine.runIfStale() }
            Task {
                await IABatteryTimer.reschedule(.pump)
                await IABatteryTimer.reschedule(.riley)
                await IABatteryTimer.checkDrop()
            }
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
                        Text(gauge?.phase.map { "Phase : \($0)" } ?? "100 % = neuf, 0 % = usé ou instable").font(.caption).foregroundStyle(.secondary)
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

            // Les 3 phases d'un site, avec ce qui a été appris sur tes sites
            Section {
                IASitePhaseBar(gauge: gauge)
                Text("1. Démarrage : les premières heures, la canule absorbe souvent mal et la boucle délivre plus d'insuline. C'est normal, ce n'est pas compté comme de l'usure.").font(.caption)
                if let h = gauge?.startupH {
                    Text(String(format: "Chez toi : environ %.0f h", h) + (gauge?.startupExcess.map { String(format: ", besoin %@%.0f %% par rapport à la phase stable.", $0 >= 0 ? "+" : "", $0 * 100) } ?? ".")).font(.caption).bold()
                }
                Text("2. Stable : le site absorbe bien. La référence est mesurée sur les 24 h qui suivent le démarrage.").font(.caption)
                Text("3. Usure : le besoin de la boucle dérive par rapport à cette référence (15 % ou plus), ou la santé passe sous 60 %. C'est le moment de prévoir le changement.").font(.caption)
                if let g = gauge {
                    Text(g.wearSites.map { String(format: "Chez toi : usure vers %.1f jours après la pose (appris sur %d sites).", g.lifeH / 24, $0) }
                        ?? String(format: "Usure attendue vers %.1f jours (valeur provisoire, apprise dès 2 sites passés avec une dérive).", g.lifeH / 24))
                        .font(.caption).bold()
                }
                if let r = gauge?.needRise {
                    Text(String(format: "Dérive actuelle : %@%.0f %% par rapport à la phase stable.", r >= 0 ? "+" : "", r * 100)).font(.caption).bold()
                }
            } header: { Text("Les 3 phases du site") } footer: {
                Text("Tout est appris sur tes sites des 30 derniers jours, rétroactivement : démarrage = besoin de la boucle par tranche de 2 h comparé aux heures 16 à 40 du même site ; usure = première période de 12 h où ce besoin dépasse de 15 % la phase stable. Recalculé toutes les 6 h (2 h pendant le démarrage).")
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

/// Barre en 3 couleurs : démarrage, stable, usure, avec la position actuelle du site
struct IASitePhaseBar: View {
    let gauge: IASiteGaugeResult?

    var body: some View {
        let start = gauge?.startupH ?? IASiteGauge.defaultStartupH
        let life = max(start + 24, gauge?.lifeH ?? 72)
        let total = life * 1.25
        let age = min(total, gauge?.ageH ?? 0)
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        Rectangle().fill(Color.blue.opacity(0.6)).frame(width: w * start / total)
                        Rectangle().fill(Color.green.opacity(0.6)).frame(width: w * (life - start) / total)
                        Rectangle().fill(Color.orange.opacity(0.6))
                    }
                    .clipShape(Capsule())
                    if gauge?.site != nil {
                        Image(systemName: "arrowtriangle.down.fill")
                            .font(.caption2)
                            .offset(x: max(0, min(w - 8, w * age / total - 4)), y: -12)
                    }
                }
            }
            .frame(height: 12)
            .padding(.top, 10)
            HStack {
                Text("Démarrage").foregroundStyle(.blue)
                Spacer()
                Text("Stable").foregroundStyle(.green)
                Spacer()
                Text("Usure").foregroundStyle(.orange)
            }
            .font(.caption2)
            if let g = gauge, g.site != nil {
                Text(String(format: "Tu es ici : %.0f h depuis la pose, phase %@.", g.ageH, g.phase ?? "inconnue")).font(.caption)
            }
        }
    }
}

/// Économie de batterie : la grosse analyse des réglages (30 jours) attend si la batterie du téléphone
/// est sous 20 % hors charge, ou en mode économie d'énergie. Elle se fera plus tard.
enum IAPower {
    static var canRunHeavyWork: Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return false }
        let dev = UIDevice.current
        dev.isBatteryMonitoringEnabled = true
        let charging = dev.batteryState == .charging || dev.batteryState == .full
        return charging || dev.batteryLevel < 0 || dev.batteryLevel >= 0.2
    }
}
