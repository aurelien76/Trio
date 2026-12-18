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
