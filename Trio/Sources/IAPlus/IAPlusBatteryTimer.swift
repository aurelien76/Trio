import Foundation
import SwiftUI
import UIKit
import UserNotifications

// Trio IA+ : suivi en jours des piles rechargeables 1,5 V régulées (pompe) et de l'OrangeLink.
// Ces piles gardent la même tension jusqu'au bout : le pourcentage ne veut rien dire,
// on suit donc le temps depuis la recharge, avec couleurs et rappels réglables.

enum IABatteryTimer {
    static let changed = Notification.Name("iaplus.batteryTimerChanged")

    /// Niveau de couleur actuel de la pile de la pompe (0 vert, 1 orange, 2 rouge), nil hors suivi en jours
    static var homeLevel: Int?
    static var homeColor: Color? {
        guard isOn(.pump), let l = homeLevel else { return nil }
        return color(.pump, l)
    }

    private static func key(_ k: IABatteryKind, _ n: String) -> String {
        "iaplus.batt.\(k == .pump ? "pump" : "riley").\(n)"
    }

    private static func int(_ k: IABatteryKind, _ n: String, _ def: Int) -> Int {
        UserDefaults.standard.object(forKey: key(k, n)) as? Int ?? def
    }

    private static func setInt(_ k: IABatteryKind, _ n: String, _ v: Int) {
        UserDefaults.standard.set(v, forKey: key(k, n))
        settingsChanged(k)
    }

    /// Suivi en jours actif (pile rechargeable régulée) : choisi dans la fiche de la pile,
    /// ou type « Rechargeable 1,5 V » choisi dans les réglages de la pompe Medtronic
    static func isOn(_ k: IABatteryKind) -> Bool {
        UserDefaults.standard.bool(forKey: key(k, "timer")) || pumpTypeIsRechargeable // même pile dans la pompe et l'OrangeLink
    }

    private static var chemCache: (at: Date, value: Bool)?
    /// Lit le type de pile choisi dans les réglages Medtronic de Trio (2 = Rechargeable 1,5 V, ajouté par Trio IA+)
    static var pumpTypeIsRechargeable: Bool {
        if let c = chemCache, Date().timeIntervalSince(c.at) < 30 { return c.value }
        var v = false
        if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PumpManagerState.plist"),
            let data = try? Data(contentsOf: url),
            let pl = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
            let st = pl["state"] as? [String: Any],
            let chem = st["batteryChemistry"] as? Int
        {
            v = chem == 2
        }
        chemCache = (Date(), v)
        return v
    }
    static func setOn(_ k: IABatteryKind, _ v: Bool) { UserDefaults.standard.set(v, forKey: key(k, "timer")); settingsChanged(k) }

    /// Vert jusqu'à N jours, rouge à partir de M jours, orange entre les deux
    static func greenDays(_ k: IABatteryKind) -> Int { int(k, "green", 3) }
    static func setGreenDays(_ k: IABatteryKind, _ v: Int) { setInt(k, "green", v) }
    static func redDays(_ k: IABatteryKind) -> Int { int(k, "red", 5) }
    static func setRedDays(_ k: IABatteryKind, _ v: Int) { setInt(k, "red", v) }

    static func remindOn(_ k: IABatteryKind) -> Bool { UserDefaults.standard.object(forKey: key(k, "remind")) as? Bool ?? true }
    static func setRemindOn(_ k: IABatteryKind, _ v: Bool) { UserDefaults.standard.set(v, forKey: key(k, "remind")); settingsChanged(k) }
    static func remindDays(_ k: IABatteryKind) -> Int { int(k, "remindDays", 3) }
    static func setRemindDays(_ k: IABatteryKind, _ v: Int) { setInt(k, "remindDays", v) }
    static func remindEveryH(_ k: IABatteryKind) -> Int { int(k, "every", 2) }
    static func setRemindEveryH(_ k: IABatteryKind, _ v: Int) { setInt(k, "every", v) }
    static func morningH(_ k: IABatteryKind) -> Int { int(k, "morning", 8) }
    static func setMorningH(_ k: IABatteryKind, _ v: Int) { setInt(k, "morning", v) }
    static func eveningH(_ k: IABatteryKind) -> Int { int(k, "evening", 21) }
    static func setEveningH(_ k: IABatteryKind, _ v: Int) { setInt(k, "evening", v) }

    static func color(_ k: IABatteryKind, _ level: Int) -> Color {
        let names = ["cGreen", "cOrange", "cRed"]
        let defs: [Color] = [.green, .orange, .red]
        if let hex = UserDefaults.standard.string(forKey: key(k, names[level])), let c = Color(iaHex: hex) { return c }
        return defs[level]
    }

