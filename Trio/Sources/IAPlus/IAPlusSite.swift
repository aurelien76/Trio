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
        guard age >= 12 else { return save(ageText + " Trop récent pour juger.") }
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

        // Usé selon la jauge (efficacité sous le seuil ou durée prévue atteinte), ou ancienne règle du besoin
        let gaugeWorn = IASiteGauge.last.map { g in g.phase == "Usé" && g.site.map { abs($0.timeIntervalSince(site)) < 3600 } == true } ?? false
        // Ancienne règle ignorée quand la jauge attribue la baisse à des repas mal déclarés
        let mealDecl = IASiteGauge.last?.diagnosis == "Déclaration repas"
        let worn = gaugeWorn || (!mealDecl && rise >= Double(IASiteAlertSettings.thresholdPct) && bg12 >= bg1 + 10)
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
    var efficiency: Double? = nil // % de l'efficacité normale (sensibilité réelle)
    var wornEff: Double? = nil
    var trendPerH: Double? = nil
    var refSites: Int? = nil
    var series: [[Double]]? = nil // [date, efficacité]
    var healthSeries: [[Double]]? = nil // [date, santé globale]
    var cvSeries: [[Double]]? = nil // [date, variabilité glycémique %]
    var normalCV: Double? = nil
    var cvNow: Double? = nil
    var ageHealthNow: Double? = nil
    var effHealthNow: Double? = nil
    var yoyoSeries: [[Double]]? = nil // [heure du repas, rebonds en mg/dL]
    var yoyoNow: Double? = nil
    var yoyoNormal: Double? = nil
    var yoyoHealthNow: Double? = nil
    var past: [IASitePast]? = nil
    // Usure réelle ou repas mal déclaré
    var fastEff: Double? = nil // efficacité à jeun (nuit, hors repas et montées inexpliquées)
    var fastSeries: [[Double]]? = nil
    var uam24: Int? = nil // montées sans glucides déclarés sur 24 h
    var diagnosis: String? = nil // Normal, Usure probable, Déclaration repas, Indéterminé
    var bolusEffRel: Double? = nil // efficacité des bolus de repas vs habitude (%)
    var bolusEffSeries: [[Double]]? = nil // [heure du repas, % de la baisse attendue]
    var yoyoWeight: Double? = nil
    var trioRatio: Double? = nil // ratio autosens / ISF dynamique appliqué par Trio, à jeun, 12 h
    var trioRatioMin: Double? = nil
    var trioRatioMax: Double? = nil
    var v: Int? = nil // version du calcul : un résultat d'une version antérieure est refait tout de suite
}

/// Résumé d'un site précédent (rétroactif)
struct IASitePast: Codable {
    let start: Date
    let hours: Double
    let early: Double? // efficacité en début de phase stable
    let last: Double? // efficacité sur les dernières heures avant le changement
    let minE: Double?
    let hoursToWorn: Double? // heures avant d'atteindre le seuil d'usure
    var badStart: Bool? = nil // démarrage anormal (mauvais dès la pose)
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
            // Toujours sur le fil principal, sinon l'écran d'accueil ne se met pas à jour
            DispatchQueue.main.async { Foundation.NotificationCenter.default.post(name: .iaSiteGaugeChanged, object: nil) }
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
            let pump = [await latestPumpSite(), IASiteMarkers.pumpStateSetChange()].compactMap { $0 }.max()
            let manual = IASiteMarkers.dates.last
            let newest = [pump, manual].compactMap { $0 }.max()
            if let l = last, l.v == IASiteGauge.calcVersion || l.site == nil { // calcul d'une ancienne version : on refait tout de suite
                let period: Double = (l.phase == "Démarrage" || l.phase == "Démarrage anormal") ? 2 * 3600 : 3600 // toutes les heures : la note affichée est lissée sur les dernières heures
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

    // MARK: Efficacité du site (sensibilité réelle) et âge

    /// Seuil d'efficacité en dessous duquel le site est considéré usé (% de l'efficacité normale)
    static var wornEff: Double {
        get { UserDefaults.standard.object(forKey: "iaplus.site.wornEff") as? Double ?? 80 }
        set { UserDefaults.standard.set(newValue, forKey: "iaplus.site.wornEff") }
    }

    /// Fin du démarrage : efficacité (sur 4 h) revenue à au moins ce % de la normale, 2 heures de suite
    static var startupEff: Double {
        get { UserDefaults.standard.object(forKey: "iaplus.site.startupEff") as? Double ?? 90 }
        set { UserDefaults.standard.set(newValue, forKey: "iaplus.site.startupEff") }
    }

    /// Démarrage anormal : efficacité corrigée (par rapport à un démarrage habituel à la même heure) sous ce %, 2 heures de suite
    /// Seuil d'usure sur la note globale (%) : sous ce seuil, le site est « usé, à changer »
    static var wornScore: Double {
        get { UserDefaults.standard.object(forKey: "iaplus.site.wornScore") as? Double ?? 40 }
        set { UserDefaults.standard.set(newValue, forKey: "iaplus.site.wornScore") }
    }

    /// Lissage de la note : moyenne pondérée des calculs horaires sur cette durée (heures)
    static var smoothH: Double {
        get { UserDefaults.standard.object(forKey: "iaplus.site.smoothH") as? Double ?? 6 }
        set { UserDefaults.standard.set(newValue, forKey: "iaplus.site.smoothH") }
    }

    static var startupBadEff: Double {
        get { UserDefaults.standard.object(forKey: "iaplus.site.startupBadEff") as? Double ?? 75 }
        set { UserDefaults.standard.set(newValue, forKey: "iaplus.site.startupBadEff") }
    }

    /// Durée prévue d'un site (h), 4 jours par défaut
    static var nominalH: Double {
        get { UserDefaults.standard.object(forKey: "iaplus.site.nominalH") as? Double ?? 96 }
        set { UserDefaults.standard.set(newValue, forKey: "iaplus.site.nominalH") }
    }

    /// Besoin d'insuline relatif sur [a, b] : insuline réellement agissante, moins celle des repas,
    /// plus ce qui aurait été nécessaire pour ramener la glycémie à son niveau de départ, divisé par le basal programmé.
    /// 1 = le site fait exactement ce que les réglages prévoient. Plus le site absorbe mal, plus ce besoin monte.
    static func need(_ ds: IADataset, _ a: Date, _ b: Date) -> Double? {
        let g = ds.glucose(from: a, to: b)
        guard Double(g.count) > b.timeIntervalSince(a) / 300 * 0.5 else { return nil }
        var sched = 0.0
        var t = a
        while t < b { sched += (ds.profile.basal(at: t) ?? 0) / 12; t = t.addingTimeInterval(300) }
        guard sched > 0 else { return nil }
        let bol = ds.boluses(from: a, to: b).reduce(0) { $0 + $1.units }
        let delivered = sched + ds.tempExcess(from: a, to: b) + bol
        let dIOB = (ds.iob(near: b) ?? 0) - (ds.iob(near: a) ?? 0)
        let meal = ds.carbs(from: a, to: b).reduce(0.0) { acc, c in
            guard let cr = ds.profile.cr(at: c.date), cr > 0 else { return acc }
            return acc + c.carbs / cr
        }
        var corr = 0.0
        if let ga = ds.bg(at: a, tolerance: 15), let gb = ds.bg(at: b, tolerance: 15), let isf = ds.profile.isf(at: b), isf > 0 {
            corr = (gb - ga) / isf
        }
        return max(0.05, (delivered - dIOB - meal + corr) / sched)
    }

    private static func med(_ v: [Double]) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Besoins sur fenêtres glissantes de 12 h, toutes les 2 h, après le démarrage du site
    private static func series(_ ds: IADataset, site: Date, end: Date, startupH: Double) -> [(t: Date, need: Double)] {
        var out: [(Date, Double)] = []
        var t = site.addingTimeInterval((startupH + 12) * 3600)
        while t <= end {
            if let n = need(ds, t.addingTimeInterval(-12 * 3600), t) { out.append((t, n)) }
            t = t.addingTimeInterval(2 * 3600)
        }
        return out
    }

    /// Yoyo après un repas : dans les 5 h, somme des rebonds (montées et descentes de 25 mg/dL ou plus)
    /// au-delà de la montée puis de la descente normales du repas. 0 = repas propre.
    static func mealYoyo(_ ds: IADataset, _ t: Date) -> Double? {
        let v = ds.glucose(from: t, to: t.addingTimeInterval(5 * 3600)).map(\.value)
        guard v.count >= 40 else { return nil }
        let th = 25.0
        var moves: [Double] = []
        var lastExt = v[0], cand = v[0], dir = 0
        for x in v.dropFirst() {
            switch dir {
            case 0:
                if x - lastExt >= th { dir = 1; cand = x } else if lastExt - x >= th { dir = -1; cand = x }
            case 1:
                if x > cand { cand = x } else if cand - x >= th { moves.append(cand - lastExt); lastExt = cand; cand = x; dir = -1 }
            default:
                if x < cand { cand = x } else if x - cand >= th { moves.append(lastExt - cand); lastExt = cand; cand = x; dir = 1 }
            }
        }
        if abs(cand - lastExt) >= th { moves.append(abs(cand - lastExt)) }
        return moves.dropFirst(2).reduce(0, +)
    }

    /// Repas exploitables : au moins 10 g de glucides avec un bolus dans la demi-heure, sans autre repas dans les 4 h
    static func cleanMeals(_ ds: IADataset, from a: Date, to b: Date) -> [Date] {
        let meals = ds.carbs(from: a.addingTimeInterval(-4 * 3600), to: b.addingTimeInterval(4 * 3600)).filter { $0.carbs >= 10 && !$0.isFPU }
        return meals.filter { m in
            m.date >= a && m.date <= b
                && !ds.boluses(from: m.date.addingTimeInterval(-1800), to: m.date.addingTimeInterval(1800)).filter { !$0.smb }.isEmpty
                && !meals.contains { $0.date > m.date && $0.date <= m.date.addingTimeInterval(4 * 3600) }
        }.map(\.date)
    }

    /// Santé liée aux yoyos : 100 % jusqu'à la normale + 20 mg/dL de rebonds, 40 % (usé) à + 80, 0 % à + 140
    static func yoyoHealth(_ y: Double, normal: Double) -> Double {
        let d = y - normal
        if d <= 20 { return 100 }
        if d <= 80 { return 100 - 60 * (d - 20) / 60 }
        return max(10, 40 - 30 * (d - 80) / 120) // jamais sous 10 % : un site qui délivre encore n'est pas à 0
    }

    /// Variabilité glycémique (coefficient de variation, %) sur [a, b]
    static func cv(_ ds: IADataset, _ a: Date, _ b: Date) -> Double? {
        let v = ds.glucose(from: a, to: b).map(\.value)
        guard v.count > 36 else { return nil }
        let m = v.reduce(0, +) / Double(v.count)
        return sqrt(v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)) / m * 100
    }

