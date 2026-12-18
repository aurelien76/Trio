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
    struct Item: Decodable {
        let name: String
        let image: Int?
        let box: [Double]? // [x_min, y_min, x_max, y_max] en fraction 0-1 de l'image
        let carbs_g: Double
        let fat_g: Double?
        let protein_g: Double?
    }

    let items: [Item]
    let confidence: String?
    let note: String?
}

enum CarbAIService {
    static let prompt = """
    Tu aides une personne diabétique de type 1 à estimer un repas à partir de photos (numérotées 0, 1, 2... dans l'ordre d'envoi).
    Repère chaque aliment ou groupe d'aliments distinct (ex. pommes de terre, viande, fromage, dessert), estime la portion visible,
    puis ses glucides totaux (fibres non déduites), lipides et protéines en grammes.
    Pour chaque aliment, donne le numéro de la photo et un cadre qui l'entoure : [x_min, y_min, x_max, y_max] en fraction de la largeur et de la hauteur (0 à 1, origine en haut à gauche).
    Réponds UNIQUEMENT avec un JSON valide, sans texte autour, au format :
    {"items": [{"name": "nom court et portion", "image": 0, "box": [0.1, 0.2, 0.5, 0.6], "carbs_g": 0, "fat_g": 0, "protein_g": 0}], "confidence": "faible|moyenne|bonne", "note": "remarque courte en français"}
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
        let text = prompt + "\nPrécision de l'utilisateur : " + (hint.isEmpty ? "aucune" : hint)
        let answer = try await send(text: text, jpegs: jpegs, maxTokens: 2000)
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
    @State private var doseEnabled = InsulinAISettings.enabled
    @State private var dosePct = InsulinAISettings.maxPercent
    @State private var doseNotes = InsulinAISettings.userNotes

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

struct AnnotatedEntry: Identifiable {
    let index: Int
    let item: CarbAIResult.Item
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
                                Text(CarbPhotoEstimatorView.macroText(entry.item)).font(.caption2)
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
    /// Glucides, lipides, protéines en grammes, puis noms des aliments retenus
    let onUse: (Decimal, Decimal, Decimal, String) -> Void
    var withFatProtein = true

    @Environment(\.dismiss) private var dismiss
    @State private var images: [UIImage] = []
    @State private var hint = ""
    @State private var showCamera = false
    @State private var libraryItems: [PhotosPickerItem] = []
    @State private var isLoading = false
    @State private var result: CarbAIResult?
    @State private var included: Set<Int> = []
    @State private var errorText: String?
    @State private var ready = CarbAISettings.isReady

    static func macroText(_ i: CarbAIResult.Item) -> String {
        "G \(Int(i.carbs_g.rounded())) · L \(Int((i.fat_g ?? 0).rounded())) · P \(Int((i.protein_g ?? 0).rounded())) g"
    }

    private var totals: (c: Int, f: Int, p: Int) {
        guard let r = result else { return (0, 0, 0) }
        let sel = r.items.enumerated().filter { included.contains($0.offset) }.map(\.element)
        return (
            Int(sel.reduce(0) { $0 + $1.carbs_g }.rounded()),
            Int(sel.reduce(0) { $0 + ($1.fat_g ?? 0) }.rounded()),
            Int(sel.reduce(0) { $0 + ($1.protein_g ?? 0) }.rounded())
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if let r = result {
                    Section {
                        TabView {
                            ForEach(images.indices, id: \.self) { i in
                                AnnotatedMealPhoto(
                                    image: images[i],
                                    items: r.items.enumerated()
                                        .filter { ($0.element.image ?? 0) == i || (images.count == 1) }
                                        .map { AnnotatedEntry(index: $0.offset, item: $0.element) },
                                    included: included
                                )
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: images.count > 1 ? .always : .never))
                        .frame(height: 340)
                    } footer: { Text("Touche un aliment dans la liste pour l'inclure ou l'exclure.") }

                    Section {
                        ForEach(Array(r.items.enumerated()), id: \.offset) { idx, item in
                            Button {
                                if included.contains(idx) { included.remove(idx) } else { included.insert(idx) }
                            } label: {
                                HStack {
                                    Image(systemName: included.contains(idx) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(AnnotatedMealPhoto.colors[idx % AnnotatedMealPhoto.colors.count])
                                    VStack(alignment: .leading) {
                                        Text(item.name).foregroundStyle(.primary)
                                        Text(Self.macroText(item)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        HStack {
                            Text("Total retenu").bold()
                            Spacer()
                            Text("G \(totals.c) · L \(totals.f) · P \(totals.p) g").bold()
                        }
                        if let c = r.confidence { Text("Confiance : \(c)").font(.footnote) }
                        if let n = r.note, !n.isEmpty { Text(n).font(.footnote).foregroundStyle(.secondary) }
                        Button(
                            withFatProtein ? "Pré-remplir G \(totals.c) · L \(totals.f) · P \(totals.p) g" :
                                "Pré-remplir \(totals.c) g de glucides"
                        ) {
                            let names = r.items.enumerated().filter { included.contains($0.offset) }
                                .map(\.element.name).joined(separator: ", ")
                            onUse(Decimal(totals.c), Decimal(totals.f), Decimal(totals.p), names)
                            close()
                        }
                        .disabled(included.isEmpty)
                    } header: { Text("Suggestion IA") } footer: {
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
                                                Image(systemName: "xmark.circle.fill")
                                                    .foregroundStyle(.white, .black.opacity(0.6))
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
                    TextField("Précision (ex. assiette 26 cm, je ne mange pas le pain)", text: $hint, axis: .vertical)
                } header: { Text("Repas") } footer: { Text("Les photos restent en mémoire et sont effacées à la fermeture.") }

                Section {
                    Button {
                        Task { await analyze() }
                    } label: {
                        HStack {
                            Text(result == nil ? "Analyser le repas" : "Relancer l'analyse")
                            Spacer()
                            if isLoading { ProgressView() }
                        }
                    }
                    .disabled(images.isEmpty || !ready || isLoading)
                    if !ready { Text("Configure l'IA dans les réglages ci-dessous.").font(.footnote) }
                    if let errorText { Text(errorText).foregroundStyle(.red).font(.footnote) }
                } footer: {
                    Text("IA : \(CarbAISettings.provider.label)")
                }

                Section {
                    NavigationLink("Réglages IA") { CarbAISettingsView() }
                }
            }
            .navigationTitle("Repas par photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Fermer") { close() } }
            }
            .onAppear { ready = CarbAISettings.isReady }
            .fullScreenCover(isPresented: $showCamera) {
                CameraCaptureView { img in
                    images.append(img.resizedForCarbAI())
                    result = nil
                    if ready { Task { await analyze() } }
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
                    result = nil
                }
            }
        }
    }

    private func analyze() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            let r = try await CarbAIService.estimate(images: images, hint: hint)
            result = r
            included = Set(r.items.indices)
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
            let siteTypes = ["Prime", "Rewind", "Site Change", "Insulin Change"]
            let pumpSite = pe.last(where: { siteTypes.contains($0.type ?? "") })?.timestamp
            let manualSite = IASiteMarkers.dates.last
            if let site = [pumpSite, manualSite].compactMap({ $0 }).max() {
                out["dernier_changement_site_heures"] = Int(now.timeIntervalSince(site) / 3600)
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
      activité inhabituelle (pas), fréquence cardiaque élevée au repos (maladie, stress, fatigue), maladie probable, usure du site,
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

        return InsulinAISuggestion(
            dose: dose,
            rawDose: raw,
            flags: (r.flags ?? []).map { ($0.label, ($0.effect ?? "") == "+", $0.level ?? "") },
            explanation: r.explanation ?? "",
            clampNote: note,
            trioDose: trio,
            carbs: carbs
        )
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
