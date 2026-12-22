import Observation
import SwiftUI

// Trio IA+ : bouton « IA » sur la courbe de l'accueil. Ouvre un petit chat en bas en laissant la courbe visible.
// On peut entourer une zone de la courbe au doigt, puis demander « c'était à cause de quoi ? ».

@Observable final class IAChartAsk {
    static let shared = IAChartAsk()
    var active = false
    var drawMode = true
    var scroll = Date().addingTimeInterval(-6 * 3600) // bord gauche visible de la courbe
    var visible: TimeInterval = 6 * 3600 // durée visible
    var width: CGFloat = 1
    var stroke: [CGPoint] = []
    var range: ClosedRange<Date>?

    func date(atX x: CGFloat) -> Date { scroll.addingTimeInterval(Double(x / max(width, 1)) * visible) }
    func x(of d: Date) -> CGFloat { CGFloat(d.timeIntervalSince(scroll) / visible) * width }
}

/// Recopie la fenêtre visible de la courbe (posé dans MainChartView)
struct IAChartWindowReporter: ViewModifier {
    let scroll: Date
    let visible: TimeInterval
    let width: CGFloat

    @State private var ask = IAChartAsk.shared

    // Ne recopie la fenêtre de la courbe que quand le chat IA est ouvert :
    // sinon chaque défilement de la courbe redessinerait aussi les calques IA (saccades).
    func body(content: Content) -> some View {
        content
            .onAppear { update() }
            .onChange(of: scroll) { if ask.active { update() } }
            .onChange(of: visible) { if ask.active { update() } }
            .onChange(of: width) { update() }
            .onChange(of: ask.active) { if ask.active { update() } }
    }

    private func update() {
        let a = IAChartAsk.shared
        a.scroll = scroll
        a.visible = visible
        a.width = width
    }
}

/// Calque de dessin au-dessus de la courbe, actif seulement quand le chat IA est ouvert
struct IAChartLassoOverlay: View {
    @State private var ask = IAChartAsk.shared

    var body: some View {
        if ask.active {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    if let r = ask.range {
                        let x0 = ask.x(of: r.lowerBound), x1 = ask.x(of: r.upperBound)
                        Rectangle()
                            .fill(Color.orange.opacity(0.15))
                            .overlay(Rectangle().stroke(Color.orange, style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
                            .frame(width: max(4, x1 - x0), height: geo.size.height)
                            .offset(x: x0)
                    }
                    if ask.stroke.count > 1 {
                        Path { p in
                            p.addLines(ask.stroke)
                        }
                        .stroke(Color.orange, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    }
                    if ask.drawMode {
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 2)
                                    .onChanged { v in ask.stroke.append(v.location) }
                                    .onEnded { _ in
                                        let xs = ask.stroke.map(\.x)
                                        if let lo = xs.min(), let hi = xs.max(), hi - lo > 8 {
                                            ask.range = ask.date(atX: lo) ... ask.date(atX: hi)
                                        }
                                        ask.stroke = []
                                    }
                            )
                    }
                }
            }
            .allowsHitTesting(ask.drawMode)
        }
    }
}

/// Bouton « IA » entouré, au-dessus du bouton « i » de la courbe
struct IAChartAskButton: View {
    @State private var ask = IAChartAsk.shared

    var body: some View {
        Button {
            ask.active.toggle()
        } label: {
            Text("IA")
                .font(.caption).fontWeight(.bold)
                .foregroundStyle(ask.active ? Color.white : .primary)
                .frame(width: 32, height: 32)
                .background(Circle().fill(ask.active ? Color.accentColor : Color.clear))
                .overlay(Circle().stroke(Color.primary.opacity(0.4), lineWidth: 2))
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .padding(.trailing, 16)
        .accessibilityLabel(Text("Demander à l'IA sur la courbe"))
        .sheet(isPresented: $ask.active) {
            IAChartChatPanel()
                .presentationDetents([.height(330), .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .height(330)))
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled(false)
        }
        .onChange(of: ask.active) { if !ask.active { ask.range = nil; ask.stroke = [] } }
    }
}

struct IAChartChatPanel: View {
    @State private var ask = IAChartAsk.shared
    @State private var messages: [IAChatMessage] = []
    @State private var input = ""
    @State private var loading = false