    static func setColor(_ k: IABatteryKind, _ level: Int, _ c: Color) {
        let names = ["cGreen", "cOrange", "cRed"]
        UserDefaults.standard.set(c.iaHex, forKey: key(k, names[level]))
        Foundation.NotificationCenter.default.post(name: changed, object: nil)
    }

    /// 0 vert, 1 orange, 2 rouge
    static func level(_ k: IABatteryKind, ageDays: Double) -> Int {
        if ageDays >= effRed(k) { return 2 }
        if ageDays > effGreen(k) { return 1 }
        return 0
    }

    // MARK: Recharges passées détectées dans l'historique (rétroactif)

    static func detectOn(_ k: IABatteryKind) -> Bool { UserDefaults.standard.object(forKey: key(k, "detect")) as? Bool ?? true }
    static func setDetectOn(_ k: IABatteryKind, _ v: Bool) { UserDefaults.standard.set(v, forKey: key(k, "detect")); settingsChanged(k) }
    static func detectPts(_ k: IABatteryKind) -> Int { int(k, "detectPts", k == .riley ? 15 : 6) } // OrangeLink : % plat qui oscille, seuil plus haut
    private static func jump0(_ k: IABatteryKind) -> Int { detectPts(k) * 1000 + (k == .riley ? fullPct() : 0) }
    /// OrangeLink : niveau considéré comme « plein » après une recharge
    static func fullPct() -> Int { int(.riley, "fullPct", 95) }
    static func setFullPct(_ v: Int) { setInt(.riley, "fullPct", v) }
    private static var detectCache: [String: [Date]] = [:]
    static func setDetectPts(_ k: IABatteryKind, _ v: Int) { setInt(k, "detectPts", v) }

    private static func median(_ v: [Double]) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Une pile régulée remise en charge remonte un peu : le niveau des 2 h qui suivent dépasse
    /// d'au moins N points le plus bas des 6 h d'avant. Au moins 12 h entre deux recharges détectées.
    static func detectedRecharges(_ k: IABatteryKind) async -> [Date] {
        guard detectOn(k) else { return [] }
        let pts = k == .pump ? await IABattery.pumpPoints() : IARileyBattery.points
        guard pts.count >= 8 else { return [] }
        let cacheKey = "\(k == .pump ? "p" : "r")\(jump0(k))\(pts.count)\(pts.last!.date.timeIntervalSince1970)"
        if let c = detectCache[cacheKey] { return c }
        let jump = Double(detectPts(k))
        var out: [Date] = []
        var j = 0, e = 0 // fenêtres glissantes : 6 h avant, 2 h après
        for i in 1 ..< pts.count {
            let t = pts[i].date
            while j < i, pts[j].date < t.addingTimeInterval(-6 * 3600) { j += 1 }
            if e < i { e = i }
            while e + 1 < pts.count, pts[e + 1].date <= t.addingTimeInterval(2 * 3600) { e += 1 }
            if let l = out.last, t.timeIntervalSince(l) < (k == .riley ? 24 : 12) * 3600 { continue }
            let before = pts[j ..< i].map(\.percent)
            let after = pts[i ... e].map(\.percent)
            guard before.count >= 3, after.count >= 3, let lo = before.min(), let med = median(after),
                  let prevMed = median(Array(before.suffix(3))) else { continue }
            if k == .riley {
                // OrangeLink : le % oscille (70 ↔ 90) sans recharge. Une vraie recharge = retour au niveau plein,
                // tenu pendant les 2 h suivantes, après être passé nettement en dessous.
                let full = Double(fullPct())
                if Double(pts[i].percent) >= full, med >= full, (after.min() ?? 0) >= full - 5, lo <= full - jump { out.append(t) }
            } else if med >= lo + jump, pts[i].percent >= prevMed + jump * 0.6 { out.append(t) }
        }
        detectCache = [cacheKey: out]
        return out
    }

    /// OrangeLink : suivre les recharges de la pile de la pompe (mêmes piles, changées ensemble).
    /// Par défaut en mode rechargeable, car le % de l'OrangeLink oscille (70 ↔ 90) et fausse la détection.
    static func followPump() -> Bool { UserDefaults.standard.object(forKey: key(.riley, "followPump")) as? Bool ?? false }
    static func setFollowPump(_ v: Bool) { UserDefaults.standard.set(v, forKey: key(.riley, "followPump")); settingsChanged(.riley) }
    /// Source des recharges et durées : la pompe si l'OrangeLink la suit
    static func src(_ k: IABatteryKind) -> IABatteryKind { k == .riley && followPump() ? .pump : k }

