import CoreData
import Foundation

// Trio IA+ : lecture des données Trio (lecture seule) et outils communs

struct IAGlucose {
    let date: Date
    let value: Double // mg/dL
}

struct IACarb {
    let date: Date
    let carbs: Double
    let fat: Double
    let protein: Double
    let note: String
    var isFPU: Bool = false // glucides équivalents des lipides/protéines, étalés par Trio
}

struct IABolus {
    let date: Date
    let units: Double
    let smb: Bool
    let external: Bool
}

struct IALoop {
    let date: Date
    let rate: Double? // débit temporaire posé (U/h)
    let scheduled: Double? // basal programmé (U/h)
    let enacted: Bool
    let iob: Double?
    let sens: Double? // ratio autosens
}

struct IAScheduleEntry {
    let minute: Int
    let value: Double
}

struct IAProfile {
    var basal: [IAScheduleEntry] = []
    var cr: [IAScheduleEntry] = []
    var isf: [IAScheduleEntry] = [] // toujours en mg/dL par U
    var isfUnits: GlucoseUnits = .mgdL
    var dia: Double? // durée d'action de l'insuline réglée (h)
    var bolusFactor: Double? // pourcentage de bolus recommandé (0-1)
    var peak: Double? // pic d'action (min)
    var curve: String?
    var autosensMin: Double = 0.7 // réglages Trio (relus, pas recopiés)
    var autosensMax: Double = 1.2

    static func value(_ entries: [IAScheduleEntry], at date: Date) -> Double? {
        guard !entries.isEmpty else { return nil }
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return entries.last(where: { $0.minute <= m })?.value ?? entries.first?.value
    }

    func basal(at d: Date) -> Double? { Self.value(basal, at: d) }
    func cr(at d: Date) -> Double? { Self.value(cr, at: d) }
    func isf(at d: Date) -> Double? { Self.value(isf, at: d) }
}

struct IATDD {
    let date: Date
    let total: Double
    let bolus: Double
}

struct IADataset {
    let from: Date
    let to: Date
    var glucose: [IAGlucose] = []
    var carbs: [IACarb] = []
    var boluses: [IABolus] = []
    var loops: [IALoop] = []
    var tdd: [IATDD] = []
    var siteChanges: [Date] = []
    var pumpSiteChanges: [Date] = []
    var profile = IAProfile()

    /// Glycémie la plus proche d'un instant, dans une tolérance en minutes
    func bg(at d: Date, tolerance: Double = 10) -> Double? {
        var lo = 0, hi = glucose.count - 1
        guard hi >= 0 else { return nil }
        while lo < hi {
            let mid = (lo + hi) / 2
            if glucose[mid].date < d { lo = mid + 1 } else { hi = mid }
        }
        var best: IAGlucose?
        for i in [lo - 1, lo] where i >= 0 && i < glucose.count {
            let g = glucose[i]
            if best == nil || abs(g.date.timeIntervalSince(d)) < abs(best!.date.timeIntervalSince(d)) { best = g }
        }
        guard let b = best, abs(b.date.timeIntervalSince(d)) <= tolerance * 60 else { return nil }
        return b.value
    }