    /// Pente (points d'efficacité par heure) par moindres carrés
    private static func slope(_ pts: [(t: Date, e: Double)]) -> Double? {
        guard pts.count >= 4, let f = pts.first, let l = pts.last, l.t.timeIntervalSince(f.t) >= 8 * 3600 else { return nil }
        let xs = pts.map { $0.t.timeIntervalSince(f.t) / 3600 }, ys = pts.map(\.e)
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        let den = xs.map { ($0 - mx) * ($0 - mx) }.reduce(0, +)
        guard den > 0 else { return nil }
        return zip(xs, ys).map { ($0 - mx) * ($1 - my) }.reduce(0, +) / den
    }

    /// Plus forte montée de glycémie sur [a, b] (mg/dL)
    static func maxRise(_ ds: IADataset, _ a: Date, _ b: Date) -> Double {
        var mn = Double.infinity, r = 0.0
        for p in ds.glucose(from: a, to: b) { mn = min(mn, p.value); r = max(r, p.value - mn) }
        return r
    }

    /// Besoins « à jeun » : fenêtres de 4 h, toutes les heures, sans glucides (dans les 4 h avant ni pendant),
    /// sans bolus manuel (3 h avant ni pendant) et sans montée inexpliquée de 40 mg/dL ou plus.
    /// Un site usé se voit aussi ici ; un repas mal déclaré, non.
    static func fastNeeds(_ ds: IADataset, from a: Date, to b: Date) -> [(t: Date, need: Double)] {
        var out: [(t: Date, need: Double)] = []
        var t = a.addingTimeInterval(4 * 3600)
        while t <= b {
            let s0 = t.addingTimeInterval(-4 * 3600)
            if !ds.carbs(from: s0.addingTimeInterval(-4 * 3600), to: t).contains(where: { $0.carbs >= 1 && !$0.isFPU }),
               !ds.boluses(from: s0.addingTimeInterval(-3 * 3600), to: t).contains(where: { !$0.smb }),
               let n = need(ds, s0, t)
            {
                out.append((t, n))
            }
            t = t.addingTimeInterval(3600)
        }
        return out
    }

    /// Efficacité d'un bolus de repas : après le pic (dans les 3 h), baisse obtenue en 2 h 30
    /// rapportée à la baisse attendue de l'insuline active au pic (IOB × ISF), en %.
    /// Même si la dose était trop faible, l'insuline donnée doit faire baisser en proportion, comme d'habitude.
    /// Corrections sans repas : bolus manuel ≥ 0,5 U sans glucides de 3 h avant à 3 h après.
    /// Pour chacune : [date, baisse en % de bolus × ISF, délai avant que ça baisse (min), durée de la baisse (min)].
    /// Ne dépend pas de la déclaration des repas : mesure directe de ce que le site délivre et à quelle vitesse.
    static func corrections(_ ds: IADataset, from a: Date, to b: Date) -> [[Double]] {
        ds.boluses(from: a, to: b).compactMap { x in
            guard !x.smb, x.units >= 0.5, x.date < Date().addingTimeInterval(-5 * 3600),
                  !ds.carbs(from: x.date.addingTimeInterval(-3 * 3600), to: x.date.addingTimeInterval(3 * 3600)).contains(where: { $0.carbs >= 1 && !$0.isFPU }),
                  let bg0 = ds.bg(at: x.date), let isf = ds.profile.isf(at: x.date), isf > 0 else { return nil }
            let g = ds.glucose(from: x.date, to: x.date.addingTimeInterval(5 * 3600))
            guard g.count >= 30, let nadir = g.min(by: { $0.value < $1.value }) else { return nil }
            let drop = bg0 - nadir.value
            guard drop > 5 else { return [x.date.timeIntervalSince1970, 0, 300, 0] }
            let amp = min(200, drop / (x.units * isf) * 100)
            let seuil = bg0 - max(10, 0.25 * drop)
            let start = g.first(where: { $0.value <= seuil })?.date ?? nadir.date
            let delay = start.timeIntervalSince(x.date) / 60
            let dur = max(0, nadir.date.timeIntervalSince(start) / 60)
            return [x.date.timeIntervalSince1970, amp, delay, dur]
        }
    }

    /// Ratio que Trio applique lui-même (autosens / ISF dynamique), médiane sur [a, b], seulement quand la glycémie
    /// est entre 80 et 160 : avec l'ISF dynamique le ratio dépend de la glycémie, on compare donc à glycémie comparable.
    /// Un ratio plus haut que d'habitude = Trio doit pousser plus d'insuline pour tenir : le site délivre moins bien,
    /// même si la glycémie reste correcte.
    static func trioRatio(_ ds: IADataset, _ a: Date, _ b: Date) -> Double? {
        let v: [Double] = ds.loops(from: a, to: b).compactMap { l in
            guard let r = l.sens, r > 0, let g = ds.bg(at: l.date), g >= 80, g <= 160,
                  // à jeun seulement : pas de glucides 4 h avant ni de bolus manuel 3 h avant, sinon un repas mal
                  // déclaré ou mal dosé ferait monter le ratio sans que le site y soit pour quelque chose
                  !ds.carbs(from: l.date.addingTimeInterval(-4 * 3600), to: l.date).contains(where: { $0.carbs >= 1 && !$0.isFPU }),
                  !ds.boluses(from: l.date.addingTimeInterval(-3 * 3600), to: l.date).contains(where: { !$0.smb })
            else { return nil }
            return r
        }
        return v.count >= 24 ? med(v) : nil
    }

    static func mealBolusEff(_ ds: IADataset, _ t: Date) -> Double? {
        let g = ds.glucose(from: t, to: t.addingTimeInterval(3 * 3600))
        guard g.count >= 20, let pk = g.max(by: { $0.value < $1.value }),
              pk.date > t.addingTimeInterval(20 * 60), pk.date < t.addingTimeInterval(170 * 60),
              let iob = ds.iob(near: pk.date), iob >= 0.5, let isf = ds.profile.isf(at: pk.date), isf > 0 else { return nil }
        let after = ds.glucose(from: pk.date, to: pk.date.addingTimeInterval(150 * 60)).map(\.value)
        guard after.count >= 20, let mn = after.min() else { return nil }
        return min(200, max(0, (pk.value - mn) / (iob * isf) * 100))
    }

    /// Montées inexpliquées (UAM) : +40 mg/dL en 2 h sans glucides déclarés (1 h avant jusqu'au pic)
    static func uamEvents(_ ds: IADataset, from a: Date, to b: Date) -> [Date] {
        var out: [Date] = []
        var lastEv = Date.distantPast
        for p in ds.glucose(from: a, to: b) where p.date.timeIntervalSince(lastEv) > 3 * 3600 {
            let w = ds.glucose(from: p.date.addingTimeInterval(-2 * 3600), to: p.date)
            guard let mn = w.min(by: { $0.value < $1.value }), p.value - mn.value >= 40 else { continue }
            if !ds.carbs(from: mn.date.addingTimeInterval(-3600), to: p.date).contains(where: { $0.carbs >= 5 }) {
                out.append(mn.date)
                lastEv = p.date
            }
        }
        return out
    }

    /// Santé liée à l'âge : descend dès la pose, 100 % au départ, environ 30 % à la durée prévue, 0 % à 1,5 fois
    static func ageHealth(_ ageH: Double) -> Double {
        let n = nominalH
        if ageH <= n { return 100 - 70 * max(0, ageH) / n }
        return max(0, 30 - 30 * (ageH - n) / (0.5 * n))
    }

    /// Santé liée à l'efficacité : 100 % à l'efficacité normale ou mieux, 40 % (usé) au seuil, 0 % 20 points sous le seuil
    static func effHealth(_ e: Double) -> Double {
        let thr = wornEff
        if e >= 100 { return 100 }
        if e >= thr { return 40 + 60 * (e - thr) / (100 - thr) }
        return max(10, 40 - 30 * (thr - e) / 30) // 10 % à 30 points sous le seuil, jamais 0 : le site délivre encore
    }