    private var rangeText: String {
        if let r = ask.range {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            let sameDay = Calendar.current.isDate(r.lowerBound, inSameDayAs: Date())
            return "Zone entourée : " + (sameDay ? "" : IAFormat.day.string(from: r.lowerBound) + " ") + f.string(from: r.lowerBound) + " à " + f.string(from: r.upperBound)
        }
        return "Rien d'entouré : je regarde la partie visible de la courbe"
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                Text(rangeText).font(.caption).lineLimit(2)
                Spacer()
                if ask.range != nil {
                    Button("Effacer") { ask.range = nil }.font(.caption)
                }
                Toggle(isOn: $ask.drawMode) { Image(systemName: "pencil.tip") }
                    .toggleStyle(.button)
                    .font(.caption)
            }
            .padding(.horizontal)
            .padding(.top, 12)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if messages.isEmpty {
                            Text("Entoure au doigt un moment de la courbe (crayon activé), puis pose ta question.")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                ForEach(["C'était à cause de quoi ?", "Pourquoi ça pompe ici ?", "Qu'aurais-je dû faire ?"], id: \.self) { q in
                                    Button(q) { input = q; Task { await send() } }
                                        .buttonStyle(.bordered).font(.caption2)
                                }
                            }
                        }
                        ForEach(messages) { m in
                            Text(m.text)
                                .font(.callout)
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: m.role == "user" ? .trailing : .leading)
                                .background(m.role == "user" ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.1),
                                            in: RoundedRectangle(cornerRadius: 10))
                                .id(m.id)
                        }
                        if loading { ProgressView() }
                    }
                    .padding(.horizontal)
                }
                .onChange(of: messages.count) { if let l = messages.last { withAnimation { proxy.scrollTo(l.id) } } }
            }

            HStack {
                TextField("Ta question sur cette zone…", text: $input, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1 ... 3)
                Button { Task { await send() } } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || loading || !CarbAISettings.isReady)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            if !CarbAISettings.isReady { Text("Configure l'IA dans Réglages, Trio IA+.").font(.caption2) }
        }
    }

    /// Données détaillées de la zone, avec 2 h avant pour comprendre ce qui l'a précédée
    private func zoneContext(_ a: Date, _ b: Date) async -> String {
        let days = Int(Date().timeIntervalSince(a) / 86400) + 2
        let ds = await IAData.load(days: min(90, days))
        let from = a.addingTimeInterval(-2 * 3600), to = b.addingTimeInterval(3600)
        let f = DateFormatter()
        f.dateFormat = "dd/MM HH:mm"
        var t: [String] = []
        t.append("Zone demandée : du \(f.string(from: a)) au \(f.string(from: b)). Données de \(f.string(from: from)) à \(f.string(from: to)), glycémies en mg/dL.")
        t.append("Glycémie (5 min) : " + ds.glucose(from: from, to: to).map { "\(f.string(from: $0.date).suffix(5)) \(Int($0.value))" }.joined(separator: ", "))
        t.append("Repas : " + ds.carbs(from: from.addingTimeInterval(-2 * 3600), to: to)
            .map { String(format: "%@ %.0fg G, %.0fg L, %.0fg P %@", f.string(from: $0.date), $0.carbs, $0.fat, $0.protein, $0.note) }.joined(separator: "; "))
        t.append("Bolus et SMB : " + ds.boluses(from: from.addingTimeInterval(-2 * 3600), to: to)
            .map { String(format: "%@ %.2fU%@", f.string(from: $0.date), $0.units, $0.smb ? " SMB" : "") }.joined(separator: "; "))
        t.append("Boucle (débit posé / programmé, IOB, autosens) : " + ds.loops(from: from, to: to).enumerated().filter { $0.offset % 3 == 0 }.map(\.element)
            .map { l in
                "\(f.string(from: l.date).suffix(5)) " + (l.enacted ? String(format: "%.2f/%.2f", l.rate ?? 0, l.scheduled ?? 0) : "-") +
                    String(format: " IOB %.2f", l.iob ?? 0) + (l.sens.map { String(format: " as %.2f", $0) } ?? "")
            }.joined(separator: "; "))
        if let s = ds.siteChanges.last(where: { $0 <= a }) {
            t.append("Site posé le \(f.string(from: s)), soit \(Int(a.timeIntervalSince(s) / 3600)) h avant la zone.")
        }
        if let gl = IASiteGauge.last, let g = gl.score {
            let eff = gl.efficiency.map { String(format: "%.0f %% de la normale", $0) } ?? "non mesurée"
            let ph = gl.phase ?? "inconnu"
            t.append("Santé du site actuelle : \(g) %, état \(ph), efficacité \(eff) (démarrage ≈ \(Int(gl.startupH ?? 10)) h avec besoin plus élevé normal).")
            if let d = gl.diagnosis {
                t.append("Efficacité à jeun \(gl.fastEff.map { String(format: "%.0f %%", $0) } ?? "non mesurée"), \(gl.uam24 ?? 0) montée(s) sans glucides déclarés sur 24 h, diagnostic site : \(d) (Déclaration repas = repas oubliés ou sous-estimés, pas une usure).")
            }
        }
        t.append("Réglages : basal " + ds.profile.basal.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.2f", $0.value))" }.joined(separator: ", ")
            + " ; ratios " + ds.profile.cr.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.1f", $0.value))" }.joined(separator: ", ")
            + " ; ISF " + ds.profile.isf.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.0f", $0.value))" }.joined(separator: ", "))
        let workouts = await IAAnalysisEngine.workouts(from: from.addingTimeInterval(-6 * 3600), to: to)
        if !workouts.isEmpty { t.append("Sport : " + workouts.map { "\(f.string(from: $0.start)) \(Int($0.duration / 60)) min" }.joined(separator: ", ")) }
        return t.joined(separator: "\n")
    }

    private func send() async {
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        input = ""
        messages.append(IAChatMessage(role: "user", text: q))
        loading = true
        defer { loading = false }
        let r = ask.range ?? (ask.scroll ... min(Date(), ask.scroll.addingTimeInterval(ask.visible)))
        let ctx = await zoneContext(r.lowerBound, r.upperBound)
        var history: [(role: String, text: String)] = []
        for (i, m) in messages.enumerated() {
            if i == messages.count - 1 {
                history.append((role: "user", text: "Données de la zone que je regarde :\n\(ctx)\n\nMa question : \(m.text)"))
            } else {
                history.append((role: m.role, text: m.text))
            }
        }
        do {
            let a = try await CarbAIService.chat(
                system: IAPrompts.chatSystem + "\nConcentre-toi sur la zone demandée.",
                messages: history, maxTokens: 500
            )
            messages.append(IAChatMessage(role: "assistant", text: a.trimmingCharacters(in: .whitespacesAndNewlines)))
        } catch {
            messages.append(IAChatMessage(role: "assistant", text: "Erreur : \(error.localizedDescription)"))
        }
    }
}
