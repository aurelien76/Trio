import Charts
import CoreData
import Foundation
import RileyLinkBLEKit
import SwiftUI

// Trio IA+ : suivi de la pile de la pompe et de la pile du RileyLink / OrangeLink
// (courbe, consommation par jour, date estimée à 10 %)

enum IABatteryKind {
    case pump, riley
    var title: String { self == .pump ? "Pile de la pompe" : "Pile du RileyLink" }
    var markerKey: String { self == .pump ? "iaplus.batteryChanges" : "iaplus.rileyBatteryChanges" }
}

/// Journal de la pile du RileyLink / OrangeLink. Trio ne la garde pas, on la note nous-mêmes.
/// Lecture demandée au RileyLink au plus toutes les 30 min, sur ses tops d'horloge.
enum IARileyBattery {
    private static let key = "iaplus.rileyBattery"
    private static let lock = NSLock()
    private static var lastRequest = Date.distantPast
    private static var observers: [NSObjectProtocol] = []
    static let changed = Notification.Name("iaplus.rileyBatteryChanged")

    static var points: [IABatteryPoint] {
        (UserDefaults.standard.array(forKey: key) as? [[Double]] ?? []).compactMap { a in
            a.count == 2 ? IABatteryPoint(date: Date(timeIntervalSince1970: a[0]), percent: a[1]) : nil
        }
    }

    static var latest: IABatteryPoint? { points.last }

    private static let seenKey = "iaplus.rileySeen"
    /// Dernière fois qu'un RileyLink / OrangeLink a été vu
    static var lastSeen: Date? {
        let t = UserDefaults.standard.double(forKey: seenKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private static func markSeen() {
        let now = Date().timeIntervalSince1970
        let old = UserDefaults.standard.double(forKey: seenKey)
        guard now - old > 60 else { return }
        UserDefaults.standard.set(now, forKey: seenKey)
        if old == 0 || now - old > 24 * 3600 {
            DispatchQueue.main.async { Foundation.NotificationCenter.default.post(name: changed, object: nil) }
        }
    }

    private static let discKey = "iaplus.rileyDisconnectedAt"
    private static let outageKey = "iaplus.rileyOutages"

    /// Coupures courtes de l'OrangeLink : [début, fin] (90 jours)
    static var outages: [(Date, Date)] {
        (UserDefaults.standard.array(forKey: outageKey) as? [[Double]] ?? []).compactMap {
            $0.count == 2 ? (Date(timeIntervalSince1970: $0[0]), Date(timeIntervalSince1970: $0[1])) : nil
        }
    }

    static func connectionChanged(_ connected: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let d = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        if !connected {
            if d.double(forKey: discKey) == 0 { d.set(now, forKey: discKey) }
            return
        }
        let start = d.double(forKey: discKey)
        guard start > 0 else { return }
        d.removeObject(forKey: discKey)
        let gap = now - start
        guard gap >= 10, gap <= 30 * 60 else { return }
        var arr = d.array(forKey: outageKey) as? [[Double]] ?? []
        arr.append([start, now])
        arr.removeAll { ($0.first ?? 0) < now - 90 * 86400 }
        d.set(arr, forKey: outageKey)
        lastRequest = .distantPast // redemander le niveau de pile tout de suite
    }

    static func record(_ pct: Int) {
        lock.lock()
        defer { lock.unlock() }
        var arr = UserDefaults.standard.array(forKey: key) as? [[Double]] ?? []
        let now = Date().timeIntervalSince1970
        if let l = arr.last, l.count == 2, l[1] == Double(pct), now - l[0] < 30 * 60 { return }
        arr.append([now, Double(pct)])
        arr.removeAll { $0.first ?? 0 < now - 90 * 86400 }
        UserDefaults.standard.set(arr, forKey: key)
        let jumped = arr.count >= 2 && arr[arr.count - 1][1] >= arr[arr.count - 2][1] + 15
        DispatchQueue.main.async { Foundation.NotificationCenter.default.post(name: changed, object: nil) }
        if jumped, IABatteryTimer.isOn(.riley) { Task { await IABatteryTimer.reschedule(.riley) } }
    }

    static func start() {
        guard observers.isEmpty else { return }
        let nc = Foundation.NotificationCenter.default
        observers.append(nc.addObserver(forName: .DeviceBatteryLevelUpdated, object: nil, queue: nil) { note in
            if let lvl = note.userInfo?[RileyLinkBluetoothDevice.batteryLevelKey] as? Int, (0 ... 100).contains(lvl) {
                record(lvl)
            }
        })
        // Coupure de connexion courte (10 s à 30 min) = pile probablement retirée puis remise
        observers.append(nc.addObserver(forName: .DeviceConnectionStateDidChange, object: nil, queue: nil) { note in
            guard let device = note.object as? RileyLinkBluetoothDevice else { return }
            connectionChanged(device.isConnected)
        })
        // Le RileyLink signale une fin de session à chaque échange avec la pompe (boucle toutes les 5 min)
        // et des tops d'horloge : on s'en sert pour savoir qu'il est là et lui demander sa pile.
        for name in [Notification.Name.DeviceDidStartIdle, .DeviceTimerDidTick, .DeviceConnectionStateDidChange] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: nil) { note in
                guard let device = note.object as? RileyLinkDevice else { return }
                markSeen()
                lock.lock()
                let due = Date().timeIntervalSince(lastRequest) > 30 * 60
                if due { lastRequest = Date() }
                lock.unlock()
                if due { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { device.updateBatteryLevel() } }
            })
        }
    }
}