    static let calcVersion = 18
    static let endFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.dateFormat = "EEEE d MMM 'à' HH'h'mm"; return f
    }()

    @discardableResult static func refresh() async -> IASiteGaugeResult {
        running = true
        defer { running = false }
        let now = Date()
        let ds = await IAData.load(days: 30)
        let st = learnStartup(ds, now: now)
        cachedStartup = (now, st)
        let thr = wornEff, nomH = nominalH
        guard let site = ds.siteChanges.last else {
            let r = IASiteGaugeResult(score: nil, site: nil, source: "inconnu", ageH: 0, lifeH: nomH, needRise: nil, cvRecent: nil,
                                      cvDay1: nil, computedAt: now, lines: ["Aucun changement de site connu sur 30 jours."])
            last = r
            return r
        }
        let fromPump = ds.pumpSiteChanges.contains { abs($0.timeIntervalSince(site)) < 6 * 3600 }
        let source = fromPump ? "amorçage de canule par la pompe" : "noté à la main"
        let ageH = now.timeIntervalSince(site) / 3600

        // Sites précédents (rétroactif, 30 jours) : besoin normal = début de phase stable (24 h après le démarrage)
        let sites = ds.siteChanges.sorted()
        var pastRaw: [(start: Date, end: Date, pts: [(t: Date, need: Double)], early: Double)] = []
        for (i, s0) in sites.enumerated() where i + 1 < sites.count {
            let e0 = sites[i + 1]
            guard e0.timeIntervalSince(s0) >= (st.hours + 30) * 3600 else { continue }
            let pts = series(ds, site: s0, end: e0, startupH: st.hours)
            let early = pts.filter { $0.t <= s0.addingTimeInterval((st.hours + 36) * 3600) }.map(\.need)
            if early.count >= 3, let m = med(early) { pastRaw.append((s0, e0, pts, m)) }
        }
        let cur = series(ds, site: site, end: now, startupH: st.hours)
        let curEarly = med(cur.filter { $0.t <= site.addingTimeInterval((st.hours + 36) * 3600) }.map(\.need))
        let refFromPast = pastRaw.count >= 2 ? med(pastRaw.map(\.early)) : nil
        let refNeed = refFromPast ?? (cur.count >= 3 ? curEarly : nil)
        let refSites = refFromPast != nil ? pastRaw.count : 0
        // Besoin normal à jeun : sites précédents (36 h après le démarrage), sinon début du site en cours
        let pastFast: [Double] = pastRaw.compactMap { p in
            let v = fastNeeds(ds, from: p.start.addingTimeInterval(st.hours * 3600), to: min(p.end, p.start.addingTimeInterval((st.hours + 36) * 3600))).map(\.need)
            return v.count >= 3 ? med(v) : nil
        }
        let refFast: Double? = pastFast.count >= 2 ? med(pastFast) : {
            let v = fastNeeds(ds, from: site.addingTimeInterval(st.hours * 3600), to: min(now, site.addingTimeInterval((st.hours + 36) * 3600))).map(\.need)
            return v.count >= 3 ? med(v) : nil
        }()

        // Démarrage habituel heure par heure (rétroactif) : efficacité sur 4 h de chaque site passé
        // rapportée à sa propre phase stable. Sert à distinguer un démarrage normal d'un site mauvais dès la pose.
        var expByH: [Int: Double] = [:]
        do {
            var acc: [Int: [Double]] = [:]
            for p in pastRaw {
                for h in 2 ... 16 {
                    let a = p.start.addingTimeInterval(Double(max(0, h - 4)) * 3600), b = p.start.addingTimeInterval(Double(h) * 3600)
                    if b < p.end, let n = need(ds, a, b) { acc[h, default: []].append(min(150, p.early / n * 100)) }
                }
            }
            for (h, v) in acc where v.count >= 2 { expByH[h] = med(v) }
        }
        func expected(_ h: Int) -> Double { expByH[h] ?? (st.excess.map { 100 / (1 + max(0, $0)) } ?? 85) }

        // Démarrage du site en cours : terminé quand l'efficacité sur 4 h revient à la normale (2 heures de suite),
        // au plus tard à une durée maximale (2 fois le démarrage appris, 12 h minimum)
        let maxStartH = max(12, 2 * st.hours)
        var startEndH: Double?
        var startEffNow: Double?
        var startAdjNow: Double? // efficacité corrigée : 100 % = démarrage aussi bon qu'un démarrage habituel à la même heure
        var badStartAt: Double?
        if let ref = refNeed {
            var ok = 0, bad = 0
            var h = 2.0
            while h <= min(ageH, maxStartH) {
                let a = site.addingTimeInterval(max(0, h - 4) * 3600), b = site.addingTimeInterval(h * 3600)
                if let n = need(ds, a, b) {
                    let e = min(150, ref / n * 100) // sur 4 h un repas pèse lourd : plafonné, indicatif
                    let adj = min(150, e / expected(Int(h)) * 100)
                    startEffNow = e
                    startAdjNow = adj
                    ok = e >= startupEff ? ok + 1 : 0
                    bad = h >= 3 && adj < startupBadEff ? bad + 1 : 0
                    if bad >= 2, badStartAt == nil { badStartAt = h }
                    if adj >= startupBadEff, badStartAt != nil, bad == 0 { badStartAt = nil } // redevenu correct
                    if ok >= 2 { startEndH = h; break }
                }
                h += 1
            }
        }
        let inStartup = startEndH == nil && ageH < maxStartH
        let curStartH = startEndH ?? (ageH >= maxStartH ? maxStartH : st.hours)
        let curS = series(ds, site: site, end: now, startupH: curStartH)

        var past: [IASitePast] = []
        if let ref = refNeed {
            for p in pastRaw {
                let es = p.pts.map { (t: $0.t, e: ref / $0.need * 100) }
                let worn = es.first { $0.e <= thr }
                var bs = false, bad = 0
                for h in 3 ... 12 {
                    let a = p.start.addingTimeInterval(Double(max(0, h - 4)) * 3600), b = p.start.addingTimeInterval(Double(h) * 3600)
                    guard b < p.end, let n = need(ds, a, b) else { continue }
                    bad = (ref / n * 100) / expected(h) * 100 < startupBadEff ? bad + 1 : 0
                    if bad >= 2 { bs = true; break }
                }
                var ps = IASitePast(start: p.start, hours: p.end.timeIntervalSince(p.start) / 3600,
                                    early: ref / p.early * 100, last: es.last?.e,
                                    minE: es.map(\.e).min(), hoursToWorn: worn.map { $0.t.timeIntervalSince(p.start) / 3600 })
                ps.badStart = bs
                past.append(ps)
            }
        }

        var lines = ["Site posé le \(IAFormat.dayTime.string(from: site)) (\(source)), il y a \(fmt(ageH))."]
        if let pp = ds.pumpSiteChanges.last {
            let h = Int(now.timeIntervalSince(pp) / 3600)
            lines.append("Âge de la canule selon la pompe (dernier amorçage) : \(h / 24) j \(h % 24) h.")
        }
        if st.sites >= 2 {
            var t = String(format: "Démarrage habituel appris sur %d sites : %.0f h", st.sites, st.hours)
            if let e = st.excess { t += String(format: ", besoin %@%.0f %% par rapport à la phase stable", e >= 0 ? "+" : "", e * 100) }
            lines.append(t + ".")
        } else {
            lines.append(String(format: "Démarrage : %.0f h par défaut (pas encore assez de sites complets pour l'apprendre).", st.hours))
        }
        if let ref = refNeed {
            lines.append(refSites >= 2
                ? String(format: "Efficacité normale = besoin médian de tes %d sites précédents en début de phase stable (%.0f %% du basal programmé).", refSites, ref * 100)
                : String(format: "Référence provisoire = début de phase stable de ce site (%.0f %% du basal programmé), en attendant 2 sites précédents complets.", ref * 100))
        }
        let ageH100 = ageHealth(ageH)

        // Phase 1 : démarrage, un besoin plus élevé est normal
        if inStartup {
            lines.append(String(format: "Démarrage en cours : il se termine quand l'efficacité revient à %.0f %% de la normale deux heures de suite, au plus tard après %.0f h. Un besoin plus élevé est habituel, ce n'est pas de l'usure.", startupEff, maxStartH))
            if let e = startEffNow {
                lines.append(String(format: "Efficacité du démarrage (4 dernières heures, indicatif, plafonnée à 150) : %.0f %% de la normale. Un repas ou un bolus récent la fait beaucoup varier.", e))
            }
            let badStart = badStartAt != nil
            var startScore = 100.0
            if let adj = startAdjNow {
                lines.append(String(format: "Comparé à un démarrage habituel à la même heure (%.0f %% attendu) : %.0f %%.", expected(Int(min(ageH, 16))), adj))
                if badStart {
                    startScore = effHealth(adj)
                    lines.append(String(format: "Démarrage anormal depuis %.0f h : le site absorbe nettement moins bien qu'un démarrage habituel. Site probablement mauvais dès la pose%@.",
                                        badStartAt ?? 0, startScore <= 40 ? ", à changer" : ", à surveiller"))
                }
            }
            var r = IASiteGaugeResult(score: Int(startScore.rounded()), site: site, source: source, ageH: ageH, lifeH: nomH, needRise: nil, cvRecent: nil,
                                      cvDay1: nil, computedAt: now, lines: lines, phase: badStart ? (startScore <= wornScore ? "Usé" : "Démarrage anormal") : "Démarrage", startupH: st.hours,
                                      startupExcess: st.excess, wearSites: nil, remainingH: badStart && startScore <= 40 ? 0 : nil)
            r.wornEff = thr
            r.refSites = refSites
            r.past = past
            r.ageHealthNow = ageH100
            r.efficiency = startEffNow
            r.healthSeries = [[site.timeIntervalSince1970, 100], [now.timeIntervalSince1970, 100]]
            r.v = calcVersion
            last = r
            return r
        }

        // Phase 2 / 3 : efficacité = besoin normal / besoin actuel
        if let e = startEndH {
            lines.append(String(format: "Démarrage terminé après %.0f h : efficacité revenue à la normale.", e))
        } else if ageH >= maxStartH {
            lines.append(String(format: "Démarrage arrêté à la durée maximale (%.0f h) sans retour complet à la normale.", maxStartH))
        }
        let effPts = refNeed.map { ref in curS.map { (t: $0.t, e: ref / $0.need * 100) } } ?? []
        let effNow = effPts.count >= 2 ? med(effPts.suffix(2).map(\.e)) : effPts.last?.e
        let recent = effPts.filter { $0.t >= now.addingTimeInterval(-24 * 3600) }
        let sl = slope(recent) // points par heure
        var etaEff: Double?
        if let e = effNow, let sl, sl < -0.2, e > thr { etaEff = (e - thr) / -sl }

        // Usure réelle ou repas mal déclaré : efficacité à jeun sur 24 h et montées inexpliquées
        let from24 = max(site.addingTimeInterval(curStartH * 3600), now.addingTimeInterval(-24 * 3600))
        let fastCur = fastNeeds(ds, from: site.addingTimeInterval(curStartH * 3600), to: now)
        let fastPts: [(t: Date, e: Double)] = refFast.map { ref in fastCur.map { (t: $0.t, e: min(200, ref / $0.need * 100)) } } ?? []
        let fast24 = fastPts.filter { $0.t >= from24 }.map(\.e)
        let fastEff = fast24.count >= 3 ? med(fast24) : nil
        let uam = uamEvents(ds, from: from24, to: now)
        // Montées à jeun : aucun glucide déclaré dans les 4 h avant (souvent la nuit). Sans repas, ce n'est pas une
        // erreur de déclaration : c'est le site qui n'absorbe plus bien.
        let uamFasting = uam.filter { d in !ds.carbs(from: d.addingTimeInterval(-4 * 3600), to: d.addingTimeInterval(1800)).contains(where: { $0.carbs >= 5 && !$0.isFPU }) }
        // Efficacité des bolus de repas : habitude apprise sur les sites précédents
        var pastB: [Double] = []
        for p in pastRaw {
            for m in cleanMeals(ds, from: p.start.addingTimeInterval(st.hours * 3600), to: p.end.addingTimeInterval(-4 * 3600)) {
                if let b = mealBolusEff(ds, m) { pastB.append(b) }
            }
        }
        let bNormal = pastB.count >= 4 ? med(pastB) : nil
        let bMeals = cleanMeals(ds, from: site.addingTimeInterval(curStartH * 3600), to: now.addingTimeInterval(-4 * 3600))
        let bSeries: [[Double]] = bMeals.compactMap { m in mealBolusEff(ds, m).map { [m.timeIntervalSince1970, $0] } }
        // Corrections (bolus sans repas) : habitude des sites précédents, puis médiane des 3 dernières du site en cours
        let pastC: [[Double]] = pastRaw.flatMap { p in corrections(ds, from: p.start.addingTimeInterval(st.hours * 3600), to: p.end) }
        let cSeries = corrections(ds, from: site.addingTimeInterval(curStartH * 3600), to: now)
        // 3 paramètres comparés à l'habitude : combien ça baisse, au bout de combien de temps, pendant combien de temps
        func rel(_ k: Int, inverse: Bool = false) -> Double? {
            guard pastC.count >= 3, let n = med(pastC.map { $0[k] }), n > 0, !cSeries.isEmpty,
                  let c = med(cSeries.suffix(3).map { $0[k] }) else { return nil }
            return min(150, inverse ? (c > 0 ? n / c * 100 : 150) : c / n * 100)
        }
        // Ratio de Trio : habitude (36 h après le démarrage des sites précédents) contre 12 dernières heures
        let pastR: [Double] = pastRaw.compactMap { p in trioRatio(ds, p.start.addingTimeInterval(st.hours * 3600), min(p.end, p.start.addingTimeInterval((st.hours + 36) * 3600))) }
        let ratioNormal = pastR.count >= 2 ? med(pastR) : trioRatio(ds, site.addingTimeInterval(curStartH * 3600), min(now, site.addingTimeInterval((curStartH + 24) * 3600)))
        let ratioNow = trioRatio(ds, max(site.addingTimeInterval(curStartH * 3600), now.addingTimeInterval(-12 * 3600)), now)
        let aMax = max(1.01, ds.profile.autosensMax) // max autosens réglé dans Trio
        let ratioRel: Double? = { guard let n = ratioNormal, n > 0, let c = ratioNow else { return nil }; return c / n }()
        let corrRel = rel(1) // baisse
        let corrDelayRel = rel(2, inverse: true) // délai : plus long = moins bien
        let corrDurRel = rel(3) // durée : plus courte = moins bien
        let cNow = cSeries.suffix(3)
        let corrDelay = cNow.isEmpty ? nil : med(cNow.map { $0[2] }), corrDur = cNow.isEmpty ? nil : med(cNow.map { $0[3] })
        let bolusRel: Double? = {
            guard let n = bNormal, n > 0, bSeries.count >= 2, let c = med(bSeries.suffix(5).map { $0[1] }) else { return nil }
            return c / n * 100
        }()

        var diag = "Indéterminé"
        var diagBy = "" // à jeun ou bolus
        if let e = effNow {
            if e >= 95 { diag = "Normal" }
            else if let f = fastEff { diag = f < 90 ? "Usure probable" : f >= 95 ? "Déclaration repas" : "Indéterminé"; diagBy = "jeun" }
            // 2 montées ou plus sans aucun repas : usure, quoi que disent les bolus
            if diag != "Usure probable", uamFasting.count >= 2 { diag = "Usure probable"; diagBy = "nuit" }
            if diag != "Usure probable", let c = ratioNow, c > 1 + 0.6 * (aMax - 1) { diag = "Usure probable"; diagBy = "ratio" }
            if diag != "Usure probable", let c = corrRel, c < 75 || (corrDelayRel ?? 100) < 70 || (corrDurRel ?? 100) < 70 {
                _ = c; diag = "Usure probable"; diagBy = "corrections"
            }
            // L'efficacité des bolus varie trop d'un repas à l'autre (estimation, gras, activité) : elle ne tranche plus.
            // Sans montée à jeun ni mesure à jeun nette, des montées après repas seulement orientent vers la déclaration.
            if diag == "Indéterminé", fastEff == nil, uamFasting.isEmpty, !uam.isEmpty, e >= thr - 20 { diag = "Déclaration repas"; diagBy = "repas" }
        }
        // Santé liée à l'efficacité. L'efficacité affichée reste toujours la mesure réelle (accueil et fiche identiques).
        // Repas mal déclaré : jugé sur l'efficacité à jeun si mesurée, sinon baisse comptée à moitié ; pas de fin anticipée.
        // Même règle pour la note actuelle et pour la projection de la fin
        let hOf: (Double) -> Double = { e in
            guard diag == "Déclaration repas" else { return effHealth(e) }
            if diagBy == "jeun", let f = fastEff { return effHealth(max(f, e)) }
            return 100 - (100 - effHealth(e)) * 0.3
        }
        let effH: Double? = effNow.map { hOf($0) }

        // L'âge n'entre pas dans la note : seulement l'efficacité réelle (et le yoyo)
        var health = 100.0
        if let e = effNow, let eh = effH {
            health = eh
            lines.append(String(format: "Efficacité : %.0f %% de la normale (12 dernières heures). Usé à partir de %.0f %%.", e, thr))
            if let sl {
                lines.append(String(format: "Tendance sur 24 h : %@%.1f point par heure (%@%.0f par jour).", sl >= 0 ? "+" : "", sl, sl >= 0 ? "+" : "", sl * 24))
            }
            if let f = fastEff {
                lines.append(String(format: "Efficacité à jeun (nuit et hors repas, 24 h) : %.0f %% de la normale.", f))
            } else {
                lines.append("Efficacité à jeun : pas assez de périodes de 4 h sans repas ni bolus sur 24 h pour la mesurer.")
            }
            if !uam.isEmpty {
                lines.append(String(format: "%d montée%@ sans glucides déclarés sur 24 h (repas oublié ou sous-estimé ?).", uam.count, uam.count > 1 ? "s" : ""))
            }
            switch (diag, diagBy) {
            case ("Usure probable", "jeun"): lines.append("Diagnostic : usure probable, l'efficacité baisse aussi à jeun.")
            case ("Usure probable", "ratio"): lines.append(String(format: "Diagnostic : usure probable, Trio applique un ratio %.2f, proche de ton max %.2f : il pousse plus d'insuline pour tenir la glycémie.", ratioNow ?? 1, ds.profile.autosensMax))
            case ("Usure probable", "corrections"): lines.append("Diagnostic : usure probable, tes corrections sans repas agissent moins bien que d'habitude.")
            case ("Usure probable", "nuit"): lines.append(String(format: "Diagnostic : usure probable, %d montées sans aucun repas dans les 4 h avant (souvent la nuit).", uamFasting.count))
            case ("Usure probable", _): lines.append("Diagnostic : usure probable, les bolus de repas font moins baisser que d'habitude.")
            case ("Déclaration repas", "jeun"): lines.append("Diagnostic : plutôt une déclaration des repas. À jeun le site est normal, la baisse vient des repas ou des montées non déclarées. Pas compté comme usure.")
            case ("Déclaration repas", _): lines.append("Diagnostic : plutôt une déclaration des repas. Montées seulement après les repas, aucune à jeun ; à jeun pas mesurable : baisse comptée à 30 %.")
            case ("Indéterminé", _): lines.append("Diagnostic : baisse d'efficacité, cause indéterminée. Comptée en entier par prudence.")
            default: break
            }
            lines.append(String(format: "Santé efficacité %.0f %%.", eh))
        } else {
            lines.append("Efficacité : pas encore assez de données après le démarrage (12 h nécessaires).")
            lines.append("Santé : 100 % en attendant une mesure d'efficacité.")
        }
        // Yoyo après les repas : normale = médiane des repas en phase stable des sites précédents
        var pastY: [Double] = []
        for p in pastRaw {
            for m in cleanMeals(ds, from: p.start.addingTimeInterval(st.hours * 3600), to: p.end.addingTimeInterval(-5 * 3600)) {
                if let y = mealYoyo(ds, m) { pastY.append(y) }
            }
        }
        let yNormal = pastY.count >= 4 ? (med(pastY) ?? 20) : 20
        let curMeals = cleanMeals(ds, from: site.addingTimeInterval(curStartH * 3600), to: now.addingTimeInterval(-5 * 3600))
        let ySeries: [[Double]] = curMeals.compactMap { m in mealYoyo(ds, m).map { [m.timeIntervalSince1970, $0] } }
        let yNow = ySeries.count >= 2 ? med(ySeries.suffix(3).map { $0[1] }) : nil
        // Yoyo modéré par l'efficacité des bolus : si l'insuline fait baisser comme d'habitude,
        // les rebonds viennent plutôt du repas (dose ou déclaration) que du site
        var yWeight: Double = bolusRel.map { $0 >= 90 ? 0.65 : 1 } ?? 1 // indicatif : allège le yoyo au plus à 65 %
        // Yoyo très au-dessus de la normale ou usure probable : il compte quand même
        if let y = yNow {
            if y > yNormal + 140 { yWeight = max(yWeight, 0.65) } else if y > yNormal + 100 { yWeight = max(yWeight, 0.5) }
        }
        if diag == "Usure probable" { yWeight = 1 }
        let yHealth = yNow.map { 100 - (100 - yoyoHealth($0, normal: yNormal)) * yWeight }
        if let y = yNow, let yh = yHealth {
            health = min(health, yh)
            lines.append(String(format: "Yoyo après les repas : %.0f mg/dL de rebonds (médiane des 3 derniers repas), normale %.0f%@. Santé yoyo %.0f %%.",
                                y, yNormal, pastY.count >= 4 ? String(format: " sur %d repas de tes sites précédents", pastY.count) : " (valeur de départ)", yh))
        } else {
            lines.append("Yoyo après les repas : pas encore 2 repas exploitables depuis la fin du démarrage.")
        }
        if let b = bolusRel {
            lines.append(String(format: "Efficacité des bolus (indicatif, médiane des 5 derniers repas) : %.0f %% de ton habitude. Yoyo compté à %.0f %%.", b, yWeight * 100))
        } else {
            lines.append("Efficacité des bolus : pas encore assez de repas (ou d'historique) pour comparer, yoyo compté en entier.")
        }
        if let c = ratioNow {
            let n = ratioNormal ?? c, r = ratioRel ?? 1
            let pos = c <= 1 ? "côté « marche mieux »" : String(format: "%.0f %% du chemin vers ton max %.2f", min(100, (c - 1) / (aMax - 1) * 100), aMax)
            lines.append(String(format: "Ratio appliqué par Trio (à jeun, 12 dernières h, glycémie 80 à 160) : %.2f (min %.2f, max %.2f), %@. Habituellement %.2f (%@%.0f %%).",
                                c, ds.profile.autosensMin, aMax, pos, n, r >= 1 ? "+" : "", (r - 1) * 100))
        }
        if let a = corrRel {
            lines.append(String(format: "Corrections sans repas (3 dernières) : baisse %.0f %% de l'habitude, commence à baisser après %.0f min (%@), baisse pendant %.0f min (%@).",
                                a, corrDelay ?? 0, corrDelayRel.map { $0 >= 95 ? "normal" : $0 >= 75 ? "un peu lent" : "lent" } ?? "?",
                                corrDur ?? 0, corrDurRel.map { $0 >= 95 ? "normal" : $0 >= 75 ? "un peu court" : "court" } ?? "?"))
        } else if !cSeries.isEmpty {
            lines.append("Corrections sans repas : pas encore assez d'historique sur tes sites précédents pour comparer.")
        }
        // ── Note simple : (performance du site) × (facteur d'âge), jamais sous 10 % ──
        // Performance = moyenne pondérée des signaux, en donnant le plus de poids à ce qui ne dépend pas
        // de la déclaration des glucides (à jeun, montées sans repas). Repas et yoyo comptent moins.
        let sFast: Double? = fastEff.map { effHealth($0) }
        let sEff: Double = effNow.map { effHealth($0) } ?? 100
        let sUam: Double = max(40, 100 - 15 * Double(uamFasting.count)) // chaque montée sans repas sur 24 h : −15
        let sYoyo: Double = yHealth ?? 100
        var parts: [(Double, Double)] = [(sEff, 0.2), (sUam, 0.3), (sYoyo, 0.2)]
        if let f = sFast { parts.append((f, 0.3)) } else { parts[1].1 += 0.15; parts[0].1 += 0.15 }
        // Corrections sans repas : signal fort quand il existe (100 % = comme sur tes sites précédents)
        func sc(_ r: Double) -> Double { r >= 100 ? 100 : r >= 75 ? 40 + 60 * (r - 75) / 25 : max(10, 40 - 30 * (75 - r) / 30) }
        let sCorr: Double? = corrRel.map { a in
            0.5 * sc(a) + 0.25 * sc(corrDelayRel ?? a) + 0.25 * sc(corrDurRel ?? a)
        }
        if let c = sCorr { parts.append((c, 0.35)) }
        // Ratio appliqué par Trio, sur l'échelle des réglages de chacun (autosens min / max) :
        // 1 = normal ; sous 1 jusqu'au min = marche mieux (100) ; au-dessus, de 1 jusqu'au max = marche de plus en plus mal (→ 10)
        let sRatio: Double? = ratioNow.map { r in r <= 1 ? 100 : max(10, 100 - 90 * min(1, (r - 1) / (aMax - 1))) }
        if let r = sRatio { parts.append((r, 0.25)) }
        let perf = parts.reduce(0.0) { $0 + $1.0 * $1.1 } / parts.reduce(0.0) { $0 + $1.1 }
        // Âge : multiplie le reste, 1 jusqu'à la moitié de la durée cible, 0,85 à la cible, 0,7 à 1,5 fois
        let n = nominalH
        let ageF = ageH <= 0.5 * n ? 1 : max(0.6, 1 - 0.15 * (ageH - 0.5 * n) / (0.5 * n))
        health = max(10, perf * ageF)
        lines.append(String(format: "Note = performance %.0f %% × âge %.2f = %.0f %%. Performance : %@montées sans repas %.0f, efficacité %.0f, yoyo %.0f.",
                            perf, ageF, health, (sRatio.map { String(format: "compensation Trio %.0f, ", $0) } ?? "") + (sFast.map { String(format: "à jeun %.0f, ", $0) } ?? "") + (sCorr.map { String(format: "corrections sans repas %.0f, ", $0) } ?? ""), sUam, sEff, sYoyo))

        // Note affichée : calcul toutes les heures, moyenne pondérée des dernières heures (les plus récentes pèsent plus),
        // et jamais de remontée sur un même site (seul un changement remet à 100 %).
        // Remise à zéro si un réglage change, pour que le nouveau réglage s'applique.
        let rawHealth = health
        let win = smoothH
        let sig = String(format: "%.0f-%.0f-%.0f-%.0f-%d", thr, wornScore, startupEff, win, calcVersion)
        let histKey = "iaplus.site.healthHist"
        var pts: [[Double]] = []
        var shownPrev: Double?
        if let m = UserDefaults.standard.dictionary(forKey: histKey), let ms = m["site"] as? Double,
           m["sig"] as? String == sig, abs(ms - site.timeIntervalSince1970) < 60
        {
            pts = (m["pts"] as? [[Double]]) ?? []
            shownPrev = m["shown"] as? Double
        }
        let nowTs = now.timeIntervalSince1970
        if let last = pts.last, nowTs - last[0] < 50 * 60 { pts[pts.count - 1] = [last[0], rawHealth] } else { pts.append([nowTs, rawHealth]) }
        pts = pts.filter { nowTs - $0[0] <= win * 3600 + 60 }
        var wSum = 0.0, hSum = 0.0
        for p in pts {
            let w = 1 - 0.5 * min(1, (nowTs - p[0]) / (win * 3600)) // 1 pour le calcul actuel, 0,5 pour le plus ancien
            wSum += w; hSum += w * p[1]
        }
        let smooth = wSum > 0 ? hSum / wSum : rawHealth
        // Juste après le démarrage (pendant le temps du lissage), la note peut encore bouger dans les deux sens
        let settling = ageH < curStartH + win
        health = settling ? smooth : min(shownPrev ?? smooth, smooth)
        UserDefaults.standard.set(["site": site.timeIntervalSince1970, "sig": sig, "pts": pts, "shown": health], forKey: histKey)
        lines.append(String(format: "Note affichée %.0f %% : moyenne pondérée de %d calcul%@ horaire%@ sur %.0f h (calcul du moment %.0f %%), sans remontée sur ce site.",
                            health, pts.count, pts.count > 1 ? "s" : "", pts.count > 1 ? "s" : "", win, rawHealth))

        // Fin estimée : la note descend-elle vers 40 % (usé) au rythme de la tendance d'efficacité ?
        var remaining: Double?
        var endWhy = ""
        let ws = wornScore // seuil d'usure réglé sur la note globale
        // Pente des calculs horaires (note brute) : si elle baisse, on projette jusqu'au seuil d'usure de la note
        if pts.count >= 3, health > ws {
            let xs = pts.map { ($0[0] - pts[0][0]) / 3600 }, ys = pts.map { $0[1] }
            let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
            let den = zip(xs, xs).reduce(0.0) { $0 + ($1.0 - mx) * ($1.1 - mx) }
            if den > 0 {
                let slopeH = zip(xs, ys).reduce(0.0) { $0 + ($1.0 - mx) * ($1.1 - my) } / den
                if slopeH < -0.05 { remaining = min(240, (health - ws) / -slopeH); endWhy = "selon la baisse des derniers calculs horaires" }
            }
        }
        if remaining == nil, let e = effNow, let sl, sl < -0.2, health > ws {
            let rate = (hOf(e) - hOf(e + sl)) * 0.35 * ageF // l'efficacité ne pèse qu'une partie de la note
            if rate > 0.05 { remaining = min(240, (health - ws) / rate); endWhy = "selon la baisse d'efficacité actuelle" }
        }
        // Sinon : l'âge continue de faire baisser la note (projection sans plancher : −0,15 par demi-cible)
        if remaining == nil, health > ws {
            let target = ws / max(1, perf) // facteur d'âge qui donnerait le seuil
            let hAt = target >= 0.85 ? 0.5 * n + (1 - target) / 0.15 * 0.5 * n : n + (0.85 - target) / 0.15 * 0.5 * n
            if hAt > ageH { remaining = min(240, hAt - ageH); endWhy = "avec l'âge du site, à performance égale" }
        }
        if remaining == nil, health > ws {
            let reached = past.compactMap(\.hoursToWorn)
            if reached.count >= 2, let m = med(reached), m > ageH { remaining = m - ageH; endWhy = "selon la durée de tes sites précédents" }
        }
        // Un site ne s'améliore pas avec le temps : jamais de fin au-delà de 1,5 fois la cible
        if !(health <= ws) {
            let cap = max(0, 1.5 * n - ageH)
            if remaining == nil || remaining! > cap { remaining = cap; endWhy = "au plus tard à 1,5 fois la durée cible" }
        }
        _ = etaEff
        let yoyoWorn = (yHealth ?? 100) <= 40
        _ = yoyoWorn
        let worn = health <= ws
        if worn {
            lines.append(yoyoWorn ? "Trop de yoyo après les repas : site probablement usé, à changer."
                : String(format: "Site usé (note à %.0f %% ou moins) : à changer.", ws))
        } else if let rem = remaining {
            lines.append(String(format: "Fin estimée dans environ %@ (vers le %@), %@.", fmt(rem),
                                IAFormat.dayTime.string(from: now.addingTimeInterval(rem * 3600)), endWhy))
        } else {
            lines.append("Pas de fin estimée : la note ne baisse pas et pas assez de sites précédents.")
        }
        if !past.isEmpty {
            let reached = past.compactMap(\.hoursToWorn)
            if reached.count >= 2, let m = med(reached) {
                lines.append(String(format: "Tes sites précédents : seuil d'usure atteint vers %@ (médiane de %d sites sur %d).", fmt(m), reached.count, past.count))
            }
        }
        // Séries pour les graphiques : santé globale, variabilité glycémique (indicative, non comptée)
        // Historique reconstruit comme la note : efficacité × âge, lissée, libre pendant le démarrage
        // (+ le temps du lissage), puis jamais de remontée.
        var hSeries: [[Double]] = [[site.timeIntervalSince1970, 100]]
        var lastRaw: [Double] = []
        var low = 100.0
        let freeUntil = site.addingTimeInterval((curStartH + win) * 3600)
        for p in effPts {
            let a = p.t.timeIntervalSince(site) / 3600
            let af = a <= 0.5 * n ? 1 : max(0.6, 1 - 0.15 * (a - 0.5 * n) / (0.5 * n))
            let raw = max(10, (0.35 * effHealth(p.e) + 0.65 * 100) * af) // l'efficacité seule ne pèse qu'une part de la note
            lastRaw.append(raw); if lastRaw.count > max(1, Int(win / 2)) { lastRaw.removeFirst() } // points toutes les 2 h
            let sm = lastRaw.reduce(0, +) / Double(lastRaw.count)
            if p.t < freeUntil { low = sm } else { low = min(low, sm) }
            hSeries.append([p.t.timeIntervalSince1970, low])
        }
        hSeries.append([now.timeIntervalSince1970, health])
        let cvS: [[Double]] = curS.compactMap { p in cv(ds, p.t.addingTimeInterval(-12 * 3600), p.t).map { [p.t.timeIntervalSince1970, $0] } }
        let normalCV = med(pastRaw.compactMap { p in
            cv(ds, p.start.addingTimeInterval(st.hours * 3600), p.start.addingTimeInterval((st.hours + 24) * 3600))
        })
        var r = IASiteGaugeResult(score: Int(health.rounded()), site: site, source: source, ageH: ageH, lifeH: nomH,
                                  needRise: effNow.map { 100 / $0 - 1 }, cvRecent: nil, cvDay1: nil, computedAt: now, lines: lines,
                                  phase: worn ? "Usé" : "En marche", startupH: curStartH, startupExcess: st.excess, wearSites: nil,
                                  remainingH: worn ? 0 : remaining)
        r.efficiency = effNow
        r.wornEff = thr
        r.trendPerH = sl
        r.refSites = refSites
        r.series = effPts.map { [$0.t.timeIntervalSince1970, $0.e] }
        r.healthSeries = hSeries
        r.cvSeries = cvS
        r.normalCV = normalCV
        r.cvNow = cvS.last?[1]
        r.ageHealthNow = ageH100
        r.yoyoSeries = ySeries
        r.yoyoNow = yNow
        r.yoyoNormal = yNormal
        r.yoyoHealthNow = yHealth
        r.past = past
        r.fastEff = fastEff
        r.fastSeries = fastPts.map { [$0.t.timeIntervalSince1970, $0.e] }
        r.uam24 = uam.count
        r.diagnosis = effNow == nil ? nil : diag
        r.bolusEffRel = bolusRel
        r.bolusEffSeries = bNormal.map { n in bSeries.map { [$0[0], $0[1] / n * 100] } } ?? []
        r.yoyoWeight = yWeight
        r.effHealthNow = effH
        r.trioRatio = ratioNow
        r.trioRatioMin = ds.profile.autosensMin
        r.trioRatioMax = ds.profile.autosensMax
        r.v = calcVersion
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
                Image(systemName: result?.phase == "Démarrage" ? "hourglass"
                    : result?.phase == "Démarrage anormal" ? "exclamationmark.triangle.fill" : "bandage.fill")
                    .font(.callout)
                    .foregroundStyle(result?.phase == "Démarrage" ? Color.blue
                        : result?.phase == "Démarrage anormal" ? Color.orange : IASiteGauge.color(result?.score))
                // Efficacité par rapport à la normale (sinon santé selon l'âge)
                // Démarrage : sablier + efficacité du démarrage (ou « démarr. »), sur une seule ligne
                Text(result?.score.map { "\($0) %" } ?? "Site ?") // même chiffre que « Santé du site » dans la fiche, démarrage compris
                    .font(.callout).fontWeight(.bold).fontDesign(.rounded)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize()
                // Posé depuis X j (se met à jour seul) ; « à changer » si usé
                if let site = result?.site {
                    let worn = result?.phase == "Usé"
                    // « 3.3/1.0 j » : âge / durée restante estimée (recalée depuis le dernier calcul)
                    let age = Date().timeIntervalSince(site) / 3600
                    let rem = result.flatMap { r in r.remainingH.map { max(0, $0 - Date().timeIntervalSince(r.computedAt) / 3600) } }
                    let txt = rem.map { r in age >= 24 && r >= 24 ? String(format: "%.1f/%.1f j", age / 24, r / 24)
                        : "\(IASiteGauge.fmt(age))/\(IASiteGauge.fmt(r))" } ?? IASiteGauge.fmt(age)
                    Text(worn ? "à changer" : (result?.phase == "Démarrage" ? IASiteGauge.fmt(age) : txt))
                        .font(.caption).bold()
                        .foregroundStyle(worn ? Color.red : Color.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Santé du site de perfusion"))
        .onReceive(Foundation.NotificationCenter.default.publisher(for: .iaSiteGaugeChanged)) { _ in result = IASiteGauge.last }
        .onReceive(Timer.publish(every: 120, on: .main, in: .common).autoconnect()) { _ in
            result = IASiteGauge.last
            IASiteGauge.refreshIfStale()
        }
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
    private static var lastSiteCheck = Date.distantPast
    private static var observer: NSObjectProtocol?

    static func start() {
        guard !started else { return }
        started = true
        IARileyBattery.start()
        observer = Foundation.NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave, object: nil, queue: .main
        ) { _ in
            // Changement de site : vérifié toutes les 2 minutes (lecture très légère du dernier amorçage)
            if Date().timeIntervalSince(lastSiteCheck) > 120 {
                lastSiteCheck = Date()
                IASiteGauge.refreshIfStale()
            }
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
    @State private var wornEff = IASiteGauge.wornEff
    @State private var wornScore = IASiteGauge.wornScore
    @State private var nominalH = IASiteGauge.nominalH
    @State private var recalcTask: Task<Void, Never>?
    @State private var smoothH = IASiteGauge.smoothH
    @State private var startupEff = IASiteGauge.startupEff
    @State private var startupBadEff = IASiteGauge.startupBadEff
    @State private var status = IASiteAlertSettings.lastCheckText
    @State private var checking = false

    @State private var gauge = IASiteGauge.last
    @State private var refreshing = false

    /// Recalcul automatique 1 s après le dernier changement de réglage (le seuil change la note et la fin estimée)
    private func recalcSoon() {
        recalcTask?.cancel()
        recalcTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            refreshing = true
            gauge = await IASiteGauge.refresh()
            refreshing = false
        }
    }

    private func diagText() -> String {
        let u = gauge?.uam24.map { $0 > 0 ? " · \($0) montée\($0 > 1 ? "s" : "") non déclarée\($0 > 1 ? "s" : "") sur 24 h" : "" } ?? ""
        switch gauge?.diagnosis {
        case "Usure probable": return "usure probable" + u
        case "Déclaration repas": return "plutôt repas mal déclarés, pas d'usure" + u
        case "Indéterminé": return "cause indéterminée" + u
        case "Normal": return "site normal" + u
        default: return "après le démarrage"
        }
    }

    private func remainingText() -> String {
        guard let g = gauge, let r0 = g.remainingH else { return "" }
        let rem = max(0, r0 - Date().timeIntervalSince(g.computedAt) / 3600)
        return rem <= 0 ? "à changer" : "reste ≈ " + IASiteGauge.fmt(rem)
    }

    /// Projection de la santé jusqu'à la fin estimée (descente linéaire vers 40 %)
    private func projection() -> [[Double]]? {
        guard let g = gauge, let r = g.remainingH, r > 0, let h = g.score else { return nil }
        let now = Date().timeIntervalSince1970
        return [[now, Double(h)], [now + r * 3600, 40]]
    }

    /// Courbe de santé selon l'âge, de la pose à 1,5 fois la durée prévue
    private func ageCurve() -> [[Double]] {
        guard let site = gauge?.site else { return [] }
        let n = IASiteGauge.nominalH
        return stride(from: 0.0, through: 1.5 * n, by: max(1, n / 48)).map {
            [site.timeIntervalSince1970 + $0 * 3600, IASiteGauge.ageHealth($0)]
        }
    }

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
                        Text(gauge?.phase.map { "État : \($0)" } ?? "").font(.caption).foregroundStyle(.secondary)
                        if let g = gauge { Text("Calculé le \(IAFormat.dayTime.string(from: g.computedAt))").font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                // Fin estimée bien visible : jour, heure et durée restante (quand l'efficacité baisse)
                if let g = gauge, g.site != nil {
                    let posed = g.site.map { IASiteGauge.fmt(Date().timeIntervalSince($0) / 3600) } ?? "?"
                    if g.phase == "Usé" {
                        Label("Site à changer (posé depuis \(posed))", systemImage: "exclamationmark.circle.fill")
                            .font(.subheadline).bold().foregroundStyle(.red)
                    } else if let r0 = g.remainingH, g.phase != "Démarrage" {
                        let rem = max(0, r0 - Date().timeIntervalSince(g.computedAt) / 3600)
                        let end = Date().addingTimeInterval(rem * 3600)
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Fin estimée : \(IASiteGauge.endFmt.string(from: end))", systemImage: "calendar.badge.clock")
                                .font(.subheadline).bold()
                            Text("Reste environ \(IASiteGauge.fmt(rem)) · posé depuis \(posed)").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Pas de fin estimée", systemImage: "calendar")
                                .font(.subheadline).bold()
                            Text(g.phase == "Démarrage" ? "Démarrage en cours · posé depuis \(posed)"
                                : "Performance stable, fin au-delà de 1,5 fois la cible · posé depuis \(posed)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                DisclosureGroup("Détail du calcul") {
                    ForEach(gauge?.lines ?? [], id: \.self) { Text($0).font(.caption) }
                }
                .font(.subheadline)
                Button {
                    Task {
                        refreshing = true
                        gauge = await IASiteGauge.refresh()
                        refreshing = false
                    }
                } label: { HStack { Text("Recalculer maintenant"); Spacer(); if refreshing { ProgressView() } } }
            } header: { Text("Santé du site") } footer: {
                Text("Note = performance du site × facteur d'âge, jamais sous 10 % ni en remontée. Recalcul automatique toutes les heures (note lissée, sans remontée), et dès qu'un amorçage de canule est fait depuis la pompe (même information que « Âge de la canule » dans les réglages de la pompe).")
            }

            // Jauge globale puis détail par paramètre ; un appui ouvre le graphique dans le temps
            Section {
                NavigationLink {
                    IASiteParamDetail(title: "Santé globale", unit: "%", points: gauge?.healthSeries ?? [], domain: 0 ... 100,
                                      lines: [("Usé", IASiteGauge.wornScore, .red)], projection: projection(),
                                      text: "Note = performance × âge, lissée et sans remontée après le démarrage. Avant la dernière mesure, l'historique est reconstruit à partir de l'efficacité seule (approximation). En pointillé : projection jusqu'à la fin estimée.")
                } label: {
                    IASiteCursor(title: "Santé globale", value: gauge?.score.map { Double($0) }, domain: 0 ... 100,
                                 zones: [(IASiteGauge.wornScore, .red), (max(IASiteGauge.wornScore, 70), .orange), (100, .green)], center: nil,
                                 valueText: gauge?.score.map { "\($0) %" } ?? "?",
                                 detail: remainingText(), big: true)
                }
                // Âge : indicatif seulement, n'entre pas dans la note. Cible 4 j, orange 1/2 j avant et après.
                let nD = IASiteGauge.nominalH / 24
                let ageD = gauge?.site.map { Date().timeIntervalSince($0) / 86400 }
                IASiteCursor(title: "Âge", value: ageD.map { min($0, nD * 1.5) }, domain: 0 ... (nD * 1.5),
                             zones: [(nD - 0.5, .green), (nD + 0.5, .orange), (nD * 1.5, .red)], center: nD,
                             valueText: ageD.map { String(format: "%.1f j", $0) } ?? "?",
                             detail: String(format: "cible %.0f j · multiplie la note (×0,85 à la cible)", nD))
                NavigationLink {
                    IASiteParamDetail(title: "Efficacité vs normale", unit: "%", points: gauge?.series ?? [], domain: 50 ... 150,
                                      lines: [("Normale", 100, .secondary), ("Usé", gauge?.wornEff ?? IASiteGauge.wornEff, .red)], projection: nil,
                                      text: "Besoin d'insuline normal ÷ besoin actuel, sur 12 h glissantes. 100 % = comme tes sites habituels en début de phase stable. Mesurée après le démarrage.")
                } label: {
                    let thr = gauge?.wornEff ?? IASiteGauge.wornEff
                    IASiteCursor(title: "Efficacité (sensibilité réelle)", value: gauge?.efficiency, domain: (thr - 15) ... (215 - thr),
                                 zones: [(thr, .red), (thr + (100 - thr) / 2, .orange), (215 - thr, .green)], center: 100,
                                 valueText: gauge?.efficiency.map { String(format: gauge?.phase == "Démarrage" ? "démarrage %.0f %%" : "%.0f %%", $0) } ?? (gauge?.phase == "Démarrage" ? "démarrage" : "?"),
                                 detail: gauge?.trendPerH.map { String(format: "tendance %@%.0f pts/jour", $0 >= 0 ? "+" : "", $0 * 24) } ?? "normale au centre")
                }
                NavigationLink {
                    IASiteParamDetail(title: "Efficacité à jeun", unit: "%", points: gauge?.fastSeries ?? [], domain: 50 ... 150,
                                      lines: [("Normale", 100, .secondary), ("Usé", gauge?.wornEff ?? IASiteGauge.wornEff, .red)], projection: nil,
                                      text: "Même calcul que l'efficacité, mais seulement sur des périodes de 4 h sans glucides, sans bolus manuel et sans montée inexpliquée (souvent la nuit). Un site usé baisse aussi ici. Si elle reste normale alors que l'efficacité globale baisse, la cause est plutôt des repas oubliés ou sous-estimés : pas d'alerte d'usure dans ce cas.")
                } label: {
                    let thr = gauge?.wornEff ?? IASiteGauge.wornEff
                    IASiteCursor(title: "Efficacité à jeun", value: gauge?.fastEff, domain: (thr - 15) ... (215 - thr),
                                 zones: [(thr, .red), (thr + (100 - thr) / 2, .orange), (215 - thr, .green)], center: 100,
                                 valueText: gauge?.fastEff.map { String(format: "%.0f %%", $0) } ?? "?",
                                 detail: diagText())
                }
                NavigationLink {
                    let n = gauge?.yoyoNormal ?? 20
                    IASiteParamDetail(title: "Yoyo après les repas", unit: "mg/dL", points: gauge?.yoyoSeries ?? [], domain: 0 ... max(200, n + 160),
                                      lines: [("Normale", n, .secondary), ("Usé", n + 80, .red)], projection: nil,
                                      text: "Pour chaque repas (au moins 10 g avec bolus, sans autre repas dans les 4 h) : somme des rebonds de 25 mg/dL ou plus dans les 5 h, au-delà de la montée et de la descente normales du repas. Un site qui absorbe mal donne souvent plus de yoyo. Normale apprise sur les repas de tes sites précédents. Compte dans la santé globale (médiane des 3 derniers repas).")
                } label: {
                    let n = gauge?.yoyoNormal ?? 20
                    IASiteCursor(title: "Yoyo après les repas", value: gauge?.yoyoNow.map { max(0, 2 * (n + 40) - $0) }, domain: (n - 40) ... (n + 120),
                                 zones: [(n, .red), (n + 60, .orange), (n + 120, .green)], center: nil,
                                 valueText: gauge?.yoyoNow.map { String(format: "%.0f mg/dL", $0) } ?? "?",
                                 detail: gauge?.yoyoHealthNow.map { h in
                                     let w = gauge?.yoyoWeight ?? 1
                                     return String(format: "santé yoyo %.0f %%, normale %.0f mg/dL", h, n)
                                         + (w < 1 ? String(format: " · compté à %.0f %% (bolus efficaces)", w * 100) : "")
                                 } ?? "pas encore 2 repas exploitables")
                }
                // Autosens / ISF dynamique de Trio, sur l'échelle de tes réglages (1 = normal)
                let rMin = min(0.99, gauge?.trioRatioMin ?? 0.7), rMax = max(1.01, gauge?.trioRatioMax ?? 1.2)
                IASiteCursor(title: "Compensation de Trio (autosens)", value: gauge?.trioRatio.map { min(max($0, rMin), rMax) }, domain: rMin ... rMax,
                             zones: [(1, .green), (1 + 0.6 * (rMax - 1), .orange), (rMax, .red)], center: 1,
                             valueText: gauge?.trioRatio.map { String(format: "%.2f", $0) } ?? "?",
                             detail: gauge?.trioRatio != nil ? String(format: "à jeun, glycémie 80 à 160 · min %.2f, max %.2f", rMin, rMax)
                                 : "pas assez de mesures à jeun entre 80 et 160 sur 12 h")
                NavigationLink {
                    IASiteParamDetail(title: "Efficacité des bolus", unit: "%", points: gauge?.bolusEffSeries ?? [], domain: 0 ... 250,
                                      lines: [("Habitude", 100, .secondary), ("Faible", 75, .red)], projection: nil,
                                      text: "Pour chaque repas : baisse de la glycémie dans les 2 h 30 après le pic, rapportée à l'insuline active au pic, comparée à tes repas des sites précédents (100 % = comme d'habitude). Une mesure seule varie beaucoup d'un repas à l'autre (gras, activité, glucides mal estimés) : la valeur retenue est la médiane des 5 derniers repas. Indicatif seulement : elle ne décide pas du diagnostic, elle allège au plus le yoyo à 65 %.",
                                      current: gauge?.bolusEffRel.map { String(format: "%.0f %% (médiane des 5 derniers repas)", $0) }, perEvent: true)
                } label: {
                    IASiteCursor(title: "Efficacité des bolus", value: gauge?.bolusEffRel, domain: 50 ... 150,
                                 zones: [(75, .red), (90, .orange), (150, .green)], center: 100,
                                 valueText: gauge?.bolusEffRel.map { String(format: "%.0f %%", $0) } ?? "?",
                                 detail: gauge?.bolusEffRel != nil ? "indicatif · médiane des 5 derniers repas" : "pas encore assez de repas")
                }
                NavigationLink {
                    IASiteParamDetail(title: "Stabilité glycémique", unit: "%", points: gauge?.cvSeries ?? [], domain: 0 ... 60,
                                      lines: gauge?.normalCV.map { n -> [(String, Double, Color)] in [("Normale", n, Color.secondary), ("Instable", n + 10, Color.orange)] } ?? [],
                                      projection: nil,
                                      text: "Variabilité de la glycémie (coefficient de variation) sur 12 h glissantes, comparée à tes sites habituels. Indicatif : non comptée dans la santé globale, car un repas ou une journée agitée la fait aussi varier.")
                } label: {
                    let n = gauge?.normalCV ?? 30
                    IASiteCursor(title: "Stabilité glycémique (indicatif)", value: gauge?.cvNow.map { 2 * n - $0 }, domain: (n - 20) ... (n + 20),
                                 zones: [(n - 10, .orange), (n + 20, .green)], center: n,
                                 valueText: gauge?.cvNow.map { String(format: "CV %.0f %%", $0) } ?? "?",
                                 detail: gauge?.normalCV.map { String(format: "normale %.0f %%", $0) } ?? "")
                }
            } header: { Text("Jauges") } footer: {
                Text("Touche une jauge pour voir son évolution depuis la pose. Note = performance du site (montées sans repas et efficacité à jeun surtout, puis efficacité et yoyo) × facteur d'âge (1 jusqu'à la moitié de la cible, 0,85 à la cible). Jamais sous 10 %, jamais de remontée. Efficacité des bolus et stabilité : indicatives.")
            }

            Section {
                Stepper(String(format: "Usé quand la note passe sous %.0f %%", wornScore), value: $wornScore, in: 0 ... 95, step: 5)
                    .onChange(of: wornScore) { IASiteGauge.wornScore = wornScore; recalcSoon() }
                Stepper(String(format: "Efficacité jugée mauvaise sous %.0f %% de la normale", wornEff), value: $wornEff, in: 0 ... 95, step: 5)
                    .onChange(of: wornEff) { IASiteGauge.wornEff = wornEff; recalcSoon() }
                Stepper(String(format: "Note lissée sur %.0f h", smoothH), value: $smoothH, in: 3 ... 24, step: 1)
                    .onChange(of: smoothH) { IASiteGauge.smoothH = smoothH; recalcSoon() }
                Stepper(String(format: "Fin du démarrage à %.0f %% d'efficacité", startupEff), value: $startupEff, in: 70 ... 100, step: 5)
                    .onChange(of: startupEff) { IASiteGauge.startupEff = startupEff; recalcSoon() }
                Stepper(String(format: "Démarrage anormal sous %.0f %%", startupBadEff), value: $startupBadEff, in: 0 ... 95, step: 5)
                    .onChange(of: startupBadEff) { IASiteGauge.startupBadEff = startupBadEff; recalcSoon() }
                HStack {
                    Text(refreshing ? "Recalcul en cours…" : "Note, fin estimée et sites précédents recalculés à chaque changement")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if refreshing { ProgressView() }
                }
            } header: { Text("Réglages") } footer: {
                Text("Efficacité : le besoin compte toute l'insuline qui a agi (basal, temporaires, SMB, bolus, moins la variation d'IOB), moins celle des repas (glucides ÷ ratio), plus celle qui aurait manqué pour revenir à la glycémie de départ (écart ÷ sensibilité), rapporté au basal programmé. La normale est apprise rétroactivement sur tes sites des 30 derniers jours.")
            }

            if let past = gauge?.past, !past.isEmpty {
                Section {
                    ForEach(Array(past.reversed().enumerated()), id: \.offset) { _, p in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "%@ : %@", IAFormat.dayTime.string(from: p.start), IASiteGauge.fmt(p.hours))).font(.caption).bold()
                            Text(String(format: "Début %.0f %%, fin %.0f %%, plus bas %.0f %%%@", p.early ?? 0, p.last ?? 0, p.minE ?? 0,
                                        (p.hoursToWorn.map { " · seuil atteint à " + IASiteGauge.fmt($0) } ?? " · seuil jamais atteint")
                                            + (p.badStart == true ? " · démarrage anormal" : "")))
                                .font(.caption)
                        }
                    }
                } header: { Text("Tes sites précédents") } footer: {
                    Text("Efficacité de chaque site par rapport à la normale. Sert à juger si le site actuel est vraiment mauvais ou dans tes habitudes.")
                }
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

/// Curseur d'efficacité centré sur la normale (100 %) : à gauche vers le seuil d'usure, à droite mieux que d'habitude
struct IASiteEffBar: View {
    let gauge: IASiteGaugeResult?

    var body: some View {
        let thr = gauge?.wornEff ?? IASiteGauge.wornEff
        let lo = thr - 15, hi = 200 - lo // échelle symétrique autour de 100
        let e = gauge?.efficiency
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                let x: (Double) -> CGFloat = { CGFloat((min(hi, max(lo, $0)) - lo) / (hi - lo)) * w }
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        Rectangle().fill(Color.red.opacity(0.6)).frame(width: x(thr))
                        Rectangle().fill(Color.orange.opacity(0.5)).frame(width: x(thr + (100 - thr) / 2) - x(thr))
                        Rectangle().fill(Color.green.opacity(0.6))
                    }
                    .clipShape(Capsule())
                    Rectangle().fill(Color.primary).frame(width: 2, height: 16).offset(x: x(100) - 1)
                    if let e {
                        Image(systemName: "arrowtriangle.down.fill").font(.caption)
                            .offset(x: x(e) - 6, y: -14)
                    }
                }
            }
            .frame(height: 12)
            .padding(.top, 12)
            HStack {
                Text(String(format: "Usé (%.0f %%)", thr)).foregroundStyle(.red)
                Spacer()
                Text("Normale 100 %")
                Spacer()
                Text("Mieux").foregroundStyle(.green)
            }
            .font(.caption2)
            if gauge?.phase == "Démarrage" {
                Text("Démarrage en cours : l'efficacité sera mesurée après.").font(.caption)
            } else if let e {
                Text(String(format: "Ton site : %.0f %% de la normale", e)
                    + (gauge?.trendPerH.map { String(format: ", tendance %@%.0f points par jour", $0 >= 0 ? "+" : "", $0 * 24) } ?? "")
                    + ".").font(.caption).bold()
            } else {
                Text("Efficacité pas encore mesurable (12 h après le démarrage).").font(.caption)
            }
        }
    }
}