    /// Changements de pile sûrs : lus dans l'historique de la pompe (pile retirée / remise),
    /// ou coupure courte de l'OrangeLink suivie d'un niveau haut. Comptent comme une date notée.
    static func eventDates(_ k: IABatteryKind) -> [Date] {
        var out: [Date] = []
        if k == .pump {
            let raw = (UserDefaults.standard.array(forKey: "iaplus.pumpBatteryEvents") as? [Double] ?? []).sorted()
            for t in raw { // pile retirée puis remise : une seule recharge (la dernière du groupe de 30 min)
                let d = Date(timeIntervalSince1970: t)
                if let l = out.last, d.timeIntervalSince(l) < 30 * 60 { out[out.count - 1] = d } else { out.append(d) }
            }
        } else {
            let pts = IARileyBattery.points
            let high = Double(fullPct() - 10)
            for (_, end) in IARileyBattery.outages {
                let after = pts.filter { $0.date >= end && $0.date <= end.addingTimeInterval(2 * 3600) }.map(\.percent)
                if let m = after.max(), m >= high { out.append(end) }
            }
        }
        return out
    }

    /// Dates sûres : notées à la main + lues dans l'historique / coupure
    static func exactDates(_ k: IABatteryKind) -> [Date] {
        var all = (IABatteryMarkers.dates(k) + eventDates(k)).sorted()
        all = all.reduce(into: [Date]()) { acc, d in if let l = acc.last, d.timeIntervalSince(l) < 6 * 3600 { acc[acc.count - 1] = d } else { acc.append(d) } }
        return all
    }

    /// Date de la dernière recharge : notée à la main, détectée dans l'historique, ou remontée de l'OrangeLink
    static func chargeDate(_ k: IABatteryKind) async -> Date? {
        if src(k) != k { return await chargeDate(src(k)) }
        let manual = exactDates(k).last
        let detected = await detectedRecharges(k).last
        // Le début de segment de l'analyse % n'est plus utilisé : avec une pile régulée (% presque plat),
        // la moindre variation le remettait à zéro (« 0.0 j »). Seules une vraie remontée ou une date notée comptent.
        // Une date notée à la main l'emporte : une détection ne compte que si elle arrive plus de 24 h après
        if let m = manual {
            if let d = detected, d.timeIntervalSince(m) > 24 * 3600 { return d }
            return m
        }
        return detected
    }

    struct Span { let from: Date; let to: Date; let auto: Bool
        var days: Double { to.timeIntervalSince(from) / 86400 }
    }

    /// Durées des charges précédentes : recharges notées et détectées, y compris dans le passé
    static func previousDurations(_ k: IABatteryKind) async -> [Span] {
        if src(k) != k { return await previousDurations(src(k)) }
        let manuals = exactDates(k)
        var starts: [(Date, Bool)] = manuals.map { ($0, false) }
        // détections dans les 24 h qui suivent une date notée à la main : ignorées (la date notée l'emporte)
        starts += await detectedRecharges(k).filter { d in !manuals.contains { d >= $0 && d.timeIntervalSince($0) <= 24 * 3600 } }.map { ($0, true) }
        starts.sort { $0.0 < $1.0 }
        var dedup: [(Date, Bool)] = []
        for x in starts {
            if let l = dedup.last, x.0.timeIntervalSince(l.0) < 6 * 3600 {
                if !x.1 { dedup[dedup.count - 1] = x } // une date notée à la main l'emporte
                continue
            }
            dedup.append(x)
        }
        guard dedup.count >= 2 else {
            UserDefaults.standard.removeObject(forKey: key(k, "learnedMed"))
            return []
        }
        let spans = (1 ..< dedup.count).map { Span(from: dedup[$0 - 1].0, to: dedup[$0].0, auto: dedup[$0 - 1].1) }
            .filter { $0.days >= 1 } // une charge de moins d'un jour = fausse détection
        // Au moins 3 vraies charges pour apprendre (2 charges, souvent faussées par une détection, ne suffisent pas)
        if let m = median(spans.map(\.days)), spans.count >= 3 {
            UserDefaults.standard.set(m, forKey: key(k, "learnedMed"))
            UserDefaults.standard.set(spans.count, forKey: key(k, "learnedN"))
        } else {
            // pas assez de vraies charges : on oublie l'ancienne durée apprise (réglages par défaut 3 j / 5 j)
            UserDefaults.standard.removeObject(forKey: key(k, "learnedMed"))
            UserDefaults.standard.removeObject(forKey: key(k, "learnedN"))
        }
        return spans
    }