    // Les listes sont triées par date : recherche dichotomique au lieu de parcourir tout l'historique
    // (l'analyse fait des milliers de recherches, c'est ce qui économise le plus de batterie).
    private static func lower<T>(_ arr: [T], _ d: Date, _ key: (T) -> Date) -> Int {
        var lo = 0, hi = arr.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if key(arr[mid]) < d { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private static func slice<T>(_ arr: [T], _ a: Date, _ b: Date, _ key: (T) -> Date) -> [T] {
        guard b > a, !arr.isEmpty else { return [] }
        let i = lower(arr, a, key), j = lower(arr, b, key)
        return i < j ? Array(arr[i ..< j]) : []
    }

    func glucose(from a: Date, to b: Date) -> [IAGlucose] { Self.slice(glucose, a, b) { $0.date } }
    func carbs(from a: Date, to b: Date) -> [IACarb] { Self.slice(carbs, a, b) { $0.date } }
    func boluses(from a: Date, to b: Date) -> [IABolus] { Self.slice(boluses, a, b) { $0.date } }
    func loops(from a: Date, to b: Date) -> [IALoop] { Self.slice(loops, a, b) { $0.date } }

    func iob(near d: Date) -> Double? {
        loops(from: d.addingTimeInterval(-6 * 60), to: d.addingTimeInterval(6 * 60))
            .min(by: { abs($0.date.timeIntervalSince(d)) < abs($1.date.timeIntervalSince(d)) })?.iob
    }

    /// Insuline délivrée au-dessus (ou en dessous) du basal programmé entre deux instants, via les débits temporaires
    func tempExcess(from a: Date, to b: Date) -> Double {
        var u = 0.0
        for l in loops(from: a, to: b) where l.enacted {
            if let r = l.rate, let s = l.scheduled { u += (r - s) * 5 / 60 }
        }
        return u
    }
}

/// Changements de site notés à la main (bouton dans Trio IA+)
enum IASiteMarkers {
    /// Dernier changement de cathéter (amorçage de canule) mémorisé par la pompe Medtronic dans Trio :
    /// c'est la date affichée en « Âge de la canule ». Lu dans l'état sauvegardé de la pompe.
    static func pumpStateSetChange() -> Date? {
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PumpManagerState.plist"),
            let data = try? Data(contentsOf: url),
            let pl = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
            let st = pl["state"] as? [String: Any]
        else { return nil }
        return st["lastSetChangeDate"] as? Date
    }

    /// Événements pompe qui signalent un changement de site (amorçage de canule, rembobinage, changement de site)
    /// Seul l'amorçage de canule (prime « fixe », noté SiteChange par Trio) compte comme changement de site.
    /// Rewind + Prime manuel = changement de réservoir et purge de la tubulure, ce n'est pas un nouveau site.
    static let pumpTypes: Set<String> = ["SiteChange", "Site Change"]
    private static let key = "iaplus.siteChanges"
    static var dates: [Date] {
        get { (UserDefaults.standard.array(forKey: key) as? [Double] ?? []).map { Date(timeIntervalSince1970: $0) }.sorted() }
        set { UserDefaults.standard.set(newValue.map(\.timeIntervalSince1970), forKey: key) }
    }

    static func add(_ d: Date = Date()) { dates = dates + [d] }
    static func remove(_ d: Date) { dates = dates.filter { abs($0.timeIntervalSince(d)) > 1 } }
}

enum IAData {
    static func load(days: Int) async -> IADataset {
        let to = Date()
        let from = to.addingTimeInterval(-Double(days) * 86400)
        let ctx = CoreDataStack.shared.newTaskContext()
        var ds: IADataset = await ctx.perform {
            var ds = IADataset(from: from, to: to)

            let g = GlucoseStored.fetchRequest()
            g.predicate = NSPredicate(format: "date > %@", from as NSDate)
            g.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            ds.glucose = ((try? ctx.fetch(g)) ?? []).compactMap { x in
                guard let d = x.date, x.glucose > 20 else { return nil }
                return IAGlucose(date: d, value: Double(x.glucose))
            }

            let c = CarbEntryStored.fetchRequest()
            c.predicate = NSPredicate(format: "date > %@ AND isFPU == NO", from as NSDate)
            c.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            ds.carbs = ((try? ctx.fetch(c)) ?? []).compactMap { x in
                guard let d = x.date else { return nil }
                return IACarb(date: d, carbs: x.carbs, fat: x.fat, protein: x.protein, note: x.note ?? "", isFPU: x.isFPU)
            }

            let p = PumpEventStored.fetchRequest()
            p.predicate = NSPredicate(format: "timestamp > %@", from as NSDate)
            p.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]
            for e in (try? ctx.fetch(p)) ?? [] {
                guard let t = e.timestamp else { continue }
                if let b = e.bolus {
                    let u = b.amount?.doubleValue ?? 0
                    if u > 0 { ds.boluses.append(IABolus(date: t, units: u, smb: b.isSMB, external: b.isExternal)) }
                } else if IASiteMarkers.pumpTypes.contains(e.type ?? "") {
                    if let last = ds.siteChanges.last, t.timeIntervalSince(last) < 6 * 3600 { continue }
                    ds.siteChanges.append(t)
                }
            }

            let o = OrefDetermination.fetchRequest()
            o.predicate = NSPredicate(format: "deliverAt > %@", from as NSDate)
            o.sortDescriptors = [NSSortDescriptor(key: "deliverAt", ascending: true)]
            o.propertiesToFetch = ["deliverAt", "rate", "scheduledBasal", "enacted", "iob", "sensitivityRatio"]
            ds.loops = ((try? ctx.fetch(o)) ?? []).compactMap { x in
                guard let d = x.deliverAt else { return nil }
                return IALoop(
                    date: d,
                    rate: x.rate?.doubleValue,
                    scheduled: x.scheduledBasal?.doubleValue,
                    enacted: x.enacted,
                    iob: x.iob?.doubleValue,
                    sens: x.sensitivityRatio?.doubleValue
                )
            }

            let t = NSFetchRequest<NSManagedObject>(entityName: "TDDStored")
            t.predicate = NSPredicate(format: "date > %@", from as NSDate)
            t.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            ds.tdd = ((try? ctx.fetch(t)) ?? []).compactMap { x in
                guard let d = x.value(forKey: "date") as? Date else { return nil }
                let total = (x.value(forKey: "total") as? NSDecimalNumber)?.doubleValue ?? 0
                let bolus = (x.value(forKey: "bolus") as? NSDecimalNumber)?.doubleValue ?? 0
                return IATDD(date: d, total: total, bolus: bolus)
            }
            return ds
        }

        // Réglages actuels (fichiers OpenAPS, lecture seule)
        let fs = BaseFileStorage()
        if let b = await fs.retrieveAsync(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) {
            ds.profile.basal = b.map { IAScheduleEntry(minute: $0.minutes, value: NSDecimalNumber(decimal: $0.rate).doubleValue) }
        }
        if let c = await fs.retrieveAsync(OpenAPS.Settings.carbRatios, as: CarbRatios.self) {
            ds.profile.cr = c.schedule.map { IAScheduleEntry(minute: $0.offset, value: NSDecimalNumber(decimal: $0.ratio).doubleValue) }
        }
        if let i = await fs.retrieveAsync(OpenAPS.Settings.insulinSensitivities, as: InsulinSensitivities.self) {
            let f = i.units == .mmolL ? 18.0 : 1.0
            ds.profile.isfUnits = i.userPreferredUnits
            ds.profile.isf = i.sensitivities.map {
                IAScheduleEntry(minute: $0.offset, value: NSDecimalNumber(decimal: $0.sensitivity).doubleValue * f)
            }
        }

        if let ps = await fs.retrieveAsync(OpenAPS.Settings.settings, as: PumpSettings.self) {
            ds.profile.dia = NSDecimalNumber(decimal: ps.insulinActionCurve).doubleValue
        }
        if let ts = await fs.retrieveAsync(OpenAPS.Trio.settings, as: TrioSettings.self) {
            ds.profile.bolusFactor = NSDecimalNumber(decimal: ts.overrideFactor).doubleValue
        }
        if let pr = await fs.retrieveAsync(OpenAPS.Settings.preferences, as: Preferences.self) {
            ds.profile.curve = pr.curve.rawValue
            ds.profile.peak = NSDecimalNumber(decimal: pr.insulinPeakTime).doubleValue
            ds.profile.autosensMin = NSDecimalNumber(decimal: pr.autosensMin).doubleValue
            ds.profile.autosensMax = NSDecimalNumber(decimal: pr.autosensMax).doubleValue
        }

        // Même date que « Âge de la canule » dans les réglages de la pompe (amorçage de canule mémorisé par MinimedKit)
        if let sc = IASiteMarkers.pumpStateSetChange(), sc > from,
           !ds.siteChanges.contains(where: { abs($0.timeIntervalSince(sc)) < 3600 })
        {
            ds.siteChanges = (ds.siteChanges + [sc]).sorted()
        }
        ds.pumpSiteChanges = ds.siteChanges
        var merged: [Date] = []
        for d in (ds.siteChanges + IASiteMarkers.dates.filter { $0 > from }).sorted() {
            if let l = merged.last, d.timeIntervalSince(l) < 6 * 3600 { merged[merged.count - 1] = d; continue }
            merged.append(d)
        }
        ds.siteChanges = merged
        return ds
    }
}

/// Statistiques glycémiques classiques
struct IAStats {
    let mean: Double
    let sd: Double
    let cv: Double
    let gmi: Double
    let tir: Double
    let tbr70: Double
    let tbr54: Double
    let tar180: Double
    let tar250: Double
    let coverage: Double
    let count: Int