/// Curseur horizontal avec zones de couleur (centre marqué si fourni)
struct IASiteCursor: View {
    let title: String
    let value: Double?
    let domain: ClosedRange<Double>
    let zones: [(Double, Color)] // limites hautes successives
    let center: Double?
    let valueText: String
    let detail: String
    var big = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(big ? .headline : .subheadline)
                Spacer()
                Text(valueText).font(big ? .headline : .subheadline).bold()
            }
            GeometryReader { geo in
                let w = geo.size.width
                let span = domain.upperBound - domain.lowerBound
                let x: (Double) -> CGFloat = { CGFloat((min(domain.upperBound, max(domain.lowerBound, $0)) - domain.lowerBound) / span) * w }
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        ForEach(Array(zones.enumerated()), id: \.offset) { i, z in
                            let from = i == 0 ? domain.lowerBound : zones[i - 1].0
                            Rectangle().fill(z.1.opacity(0.55)).frame(width: max(0, x(z.0) - x(from)))
                        }
                    }
                    .clipShape(Capsule())
                    if let c = center {
                        Rectangle().fill(Color.primary).frame(width: 2, height: 14).offset(x: x(c) - 1)
                    }
                    if let v = value {
                        Image(systemName: "arrowtriangle.down.fill").font(.caption)
                            .offset(x: x(v) - 6, y: -13)
                    }
                }
            }
            .frame(height: big ? 14 : 10)
            .padding(.top, 12)
            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 2)
    }
}

