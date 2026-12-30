import Charts
import CoreData
import HealthKit
import PhotosUI
import Security
import SwiftUI

// Trio IA+ : photo des repas, suggestion de dose, réglages IA
// Module perso, branche photo-glucides. Conseil uniquement, ne modifie jamais les réglages Trio.

// MARK: - Estimation des glucides par photo (IA)

// Photos gardées en mémoire uniquement, jamais enregistrées.
// La valeur proposée n'est appliquée que si l'utilisateur appuie sur « Utiliser ».

enum CarbAIProvider: String, CaseIterable, Identifiable {
    case claude
    case openai
    case gemini
    case ollama
    case custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .claude: return "Claude (Anthropic)"
        case .openai: return "OpenAI"
        case .gemini: return "Google Gemini"
        case .ollama: return "Ollama local (PC maison)"
        case .custom: return "Autre (compatible OpenAI)"
        }
    }

    var defaultURL: String {
        switch self {
        case .claude: return "https://api.anthropic.com"
        case .openai: return "https://api.openai.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .ollama: return "http://192.168.1.10:11434/v1"
        case .custom: return "http://"
        }
    }

    var defaultModel: String {
        switch self {
        case .claude: return "claude-sonnet-5-5"
        case .openai: return "gpt-4o-mini"
        case .gemini: return "gemini-2.5-flash"
        case .ollama: return "qwen2.5vl:7b"
        case .custom: return ""
        }
    }

    var needsKey: Bool { self != .ollama }
}

/// Réglages IA, stockés sur le téléphone (clés dans le trousseau, une par fournisseur)
enum CarbAISettings {
    private static let d = UserDefaults.standard

    static var provider: CarbAIProvider {
        get { CarbAIProvider(rawValue: d.string(forKey: "carbAI.provider") ?? "") ?? .claude }
        set { d.set(newValue.rawValue, forKey: "carbAI.provider") }
    }

    static func url(_ p: CarbAIProvider) -> String { d.string(forKey: "carbAI.url.\(p.rawValue)") ?? p.defaultURL }
    static func setURL(_ v: String, _ p: CarbAIProvider) { d.set(v, forKey: "carbAI.url.\(p.rawValue)") }
    static func model(_ p: CarbAIProvider) -> String { d.string(forKey: "carbAI.model.\(p.rawValue)") ?? p.defaultModel }
    static func setModel(_ v: String, _ p: CarbAIProvider) { d.set(v, forKey: "carbAI.model.\(p.rawValue)") }

    static func key(_ p: CarbAIProvider) -> String {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "trio.carbphoto",
            kSecAttrAccount as String: p.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func setKey(_ v: String, _ p: CarbAIProvider) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "trio.carbphoto",
            kSecAttrAccount as String: p.rawValue
        ]
        SecItemDelete(base as CFDictionary)
        guard !v.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(v.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static var isReady: Bool {
        let p = provider
        return !model(p).isEmpty && !url(p).isEmpty && (!p.needsKey || !key(p).isEmpty)
    }
}

struct CarbAIResult: Decodable {
    struct Item: Codable {
        let name: String
        let image: Int?
        let box: [Double]? // [x_min, y_min, x_max, y_max] en fraction 0-1 de l'image
        let kind: String? // plat, emballage, etiquette
        var carbs_g: Double?
        var fat_g: Double?
        var protein_g: Double?
        let per100_carbs: Double?
        let per100_fat: Double?
        let per100_protein: Double?
        let package_g: Double?
        let unit_g: Double?
        let unit_name: String?
        let units_per_package: Double?
        let default_g: Double?
        let eaten_pct: Double?
        let source: String?
        let question: String?
        /// Calibration appliquée aux valeurs de cet aliment (estimé à vue) ; nil = valeurs brutes de l'IA
        var calib: Double?

        var hasPer100: Bool { (per100_carbs ?? -1) >= 0 && kind != "plat" }
        var unitWeight: Double? {
            if let u = unit_g, u > 0 { return u }
            if let p = package_g, let n = units_per_package, p > 0, n > 0 { return p / n }
            return nil
        }
    }

    var items: [Item]
    let confidence: String?
    let note: String?
}

enum CarbAIService {
    static let prompt = """
    Tu aides une personne diabétique de type 1 à estimer ce qu'elle mange, à partir de photos (numérotées 0, 1, 2... dans l'ordre d'envoi) \
    et/ou d'une description écrite. Glucides totaux (fibres non déduites), lipides et protéines en grammes.
    Trois cas, éventuellement mélangés :
    1. Plat ou assiette (kind "plat") : repère chaque aliment distinct, estime la portion visible et ses valeurs. \
    Si l'utilisateur dit qu'il n'en mange qu'une partie (« la moitié », « pas le pain »…), mets eaten_pct (0 à 100), sinon 100.
    2. Produit emballé (kind "emballage", ex. boîte de Pringles, paquet de biscuits) : identifie le produit et la marque. \
    Donne per100_carbs, per100_fat, per100_protein (pour 100 g), package_g (poids net du paquet), unit_g (poids d'une unité : une chips, un biscuit) \
    ou units_per_package, unit_name (« chips », « biscuit »…). Si l'utilisateur précise ce qu'il mange (« 12 chips », « la moitié du paquet », « 40 g »), \
    mets la quantité en grammes dans default_g, sinon une portion habituelle si elle est écrite sur l'emballage, sinon null. \
    carbs_g, fat_g, protein_g correspondent à default_g (ou null).
    3. Étiquette nutritionnelle photographiée (kind "etiquette") : lis les valeurs EXACTES pour 100 g, le poids net et la portion indiquée, \
    et rattache-les au produit (un seul item par produit, kind "emballage" si tu vois aussi le paquet).
    Pour les valeurs lues sur l'étiquette, source = "étiquette". Pour un produit connu sans étiquette visible, source = "produit connu" et utilise \
    les valeurs habituelles de ce produit. Sinon source = "estimation".
    question : une question courte à poser si une quantité manque (ex. « Combien de chips ? »), sinon null.
    Pour chaque item vu sur une photo, donne le numéro de la photo et un cadre [x_min, y_min, x_max, y_max] en fraction (0 à 1, origine en haut à gauche). \
    Sans photo, image et box valent null.
    Réponds UNIQUEMENT avec un JSON valide, sans texte autour :
    {"items": [{"name": "nom court", "kind": "plat", "image": 0, "box": [0.1, 0.2, 0.5, 0.6], "carbs_g": 0, "fat_g": 0, "protein_g": 0, \
    "per100_carbs": null, "per100_fat": null, "per100_protein": null, "package_g": null, "unit_g": null, "unit_name": null, \
    "units_per_package": null, "default_g": null, "eaten_pct": 100, "source": "estimation", "question": null}], \
    "confidence": "faible|moyenne|bonne", "note": "remarque courte en français"}
    """