    // MARK: Seuils appris (rétroactifs) ou réglés à la main

    static func autoOn(_ k: IABatteryKind) -> Bool { UserDefaults.standard.object(forKey: key(k, "auto")) as? Bool ?? true }
    static func setAutoOn(_ k: IABatteryKind, _ v: Bool) { UserDefaults.standard.set(v, forKey: key(k, "auto")); settingsChanged(k) }
    /// Durée médiane apprise des charges (au moins 2 charges complètes)
    static func learnedMedian(_ k: IABatteryKind) -> Double? {
        let m = UserDefaults.standard.double(forKey: key(src(k), "learnedMed"))
        return m > 0 ? m : nil
    }

    static func learnedCount(_ k: IABatteryKind) -> Int { UserDefaults.standard.integer(forKey: key(src(k), "learnedN")) }
    /// Vert jusqu'à 70 % de la durée habituelle, rouge dès 90 %, rappel dès 80 %
    static func effGreen(_ k: IABatteryKind) -> Double { autoOn(k) ? learnedMedian(k).map { $0 * 0.7 } ?? Double(greenDays(k)) : Double(greenDays(k)) }
    static func effRed(_ k: IABatteryKind) -> Double { autoOn(k) ? learnedMedian(k).map { $0 * 0.9 } ?? Double(redDays(k)) : Double(redDays(k)) }
    static func effRemind(_ k: IABatteryKind) -> Double { autoOn(k) ? learnedMedian(k).map { $0 * 0.8 } ?? Double(remindDays(k)) : Double(remindDays(k)) }

    private static func settingsChanged(_ k: IABatteryKind) {
        Foundation.NotificationCenter.default.post(name: changed, object: nil)
        Task { await reschedule(k) }
    }

    // MARK: Baisse inhabituelle (pile rechargeable régulée de la pompe)

    static func dropOn() -> Bool { UserDefaults.standard.object(forKey: key(.pump, "dropOn")) as? Bool ?? true }
    static func setDropOn(_ v: Bool) { UserDefaults.standard.set(v, forKey: key(.pump, "dropOn")); Foundation.NotificationCenter.default.post(name: changed, object: nil) }
    static func dropPts() -> Int { int(.pump, "dropPts", 5) }
    static func setDropPts(_ v: Int) { UserDefaults.standard.set(v, forKey: key(.pump, "dropPts")); Foundation.NotificationCenter.default.post(name: changed, object: nil) }

    struct DropState {
        let plateau: Double?
        let recent: Double?
        let detectedAt: Date?
    }