/// Détail d'un paramètre du site : point de départ, valeur actuelle et évolution dans le temps
struct IASiteParamDetail: View {
    let title: String
    let unit: String
    let points: [[Double]] // [date, valeur]
    let domain: ClosedRange<Double>
    let lines: [(String, Double, Color)]
    let projection: [[Double]]?
    let text: String
    var current: String? = nil // valeur retenue si ce n'est pas le dernier point (ex. médiane des derniers repas)
    var perEvent = false // une mesure par repas : liste des valeurs, pas de tendance

    var body: some View {
        List {
            if perEvent {
                Section {
                    if let c = current { HStack { Text("Valeur retenue"); Spacer(); Text(c).bold() } }
                    ForEach(Array(points.reversed().enumerated()), id: \.offset) { _, p in
                        HStack { Text("Repas du " + IAFormat.dayTime.string(from: Date(timeIntervalSince1970: p[0]))); Spacer()
                            Text(String(format: "%.0f %@", p[1], unit)).foregroundStyle(.secondary) }
                    }
                    if points.isEmpty { Text("Pas encore de repas exploitable.").foregroundStyle(.secondary) }
                }
            }
            if !perEvent { Section {
                if let f = points.first {
                    HStack { Text("Départ"); Spacer()
                        Text(String(format: "%.0f %@ le %@", f[1], unit, IAFormat.dayTime.string(from: Date(timeIntervalSince1970: f[0]))))
                            .foregroundStyle(.secondary) }
                }
                if let l = points.last {
                    HStack { Text("Actuel"); Spacer()
                        Text(String(format: "%.0f %@ le %@", l[1], unit, IAFormat.dayTime.string(from: Date(timeIntervalSince1970: l[0]))))
                            .bold() }
                }
                if let f = points.first, let l = points.last, l[0] > f[0] {
                    let perDay = (l[1] - f[1]) / ((l[0] - f[0]) / 86400)
                    HStack { Text("Évolution"); Spacer()
                        Text(String(format: "%@%.0f points par jour", perDay >= 0 ? "+" : "", perDay)).foregroundStyle(.secondary) }
                }
                if points.isEmpty {
                    Text("Pas encore de données pour ce paramètre.").foregroundStyle(.secondary)
                }
            } }
            if points.count >= 2 {
                Section {
                    Chart {
                        ForEach(Array(points.enumerated()), id: \.offset) { _, p in
                            if !perEvent {
                                LineMark(x: .value("Heure", Date(timeIntervalSince1970: p[0])), y: .value(title, p[1]), series: .value("s", "mesure"))
                                    .foregroundStyle(.green)
                            }
                            PointMark(x: .value("Heure", Date(timeIntervalSince1970: p[0])), y: .value(title, p[1]))
                                .symbolSize(12).foregroundStyle(.green)
                        }
                        if let pr = projection {
                            ForEach(Array(pr.enumerated()), id: \.offset) { _, p in
                                LineMark(x: .value("Heure", Date(timeIntervalSince1970: p[0])), y: .value(title, p[1]), series: .value("s", "projection"))
                                    .foregroundStyle(.orange)
                                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4]))
                            }
                        }
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                            RuleMark(y: .value(l.0, l.1)).foregroundStyle(l.2)
                                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                .annotation(position: .top, alignment: .leading) { Text(l.0).font(.caption2).foregroundStyle(l.2) }
                        }
                    }
                    .chartYScale(domain: domain)
                    .frame(height: 240)
                }
            }
            Section { Text(text).font(.caption) }
        }
        .navigationTitle(title)
    }
}
