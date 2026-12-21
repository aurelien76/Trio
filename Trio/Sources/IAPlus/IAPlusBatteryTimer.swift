import Foundation
import SwiftUI
import UIKit
import UserNotifications

// Trio IA+ : suivi en jours des piles rechargeables 1,5 V régulées (pompe) et de l'OrangeLink.
// Ces piles gardent la même tension jusqu'au bout : le pourcentage ne veut rien dire,
// on suit donc le temps depuis la recharge, avec couleurs et rappels réglables.

enum IABatteryTimer {
    static let changed = Notification.Name("iaplus.batteryTimerChanged")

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
        UserDefaults.standard.bool(forKey: key(k, "timer")) || (k == .pump && pumpTypeIsRechargeable)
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
        if ageDays >= Double(redDays(k)) { return 2 }
        if ageDays > Double(greenDays(k)) { return 1 }
        return 0
    }

    /// Date de la dernière recharge : notée à la main, ou remontée de niveau détectée (OrangeLink)
    static func chargeDate(_ k: IABatteryKind) async -> Date? {
        let manual = IABatteryMarkers.dates(k).last
        guard k == .riley else { return manual }
        let r = await IABattery.load(.riley)
        return [manual, r.start?.date].compactMap { $0 }.max()
    }

    /// Durées des charges précédentes (entre deux recharges notées ou détectées)
    static func previousDurations(_ k: IABatteryKind) async -> [(from: Date, to: Date)] {
        var starts = IABatteryMarkers.dates(k)
        if k == .riley {
            let r = await IABattery.load(.riley)
            starts += r.previous.map(\.start)
            if let s = r.start?.date { starts.append(s) }
        }
        let s = Array(Set(starts.map { Int($0.timeIntervalSince1970 / 600) })).sorted().map { Date(timeIntervalSince1970: Double($0) * 600) }
        guard s.count >= 2 else { return [] }
        return (1 ..< s.count).map { (s[$0 - 1], s[$0]) }
    }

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
        let first = charge.addingTimeInterval(Double(remindDays(k)) * 86400)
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

/// Pile de la pompe en suivi en jours, sur l'accueil (remplace le pourcentage)
struct IAPumpBatteryTimerBadge: View {
    @State private var on = IABatteryTimer.isOn(.pump)
    @State private var age: Double?
    @State private var drop = false
    @State private var tick = 0

    var body: some View {
        Group {
            if on {
                let lvl = drop ? 2 : (age.map { IABatteryTimer.level(.pump, ageDays: $0) } ?? 0)
                HStack {
                    Image(systemName: "candybarphone").font(.caption).foregroundStyle(.secondary)
                    Image(systemName: ["battery.100", "battery.50", "battery.25"][lvl])
                        .font(.callout)
                        .foregroundStyle(age == nil ? Color.secondary : IABatteryTimer.color(.pump, lvl))
                    Text(age.map { String(format: "%.1f j", $0) } ?? "? j")
                        .font(.callout).fontWeight(.bold).fontDesign(.rounded)
                    if drop {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(IABatteryTimer.color(.pump, 2))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Pile de la pompe, jours depuis la recharge"))
                .modifier(IABatteryTap(kind: .pump))
            }
        }
        .task(id: tick) { await refresh() }
        .onReceive(Foundation.NotificationCenter.default.publisher(for: IABatteryTimer.changed)) { _ in tick += 1 }
        .onReceive(Timer.publish(every: 600, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
    }

    private func refresh() async {
        on = IABatteryTimer.isOn(.pump)
        age = await IABatteryTimer.chargeDate(.pump).map { Date().timeIntervalSince($0) / 86400 }
        if on, IABatteryTimer.dropOn() {
            let st = await IABatteryTimer.dropState()
            drop = st.detectedAt != nil
        } else {
            drop = false
        }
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
    @State private var durations: [(from: Date, to: Date)] = []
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
                .disabled(kind == .pump && IABatteryTimer.pumpTypeIsRechargeable)
                .onChange(of: on) { if loaded { IABatteryTimer.setOn(kind, on); onChange() } }
                if kind == .pump && IABatteryTimer.pumpTypeIsRechargeable {
                    Text("Type « Rechargeable 1,5 V » choisi dans les réglages de la pompe : suivi en jours activé.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("Type de pile") } footer: {
                Text(kind == .pump
                    ? "Les piles Li-ion 1,5 V rechargeables gardent la même tension jusqu'au bout puis s'arrêtent net : le pourcentage reste bloqué vers 50 % et l'alerte de pile faible de la pompe n'arrive pas. En suivi en jours, Trio IA+ compte le temps depuis la recharge. Le type Alcaline / Lithium des réglages de la pompe reste celui de Trio."
                    : "Le pourcentage de l'OrangeLink est réel. Le suivi en jours ajoute les couleurs et rappels selon le temps depuis la recharge (détectée quand le niveau remonte, ou notée à la main).")
            }

            if on {
                Section("Depuis la recharge") {
                    if let charge {
                        let age = Date().timeIntervalSince(charge) / 86400
                        let lvl = IABatteryTimer.level(kind, ageDays: age)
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
                    } else {
                        Text("Pas encore de recharge notée. Appuie sur le bouton ci-dessous après la prochaine recharge.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Je viens de la recharger") {
                        IABatteryTimer.recharged(kind)
                        Task { await load(); onChange() }
                    }
                    DatePicker("Ou rechargée le", selection: $pickDate, in: ...Date())
                    Button("Noter cette date") {
                        IABatteryTimer.recharged(kind, at: pickDate)
                        Task { await load(); onChange() }
                    }
                }

                if !durations.isEmpty {
                    Section("Charges précédentes") {
                        let days = durations.map { $0.to.timeIntervalSince($0.from) / 86400 }
                        Text(String(format: "Durée moyenne : %.1f jours sur %d charges", days.reduce(0, +) / Double(days.count), days.count))
                            .font(.caption).bold()
                        ForEach(Array(durations.suffix(8).reversed().enumerated()), id: \.offset) { _, d in
                            Text(String(format: "Du %@ au %@ : %.1f jours", IAFormat.dayTime.string(from: d.from),
                                        IAFormat.dayTime.string(from: d.to), d.to.timeIntervalSince(d.from) / 86400))
                                .font(.caption)
                        }
                    }
                }

                Section("Couleurs") {
                    Stepper("Vert jusqu'à \(green) j", value: $green, in: 1 ... 60)
                        .onChange(of: green) { if loaded { if red <= green { red = green + 1 }; IABatteryTimer.setGreenDays(kind, green) } }
                    Stepper("Rouge à partir de \(red) j", value: $red, in: 2 ... 90)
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
        dropOn = IABatteryTimer.dropOn()
        dropPts = IABatteryTimer.dropPts()
        if kind == .pump { drop = await IABatteryTimer.dropState() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        loaded = true
    }
}