    /// Envoie texte + images au fournisseur choisi, renvoie le texte de la réponse
    static func send(text: String, jpegs: [Data], maxTokens: Int) async throws -> String {
        let p = CarbAISettings.provider
        let base = CarbAISettings.url(p).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let model = CarbAISettings.model(p)
        let key = CarbAISettings.key(p)
        var req: URLRequest
        var body: [String: Any]

        if p == .claude {
            guard let url = URL(string: base + "/v1/messages") else { throw err("Adresse invalide") }
            req = URLRequest(url: url)
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            var content: [[String: Any]] = jpegs.map {
                ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
            }
            content.append(["type": "text", "text": text])
            body = ["model": model, "max_tokens": maxTokens, "messages": [["role": "user", "content": content]]]
        } else {
            guard let url = URL(string: base + "/chat/completions") else { throw err("Adresse invalide") }
            req = URLRequest(url: url)
            if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            var content: [[String: Any]] = jpegs.map {
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\($0.base64EncodedString())"]]
            }
            content.append(["type": "text", "text": text])
            body = ["model": model, "max_tokens": maxTokens, "messages": [["role": "user", "content": content]]]
        }

        req.httpMethod = "POST"
        req.timeoutInterval = p == .ollama ? 240 : 60
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await IANet.perform(req, provider: p)
        if let http = resp as? HTTPURLResponse {
            if http.statusCode == 200 { IAUsage.record(p) } else if http.statusCode == 429 { IAUsage.markExhausted(p) }
        }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw err("Erreur \(code) : \(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if p == .claude {
            return ((json?["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
        }
        let msg = ((json?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])
        return msg?["content"] as? String ?? ""
    }

    static func estimate(images: [UIImage], hint: String) async throws -> CarbAIResult {
        let jpegs = images.compactMap { $0.resizedForCarbAI().jpegData(compressionQuality: 0.6) }
        var text = prompt
        if jpegs.isEmpty { text += "\nAucune photo : base-toi uniquement sur la description." }
        text += "\nDescription ou précision de l'utilisateur : " + (hint.isEmpty ? "aucune" : hint)
        let answer = try await send(text: text, jpegs: jpegs, maxTokens: 2500)
        guard let start = answer.firstIndex(of: "{"), let end = answer.lastIndex(of: "}") else {
            throw err("Réponse IA illisible")
        }
        return try JSONDecoder().decode(CarbAIResult.self, from: Data(answer[start ... end].utf8))
    }

    static func test() async -> String {
        let t0 = Date()
        do {
            let r = try await send(text: "Réponds simplement OK.", jpegs: [], maxTokens: 10)
            return String(
                format: "Connexion OK (%.1f s) : %@",
                Date().timeIntervalSince(t0),
                r.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        } catch {
            return "Échec : \(error.localizedDescription)"
        }
    }

    private static func err(_ m: String) -> NSError {
        NSError(domain: "CarbAI", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
    }
}

extension UIImage {
    func resizedForCarbAI(maxSide: CGFloat = 1280) -> UIImage {
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// Écran de réglages IA (accessible depuis Réglages > Repas et depuis la fenêtre photo)
struct CarbAISettingsView: View {
    @State private var provider = CarbAISettings.provider
    @State private var url = ""
    @State private var model = ""
    @State private var key = ""
    @State private var testResult: String?
    @State private var testing = false
    @State private var fallback = ""
    @State private var mealNote = IAMealNote.enabled
    @State private var doseEnabled = InsulinAISettings.enabled
    @State private var dosePct = InsulinAISettings.maxPercent
    @State private var doseNotes = InsulinAISettings.userNotes
    @State private var calibOn = IAPhotoCalib.enabled
    @State private var calibAuto = IAPhotoCalib.auto
    @State private var calibManual = IAPhotoCalib.manual

    var body: some View {
        Form {
            Section {
                Picker("IA", selection: $provider) {
                    ForEach(CarbAIProvider.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("Ollama local : l'iPhone doit être sur le Wi-Fi de la maison, ou passer par un VPN.")
            }

            Section("Connexion") {
                TextField("Adresse", text: $url)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Modèle", text: $model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Modèle de secours si surchargé (facultatif)", text: $fallback)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                if provider.needsKey {
                    SecureField("Clé API", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Button("Valeurs par défaut") {
                    url = provider.defaultURL
                    model = provider.defaultModel
                }
            }

            Section {
                Toggle("Noter les aliments dans le commentaire", isOn: $mealNote)
                    .onChange(of: mealNote) { IAMealNote.enabled = mealNote }
            } header: { Text("Repas") } footer: {
                Text("Les aliments retenus et leurs quantités sont ajoutés au commentaire du repas dans Trio, à la suite de ce qui y est déjà écrit. Ils servent aussi à la mémoire des repas.")
            }

            Section {
                Toggle("Calibrer les portions estimées", isOn: $calibOn)
                    .onChange(of: calibOn) { IAPhotoCalib.enabled = calibOn }
                if calibOn {
                    Picker("Mode", selection: $calibAuto) {
                        Text("Auto (appris)").tag(true)
                        Text("Manuel").tag(false)
                    }.pickerStyle(.segmented)
                        .onChange(of: calibAuto) { IAPhotoCalib.auto = calibAuto }
                    if calibAuto {
                        let s = IAPhotoCalib.samples
                        Text(IAPhotoCalib.learned.map { String(format: "Facteur appris ×%.2f sur %d repas", $0, s.count) } ?? "Pas encore assez de repas corrigés (\(s.count)/3), facteur ×1")
                            .font(.callout)
                        Button("Reprendre ce facteur en manuel") {
                            calibManual = IAPhotoCalib.learned ?? 1
                            IAPhotoCalib.manual = calibManual
                            calibAuto = false
                        }
                    } else {
                        Stepper(String(format: "Facteur ×%.2f", calibManual), value: $calibManual, in: 0.3 ... 1.5, step: 0.05)
                            .onChange(of: calibManual) { IAPhotoCalib.manual = calibManual }
                    }
                }
            } header: { Text("Calibration des portions") } footer: {
                Text("Multiplie les glucides, lipides et protéines des aliments estimés à vue (le % mangé n'est pas touché). Auto : médiane de tes corrections sur les 10 derniers repas IA (ce que tu as retenu ÷ ce que l'IA estimait), y compris les corrections faites après coup dans l'historique. Les étiquettes et les poids saisis ne sont pas modifiés. Tu peux toujours changer chaque portion avant de valider.")
            }

            IAQuotaSettingsSection(provider: provider)

            Section {
                Toggle("Suggestion de dose IA", isOn: $doseEnabled)
                    .onChange(of: doseEnabled) { InsulinAISettings.enabled = doseEnabled }
                Stepper("Écart max avec Trio : ±\(dosePct) %", value: $dosePct, in: 5 ... 30, step: 5)
                    .onChange(of: dosePct) { InsulinAISettings.maxPercent = dosePct }
                TextField("Infos utiles pour l'IA (ex. sport le mardi soir, règles, stress)", text: $doseNotes, axis: .vertical)
                    .onChange(of: doseNotes) { InsulinAISettings.userNotes = doseNotes }
            } header: { Text("Dose d'insuline") } footer: {
                Text(
                    "L'IA ne fait que proposer. Sa valeur est bornée à l'écart choisi autour de la recommandation Trio et au bolus max, jamais à la hausse si la glycémie est sous la cible, prévue sous la cible ou en baisse. Tu choisis et tu valides toujours toi-même."
                )
            }

            Section {
                Button {
                    save()
                    testing = true
                    testResult = nil
                    Task {
                        testResult = await CarbAIService.test()
                        testing = false
                    }
                } label: {
                    HStack { Text("Tester la connexion")
                        Spacer()
                        if testing { ProgressView() } }
                }
                .disabled(testing)
                if let testResult {
                    Text(testResult).font(.footnote)
                        .foregroundStyle(testResult.hasPrefix("Connexion OK") ? .green : .red)
                }
            }
        }
        .navigationTitle("Réglages IA")
        .onAppear(perform: load)
        .onChange(of: provider) {
            CarbAISettings.provider = provider
            load()
        }
        .onDisappear(perform: save)
    }

    private func load() {
        url = CarbAISettings.url(provider)
        model = CarbAISettings.model(provider)
        fallback = IANet.fallbackModel(provider)
        key = CarbAISettings.key(provider)
        testResult = nil
    }

    private func save() {
        CarbAISettings.provider = provider
        CarbAISettings.setURL(url, provider)
        CarbAISettings.setModel(model, provider)
        IANet.setFallbackModel(fallback, provider)
        if provider.needsKey { CarbAISettings.setKey(key, provider) }
    }
}

private struct CameraCaptureView: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraCaptureView
        init(_ parent: CameraCaptureView) { self.parent = parent }

        func imagePickerController(
            _: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let img = info[.originalImage] as? UIImage { parent.onImage(img) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_: UIImagePickerController) { parent.dismiss() }
    }
}

/// Quantité retenue pour un aliment : pourcentage de la portion vue, grammes, unités ou pourcentage du paquet
enum IAPortionMode: String, CaseIterable, Identifiable {
    case pct, grams, units, pack
    var id: String { rawValue }
}

struct IAPortion {
    var mode: IAPortionMode
    var value: Double
}

struct IAMacros {
    var c: Double = 0
    var f: Double = 0
    var p: Double = 0
    static func + (a: IAMacros, b: IAMacros) -> IAMacros { IAMacros(c: a.c + b.c, f: a.f + b.f, p: a.p + b.p) }
    var text: String { "G \(Int(c.rounded())) · L \(Int(f.rounded())) · P \(Int(p.rounded())) g" }
}

enum IAMealCalc {
    static func defaultPortion(_ it: CarbAIResult.Item) -> IAPortion {
        if it.hasPer100 {
            if let g = it.default_g, g > 0 {
                if let u = it.unitWeight { return IAPortion(mode: .units, value: max(1, (g / u).rounded())) }
                return IAPortion(mode: .grams, value: g.rounded())
            }
            return IAPortion(mode: it.unitWeight != nil ? .units : .grams, value: 0)
        }
        return IAPortion(mode: .pct, value: min(100, max(0, it.eaten_pct ?? 100)))
    }

    static func grams(_ it: CarbAIResult.Item, _ p: IAPortion) -> Double? {
        switch p.mode {
        case .grams: return p.value
        case .units: return it.unitWeight.map { $0 * p.value }
        case .pack: return it.package_g.map { $0 * p.value / 100 }
        case .pct: return nil
        }
    }

    static func macros(_ it: CarbAIResult.Item, _ p: IAPortion) -> IAMacros {
        if it.hasPer100, p.mode != .pct, let g = grams(it, p) {
            return IAMacros(c: (it.per100_carbs ?? 0) * g / 100, f: (it.per100_fat ?? 0) * g / 100, p: (it.per100_protein ?? 0) * g / 100)
        }
        let k = (p.mode == .pct ? p.value : 100) / 100
        return IAMacros(c: (it.carbs_g ?? 0) * k, f: (it.fat_g ?? 0) * k, p: (it.protein_g ?? 0) * k)
    }

    /// Paliers des unités : fractions sous 1, puis demi-unités jusqu'à 3, puis unités entières
    static func nextUnits(_ v: Double, up: Bool) -> Double {
        let ladder: [Double] = [0, 0.25, 1.0 / 3, 0.5, 2.0 / 3, 0.75, 1, 1.5, 2, 2.5, 3]
        if up {
            if let n = ladder.first(where: { $0 > v + 0.001 }) { return n }
            return (v + 1).rounded(.down)
        } else {
            if v > 3.001 { return max(3, (v - 1).rounded(.up)) }
            return ladder.last(where: { $0 < v - 0.001 }) ?? 0
        }
    }

    /// 0,5 → « 1/2 », 1,5 → « 1 1/2 »
    static func unitsText(_ v: Double) -> String {
        let whole = Int(v.rounded(.down)), frac = v - Double(whole)
        let fracs: [(Double, String)] = [(0.25, "1/4"), (1.0 / 3, "1/3"), (0.5, "1/2"), (2.0 / 3, "2/3"), (0.75, "3/4")]
        if frac < 0.01 { return "\(whole)" }
        if let f = fracs.first(where: { abs($0.0 - frac) < 0.02 }) { return whole == 0 ? f.1 : "\(whole) \(f.1)" }
        return String(format: "%.2f", v)
    }

    static func portionText(_ it: CarbAIResult.Item, _ p: IAPortion) -> String {
        switch p.mode {
        case .pct: return p.value >= 100 ? "" : "\(Int(p.value)) %"
        case .grams: return "\(Int(p.value)) g"
        case .units: return "\(unitsText(p.value)) \(it.unit_name ?? "unités")"
        case .pack: return "\(Int(p.value)) % du paquet"
        }
    }
}

/// Note ajoutée au repas dans Trio
enum IAMealNote {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "iaplus.mealNote") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "iaplus.mealNote") }
    }

    static func merge(_ existing: String, _ foods: String) -> String {
        guard enabled, !foods.isEmpty else { return existing }
        let e = existing.trimmingCharacters(in: .whitespaces)
        let merged = e.isEmpty ? foods : (e.contains(foods) ? e : e + " · " + foods)
        return String(merged.prefix(150))
    }
}

struct AnnotatedEntry: Identifiable {
    let index: Int
    let item: CarbAIResult.Item
    let label: String
    var id: Int { index }
}

/// Photo avec les aliments entourés et annotés par l'IA
struct AnnotatedMealPhoto: View {
    let image: UIImage
    let items: [AnnotatedEntry]
    let included: Set<Int>

    static let colors: [Color] = [.orange, .green, .blue, .pink, .yellow, .purple, .cyan, .red]

    var body: some View {
        Image(uiImage: image).resizable().scaledToFit()
            .overlay {
                GeometryReader { geo in
                    ForEach(items) { entry in
                        if let b = entry.item.box, b.count == 4 {
                            let rect = CGRect(
                                x: b[0] * geo.size.width, y: b[1] * geo.size.height,
                                width: max(10, (b[2] - b[0]) * geo.size.width),
                                height: max(10, (b[3] - b[1]) * geo.size.height)
                            )
                            let color = Self.colors[entry.index % Self.colors.count]
                            let on = included.contains(entry.index)
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(color, style: StrokeStyle(lineWidth: 3, dash: on ? [] : [6]))
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                                .opacity(on ? 1 : 0.4)
                            VStack(spacing: 0) {
                                Text(entry.item.name).font(.caption.bold()).lineLimit(1)
                                Text(entry.label).font(.caption2)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(color.opacity(on ? 0.85 : 0.35), in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(.white)
                            .fixedSize()
                            .position(x: rect.midX, y: max(14, rect.minY + 14))
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct CarbPhotoEstimatorView: View {
    /// Glucides, lipides, protéines en grammes, puis aliments retenus (avec quantités) pour la note du repas
    let onUse: (Decimal, Decimal, Decimal, String) -> Void
    var withFatProtein = true
    var autoCamera = false // raccourci « Repas photo IA » : appareil photo ouvert d'office

    @Environment(\.dismiss) private var dismiss
    @State private var autoCameraDone = false
    @State private var images: [UIImage] = []
    @State private var hint = ""
    @State private var showCamera = false
    @State private var libraryItems: [PhotosPickerItem] = []
    @State private var isLoading = false
    @State private var result: CarbAIResult?
    @State private var included: Set<Int> = []
    @State private var portions: [Int: IAPortion] = [:]
    @State private var errorText: String?
    @State private var ready = CarbAISettings.isReady

    private func portion(_ i: Int) -> IAPortion {
        portions[i] ?? result.map { IAMealCalc.defaultPortion($0.items[i]) } ?? IAPortion(mode: .pct, value: 100)
    }

    private func macros(_ i: Int) -> IAMacros {
        guard let r = result, i < r.items.count else { return IAMacros() }
        return IAMealCalc.macros(r.items[i], portion(i))
    }

    private var totals: IAMacros {
        guard let r = result else { return IAMacros() }
        return r.items.indices.filter { included.contains($0) }.reduce(IAMacros()) { $0 + macros($1) }
    }

    private var foodsText: String {
        guard let r = result else { return "" }
        return r.items.indices.filter { included.contains($0) }.map { i in
            let pt = IAMealCalc.portionText(r.items[i], portion(i))
            return r.items[i].name + (pt.isEmpty ? "" : " " + pt)
        }.joined(separator: ", ")
    }

    private func needsQuantity(_ i: Int) -> Bool {
        guard let r = result else { return false }
        return r.items[i].hasPer100 && portion(i).mode != .pct && portion(i).value <= 0
    }

    var body: some View {
        NavigationStack {
            Form {
                if let r = result {
                    if !images.isEmpty {
                        Section {
                            TabView {
                                ForEach(images.indices, id: \.self) { i in
                                    AnnotatedMealPhoto(
                                        image: images[i],
                                        items: r.items.enumerated()
                                            .filter { ($0.element.image ?? 0) == i || images.count == 1 }
                                            .map { AnnotatedEntry(index: $0.offset, item: $0.element, label: macros($0.offset).text) },
                                        included: included
                                    )
                                }
                            }
                            .tabViewStyle(.page(indexDisplayMode: images.count > 1 ? .always : .never))
                            .frame(height: 320)
                        }
                    }

                    ForEach(Array(r.items.enumerated()), id: \.offset) { idx, item in
                        Section {
                            itemHeader(idx, item)
                            if included.contains(idx) { portionControl(idx, item) }
                        } footer: {
                            itemFooter(item)
                        }
                    }

                    Section {
                        HStack {
                            Text("Total retenu").bold()
                            Spacer()
                            Text(totals.text).bold().monospacedDigit()
                        }
                        if let c = r.confidence { Text("Confiance : \(c)").font(.footnote) }
                        Text(IAPhotoCalib.label + ". Valeurs des aliments estimés à vue déjà multipliées, le % mangé reste le tien.").font(.footnote).foregroundStyle(.secondary)
                        if let n = r.note, !n.isEmpty { Text(n).font(.footnote).foregroundStyle(.secondary) }
                        let t = totals
                        Button(withFatProtein ? "Pré-remplir \(t.text)" : "Pré-remplir \(Int(t.c.rounded())) g de glucides") {
                            // Garde le détail du repas pour pouvoir changer la portion plus tard depuis l'historique
                            IAMealLog.add(items: r.items.indices.filter { included.contains($0) }.map { (r.items[$0], portion($0)) })
                            onUse(Decimal(Int(t.c.rounded())), Decimal(Int(t.f.rounded())), Decimal(Int(t.p.rounded())), foodsText)
                            close()
                        }
                        .disabled(included.isEmpty || included.contains(where: { needsQuantity($0) }))
                        if included.contains(where: { needsQuantity($0) }) {
                            Text("Indique d'abord la quantité des produits en orange.").font(.caption).foregroundStyle(.orange)
                        }
                    } footer: {
                        Text("Estimation indicative. Les valeurs restent modifiables, vérifie-les avant de valider un bolus.")
                    }
                }

                Section {
                    if !images.isEmpty && result == nil {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(images.indices, id: \.self) { i in
                                    Image(uiImage: images[i]).resizable().scaledToFill()
                                        .frame(width: 90, height: 90).clipped().cornerRadius(8)
                                        .overlay(alignment: .topTrailing) {
                                            Button { images.remove(at: i) } label: {
                                                Image(systemName: "xmark.circle.fill").foregroundStyle(.white, .black.opacity(0.6))
                                            }.buttonStyle(.borderless)
                                        }
                                }
                            }
                        }
                    }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { showCamera = true } label: { Label("Prendre une photo", systemImage: "camera") }
                    }
                    PhotosPicker(selection: $libraryItems, maxSelectionCount: 5, matching: .images) {
                        Label("Choisir dans la photothèque", systemImage: "photo.on.rectangle")
                    }
                    TextField("Ou décris ton repas (ex. 2 tartines beurre confiture, un café au lait, la moitié de la boîte)",
                              text: $hint, axis: .vertical)
                        .lineLimit(2 ... 6)
                } header: { Text("Repas") } footer: {
                    Text("Photo du plat, du paquet ou de l'étiquette nutritionnelle, ou simple description. Les photos ne sont jamais enregistrées.")
                }

                Section {
                    Button {
                        Task { await analyze() }
                    } label: {
                        HStack {
                            Text(result == nil ? "Analyser" : "Relancer avec ces précisions")
                            Spacer()
                            if isLoading { ProgressView() }
                        }
                    }
                    .disabled((images.isEmpty && hint.trimmingCharacters(in: .whitespaces).isEmpty) || !ready || isLoading)
                    if !ready { Text("Configure l'IA dans Réglages, Trio IA+.").font(.footnote) }
                    if let errorText { Text(errorText).foregroundStyle(.red).font(.footnote) }
                } footer: {
                    Text("IA : \(CarbAISettings.provider.label)")
                }

                Section {
                    NavigationLink("Réglages IA") { CarbAISettingsView() }
                }
            }
            .navigationTitle("Repas par IA")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Fermer") { close() } }
            }
            .onAppear {
                ready = CarbAISettings.isReady
                if autoCamera, !autoCameraDone, images.isEmpty {
                    autoCameraDone = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showCamera = true }
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraCaptureView { img in
                    images.append(img.resizedForCarbAI())
                    if ready, result == nil { Task { await analyze() } }
                }.ignoresSafeArea()
            }
            .onChange(of: libraryItems) {
                let items = libraryItems
                guard !items.isEmpty else { return }
                libraryItems = []
                Task {
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) {
                            images.append(img.resizedForCarbAI())
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func itemHeader(_ idx: Int, _ item: CarbAIResult.Item) -> some View {
        Button {
            if included.contains(idx) { included.remove(idx) } else { included.insert(idx) }
        } label: {
            HStack {
                Image(systemName: included.contains(idx) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(AnnotatedMealPhoto.colors[idx % AnnotatedMealPhoto.colors.count])
                VStack(alignment: .leading) {
                    Text(item.name).foregroundStyle(.primary)
                    Text(macros(idx).text).font(.caption).foregroundStyle(needsQuantity(idx) ? .orange : .secondary)
                }
                Spacer()
                if let k = item.kind, k != "plat" { Image(systemName: "shippingbox").foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder private func portionControl(_ idx: Int, _ item: CarbAIResult.Item) -> some View {
        let pt = portion(idx)
        if item.hasPer100 {
            let opts: [IAPortionMode?] = [item.unitWeight != nil ? .units : nil, item.package_g != nil ? .pack : nil, .grams]
            let modes = opts.compactMap { $0 }
            Picker("Quantité en", selection: Binding(
                get: { pt.mode },
                set: { m in portions[idx] = IAPortion(mode: m, value: convert(item, pt, to: m)) }
            )) {
                ForEach(modes) { m in
                    Text(m == .units ? (item.unit_name ?? "Unités").capitalized : m == .pack ? "% du paquet" : "Grammes").tag(m)
                }
            }
            .pickerStyle(.segmented)
            HStack {
                Text(item.question ?? (pt.mode == .units ? "Combien en manges-tu ?" : pt.mode == .pack ? "Quelle part du paquet ?" : "Combien de grammes ?"))
                    .font(.callout)
                    .foregroundStyle(needsQuantity(idx) ? .orange : .primary)
                Spacer()
                if pt.mode == .units {
                    // Unités : 1/4, 1/3, 1/2, 2/3, 3/4 sous 1 au lieu de passer directement à 0
                    Text(IAMealCalc.unitsText(pt.value)).monospacedDigit().frame(minWidth: 44, alignment: .trailing)
                    Text(item.unit_name ?? "u.").foregroundStyle(.secondary)
                    Stepper("", onIncrement: {
                        portions[idx] = IAPortion(mode: .units, value: IAMealCalc.nextUnits(pt.value, up: true))
                    }, onDecrement: {
                        portions[idx] = IAPortion(mode: .units, value: IAMealCalc.nextUnits(pt.value, up: false))
                    })
                        .labelsHidden()
                } else {
                    TextField("0", value: Binding(
                        get: { pt.value },
                        set: { portions[idx] = IAPortion(mode: pt.mode, value: max(0, $0)) }
                    ), format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                    Text(pt.mode == .pack ? "%" : "g").foregroundStyle(.secondary)
                    Stepper("", value: Binding(
                        get: { pt.value },
                        set: { portions[idx] = IAPortion(mode: pt.mode, value: max(0, $0)) }
                    ), step: 10)
                        .labelsHidden()
                }
            }
            if pt.mode == .pack {
                HStack {
                    ForEach([25.0, 50, 75, 100], id: \.self) { v in
                        Button("\(Int(v)) %") { portions[idx] = IAPortion(mode: .pack, value: v) }.buttonStyle(.bordered)
                    }
                }
            }
        } else {
            VStack(alignment: .leading) {
                Text("Mangé : \(Int(pt.value)) % de la portion vue").font(.callout)
                Slider(value: Binding(
                    get: { pt.value },
                    set: { portions[idx] = IAPortion(mode: .pct, value: $0.rounded()) }
                ), in: 0 ... 150, step: 5)
                HStack {
                    ForEach([25.0, 50, 75, 100], id: \.self) { v in
                        Button("\(Int(v)) %") { portions[idx] = IAPortion(mode: .pct, value: v) }.buttonStyle(.bordered).font(.caption)
                    }
                }
            }
        }
    }

    @ViewBuilder private func itemFooter(_ item: CarbAIResult.Item) -> some View {
        if item.hasPer100 {
            Text(per100Text(item))
        } else if let s = item.source {
            Text("Source : \(s)")
        }
    }

    private func per100Text(_ item: CarbAIResult.Item) -> String {
        var parts = [String(format: "Pour 100 g : G %.0f · L %.0f · P %.0f", item.per100_carbs ?? 0, item.per100_fat ?? 0, item.per100_protein ?? 0)]
        if let p = item.package_g { parts.append(String(format: "paquet %.0f g", p)) }
        if let u = item.unitWeight { parts.append(String(format: "%.1f g par %@", u, item.unit_name ?? "unité")) }
        if let s = item.source { parts.append("source : \(s)") }
        return parts.joined(separator: " · ")
    }

    private func convert(_ item: CarbAIResult.Item, _ p: IAPortion, to m: IAPortionMode) -> Double {
        guard let g = IAMealCalc.grams(item, p) else { return 0 }
        switch m {
        case .grams: return g.rounded()
        case .units: return item.unitWeight.map { (g / $0).rounded() } ?? 0
        case .pack: return item.package_g.map { (g / $0 * 100).rounded() } ?? 0
        case .pct: return 100
        }
    }

    private func analyze() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            var r = try await CarbAIService.estimate(images: images, hint: hint)
            // Calibration : les glucides, lipides et protéines des aliments estimés à vue sont multipliés par le facteur.
            // Le « % mangé » reste celui de l'IA (100 % = tu manges toute la portion vue).
            let f = IAPhotoCalib.factor
            if f != 1 {
                r.items = r.items.map { it in
                    guard !it.hasPer100 else { return it }
                    var x = it
                    x.carbs_g = it.carbs_g.map { $0 * f }
                    x.fat_g = it.fat_g.map { $0 * f }
                    x.protein_g = it.protein_g.map { $0 * f }
                    x.calib = f
                    return x
                }
            }
            result = r
            included = Set(r.items.indices)
            portions = [:]
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func close() {
        images.removeAll()
        result = nil
        dismiss()
    }
}

// MARK: - Suggestion de dose IA (conseil seulement, bornée par Trio)

enum InsulinAISettings {
    private static let d = UserDefaults.standard
    static var enabled: Bool {
        get { d.bool(forKey: "insulinAI.enabled") }
        set { d.set(newValue, forKey: "insulinAI.enabled") }
    }

    static var maxPercent: Int {
        get { let v = d.integer(forKey: "insulinAI.maxPct")
            return v == 0 ? 20 : min(30, max(5, v)) }
        set { d.set(newValue, forKey: "insulinAI.maxPct") }
    }

    static var userNotes: String {
        get { d.string(forKey: "insulinAI.notes") ?? "" }
        set { d.set(newValue, forKey: "insulinAI.notes") }
    }
}

private struct InsulinAIAnswer: Decodable {
    struct Flag: Decodable, Hashable {
        let label: String
        let effect: String? // "+" ou "-"
        let level: String?
    }

    let suggested_u: Double
    let flags: [Flag]?
    let explanation: String?
}

struct InsulinAISuggestion {
    let dose: Decimal
    let rawDose: Decimal
    let flags: [(label: String, up: Bool, level: String)]
    let explanation: String
    let clampNote: String?
    let trioDose: Decimal
    let carbs: Decimal
    var details: [String] = []
}

enum InsulinAIService {
    /// Données envoyées à l'IA : situation actuelle, calcul Trio, historique récent
    @MainActor static func snapshot(_ st: Treatments.StateModel) -> [String: Any] {
        [
            "unites_glycemie_app": st.units == .mgdL ? "mg/dL" : "mmol/L",
            "glycemie_actuelle_mgdl": NSDecimalNumber(decimal: st.currentBG).doubleValue,
            "delta_mgdl": NSDecimalNumber(decimal: st.deltaBG).doubleValue,
            "cible_mgdl": NSDecimalNumber(decimal: st.target).doubleValue,
            "glycemie_min_prevue_mgdl": NSDecimalNumber(decimal: st.minPredBG).doubleValue,
            "glycemie_finale_prevue_mgdl": NSDecimalNumber(decimal: st.evBG).doubleValue,
            "iob_u": NSDecimalNumber(decimal: st.iob).doubleValue,
            "cob_g": Int(st.cob),
            "isf": NSDecimalNumber(decimal: st.isf).doubleValue,
            "ratio_glucidique_g_par_u": NSDecimalNumber(decimal: st.carbRatio).doubleValue,
            "basal_actuel_u_h": NSDecimalNumber(decimal: st.currentBasal).doubleValue,
            "repas_saisi": [
                "glucides_g": NSDecimalNumber(decimal: st.carbs).doubleValue,
                "lipides_g": NSDecimalNumber(decimal: st.fat).doubleValue,
                "proteines_g": NSDecimalNumber(decimal: st.protein).doubleValue,
                "heure": ISO8601DateFormatter().string(from: st.date),
                "note": st.note
            ] as [String: Any],
            "calcul_trio": [
                "dose_recommandee_u": NSDecimalNumber(decimal: st.insulinCalculated).doubleValue,
                "insuline_glucides_u": NSDecimalNumber(decimal: st.wholeCobInsulin).doubleValue,
                "insuline_correction_cible_u": NSDecimalNumber(decimal: st.targetDifferenceInsulin).doubleValue,
                "reduction_iob_u": NSDecimalNumber(decimal: st.iobInsulinReduction).doubleValue,
                "total_avant_facteur_u": NSDecimalNumber(decimal: st.wholeCalc).doubleValue,
                "facteur_recommandation": NSDecimalNumber(decimal: st.fraction).doubleValue,
                "bolus_max_u": NSDecimalNumber(decimal: st.maxBolus).doubleValue,
                "repas_gras_coche": st.useFattyMealCorrectionFactor,
                "super_bolus_coche": st.useSuperBolus
            ] as [String: Any]
        ]
    }

    /// Historique lu dans la base de Trio (lecture seule)
    static func history() async -> [String: Any] {
        let ctx = CoreDataStack.shared.newTaskContext()
        return await ctx.perform {
            let now = Date()
            let iso = ISO8601DateFormatter()
            var out: [String: Any] = [:]

            // Glycémies 7 jours : résumé par jour + courbe des 12 dernières heures (toutes les 15 min)
            let g = GlucoseStored.fetchRequest()
            g.predicate = NSPredicate(format: "date > %@", now.addingTimeInterval(-7 * 86400) as NSDate)
            g.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            let gl = (try? ctx.fetch(g)) ?? []
            let cal = Calendar.current
            var perDay: [String: [Int]] = [:]
            let dayFmt = DateFormatter()
            dayFmt.dateFormat = "yyyy-MM-dd"
            for x in gl { if let d = x.date { perDay[dayFmt.string(from: d), default: []].append(Int(x.glucose)) } }
            out["glycemie_par_jour"] = perDay.keys.sorted().map { k -> [String: Any] in
                let v = perDay[k]!
                let n = Double(v.count)
                return [
                    "jour": k,
                    "moyenne": v.reduce(0, +) / max(1, v.count),
                    "pct_sous_70": Int(Double(v.filter { $0 < 70 }.count) / n * 100),
                    "pct_au_dessus_180": Int(Double(v.filter { $0 > 180 }.count) / n * 100)
                ]
            }
            var last12: [String] = []
            var lastBucket: Date?
            for x in gl where (x.date ?? .distantPast) > now.addingTimeInterval(-12 * 3600) {
                guard let d = x.date else { continue }
                if lastBucket == nil || d.timeIntervalSince(lastBucket!) >= 15 * 60 {
                    last12
                        .append(
                            "\(cal.component(.hour, from: d))h\(String(format: "%02d", cal.component(.minute, from: d))) \(x.glucose)"
                        )
                    lastBucket = d
                }
            }
            out["glycemie_12h_mgdl"] = last12

            // Repas 3 jours
            let c = CarbEntryStored.fetchRequest()
            c.predicate = NSPredicate(format: "date > %@ AND isFPU == NO", now.addingTimeInterval(-3 * 86400) as NSDate)
            c.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            out["repas_3j"] = ((try? ctx.fetch(c)) ?? []).map { e -> [String: Any] in
                let x = e
                return [
                    "heure": iso.string(from: x.date ?? now),
                    "glucides": x.carbs,
                    "lipides": x.fat,
                    "proteines": x.protein,
                    "note": x.note ?? ""
                ]
            }

            // Bolus et événements pompe 3 jours, dernier changement de site
            let p = PumpEventStored.fetchRequest()
            p.predicate = NSPredicate(format: "timestamp > %@", now.addingTimeInterval(-4 * 86400) as NSDate)
            p.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]
            let pe = (try? ctx.fetch(p)) ?? []
            var bolus: [[String: Any]] = []
            var smbPerDay: [String: Double] = [:]
            for e in pe {
                guard let t = e.timestamp, let b = e.bolus else { continue }
                let u = b.amount?.doubleValue ?? 0
                if b.isSMB { smbPerDay[dayFmt.string(from: t), default: 0] += u }
                else if t > now
                    .addingTimeInterval(-3 * 86400)
                {
                    bolus.append(["heure": iso.string(from: t), "u": u, "externe": b.isExternal]) }
            }
            out["bolus_manuels_3j"] = bolus
            out["smb_total_par_jour_u"] = smbPerDay
            let siteTypes = Array(IASiteMarkers.pumpTypes)
            let pumpSite = pe.last(where: { siteTypes.contains($0.type ?? "") })?.timestamp
            let manualSite = IASiteMarkers.dates.last
            if let site = [pumpSite, manualSite].compactMap({ $0 }).max() {
                out["dernier_changement_site_heures"] = Int(now.timeIntervalSince(site) / 3600)
                if let g = IASiteGauge.last, let gs = g.site, abs(gs.timeIntervalSince(site)) < 6 * 3600, let ph = g.phase {
                    var info: [String: Any] = ["phase": ph, "sante_pct": g.score ?? -1]
                    if let h = g.startupH { info["duree_demarrage_habituelle_h"] = Int(h) }
                    if let e = g.startupExcess { info["surplus_besoin_demarrage_pct"] = Int((e * 100).rounded()) }
                    if let r = g.needRise { info["derive_besoin_vs_phase_stable_pct"] = Int((r * 100).rounded()) }
                    if let e = g.efficiency { info["efficacite_site_vs_normale_pct"] = Int(e.rounded()) }
                    if let t = g.trendPerH { info["tendance_efficacite_points_par_jour"] = Int((t * 24).rounded()) }
                    if let f = g.fastEff { info["efficacite_a_jeun_pct"] = Int(f.rounded()) }
                    if let u = g.uam24 { info["montees_sans_glucides_declares_24h"] = u }
                    if let d = g.diagnosis { info["diagnostic_site"] = d }
                    if let b = g.bolusEffRel { info["efficacite_bolus_vs_habitude_pct"] = Int(b.rounded()) }
                    out["site_perfusion"] = info
                }
            } else {
                out["dernier_changement_site_heures"] = "inconnu (plus de 4 jours ou non enregistré)"
            }

            // Sensibilité détectée par Trio (autosens), 24 h, toutes les heures
            let o = OrefDetermination.fetchRequest()
            o.predicate = NSPredicate(format: "deliverAt > %@", now.addingTimeInterval(-24 * 3600) as NSDate)
            o.sortDescriptors = [NSSortDescriptor(key: "deliverAt", ascending: true)]
            var sens: [String] = []
            var lastH: Date?
            for x in (try? ctx.fetch(o)) ?? [] {
                guard let d = x.deliverAt, let r = x.sensitivityRatio else { continue }
                if lastH == nil || d.timeIntervalSince(lastH!) >= 3600 {
                    sens.append("\(cal.component(.hour, from: d))h \(r)")
                    lastH = d
                }
            }
            out["ratio_sensibilite_autosens_24h"] = sens
            return out
        }
    }

    static let prompt = """
    Tu es un assistant de conseil pour une personne diabétique de type 1 sous boucle fermée Trio (oref).
    Trio a calculé une dose de bolus avec ses réglages. Ta mission : proposer une dose ajustée en tenant compte du contexte
    (historique de glycémies, repas et bolus des jours précédents, habitudes à la même heure, ratio autosens, âge du site de perfusion,
    signes de résistance ou de forte sensibilité, maladie probable, repas gras ou protéiné, tendance actuelle).
    Règles :
    - Reste proche de la dose Trio. Écart maximum autorisé : ±MAXPCT %. Si rien de net ne justifie un écart, propose la dose Trio.
    - N'augmente jamais si la glycémie est sous la cible, prévue sous la cible, ou en baisse.
    - Sois prudent : en cas de doute, va vers moins d'insuline.
    - Signale tous les facteurs pertinents que tu repères, sans te limiter à une liste. Exemples : sport détecté (récent, en cours ou noté),
      activité inhabituelle (pas), fréquence cardiaque élevée au repos (maladie, stress, fatigue), maladie probable, site de perfusion \
      (3 phases : Démarrage où un besoin plus élevé est habituel et n'est pas de l'usure, Stable, puis Usure où le besoin dérive),
      résistance ou forte sensibilité (autosens, tendances des derniers jours), habitudes à cette heure (phénomène de l'aube, repas récurrents),
      repas gras ou protéiné, hypos récentes, glucides ou bolus récents oubliés, alcool, chaleur, cycle, notes de l'utilisateur.
    - Appuie chaque facteur sur une donnée précise, et indique s'il pousse vers plus (+) ou moins (-) d'insuline.
    Réponds UNIQUEMENT avec un JSON valide :
    {"suggested_u": nombre, "flags": [{"label": "ex. Usure du site détectée", "effect": "+ ou -", "level": "faible|moyen|fort"}], "explanation": "2 à 4 phrases en français, concrètes, citant les données utilisées"}
    """

    @MainActor static func suggest(_ st: Treatments.StateModel) async throws -> InsulinAISuggestion {
        let trio = st.insulinCalculated
        let carbs = st.carbs
        var payload = snapshot(st)
        payload["historique"] = await history()
        payload["sante_apple"] = await InsulinAIHealth.data()
        if let a = IAAnalysisSettings.last { payload["analyse_reglages_trio_ia"] = a.summary }
        let notes = InsulinAISettings.userNotes
        if !notes.isEmpty { payload["infos_utilisateur"] = notes }
        payload["maintenant"] = ISO8601DateFormatter().string(from: Date())
        let json = String(data: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), encoding: .utf8) ??
            "{}"
        let pct = InsulinAISettings.maxPercent
        let text = prompt.replacingOccurrences(of: "MAXPCT", with: "\(pct)") + "\nDonnées :\n" + json

        let answer = try await CarbAIService.send(text: text, jpegs: [], maxTokens: 1200)
        guard let a = answer.firstIndex(of: "{"), let b = answer.lastIndex(of: "}") else {
            throw NSError(domain: "InsulinAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Réponse IA illisible"])
        }
        let r = try JSONDecoder().decode(InsulinAIAnswer.self, from: Data(answer[a ... b].utf8))

        // Garde-fous appliqués par le code, quoi que dise l'IA
        let raw = Decimal(max(0, r.suggested_u))
        let f = Decimal(pct) / 100
        var upper = trio * (1 + f)
        let lower = trio * (1 - f)
        var reason: [String] = []
        if st.currentBG < st.target || st.minPredBG < st.target || st.deltaBG < 0 {
            upper = trio
        }
        var dose = min(max(raw, lower), upper)
        if dose > st.maxBolus { dose = st.maxBolus
            reason.append("bolus max") }
        dose = st.apsManager.roundBolus(amount: max(0, dose))
        if raw >
            upper { reason.append(upper == trio ? "pas de hausse (glycémie basse, prévue basse ou en baisse)" : "+\(pct) % max") }
        if raw < lower { reason.append("-\(pct) % max") }
        let note: String? = reason.isEmpty ? nil :
            "L'IA proposait \(NSDecimalNumber(decimal: raw).doubleValue.formatted(.number.precision(.fractionLength(0 ... 2)))) U, limité (\(reason.joined(separator: ", ")))."

        func u(_ x: Decimal) -> String { String(format: "%.2f", NSDecimalNumber(decimal: x).doubleValue) }
        let blocked = upper == trio
        let details: [String] = [
            "Calcul Trio : glucides \(u(st.wholeCobInsulin)) U + correction vers la cible \(u(st.targetDifferenceInsulin)) U − insuline active \(u(st.iobInsulinReduction)) U = \(u(st.wholeCalc)) U, × facteur \(u(st.fraction)) → \(u(trio)) U.",
            "Proposition brute de l'IA : \(u(raw)) U.",
            "Bornes appliquées par le code : de \(u(lower)) à \(u(upper)) U (±\(pct) % autour de Trio)\(blocked ? ", hausse bloquée car glycémie sous la cible, prévue sous la cible ou en baisse" : ""), bolus max \(u(st.maxBolus)) U, arrondi au pas de la pompe.",
            "Dose finale proposée : \(u(dose)) U.",
            "Données envoyées à l'IA : glycémie, tendance et prévisions, IOB, COB, réglages, repas saisi, glycémies 7 jours et courbe 12 h, repas et bolus 3 jours, SMB, autosens 24 h, âge du site, Apple Santé (sport, pas, cœur), dernière analyse des réglages, tes notes."
        ]
        return InsulinAISuggestion(
            dose: dose,
            rawDose: raw,
            flags: (r.flags ?? []).map { ($0.label, ($0.effect ?? "") == "+", $0.level ?? "") },
            explanation: r.explanation ?? "",
            clampNote: note,
            trioDose: trio,
            carbs: carbs,
            details: details)
    }
}

struct InsulinAISuggestionRow: View {
    let state: Treatments.StateModel
    let formatter: NumberFormatter

    @State private var loading = false
    @State private var suggestion: InsulinAISuggestion?
    @State private var errorText: String?

    private var outdated: Bool {
        guard let s = suggestion else { return false }
        return s.trioDose != state.insulinCalculated || s.carbs != state.carbs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Suggestion IA", systemImage: "sparkles")
                Spacer()
                if loading {
                    ProgressView()
                } else if let s = suggestion, !outdated {
                    Button {
                        state.amount = s.dose
                    } label: {
                        HStack {
                            Text(formatter.string(from: NSDecimalNumber(decimal: s.dose)) ?? "")
                            Text(" U").foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.bordered).padding(.trailing, -10)
                    .disabled(state.amount == s.dose)
                } else {
                    Button(suggestion == nil ? "Demander" : "Recalculer") { Task { await ask() } }
                        .buttonStyle(.bordered).padding(.trailing, -10)
                        .disabled(!CarbAISettings.isReady)
                }
            }

            if let s = suggestion {
                if !s.flags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(Array(s.flags.enumerated()), id: \.offset) { _, f in
                                Text("\(f.up ? "▲" : "▼") \(f.label)\(f.level.isEmpty ? "" : " (\(f.level))")")
                                    .font(.caption)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background((f.up ? Color.orange : Color.blue).opacity(0.2), in: Capsule())
                            }
                        }
                    }
                }
                if !s.explanation.isEmpty { Text(s.explanation).font(.footnote).foregroundStyle(.secondary) }
                if let n = s.clampNote { Text(n).font(.caption).foregroundStyle(.orange) }
                DisclosureGroup("Détail du calcul") {
                    ForEach(s.details, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                }
                .font(.caption)
                if outdated {
                    Text("Repas ou calcul Trio modifié, relance la suggestion.").font(.caption).foregroundStyle(.orange) }
            }
            if let errorText { Text(errorText).font(.caption).foregroundStyle(.red) }
            if !CarbAISettings.isReady { Text("Configure l'IA dans Réglages IA.").font(.caption) }
        }
    }

    private func ask() async {
        loading = true
        errorText = nil
        defer { loading = false }
        do {
            suggestion = try await InsulinAIService.suggest(state)
        } catch {
            errorText = error.localizedDescription
        }
    }
}

/// Lecture Apple Santé (sport, pas, fréquence cardiaque), lecture seule
enum InsulinAIHealth {
    static let store = HKHealthStore()

    static func data() async -> [String: Any] {
        guard HKHealthStore.isHealthDataAvailable() else { return ["disponible": false] }
        let steps = HKQuantityType(.stepCount)
        let hr = HKQuantityType(.heartRate)
        let rhr = HKQuantityType(.restingHeartRate)
        try? await store.requestAuthorization(toShare: [], read: [steps, hr, rhr, HKObjectType.workoutType()])

        let now = Date()
        let h: TimeInterval = 3600
        let iso = ISO8601DateFormatter()
        var out: [String: Any] = [:]

        let workouts: [HKWorkout] = await withCheckedContinuation { c in
            let q = HKSampleQuery(
                sampleType: .workoutType(),
                predicate: HKQuery.predicateForSamples(withStart: now.addingTimeInterval(-48 * h), end: now),
                limit: 20,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, s, _ in c.resume(returning: (s as? [HKWorkout]) ?? []) }
            store.execute(q)
        }
        out["sport_48h"] = workouts.map { w -> [String: Any] in
            let kcal = w.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?
                .doubleValue(for: .kilocalorie()) ?? 0
            return [
                "debut": iso.string(from: w.startDate),
                "duree_min": Int(w.duration / 60),
                "type": name(w.workoutActivityType),
                "kcal_actives": Int(kcal)
            ]
        }

        if let v = await stat(steps, now.addingTimeInterval(-3 * h), now, sum: true) { out["pas_3h"] = v }
        if let v = await stat(steps, now.addingTimeInterval(-24 * h), now, sum: true) { out["pas_24h"] = v }
        if let week = await stat(steps, now.addingTimeInterval(-7 * 24 * h), now, sum: true) {
            out["pas_moyenne_jour_7j"] = week / 7 }
        if let v = await stat(hr, now.addingTimeInterval(-h), now, sum: false) { out["fc_moyenne_1h"] = v }
        if let v = await stat(rhr, now.addingTimeInterval(-24 * h), now, sum: false) { out["fc_repos_dernier_jour"] = v }
        if let v = await stat(rhr, now.addingTimeInterval(-7 * 24 * h), now, sum: false) { out["fc_repos_moyenne_7j"] = v }
        return out
    }

    private static func stat(_ t: HKQuantityType, _ start: Date, _ end: Date, sum: Bool) async -> Double? {
        await withCheckedContinuation { c in
            let q = HKStatisticsQuery(
                quantityType: t,
                quantitySamplePredicate: HKQuery.predicateForSamples(withStart: start, end: end),
                options: sum ? .cumulativeSum : .discreteAverage
            ) { _, s, _ in
                let v = sum ? s?.sumQuantity()?.doubleValue(for: .count())
                    : s?.averageQuantity()?.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                c.resume(returning: v.map { ($0 * 10).rounded() / 10 })
            }
            store.execute(q)
        }
    }

    private static func name(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .running: return "course"
        case .walking: return "marche"
        case .hiking: return "randonnée"
        case .cycling: return "vélo"
        case .swimming: return "natation"
        case .functionalStrengthTraining,
             .traditionalStrengthTraining: return "musculation"
        case .highIntensityIntervalTraining: return "HIIT"
        case .soccer: return "football"
        case .tennis: return "tennis"
        case .elliptical: return "elliptique"
        case .rowing: return "aviron"
        case .yoga: return "yoga"
        default: return "autre (code \(t.rawValue))"
        }
    }
}