struct IABatteryPoint: Identifiable {
    let date: Date
    let percent: Double
    var id: Date { date }
}

struct IABatteryCycle: Identifiable {
    let start: Date
    let end: Date
    let startPct: Double
    let endPct: Double
    var id: Date { start }
    var days: Double { end.timeIntervalSince(start) / 86400 }
    var perDay: Double { days > 0.5 ? (startPct - endPct) / days : 0 }
}

struct IABatteryReport {
    let points: [IABatteryPoint] // pile actuelle
    let start: IABatteryPoint?
    let current: IABatteryPoint?
    let perDay: Double? // % consommés par jour (régression)
    let eta10: Date?
    let previous: [IABatteryCycle]
    let note: String?
}

enum IABatteryMarkers {
    static func dates(_ k: IABatteryKind) -> [Date] {
        (UserDefaults.standard.array(forKey: k.markerKey) as? [Double] ?? []).map { Date(timeIntervalSince1970: $0) }.sorted()
    }

    static func add(_ k: IABatteryKind, _ d: Date = Date()) {
        // La date notée devient la dernière recharge : les dates notées plus tard sont retirées
        UserDefaults.standard.set((dates(k).filter { $0 < d } + [d]).map(\.timeIntervalSince1970), forKey: k.markerKey)
    }
}

enum IABattery {
    static func load(_ kind: IABatteryKind = .pump) async -> IABatteryReport {
        let all: [IABatteryPoint]
        if kind == .riley {
            all = IARileyBattery.points
        } else {
            all = await pumpPoints()
        }
        return analyse(all, kind)
    }

    static func pumpPoints() async -> [IABatteryPoint] {
        let ctx = CoreDataStack.shared.newTaskContext()
        return await ctx.perform {
            let r = NSFetchRequest<OpenAPS_Battery>(entityName: "OpenAPS_Battery")
            r.predicate = NSPredicate(format: "date > %@ AND display == YES", Date().addingTimeInterval(-90 * 86400) as NSDate)
            r.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            return ((try? ctx.fetch(r)) ?? []).compactMap { b in
                guard let d = b.date else { return nil }
                return IABatteryPoint(date: d, percent: b.percent)
            }
        }
    }