    init(_ g: [IAGlucose], days: Double) {
        let v = g.map(\.value)
        count = v.count
        let n = Double(max(1, v.count))
        mean = v.reduce(0, +) / n
        let m = mean
        sd = sqrt(v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / n)
        cv = mean > 0 ? sd / mean * 100 : 0
        gmi = 3.31 + 0.02392 * mean
        func pct(_ f: (Double) -> Bool) -> Double { Double(v.filter(f).count) / n * 100 }
        tir = pct { $0 >= 70 && $0 <= 180 }
        tbr70 = pct { $0 < 70 }
        tbr54 = pct { $0 < 54 }
        tar180 = pct { $0 > 180 }
        tar250 = pct { $0 > 250 }
        coverage = min(100, Double(v.count) / max(1, days * 288) * 100)
    }

    var text: String {
        String(
            format: "moyenne %.0f mg/dL, GMI %.1f %%, CV %.0f %%, TIR 70-180 %.0f %%, <70 %.1f %%, <54 %.1f %%, >180 %.0f %%, >250 %.0f %%, couverture capteur %.0f %%",
            mean, gmi, cv, tir, tbr70, tbr54, tar180, tar250, coverage
        )
    }
}

/// Percentiles par heure pour le profil type (AGP)
struct IAAGPPoint: Identifiable {
    let hour: Int
    let p10: Double, p25: Double, p50: Double, p75: Double, p90: Double
    var id: Int { hour }

