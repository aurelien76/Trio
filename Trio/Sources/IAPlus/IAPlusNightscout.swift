import CryptoKit
import Foundation

// Trio IA+ : lecture de l'historique long (plus de 90 jours) depuis Nightscout, en lecture seule
// Trio ne garde que 90 jours sur le téléphone, Nightscout garde tout.

enum IANightscout {
    static var config: (url: String, secret: String)? {
        let kc = BaseKeychain()
        let u: String? = kc.getValue(String.self, forKey: NightscoutConfig.Config.urlKey)
        let s: String? = kc.getValue(String.self, forKey: NightscoutConfig.Config.secretKey)
        guard let url = u?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), !url.isEmpty else { return nil }
        return (url, s ?? "")
    }

    private static func request(_ path: String, _ query: [URLQueryItem]) async throws -> Any {
        guard let c = config, var comp = URLComponents(string: c.url + path) else {
            throw NSError(domain: "NS", code: 1, userInfo: [NSLocalizedDescriptionKey: "Nightscout n'est pas configuré dans Trio."])
        }
        comp.queryItems = query
        guard let url = comp.url else { throw NSError(domain: "NS", code: 2) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        if !c.secret.isEmpty {
            let hash = Insecure.SHA1.hash(data: Data(c.secret.utf8)).map { String(format: "%02x", $0) }.joined()
            req.setValue(hash, forHTTPHeaderField: "api-secret")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "NS", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Nightscout a répondu \((resp as? HTTPURLResponse)?.statusCode ?? 0)."
            ])
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Glycémies, repas et bolus entre deux dates, par tranches de 15 jours
    static func dataset(from: Date, to: Date) async throws -> IADataset {
        var ds = IADataset(from: from, to: to)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        func date(_ s: String?) -> Date? { s.flatMap { iso.date(from: $0) ?? iso2.date(from: $0) } }

        var a = from
        while a < to {
            let b = min(to, a.addingTimeInterval(15 * 86400))
            let ms0 = String(Int(a.timeIntervalSince1970 * 1000)), ms1 = String(Int(b.timeIntervalSince1970 * 1000))
            if let arr = try await request("/api/v1/entries/sgv.json", [
                URLQueryItem(name: "find[date][$gte]", value: ms0),
                URLQueryItem(name: "find[date][$lt]", value: ms1),
                URLQueryItem(name: "count", value: "6000")
            ]) as? [[String: Any]] {
                for e in arr {
                    guard let ms = e["date"] as? Double, let v = e["sgv"] as? Double, v > 20 else { continue }
                    ds.glucose.append(IAGlucose(date: Date(timeIntervalSince1970: ms / 1000), value: v))
                }
            }
            if let arr = try await request("/api/v1/treatments.json", [
                URLQueryItem(name: "find[created_at][$gte]", value: iso2.string(from: a)),
                URLQueryItem(name: "find[created_at][$lt]", value: iso2.string(from: b)),
                URLQueryItem(name: "count", value: "6000")
            ]) as? [[String: Any]] {
                for t in arr {
                    guard let d = date(t["created_at"] as? String) else { continue }
                    if let c = t["carbs"] as? Double, c > 0 {
                        ds.carbs.append(IACarb(date: d, carbs: c, fat: t["fat"] as? Double ?? 0, protein: t["protein"] as? Double ?? 0,
                                               note: t["notes"] as? String ?? ""))
                    }
                    if let u = t["insulin"] as? Double, u > 0 {
                        let type = (t["eventType"] as? String ?? "").lowercased()
                        let smb = type.contains("smb") || (t["isSMB"] as? Bool ?? false)
                        ds.boluses.append(IABolus(date: d, units: u, smb: smb, external: false))
                    }
                }
            }
            a = b
        }
        ds.glucose.sort { $0.date < $1.date }
        ds.carbs.sort { $0.date < $1.date }
        ds.boluses.sort { $0.date < $1.date }
        // Réglages actuels depuis Trio
        let local = await IAData.load(days: 1)
        ds.profile = local.profile
        return ds
    }
}