    private static func analyse(_ all: [IABatteryPoint], _ kind: IABatteryKind) -> IABatteryReport {
        guard !all.isEmpty else {
            return IABatteryReport(points: [], start: nil, current: nil, perDay: nil, eta10: nil, previous: [],
                                   note: kind == .pump ? "Pas encore d'historique de pile enregistré par Trio."
                                       : "Pas encore de niveau reçu du RileyLink. Il est lu toutes les 30 min environ, ou en ouvrant la fiche du RileyLink dans les réglages de la pompe.")
        }
        // Changements de pile : remontée d'au moins 15 points, ou date notée à la main
        var starts = [0]
        for i in 1 ..< all.count where all[i].percent >= all[i - 1].percent + 15 { starts.append(i) }
        for m in IABatteryMarkers.dates(kind) {
            if let i = all.firstIndex(where: { $0.date >= m }), !starts.contains(i) { starts.append(i) }
        }
        starts.sort()
        // Changement noté à la main après la dernière mesure : nouvelle pile en attente de mesure
        let pendingMarker = IABatteryMarkers.dates(kind).last.flatMap { m in m > all.last!.date ? m : nil }
        if pendingMarker != nil { starts.append(all.count) }
        var cycles: [IABatteryCycle] = []
        for (k, s) in starts.enumerated() where k + 1 < starts.count {
            let e = starts[k + 1] - 1
            guard e > s else { continue }
            cycles.append(IABatteryCycle(start: all[s].date, end: all[e].date, startPct: all[s].percent, endPct: all[e].percent))
        }
        if let m = pendingMarker {
            return IABatteryReport(points: [], start: IABatteryPoint(date: m, percent: 100), current: nil, perDay: nil, eta10: nil,
                                   previous: Array(cycles.suffix(6)),
                                   note: "Pile changée le \(IAFormat.dayTime.string(from: m)), en attente de la première mesure de la pompe (à la prochaine boucle).")
        }
        let seg = Array(all[starts.last!...])
        let first = seg.first!, last = seg.last!
        // Pente par moindres carrés sur la pile actuelle
        var perDay: Double?
        var eta: Date?
        var note: String?
        let spanH = last.date.timeIntervalSince(first.date) / 3600
        if seg.count >= 6, spanH >= 24 {
            let xs = seg.map { $0.date.timeIntervalSince(first.date) / 3600 }
            let ys = seg.map(\.percent)
            let n = Double(xs.count)
            let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
            let num = zip(xs, ys).map { ($0 - mx) * ($1 - my) }.reduce(0, +)
            let den = xs.map { ($0 - mx) * ($0 - mx) }.reduce(0, +)
            if den > 0 {
                let slope = num / den // % par heure
                if slope < 0 {
                    perDay = -slope * 24
                    if last.percent > 10 { eta = Date().addingTimeInterval((last.percent - 10) / -slope * 3600) }
                } else {
                    note = "La courbe ne baisse pas encore assez pour estimer."
                }
            }
        } else {
            note = "Il faut au moins 24 h de suivi sur cette pile pour estimer la consommation."
        }
        return IABatteryReport(points: seg, start: first, current: last, perDay: perDay, eta10: eta,
                               previous: Array(cycles.suffix(6)), note: note)
    }
}

struct IABatteryView: View {
    var kind: IABatteryKind = .pump
    @State private var r: IABatteryReport?