    static func compute(_ g: [IAGlucose]) -> [IAAGPPoint] {
        var buckets = [[Double]](repeating: [], count: 24)
        for x in g { buckets[Calendar.current.component(.hour, from: x.date)].append(x.value) }
        return buckets.enumerated().compactMap { h, v in
            guard v.count >= 6 else { return nil }
            let s = v.sorted()
            func q(_ p: Double) -> Double { s[min(s.count - 1, Int(Double(s.count - 1) * p))] }
            return IAAGPPoint(hour: h, p10: q(0.1), p25: q(0.25), p50: q(0.5), p75: q(0.75), p90: q(0.9))
        }
    }
}

enum IAFormat {
    static func hm(_ minute: Int) -> String { String(format: "%02dh%02d", minute / 60, minute % 60) }
    static let day: DateFormatter = { let f = DateFormatter(); f.dateFormat = "EEE dd/MM"; f.locale = Locale(identifier: "fr_FR"); return f }()
    static let dayTime: DateFormatter = { let f = DateFormatter(); f.dateFormat = "dd/MM HH:mm"; return f }()
    static func isf(_ mgdl: Double, _ u: GlucoseUnits) -> String {
        u == .mmolL ? String(format: "%.1f mmol/L/U", mgdl / 18) : String(format: "%.0f mg/dL/U", mgdl)
    }
}

extension CarbAIService {
    /// Conversation avec consigne système, pour les questions IA et les textes d'analyse
    static func chat(system: String, messages: [(role: String, text: String)], maxTokens: Int = 1500) async throws -> String {
        let p = CarbAISettings.provider
        let base = CarbAISettings.url(p).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let model = CarbAISettings.model(p)
        let key = CarbAISettings.key(p)
        var req: URLRequest
        var body: [String: Any]
        let msgs: [[String: Any]] = messages.map { ["role": $0.role, "content": $0.text] }

        if p == .claude {
            guard let url = URL(string: base + "/v1/messages") else { throw NSError(domain: "IA", code: 1) }
            req = URLRequest(url: url)
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = ["model": model, "max_tokens": maxTokens, "system": system, "messages": msgs]
        } else {
            guard let url = URL(string: base + "/chat/completions") else { throw NSError(domain: "IA", code: 1) }
            req = URLRequest(url: url)
            if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            body = ["model": model, "max_tokens": maxTokens, "messages": [["role": "system", "content": system]] + msgs]
        }
        req.httpMethod = "POST"
        req.timeoutInterval = p == .ollama ? 300 : 90
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await IANet.perform(req, provider: p)
        if let http = resp as? HTTPURLResponse {
            if http.statusCode == 200 { IAUsage.record(p) } else if http.statusCode == 429 { IAUsage.markExhausted(p) }
        }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(domain: "IA", code: code, userInfo: [
                NSLocalizedDescriptionKey: "Erreur \(code) : \(String(data: data, encoding: .utf8)?.prefix(200) ?? "")"
            ])
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if p == .claude {
            return ((json?["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
        }
        let msg = (json?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
        return msg?["content"] as? String ?? ""
    }
}


/// Envoi avec nouvelles tentatives quand le serveur de l'IA est surchargé (erreurs 500, 502, 503, 504),
/// puis bascule sur le modèle de secours s'il est réglé.
enum IANet {
    static func fallbackModel(_ p: CarbAIProvider) -> String {
        UserDefaults.standard.string(forKey: "carbAI.fallback.\(p.rawValue)") ?? (p == .gemini ? "gemini-2.5-flash-lite" : "")
    }

    static func setFallbackModel(_ v: String, _ p: CarbAIProvider) {
        UserDefaults.standard.set(v, forKey: "carbAI.fallback.\(p.rawValue)")
    }

    static func perform(_ req: URLRequest, provider p: CarbAIProvider) async throws -> (Data, URLResponse) {
        let busy: Set<Int> = [500, 502, 503, 504, 529]
        var last: (Data, URLResponse)?
        for delay in [0.0, 2.0, 5.0] {
            if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            let r = try await URLSession.shared.data(for: req)
            last = r
            guard let http = r.1 as? HTTPURLResponse, busy.contains(http.statusCode) else { return r }
        }
        let fb = fallbackModel(p)
        if !fb.isEmpty, let body = req.httpBody,
           var json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           (json["model"] as? String) != fb
        {
            json["model"] = fb
            var r2 = req
            r2.httpBody = try JSONSerialization.data(withJSONObject: json)
            let r = try await URLSession.shared.data(for: r2)
            if let http = r.1 as? HTTPURLResponse, !busy.contains(http.statusCode) { return r }
            last = r
        }
        if let l = last, let http = l.1 as? HTTPURLResponse, busy.contains(http.statusCode) {
            throw NSError(domain: "IA", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Le serveur de l'IA est surchargé (erreur \(http.statusCode)), même après 3 essais\(fb.isEmpty ? "" : " et le modèle de secours"). Réessaie dans quelques minutes ou choisis un autre modèle dans Réglages IA."
            ])
        }
        return try await URLSession.shared.data(for: req)
    }
}
