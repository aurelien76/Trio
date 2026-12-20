import Charts
import CoreData
import Foundation
import SwiftUI

// Trio IA+ : suivi de la pile de la pompe (courbe, consommation par jour, date estimée à 10 %)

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
    private static let key = "iaplus.batteryChanges"
    static var dates: [Date] {
        get { (UserDefaults.standard.array(forKey: key) as? [Double] ?? []).map { Date(timeIntervalSince1970: $0) }.sorted() }
        set { UserDefaults.standard.set(newValue.map(\.timeIntervalSince1970), forKey: key) }
    }

    static func add(_ d: Date = Date()) { dates = dates + [d] }
}

enum IABattery {
    static func load() async -> IABatteryReport {
        let ctx = CoreDataStack.shared.newTaskContext()
        let all: [IABatteryPoint] = await ctx.perform {
            let r = NSFetchRequest<OpenAPS_Battery>(entityName: "OpenAPS_Battery")
            r.predicate = NSPredicate(format: "date > %@ AND display == YES", Date().addingTimeInterval(-90 * 86400) as NSDate)
            r.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            return ((try? ctx.fetch(r)) ?? []).compactMap { b in
                guard let d = b.date else { return nil }
                return IABatteryPoint(date: d, percent: b.percent)
            }
        }
        guard !all.isEmpty else {
            return IABatteryReport(points: [], start: nil, current: nil, perDay: nil, eta10: nil, previous: [],
                                   note: "Pas encore d'historique de pile enregistré par Trio.")
        }
        // Changements de pile : remontée d'au moins 15 points, ou date notée à la main
        var starts = [0]
        for i in 1 ..< all.count where all[i].percent >= all[i - 1].percent + 15 { starts.append(i) }
        for m in IABatteryMarkers.dates {
            if let i = all.firstIndex(where: { $0.date >= m }), !starts.contains(i) { starts.append(i) }
        }
        starts.sort()
        var cycles: [IABatteryCycle] = []
        for (k, s) in starts.enumerated() where k + 1 < starts.count {
            let e = starts[k + 1] - 1
            guard e > s else { continue }
            cycles.append(IABatteryCycle(start: all[s].date, end: all[e].date, startPct: all[s].percent, endPct: all[e].percent))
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
    @State private var r: IABatteryReport?

    var body: some View {
        List {
            if let r {
                Section {
                    if let s = r.start, let c = r.current {
                        row("Départ de la pile", "\(Int(s.percent)) % le \(IAFormat.dayTime.string(from: s.date))")
                        row("Actuel", "\(Int(c.percent)) %")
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
                        Text("Vert : mesures de la pompe. Orange : projection à la consommation moyenne jusqu'à 10 %.")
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
                    Button("J'ai changé la pile maintenant") {
                        IABatteryMarkers.add()
                        Task { self.r = await IABattery.load() }
                    }
                } footer: {
                    Text("Le changement de pile est détecté tout seul quand le niveau remonte. Le bouton sert si la détection l'a manqué. Les pourcentages viennent de la pompe : avec une pile lithium ils baissent par paliers, l'estimation s'affine avec le temps.")
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Pile de la pompe")
        .task { r = await IABattery.load() }
    }

    private func row(_ a: String, _ b: String) -> some View {
        HStack { Text(a); Spacer(); Text(b).monospacedDigit().foregroundStyle(.secondary) }
    }
}

/// Rend l'indicateur de pile de l'écran d'accueil cliquable
struct IABatteryTap: ViewModifier {
    @State private var show = false

    func body(content: Content) -> some View {
        Button { show = true } label: { content }
            .buttonStyle(.plain)
            .sheet(isPresented: $show) {
                NavigationStack {
                    IABatteryView()
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Fermer") { show = false } } }
                }
            }
    }
}