    var body: some View {
        List {
            IABatteryTimerSection(kind: kind) { Task { self.r = await IABattery.load(kind) } }
            if let r {
                Section {
                    if let s = r.start, let c = r.current {
                        row("Départ de la pile", "\(Int(s.percent)) % le \(IAFormat.dayTime.string(from: s.date))")
                        row("Actuel", "\(Int(c.percent)) %")
                    } else if let s = r.start {
                        row("Pile changée le", IAFormat.dayTime.string(from: s.date))
                    }
                    if let p = r.perDay { row("Consommation moyenne", String(format: "%.1f %% par jour", p)) }
                    if let e = r.eta10 {
                        row("10 % estimé le", IAFormat.dayTime.string(from: e))
                        row("Dans environ", String(format: "%.1f jours", e.timeIntervalSinceNow / 86400))
                    }
                    if let n = r.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                }

                if !r.points.isEmpty {
                    Section("Courbe de la pile actuelle") {
                        Chart {
                            ForEach(r.points) { p in
                                LineMark(x: .value("Date", p.date), y: .value("%", p.percent))
                                    .foregroundStyle(by: .value("Série", "Mesuré"))
                            }
                            if let c = r.current, let e = r.eta10 {
                                LineMark(x: .value("Date", c.date), y: .value("%", c.percent))
                                    .foregroundStyle(by: .value("Série", "Projection"))
                                LineMark(x: .value("Date", e), y: .value("%", 10.0))
                                    .foregroundStyle(by: .value("Série", "Projection"))
                                PointMark(x: .value("Date", e), y: .value("%", 10.0)).foregroundStyle(.red)
                            }
                            RuleMark(y: .value("Seuil", 10)).foregroundStyle(.red.opacity(0.5)).lineStyle(StrokeStyle(dash: [4]))
                        }
                        .chartForegroundStyleScale(["Mesuré": Color.green, "Projection": Color.orange])
                        .chartYScale(domain: 0.0 ... 100.0)
                        .frame(height: 220)
                        Text(kind == .pump ? "Vert : mesures de la pompe." : "Vert : mesures du RileyLink.")
                            .font(.caption2).foregroundStyle(.secondary)
                        Text("Orange : projection à la consommation moyenne jusqu'à 10 %.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }

                if !r.previous.isEmpty {
                    Section("Piles précédentes") {
                        ForEach(r.previous.reversed()) { c in
                            Text(String(format: "Du %@ au %@ : %.0f→%.0f %%, %.1f jours, %.1f %% par jour",
                                        IAFormat.dayTime.string(from: c.start), IAFormat.dayTime.string(from: c.end),
                                        c.startPct, c.endPct, c.days, c.perDay))
                                .font(.caption)
                        }
                    }
                }

                Section {
                    Button(kind == .pump ? "J'ai changé la pile maintenant" : "J'ai rechargé ou changé la pile maintenant") {
                        IABatteryTimer.recharged(kind)
                        Task { self.r = await IABattery.load(kind) }
                    }
                } footer: {
                    Text(kind == .pump
                        ? "Le changement de pile est détecté tout seul quand le niveau remonte. Le bouton sert si la détection l'a manqué. Les pourcentages viennent de la pompe : avec une pile lithium ils baissent par paliers, l'estimation s'affine avec le temps."
                        : "Niveau lu sur le RileyLink / OrangeLink environ toutes les 30 min, seulement quand Trio tourne. Une recharge ou un changement de pile est détecté tout seul quand le niveau remonte.")
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(kind.title)
        .task { r = await IABattery.load(kind) }
    }

    private func row(_ a: String, _ b: String) -> some View {
        HStack { Text(a); Spacer(); Text(b).monospacedDigit().foregroundStyle(.secondary) }
    }
}

/// Rend l'indicateur de pile de l'écran d'accueil cliquable
struct IABatteryTap: ViewModifier {
    var kind: IABatteryKind = .pump
    @State private var show = false

    func body(content: Content) -> some View {
        Button { show = true } label: { content }
            .buttonStyle(.plain)
            .sheet(isPresented: $show) {
                NavigationStack {
                    IABatteryView(kind: kind)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Fermer") { show = false } } }
                }
            }
    }
}

/// Pile du RileyLink / OrangeLink sur l'écran d'accueil, à côté de celle de la pompe.
/// Affichée seulement si un niveau a été reçu dans les dernières 24 h.
struct IARileyBatteryBadge: View {
    @State private var p = IARileyBattery.latest
    @State private var seen = IARileyBattery.lastSeen
    @State private var days: Double?
    @State private var timerAge: Double?
    @State private var timerOn = false

    private var present: Bool {
        let recent = [p?.date, seen].compactMap { $0 }.max()
        return recent.map { Date().timeIntervalSince($0) < 24 * 3600 } ?? false
    }

    var body: some View {
        Group {
            if present {
                HStack(spacing: 4) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.caption)
                        .foregroundStyle(timerAge.map { IABatteryTimer.color(.riley, IABatteryTimer.level(.riley, ageDays: $0)) }
                            ?? p.map { $0.percent > 30 ? Color.green : $0.percent > 15 ? Color.orange : Color.red } ?? Color.secondary)
                    // Pile rechargeable 1,5 V : pas de %, seulement le nombre de jours depuis la recharge (comme la pompe)
                    if !timerOn {
                        Text(p.map { "\(Int($0.percent)) %" } ?? "… %")
                            .font(.callout).fontWeight(.bold).fontDesign(.rounded)
                    }
                    if timerOn, timerAge == nil {
                        Text("? j").font(.callout).fontWeight(.bold).fontDesign(.rounded).foregroundStyle(.secondary)
                    } else if let timerAge {
                        Text(timerAge < 1 ? String(format: "%.0f h", timerAge * 24) : String(format: "%.1f j", timerAge))
                            .font(timerOn ? .callout : .caption).fontWeight(.bold).fontDesign(.rounded)
                            .foregroundStyle(IABatteryTimer.color(.riley, IABatteryTimer.level(.riley, ageDays: timerAge)))
                    } else if let days {
                        Text(days >= 1 ? String(format: "%.0f j", days) : String(format: "%.0f h", days * 24))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Pile du RileyLink"))
                .accessibilityValue(Text(p.map { "\(Int($0.percent)) %" } ?? "inconnu"))
                .modifier(IABatteryTap(kind: .riley))
            }
        }
        .onReceive(Foundation.NotificationCenter.default.publisher(for: IARileyBattery.changed)) { _ in
            p = IARileyBattery.latest
            seen = IARileyBattery.lastSeen
            Task { await estimate() }
        }
        .onReceive(Foundation.NotificationCenter.default.publisher(for: IABatteryTimer.changed)) { _ in
            Task { await estimate() }
        }
        .task { await estimate() }
    }

    private func estimate() async {
        let r = await IABattery.load(.riley)
        days = r.eta10.map { max(0, $0.timeIntervalSinceNow / 86400) }
        timerOn = IABatteryTimer.isOn(.riley)
        if timerOn { _ = await IABatteryTimer.previousDurations(.riley) } // remet à jour la durée apprise (sinon ancienne valeur)
        if timerOn, let c = await IABatteryTimer.chargeDate(.riley) {
            timerAge = Date().timeIntervalSince(c) / 86400
        } else {
            timerAge = nil
        }
    }
}