    /// Plateau = médiane des mesures de la charge en cours (sans les 2 premières heures ni les 3 dernières),
    /// récent = médiane des 3 dernières mesures. Baisse si récent ≤ plateau − N points.
    static func dropState() async -> DropState {
        guard let charge = await chargeDate(.pump) else { return DropState(plateau: nil, recent: nil, detectedAt: nil) }
        let pts = await IABattery.load(.pump).points.filter { $0.date > charge.addingTimeInterval(2 * 3600) }
        func med(_ v: [Double]) -> Double? {
            guard !v.isEmpty else { return nil }
            let s = v.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        let cut = Date().addingTimeInterval(-3 * 3600)
        let base = pts.filter { $0.date < cut }.map(\.percent)
        let plateau = base.count >= 6 ? med(base) : nil
        let recent = pts.count >= 3 ? med(pts.suffix(3).map(\.percent)) : nil
        let forCharge = UserDefaults.standard.double(forKey: key(.pump, "dropFor"))
        let at = UserDefaults.standard.double(forKey: key(.pump, "dropAt"))
        let detected = abs(forCharge - charge.timeIntervalSince1970) < 1 && at > 0 ? Date(timeIntervalSince1970: at) : nil
        return DropState(plateau: plateau, recent: recent, detectedAt: detected)
    }

    /// Vérifie toutes les 20 min ; une seule alerte par charge
    static func checkDrop() async {
        guard isOn(.pump), dropOn(), let charge = await chargeDate(.pump) else { return }
        let st = await dropState()
        guard st.detectedAt == nil, let p = st.plateau, let r = st.recent, r <= p - Double(dropPts()) else { return }
        UserDefaults.standard.set(charge.timeIntervalSince1970, forKey: key(.pump, "dropFor"))
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key(.pump, "dropAt"))
        await MainActor.run { Foundation.NotificationCenter.default.post(name: changed, object: nil) }
        let c = UNMutableNotificationContent()
        c.title = "Pile de la pompe : baisse inhabituelle"
        c.body = String(format: "Le niveau est passé de %.0f %% à %.0f %%. Une pile rechargeable régulée peut s'arrêter bientôt : recharge-la ou change-la dès que possible.", p, r)
        c.sound = .default
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "iaplus.batt.pumpdrop", content: c, trigger: nil))
    }

    static func recharged(_ k: IABatteryKind, at d: Date = Date()) {
        IABatteryMarkers.add(k, d)
        settingsChanged(k)
    }

    /// Programme les rappels : à partir de N jours, toutes les X heures entre le matin et le soir,
    /// sur 3 jours, jusqu'à la prochaine recharge notée.
    static func reschedule(_ k: IABatteryKind) async {
        let prefix = "iaplus.batt.\(k == .pump ? "pump" : "riley")."
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending)
        guard isOn(k), remindOn(k), let charge = await chargeDate(k) else { return }
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        let cal = Calendar.current
        let now = Date()
        _ = await previousDurations(k) // met à jour la durée apprise
        let first = charge.addingTimeInterval(effRemind(k) * 86400)
        let every = max(1, remindEveryH(k))
        let morning = min(23, max(0, morningH(k))), evening = min(23, max(morning, eveningH(k)))
        var times: [Date] = []
        var day = cal.startOfDay(for: max(first, now))
        for _ in 0 ..< 3 {
            let dayStart = cal.date(bySettingHour: morning, minute: 0, second: 0, of: day)!
            let dayEnd = cal.date(bySettingHour: evening, minute: 0, second: 0, of: day)!
            var t = max(dayStart, first)
            while t <= dayEnd {
                if t > now.addingTimeInterval(30) { times.append(t) }
                t = t.addingTimeInterval(Double(every) * 3600)
            }
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        let what = k == .pump ? "la pile de la pompe" : "l'OrangeLink"
        for (i, t) in times.prefix(40).enumerated() {
            let c = UNMutableNotificationContent()
            c.title = k == .pump ? "Pile de la pompe à recharger" : "OrangeLink à recharger"
            let age = t.timeIntervalSince(charge) / 86400
            c.body = String(format: "Rechargée il y a %.1f jours. Pense à recharger %@ aujourd'hui, puis note-le dans Trio (touche la pile sur l'accueil).", age, what)
            c.sound = .default
            c.threadIdentifier = prefix + "thread"
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: t)
            let req = UNNotificationRequest(identifier: prefix + "\(i)", content: c,
                                            trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false))
            try? await center.add(req)
        }
    }
}

