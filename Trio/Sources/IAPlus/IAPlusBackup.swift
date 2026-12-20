import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Trio IA+ : sauvegarde et restauration des réglages et de l'historique IA (changement de téléphone, réinstallation)

enum IAPlusBackup {
    private static let d = UserDefaults.standard
    static let prefixes = ["iaplus.", "carbAI.", "insulinAI."]

    static var enabled: Bool {
        get { d.object(forKey: "iaplus.backupOn") as? Bool ?? true }
        set { d.set(newValue, forKey: "iaplus.backupOn") }
    }

    static var includeKeys: Bool {
        get { d.bool(forKey: "iaplus.backupKeys") }
        set { d.set(newValue, forKey: "iaplus.backupKeys") }
    }

    private static var analysisFile: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("iaplus_analysis.json")
    }

    private static func encode(_ v: Any) -> Any? {
        switch v {
        case let x as Data: return ["__data": x.base64EncodedString()]
        case let x as Date: return ["__date": x.timeIntervalSince1970]
        case let x as [Any]: return x.compactMap { encode($0) }
        case let x as [String: Any]: return x.compactMapValues { encode($0) }
        case is String, is NSNumber: return v
        default: return nil
        }
    }

    private static func decode(_ v: Any) -> Any {
        if let x = v as? [String: Any] {
            if let b = x["__data"] as? String, let data = Data(base64Encoded: b) { return data }
            if let t = x["__date"] as? Double { return Date(timeIntervalSince1970: t) }
            return x.mapValues { decode($0) }
        }
        if let x = v as? [Any] { return x.map { decode($0) } }
        return v
    }

    /// Crée le fichier de sauvegarde Trio IA+
    static func export() throws -> URL {
        var defaults: [String: Any] = [:]
        for (k, v) in d.dictionaryRepresentation() where prefixes.contains(where: { k.hasPrefix($0) }) {
            if let e = encode(v) { defaults[k] = e }
        }
        var root: [String: Any] = [
            "format": "trio-ia-plus",
            "version": 1,
            "date": ISO8601DateFormatter().string(from: Date()),
            "defaults": defaults
        ]
        if let a = try? Data(contentsOf: analysisFile) { root["analysis"] = a.base64EncodedString() }
        if includeKeys {
            var keys: [String: String] = [:]
            for p in CarbAIProvider.allCases {
                let k = CarbAISettings.key(p)
                if !k.isEmpty { keys[p.rawValue] = k }
            }
            root["keys"] = keys
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Trio IA plus sauvegarde \(f.string(from: Date())).json")
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Restaure une sauvegarde. Renvoie un résumé de ce qui a été repris.
    static func restore(from url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["format"] as? String == "trio-ia-plus" else {
            throw NSError(domain: "IAPlus", code: 1, userInfo: [NSLocalizedDescriptionKey: "Ce fichier n'est pas une sauvegarde Trio IA+."])
        }
        var n = 0
        if let defs = root["defaults"] as? [String: Any] {
            for (k, v) in defs where prefixes.contains(where: { k.hasPrefix($0) }) {
                d.set(decode(v), forKey: k)
                n += 1
            }
        }
        var parts = ["\(n) réglage(s)"]
        if let a = root["analysis"] as? String, let ad = Data(base64Encoded: a) {
            try? ad.write(to: analysisFile, options: .atomic)
            IAAnalysisSettings.reload()
            parts.append("historique d'analyse")
        }
        if let keys = root["keys"] as? [String: String] {
            for (p, k) in keys { if let prov = CarbAIProvider(rawValue: p) { CarbAISettings.setKey(k, prov) } }
            parts.append("\(keys.count) clé(s) API")
        }
        Foundation.NotificationCenter.default.post(name: .iaUsageChanged, object: nil)
        Foundation.NotificationCenter.default.post(name: .iaSiteGaugeChanged, object: nil)
        return "Restauré : " + parts.joined(separator: ", ") + "."
    }

    /// Ajoute la sauvegarde IA à l'export des réglages de Trio, si la coche est activée
    static func shareItems(adding url: URL) -> [Any] {
        guard enabled, let b = try? export() else { return [url] }
        return [url, b]
    }
}

/// Encadré ajouté à l'écran d'export des réglages de Trio
struct IAPlusBackupSection: View {
    @State private var on = IAPlusBackup.enabled
    @State private var keys = IAPlusBackup.includeKeys
    @State private var file: URL?
    @State private var importing = false
    @State private var message: String?

    var body: some View {
        Section {
            Toggle("Données IA", isOn: $on).onChange(of: on) { IAPlusBackup.enabled = on }
            Toggle("Inclure les clés API", isOn: $keys).onChange(of: keys) { IAPlusBackup.includeKeys = keys }
            Button("Exporter seulement les données IA") {
                file = try? IAPlusBackup.export()
                message = file == nil ? "Export impossible." : nil
            }
            if let file {
                ShareLink(item: file) { Label("Envoyer ou enregistrer la sauvegarde IA", systemImage: "square.and.arrow.up") }
            }
            Button("Restaurer des données IA…") { importing = true }
            if let message { Text(message).font(.caption) }
        } header: { Text("Trio IA+") } footer: {
            Text("Coché, l'export ajoute un fichier de sauvegarde Trio IA+ : réglages IA, quota, notes, changements de site, historique d'analyse. Garde-le (Fichiers, iCloud Drive) pour le restaurer sur un nouveau téléphone. Les clés API ne sont incluses que si tu le demandes : ne partage pas ce fichier dans ce cas.")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { res in
            switch res {
            case let .success(url):
                do { message = try IAPlusBackup.restore(from: url) } catch { message = error.localizedDescription }
            case let .failure(e):
                message = e.localizedDescription
            }
        }
    }
}