extension Color {
    init?(iaHex: String) {
        var s = iaHex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self = Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    var iaHex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

/// Jours depuis la recharge, à côté du pourcentage de la pompe sur l'accueil (pile rechargeable)
struct IAPumpBatteryDaysTag: View {
    @State private var age: Double?
    @State private var drop = false
    @State private var tick = 0

    var body: some View {
        Group {
            if IABatteryTimer.isOn(.pump), age == nil {
                Text("? j")
                    .font(.callout).fontWeight(.bold).fontDesign(.rounded)
                    .foregroundStyle(.secondary)
            } else if IABatteryTimer.isOn(.pump), let age {
                let lvl = drop ? 2 : IABatteryTimer.level(.pump, ageDays: age)
                HStack(spacing: 2) {
                    Text(age < 1 ? String(format: "%.0f h", age * 24) : String(format: "%.1f j", age))
                        .font(.callout).fontWeight(.bold).fontDesign(.rounded)
                        .foregroundStyle(IABatteryTimer.color(.pump, lvl))
                    if drop {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(IABatteryTimer.color(.pump, 2))
                    }
                }
            }
        }
        .task(id: tick) { await refresh() }
        .onReceive(Foundation.NotificationCenter.default.publisher(for: IABatteryTimer.changed)) { _ in tick += 1 }
        .onReceive(Timer.publish(every: 600, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
    }

    private func refresh() async {
        guard IABatteryTimer.isOn(.pump) else {
            age = nil
            IABatteryTimer.homeLevel = nil
            return
        }
        age = await IABatteryTimer.chargeDate(.pump).map { Date().timeIntervalSince($0) / 86400 }
        if IABatteryTimer.dropOn() {
            let st = await IABatteryTimer.dropState()
            drop = st.detectedAt != nil
        } else {
            drop = false
        }
        IABatteryTimer.homeLevel = age.map { drop ? 2 : IABatteryTimer.level(.pump, ageDays: $0) }
    }
}

/// Réglages et état du suivi en jours, affichés dans la fiche de la pile
struct IABatteryTimerSection: View {
    let kind: IABatteryKind
    var onChange: () -> Void = {}
    @State private var on = false
    @State private var charge: Date?
    @State private var green = 3
    @State private var red = 5
    @State private var remind = true
    @State private var remindDays = 3
    @State private var every = 2
    @State private var morning = 8
    @State private var evening = 21
    @State private var cG = Color.green
    @State private var cO = Color.orange
    @State private var cR = Color.red
    @State private var pickDate = Date()
    @State private var durations: [IABatteryTimer.Span] = []
    @State private var auto = true
    @State private var detect = true
    @State private var detectPts = 6
    @State private var follow = false
    @State private var fullPct = 95
    @State private var dropOn = true
    @State private var dropPts = 5
    @State private var drop: IABatteryTimer.DropState?
    @State private var loaded = false

    var body: some View {
        Group {
            Section {
                Picker("Type de pile", selection: $on) {
                    Text(kind == .pump ? "Pile classique (pourcentage de la pompe)" : "Pourcentage du RileyLink").tag(false)
                    Text(kind == .pump ? "Rechargeable 1,5 V régulée (suivi en jours)" : "Suivi en jours depuis la recharge").tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .disabled(IABatteryTimer.pumpTypeIsRechargeable)
                .onChange(of: on) { if loaded { IABatteryTimer.setOn(kind, on); onChange() } }
                if IABatteryTimer.pumpTypeIsRechargeable {
                    Text("Type « Rechargeable 1,5 V » choisi dans les réglages de la pompe : suivi en jours activé (pompe et OrangeLink, mêmes piles).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("Type de pile") } footer: {
                Text(kind == .pump
                    ? "Les piles Li-ion 1,5 V rechargeables gardent la même tension jusqu'au bout puis s'arrêtent net : le pourcentage reste bloqué vers 50 % et l'alerte de pile faible de la pompe n'arrive pas. En suivi en jours, Trio IA+ compte le temps depuis la recharge. Le type Alcaline / Lithium des réglages de la pompe reste celui de Trio."
                    : "Le pourcentage de l'OrangeLink est réel. Le suivi en jours ajoute les couleurs et rappels selon le temps depuis la recharge (détectée quand le niveau remonte, ou notée à la main).")
            }

            if on, kind == .riley {
                Section {
                    Toggle("Mêmes recharges que la pile de la pompe", isOn: $follow)
                        .onChange(of: follow) { if loaded { IABatteryTimer.setFollowPump(follow); Task { await load(); onChange() } } }
                } footer: {
                    Text("Activé : l'OrangeLink reprend la date de recharge, les durées et les seuils appris de la pile de la pompe (piles changées ensemble). Désactivé (par défaut) : l'OrangeLink a son propre suivi.")
                }
            }

            if on {
                Section("Depuis la recharge") {
                    if let charge {
                        let age = Date().timeIntervalSince(charge) / 86400
                        let dropped = kind == .pump && dropOn && drop?.detectedAt != nil
                        let lvl = dropped ? 2 : IABatteryTimer.level(kind, ageDays: age)
                        if dropped, let d = drop?.detectedAt {
                            Label("Baisse inhabituelle du niveau depuis le \(IAFormat.dayTime.string(from: d)) : recharge conseillée (détail plus bas).", systemImage: "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(IABatteryTimer.color(.pump, 2))
                        }
                        HStack {
                            Text("Rechargée le")
                            Spacer()
                            Text(IAFormat.dayTime.string(from: charge)).foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("Depuis")
                            Spacer()
                            Text(String(format: "%.1f jours", age)).bold().foregroundStyle(IABatteryTimer.color(kind, lvl))
                        }
                        if let m = IABatteryTimer.learnedMedian(kind) {
                            let end = charge.addingTimeInterval(m * 86400)
                            HStack {
                                Text("Fin de charge estimée")
                                Spacer()
                                Text(IAFormat.dayTime.string(from: end)).foregroundStyle(.secondary)
                            }
                            HStack {
                                Text("Reste environ")
                                Spacer()
                                Text(String(format: "%.1f jours", max(0, end.timeIntervalSinceNow / 86400))).foregroundStyle(.secondary)
                            }
                            Text(String(format: "Selon ta durée habituelle de %.1f jours (%d charges).", m, IABatteryTimer.learnedCount(kind)))
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("La fin de charge sera estimée dès 3 charges complètes connues (en attendant : seuils fixes ci-dessous).").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Pas encore de recharge notée. Appuie sur le bouton ci-dessous après la prochaine recharge.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Je viens de la recharger") {
                        IABatteryTimer.recharged(kind)
                        Task { await load(); onChange() }
                    }
                    if kind == .riley, !follow {
                        Button("Même date que la pile de la pompe") {
                            Task {
                                if let d = await IABatteryTimer.chargeDate(.pump) { IABatteryTimer.recharged(.riley, at: d) }
                                await load(); onChange()
                            }
                        }
                    }
                    DatePicker("Ou rechargée le", selection: $pickDate, in: ...Date())
                    Button("Noter cette date") {
                        IABatteryTimer.recharged(kind, at: pickDate)
                        Task { await load(); onChange() }
                    }
                }

                if !(kind == .riley && follow) {
                Section {
                    Toggle("Retrouver les recharges dans l'historique", isOn: $detect)
                        .onChange(of: detect) { if loaded { IABatteryTimer.setDetectOn(kind, detect); Task { await load() } } }
                    if detect {
                        Stepper("Remontée d'au moins \(detectPts) points", value: $detectPts, in: 3 ... 30)
                            .onChange(of: detectPts) { if loaded { IABatteryTimer.setDetectPts(kind, detectPts); Task { await load() } } }
                        if kind == .riley {
                            Stepper("Recharge = retour à \(fullPct) % ou plus", value: $fullPct, in: 80 ... 100, step: 5)
                                .onChange(of: fullPct) { if loaded { IABatteryTimer.setFullPct(fullPct); Task { await load() } } }
                            Text("Le % de l'OrangeLink oscille sans recharge (ex. 70 ↔ 90). Une recharge n'est retenue que si le niveau revient au moins à ce seuil et y reste 2 h, après être descendu d'au moins le nombre de points réglé. Une seule par 24 h.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if durations.isEmpty {
                        Text("Pas encore de charge complète trouvée.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        let days = durations.map(\.days)
                        Text(String(format: "Durée médiane : %.1f jours sur %d charges (de %.1f à %.1f j)",
                                    days.sorted()[days.count / 2], days.count, days.min() ?? 0, days.max() ?? 0))
                            .font(.caption).bold()
                        ForEach(Array(durations.suffix(12).reversed().enumerated()), id: \.offset) { _, d in
                            Text(String(format: "Du %@ au %@ : %.1f jours%@", IAFormat.dayTime.string(from: d.from),
                                        IAFormat.dayTime.string(from: d.to), d.days, d.auto ? " (détectée)" : ""))
                                .font(.caption)
                        }
                    }
                } header: { Text("Charges précédentes") } footer: {
                    Text("Les recharges passées sont retrouvées dans l'historique de la pile (90 jours) : une pile régulée remise en charge remonte de quelques points. « Détectée » = trouvée automatiquement, à vérifier. Une date notée à la main l'emporte toujours.")
                }
                }

                Section {
                    Toggle("Seuils appris sur mes charges", isOn: $auto)
                        .onChange(of: auto) { if loaded { IABatteryTimer.setAutoOn(kind, auto) } }
                    if auto {
                        if let m = IABatteryTimer.learnedMedian(kind) {
                            Text(String(format: "Durée habituelle %.1f j (%d charges) : vert jusqu'à %.1f j, rouge dès %.1f j, rappel dès %.1f j.",
                                        m, IABatteryTimer.learnedCount(kind), IABatteryTimer.effGreen(kind), IABatteryTimer.effRed(kind),
                                        IABatteryTimer.effRemind(kind)))
                                .font(.caption)
                        } else {
                            Text("Pas encore assez de charges (2 minimum) : les valeurs de départ ci-dessous servent en attendant.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: { Text("Seuils") } footer: {
                    Text("Appris : vert jusqu'à 70 % de ta durée habituelle, rappel dès 80 %, rouge dès 90 %. Recalculé à chaque recharge. Sinon, les valeurs fixes ci-dessous.")
                }

                Section("Couleurs") {
                    Stepper(auto ? "Départ : vert jusqu'à \(green) j" : "Vert jusqu'à \(green) j", value: $green, in: 1 ... 60)
                        .onChange(of: green) { if loaded { if red <= green { red = green + 1 }; IABatteryTimer.setGreenDays(kind, green) } }
                    Stepper(auto ? "Départ : rouge à partir de \(red) j" : "Rouge à partir de \(red) j", value: $red, in: 2 ... 90)
                        .onChange(of: red) { if loaded { if green >= red { green = red - 1 }; IABatteryTimer.setRedDays(kind, red) } }
                    Text("Orange entre les deux.").font(.caption).foregroundStyle(.secondary)
                    ColorPicker("Couleur vert", selection: $cG, supportsOpacity: false)
                        .onChange(of: cG) { if loaded { IABatteryTimer.setColor(kind, 0, cG) } }
                    ColorPicker("Couleur orange", selection: $cO, supportsOpacity: false)
                        .onChange(of: cO) { if loaded { IABatteryTimer.setColor(kind, 1, cO) } }
                    ColorPicker("Couleur rouge", selection: $cR, supportsOpacity: false)
                        .onChange(of: cR) { if loaded { IABatteryTimer.setColor(kind, 2, cR) } }
                }

                if kind == .pump {
                    Section {
                        Toggle("Alerte de baisse inhabituelle", isOn: $dropOn)
                            .onChange(of: dropOn) { if loaded { IABatteryTimer.setDropOn(dropOn) } }
                        if dropOn {
                            Stepper("Baisse de \(dropPts) points", value: $dropPts, in: 2 ... 30)
                                .onChange(of: dropPts) { if loaded { IABatteryTimer.setDropPts(dropPts) } }
                            if let p = drop?.plateau {
                                Text(String(format: "Niveau habituel de cette charge : %.0f %%", p)).font(.caption)
                            } else {
                                Text("Niveau habituel en cours de mesure (quelques heures après la recharge).").font(.caption).foregroundStyle(.secondary)
                            }
                            if let r = drop?.recent { Text(String(format: "Dernières mesures : %.0f %%", r)).font(.caption) }
                            if let d = drop?.detectedAt {
                                Text("Baisse détectée le \(IAFormat.dayTime.string(from: d)) : recharge conseillée.").font(.caption).bold()
                                    .foregroundStyle(IABatteryTimer.color(.pump, 2))
                            }
                        }
                    } header: { Text("Baisse inhabituelle") } footer: {
                        Text("En fin de charge, certaines piles régulées faiblissent un peu pendant les envois radio : le pourcentage passe sous son niveau habituel. Selon la marque, ça prévient quelques heures avant l'arrêt, ou pas du tout. Ça complète le suivi en jours, sans le remplacer.")
                    }
                }

                Section {
                    Toggle("Rappel de recharge", isOn: $remind)
                        .onChange(of: remind) { if loaded { IABatteryTimer.setRemindOn(kind, remind) } }
                    if remind {
                        Stepper("À partir de \(remindDays) j", value: $remindDays, in: 1 ... 60)
                            .onChange(of: remindDays) { if loaded { IABatteryTimer.setRemindDays(kind, remindDays) } }
                        Stepper("Toutes les \(every) h", value: $every, in: 1 ... 12)
                            .onChange(of: every) { if loaded { IABatteryTimer.setRemindEveryH(kind, every) } }
                        Stepper("De \(morning) h", value: $morning, in: 0 ... 22)
                            .onChange(of: morning) { if loaded { IABatteryTimer.setMorningH(kind, morning) } }
                        Stepper("Jusqu'à \(evening) h", value: $evening, in: 1 ... 23)
                            .onChange(of: evening) { if loaded { IABatteryTimer.setEveningH(kind, evening) } }
                    }
                } header: { Text("Rappels") } footer: {
                    Text("La notification revient toutes les X heures jusqu'au soir, et les jours suivants, tant que la recharge n'est pas notée.")
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        loaded = false
        on = IABatteryTimer.isOn(kind)
        charge = await IABatteryTimer.chargeDate(kind)
        green = IABatteryTimer.greenDays(kind)
        red = IABatteryTimer.redDays(kind)
        remind = IABatteryTimer.remindOn(kind)
        remindDays = IABatteryTimer.remindDays(kind)
        every = IABatteryTimer.remindEveryH(kind)
        morning = IABatteryTimer.morningH(kind)
        evening = IABatteryTimer.eveningH(kind)
        cG = IABatteryTimer.color(kind, 0)
        cO = IABatteryTimer.color(kind, 1)
        cR = IABatteryTimer.color(kind, 2)
        durations = await IABatteryTimer.previousDurations(kind)
        auto = IABatteryTimer.autoOn(kind)
        detect = IABatteryTimer.detectOn(kind)
        follow = IABatteryTimer.followPump()
        fullPct = IABatteryTimer.fullPct()
        detectPts = IABatteryTimer.detectPts(kind)
        dropOn = IABatteryTimer.dropOn()
        dropPts = IABatteryTimer.dropPts()
        if kind == .pump { drop = await IABatteryTimer.dropState() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        loaded = true
    }
}
