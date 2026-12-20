import Charts
import Foundation
import PDFKit
import SwiftUI
import UIKit

// Trio IA+ : menu, bilan PDF pour le diabétologue, questions à l'IA

enum IAPrompts {
    static let diabetesSystem = """
    Tu es un assistant spécialisé en diabète de type 1 et en boucle fermée Trio (algorithme oref : SMB, UAM, autosens, \
    dynamic ISF, cibles temporaires, overrides). Tu parles à un adulte qui gère lui-même son traitement, en français, \
    de façon claire, concrète et concise.
    Règles :
    - Appuie chaque affirmation sur les données fournies (dates, heures, valeurs). Si une donnée manque, dis-le.
    - Explique les causes probables (repas, sport, stress, maladie, site usé, phénomène de l'aube, retard de bolus, \
    surcorrection, compression du capteur…) en les classant de la plus à la moins probable.
    - Tu peux proposer des pistes de réglage, toujours en petites étapes (une seule chose à la fois, 10 % maximum), \
    en rappelant d'observer quelques jours. Tu ne donnes jamais une dose d'insuline à injecter maintenant.
    - Si la situation paraît dangereuse (hypo sévère, cétose, glycémie très haute qui ne baisse pas), dis-le clairement \
    et rappelle les gestes de sécurité et d'appeler un médecin.
    - Toutes les glycémies fournies sont en mg/dL.
    """

    /// Format court pour les chats : constat, pourquoi, quoi faire.
    static let chatSystem = diabetesSystem + """

    Format de réponse obligatoire, court, sans introduction ni conclusion, 80 mots maximum :
    **Constat** une ou deux lignes avec les heures et valeurs clés.
    **Pourquoi** la cause la plus probable, éventuellement une seconde.
    **À faire** une à trois suggestions concrètes, une par ligne.
    Pas de rappel général ni de mise en garde sauf danger réel. Si l'utilisateur demande plus de détails, développe.
    """
}

// MARK: - Menu principal Trio IA+

struct IAPlusMenuView: View {
    var body: some View {
        List {
            Section {
                NavigationLink(destination: IAChatView()) {
                    Label("Questions à l'IA", systemImage: "bubble.left.and.text.bubble.right")
                }
                NavigationLink(destination: IAAnalysisView()) {
                    Label("Analyse des réglages", systemImage: "chart.xyaxis.line")
                }
                NavigationLink(destination: IAMealMemoryView()) {
                    Label("Mémoire des repas", systemImage: "fork.knife")
                }
                NavigationLink(destination: IASiteView()) {
                    Label("Usure du site", systemImage: "bandage")
                }
                NavigationLink(destination: IAOscillationView()) {
                    Label("Pompage (yo-yo de la glycémie)", systemImage: "waveform.path.ecg")
                }
                NavigationLink(destination: IAReportView()) {
                    Label("Bilan pour le diabétologue", systemImage: "doc.richtext")
                }
            } footer: {
                Text("Trio IA+ propose et explique. Il ne modifie jamais tes réglages ni tes doses.")
            }
            Section {
                NavigationLink(destination: CarbAISettingsView()) {
                    Label("Réglages IA", systemImage: "gearshape")
                }
            } footer: {
                Text("Choix de l'IA, photo des repas et suggestion de dose.")
            }
        }
        .navigationTitle("Trio IA+")
        .onAppear { IAAnalysisEngine.runIfStale() }
    }
}

// MARK: - Contexte de données pour l'IA

enum IAContext {
    /// Résumé compact des données Trio, envoyé avec les questions
    static func build(days: Int = 14) async -> String {
        let ds = await IAData.load(days: days)
        var t: [String] = []
        let now = Date()
        t.append("Maintenant : \(IAFormat.dayTime.string(from: now)).")
        t.append("Sur \(days) jours : " + IAStats(ds.glucose, days: Double(days)).text + ".")
        let cal = Calendar.current
        var lines: [String] = []
        for k in 0 ..< days {
            let a = cal.startOfDay(for: now.addingTimeInterval(-Double(k) * 86400))
            let b = a.addingTimeInterval(86400)
            let g = ds.glucose(from: a, to: b)
            guard !g.isEmpty else { continue }
            let s = IAStats(g, days: 1)
            let carbs = ds.carbs(from: a, to: b).reduce(0) { $0 + $1.carbs }
            let bol = ds.boluses(from: a, to: b).reduce(0) { $0 + $1.units }
            let hypos = g.filter { $0.value < 70 }.count / 3
            lines.append(String(format: "%@ moy %.0f TIR %.0f%% hypo~%dmin glucides %.0fg bolus+SMB %.1fU",
                                IAFormat.day.string(from: a), s.mean, s.tir, hypos * 15, carbs, bol))
        }
        t.append("Par jour :\n" + lines.joined(separator: "\n"))
        var last: Date?
        var curve: [String] = []
        for g in ds.glucose where g.date > now.addingTimeInterval(-24 * 3600) {
            if last == nil || g.date.timeIntervalSince(last!) >= 15 * 60 {
                curve.append("\(IAFormat.dayTime.string(from: g.date)) \(Int(g.value))")
                last = g.date
            }
        }
        t.append("Glycémie 24 h (15 min) : " + curve.joined(separator: ", "))
        let recent = now.addingTimeInterval(-3 * 86400)
        t.append("Repas 3 jours : " + ds.carbs.filter { $0.date > recent }
            .map { String(format: "%@ %.0fg%@", IAFormat.dayTime.string(from: $0.date), $0.carbs, $0.note.isEmpty ? "" : " (\($0.note))") }
            .joined(separator: "; "))
        t.append("Bolus manuels 3 jours : " + ds.boluses.filter { $0.date > recent && !$0.smb }
            .map { String(format: "%@ %.2fU", IAFormat.dayTime.string(from: $0.date), $0.units) }.joined(separator: "; "))
        let sens = ds.loops.filter { $0.date > now.addingTimeInterval(-24 * 3600) }.compactMap(\.sens)
        if !sens.isEmpty { t.append(String(format: "Autosens 24 h : min %.2f max %.2f", sens.min()!, sens.max()!)) }
        t.append("Réglages basal : " + ds.profile.basal.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.2f", $0.value))" }.joined(separator: ", "))
        t.append("Ratios g/U : " + ds.profile.cr.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.1f", $0.value))" }.joined(separator: ", "))
        t.append("ISF mg/dL/U : " + ds.profile.isf.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.0f", $0.value))" }.joined(separator: ", "))
        if let s = ds.siteChanges.last {
            t.append("Dernier changement de site : \(IAFormat.dayTime.string(from: s)) (il y a \(Int(now.timeIntervalSince(s) / 3600)) h).")
        }
        if let a = IAAnalysisSettings.last { t.append(a.summary) }
        let notes = InsulinAISettings.userNotes
        if !notes.isEmpty { t.append("Infos de l'utilisateur : \(notes)") }
        return t.joined(separator: "\n")
    }
}

// MARK: - Questions à l'IA

struct IAChatMessage: Identifiable {
    let id = UUID()
    let role: String
    let text: String
}

struct IAChatView: View {
    @State private var messages: [IAChatMessage] = []
    @State private var input = ""
    @State private var loading = false
    @State private var context: String?
    @State private var withHealth = true

    private let examples = [
        "Pourquoi j'étais haut cette nuit ?",
        "Comment se passent mes petits-déjeuners ce mois-ci ?",
        "Est-ce que mon site semble usé ?",
        "Quels repas me posent le plus de problèmes ?"
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if messages.isEmpty {
                            Text("Pose une question sur tes données. L'IA voit tes 14 derniers jours, tes réglages et la dernière analyse.")
                                .font(.footnote).foregroundStyle(.secondary)
                            ForEach(examples, id: \.self) { e in
                                Button(e) { input = e; Task { await send() } }
                                    .buttonStyle(.bordered).font(.footnote)
                            }
                        }
                        ForEach(messages) { m in
                            HStack {
                                if m.role == "user" { Spacer(minLength: 40) }
                                Text(m.text)
                                    .textSelection(.enabled)
                                    .padding(10)
                                    .background(m.role == "user" ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: 12))
                                if m.role != "user" { Spacer(minLength: 40) }
                            }
                            .id(m.id)
                        }
                        if loading { ProgressView().padding() }
                    }
                    .padding()
                }
                .onChange(of: messages.count) {
                    if let l = messages.last { withAnimation { proxy.scrollTo(l.id, anchor: .bottom) } }
                }
            }
            Divider()
            HStack {
                TextField("Ta question…", text: $input, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1 ... 4)
                Button {
                    Task { await send() }
                } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || loading || !CarbAISettings.isReady)
            }
            .padding()
        }
        .navigationTitle("Questions à l'IA")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Effacer") { messages = []; context = nil }.disabled(messages.isEmpty)
            }
        }
    }

    private func send() async {
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        input = ""
        messages.append(IAChatMessage(role: "user", text: q))
        loading = true
        defer { loading = false }
        if context == nil {
            var c = await IAContext.build()
            let health = withHealth ? await InsulinAIHealth.data() : [:]
            if withHealth, let h = try? JSONSerialization.data(withJSONObject: health),
               let hs = String(data: h, encoding: .utf8) {
                c += "\nApple Santé : " + hs
            }
            context = c
        }
        var history: [(role: String, text: String)] = []
        for (i, m) in messages.enumerated() {
            if i == 0 {
                history.append((role: "user", text: "Mes données Trio :\n\(context ?? "")\n\nMa question : \(m.text)"))
            } else {
                history.append((role: m.role, text: m.text))
            }
        }
        do {
            let a = try await CarbAIService.chat(system: IAPrompts.chatSystem, messages: history, maxTokens: 600)
            messages.append(IAChatMessage(role: "assistant", text: a.trimmingCharacters(in: .whitespacesAndNewlines)))
        } catch {
            messages.append(IAChatMessage(role: "assistant", text: "Erreur : \(error.localizedDescription)"))
        }
    }
}

// MARK: - Bilan PDF

struct IADayRow: Identifiable {
    let date: Date
    let stats: IAStats
    let carbs: Double
    let tdd: Double
    var id: Date { date }
}

struct IAReportOptions {
    var days = 30
    var custom = false
    var from = Date().addingTimeInterval(-30 * 86400)
    var to = Date()
    var weekly = true
    var name = UserDefaults.standard.string(forKey: "iaplus.reportName") ?? ""
    var stats = true
    var agp = true
    var daily = true
    var hypos = true
    var meals = true
    var insulin = true
    var settings = true
    var analysis = true
    var aiComment = false
}

struct IAReportView: View {
    @State private var o = IAReportOptions()
    @State private var url: URL?
    @State private var building = false
    @State private var errorText: String?
    @State private var showPDF = false

    var body: some View {
        Form {
            Section {
                Toggle("Choisir les dates", isOn: $o.custom)
                if o.custom {
                    DatePicker("Du", selection: $o.from, in: ...o.to, displayedComponents: .date)
                    DatePicker("Au", selection: $o.to, in: o.from ... Date(), displayedComponents: .date)
                } else {
                    Picker("Durée", selection: $o.days) {
                        ForEach([7, 14, 30, 90], id: \.self) { Text("\($0) jours").tag($0) }
                        Text("6 mois").tag(182)
                        Text("1 an").tag(365)
                    }
                }
                TextField("Nom affiché sur le bilan (facultatif)", text: $o.name)
                    .onChange(of: o.name) { UserDefaults.standard.set(o.name, forKey: "iaplus.reportName") }
            } header: { Text("Période") } footer: {
                Text("Jusqu'à 90 jours, les données viennent de Trio. Au-delà, elles sont lues dans ton Nightscout (celui configuré dans Trio).")
            }
            Section("Contenu") {
                Toggle("Statistiques (TIR, GMI, CV…)", isOn: $o.stats)
                Toggle("Tendances semaine par semaine", isOn: $o.weekly)
                Toggle("Profil glycémique type (AGP)", isOn: $o.agp)
                Toggle("Détail jour par jour", isOn: $o.daily)
                Toggle("Hypoglycémies", isOn: $o.hypos)
                Toggle("Repas et glucides", isOn: $o.meals)
                Toggle("Insuline (dose totale par jour)", isOn: $o.insulin)
                Toggle("Réglages actuels de Trio", isOn: $o.settings)
                Toggle("Propositions de l'analyse", isOn: $o.analysis)
                Toggle("Commentaire rédigé par l'IA", isOn: $o.aiComment)
            }
            Section {
                Button {
                    Task { await build() }
                } label: {
                    HStack { Text("Générer le bilan PDF"); Spacer(); if building { ProgressView() } }
                }.disabled(building)
                if let url {
                    Button { showPDF = true } label: { Label("Ouvrir le bilan", systemImage: "doc.text.magnifyingglass") }
                    ShareLink(item: url) { Label("Envoyer ou enregistrer le PDF", systemImage: "square.and.arrow.up") }
                }
                if let errorText { Text(errorText).font(.footnote).foregroundStyle(.red) }
            } footer: {
                Text("Le PDF se partage par mail, Messages, Fichiers ou AirDrop.")
            }
        }
        .navigationTitle("Bilan")
        .sheet(isPresented: $showPDF) {
            if let url {
                NavigationStack {
                    IAPDFView(url: url)
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle("Bilan")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Fermer") { showPDF = false } }
                            ToolbarItem(placement: .primaryAction) { ShareLink(item: url) { Image(systemName: "square.and.arrow.up") } }
                        }
                }
            }
        }
    }

    @MainActor private func build() async {
        building = true
        errorText = nil
        defer { building = false }
        let cal = Calendar.current
        let end = o.custom ? min(Date(), cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: o.to)) ?? Date()) : Date()
        let start = o.custom ? cal.startOfDay(for: o.from) : end.addingTimeInterval(-Double(o.days) * 86400)
        var opts = o
        opts.days = max(1, Int((end.timeIntervalSince(start) / 86400).rounded()))
        var ds: IADataset
        if start < Date().addingTimeInterval(-89 * 86400) {
            do { ds = try await IANightscout.dataset(from: start, to: end) } catch {
                errorText = "Lecture Nightscout impossible : \(error.localizedDescription)"
                return
            }
        } else {
            let local = await IAData.load(days: Int(Date().timeIntervalSince(start) / 86400) + 1)
            ds = local
            ds = IADataset(from: start, to: end, glucose: local.glucose.filter { $0.date >= start && $0.date < end },
                           carbs: local.carbs.filter { $0.date >= start && $0.date < end },
                           boluses: local.boluses.filter { $0.date >= start && $0.date < end },
                           loops: local.loops.filter { $0.date >= start && $0.date < end },
                           tdd: local.tdd.filter { $0.date >= start && $0.date < end },
                           siteChanges: local.siteChanges, pumpSiteChanges: local.pumpSiteChanges, profile: local.profile)
        }
        guard !ds.glucose.isEmpty else { errorText = "Aucune donnée de glycémie sur la période."; return }
        var comment: String?
        if o.aiComment, CarbAISettings.isReady {
            let weeks = IAReportBuilder.weeks(ds).suffix(26).map { w in
                String(format: "semaine du %@ : moy %.0f, TIR %.0f %%, <70 %.1f %%, >180 %.0f %%", IAFormat.dayOnly.string(from: w.start), w.stats.mean, w.stats.tir, w.stats.tbr70, w.stats.tar180)
            }.joined(separator: "\n")
            let ctx = IAStats(ds.glucose, days: Double(opts.days)).text + "\nTendances par semaine :\n" + weeks + "\n" + (IAAnalysisSettings.last?.summary ?? "")
            comment = try? await CarbAIService.chat(
                system: IAPrompts.diabetesSystem,
                messages: [(role: "user", text: "Rédige pour mon diabétologue un commentaire factuel de 5 à 8 phrases sur la période du \(IAFormat.dayOnly.string(from: start)) au \(IAFormat.dayOnly.string(from: end)) (évolution au fil des semaines, points forts, points à travailler). Pas de titre.\n\(ctx)")],
                maxTokens: 700
            )
        }
        let pages = IAReportBuilder.pages(ds: ds, o: opts, comment: comment)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Bilan Trio \(IAFormat.dayFile.string(from: Date())).pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let pdf = CGContext(file as CFURL, mediaBox: &box, nil) else { errorText = "Création du PDF impossible."; return }
        for (i, p) in pages.enumerated() {
            let page = IAReportPage(title: o.name.isEmpty ? "Bilan Trio" : "Bilan Trio, \(o.name)", from: ds.from, to: ds.to,
                                    number: i + 1, total: pages.count) { p }
            let r = ImageRenderer(content: page)
            r.proposedSize = .init(width: 595, height: 842)
            r.render { _, draw in
                pdf.beginPDFPage(nil)
                draw(pdf)
                pdf.endPDFPage()
            }
        }
        pdf.closePDF()
        url = file
    }
}

extension IAFormat {
    static let dayFile: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()
    static let dayOnly: DateFormatter = { let f = DateFormatter(); f.dateFormat = "dd/MM/yyyy"; return f }()
}

struct IAReportPage<Content: View>: View {
    let title: String
    let from: Date
    let to: Date
    let number: Int
    let total: Int
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 18, weight: .bold))
                Spacer()
                Text("\(IAFormat.dayOnly.string(from: from)) au \(IAFormat.dayOnly.string(from: to))").font(.system(size: 10))
            }
            Divider()
            content()
            Spacer(minLength: 0)
            HStack {
                Text("Généré par Trio IA+ (outil personnel, données Trio). Les propositions ne sont pas des prescriptions.")
                Spacer()
                Text("\(number)/\(total)")
            }
            .font(.system(size: 7))
            .foregroundStyle(.gray)
        }
        .padding(32)
        .frame(width: 595, height: 842, alignment: .topLeading)
        .background(Color.white)
        .environment(\.colorScheme, .light)
    }
}

enum IAReportBuilder {
    static func pages(ds: IADataset, o: IAReportOptions, comment: String?) -> [AnyView] {
        var pages: [AnyView] = []
        let days = Double(o.days)
        let s = IAStats(ds.glucose, days: days)
        let cal = Calendar.current

        // Page 1 : chiffres clés, AGP, commentaire
        var p1: [AnyView] = []
        if o.stats {
            p1.append(AnyView(
                VStack(alignment: .leading, spacing: 6) {
                    Text("Chiffres clés").font(.system(size: 13, weight: .semibold))
                    HStack(spacing: 18) {
                        kpi("Moyenne", String(format: "%.0f mg/dL", s.mean))
                        kpi("GMI", String(format: "%.1f %%", s.gmi))
                        kpi("CV", String(format: "%.0f %%", s.cv))
                        kpi("Capteur", String(format: "%.0f %%", s.coverage))
                    }
                    Chart {
                        BarMark(x: .value("%", s.tbr54), y: .value("", "Temps"))
                            .foregroundStyle(Color(red: 0.6, green: 0, blue: 0))
                        BarMark(x: .value("%", s.tbr70 - s.tbr54), y: .value("", "Temps")).foregroundStyle(.red)
                        BarMark(x: .value("%", s.tir), y: .value("", "Temps")).foregroundStyle(.green)
                        BarMark(x: .value("%", s.tar180 - s.tar250), y: .value("", "Temps")).foregroundStyle(.yellow)
                        BarMark(x: .value("%", s.tar250), y: .value("", "Temps")).foregroundStyle(.orange)
                    }
                    .chartYAxis(.hidden)
                    .frame(height: 40)
                    Text(String(format: "<54 : %.1f %%   54-69 : %.1f %%   70-180 : %.0f %%   181-250 : %.0f %%   >250 : %.0f %%",
                                s.tbr54, s.tbr70 - s.tbr54, s.tir, s.tar180 - s.tar250, s.tar250))
                        .font(.system(size: 9))
                }
            ))
        }
        if o.agp {
            let agp = IAAGPPoint.compute(ds.glucose)
            p1.append(AnyView(
                VStack(alignment: .leading, spacing: 4) {
                    Text("Profil glycémique type (médiane, 25-75 %, 10-90 %)").font(.system(size: 13, weight: .semibold))
                    Chart {
                        RuleMark(y: .value("bas", 70)).foregroundStyle(.green)
                        RuleMark(y: .value("haut", 180)).foregroundStyle(.green)
                        ForEach(agp) { a in
                            BarMark(x: .value("h", a.hour), yStart: .value("p10", a.p10), yEnd: .value("p90", a.p90), width: 12)
                                .foregroundStyle(Color.blue.opacity(0.15))
                            BarMark(x: .value("h", a.hour), yStart: .value("p25", a.p25), yEnd: .value("p75", a.p75), width: 12)
                                .foregroundStyle(Color.blue.opacity(0.35))
                            LineMark(x: .value("h", a.hour), y: .value("p50", a.p50)).foregroundStyle(.blue)
                        }
                    }
                    .chartXScale(domain: 0 ... 23)
                    .chartXAxis { AxisMarks(values: [0, 3, 6, 9, 12, 15, 18, 21]) }
                    .frame(height: 220)
                }
            ))
        }
        if let comment, !comment.isEmpty {
            p1.append(AnyView(
                VStack(alignment: .leading, spacing: 4) {
                    Text("Commentaire").font(.system(size: 13, weight: .semibold))
                    Text(comment).font(.system(size: 10))
                }
            ))
        }
        if !p1.isEmpty { pages.append(AnyView(VStack(alignment: .leading, spacing: 16) { ForEach(p1.indices, id: \.self) { p1[$0] } })) }

        // Tendances par semaine
        if o.weekly, o.days >= 14 {
            pages += weeklyPages(ds)
        }

        // Page 2 : jour par jour, hypos
        var dayRows: [IADayRow] = []
        for k in (0 ..< o.days).reversed() {
            let a = cal.startOfDay(for: ds.to.addingTimeInterval(-Double(k) * 86400))
            let b = a.addingTimeInterval(86400)
            let g = ds.glucose(from: a, to: b)
            guard g.count > 24 else { continue }
            let carbs = ds.carbs(from: a, to: b).reduce(0) { $0 + $1.carbs }
            let tdd = ds.tdd.filter { $0.date >= a && $0.date < b }.last?.total ?? 0
            dayRows.append(IADayRow(date: a, stats: IAStats(g, days: 1), carbs: carbs, tdd: tdd))
        }
        var hypoEvents: [(Date, Double, Int)] = []
        var start: IAGlucose?
        var minV = 999.0
        var lastLow: IAGlucose?
        for g in ds.glucose {
            if g.value < 70 {
                if start == nil { start = g; minV = g.value }
                minV = min(minV, g.value)
                lastLow = g
            } else if let st = start, let ll = lastLow, g.date.timeIntervalSince(ll.date) > 10 * 60 {
                hypoEvents.append((st.date, minV, Int(ll.date.timeIntervalSince(st.date) / 60) + 5))
                start = nil
            }
        }
        if o.daily || o.hypos || o.insulin {
            let rows = Array(dayRows.suffix(31))
            pages.append(AnyView(
                VStack(alignment: .leading, spacing: 12) {
                    if o.daily || o.insulin {
                        Text("Jour par jour").font(.system(size: 13, weight: .semibold))
                        Chart {
                            ForEach(rows) { r in
                                BarMark(x: .value("Jour", r.date, unit: .day), y: .value("TIR", r.stats.tir)).foregroundStyle(.green)
                            }
                            RuleMark(y: .value("Objectif", 70)).lineStyle(StrokeStyle(dash: [4])).foregroundStyle(.gray)
                        }
                        .chartYScale(domain: 0.0 ... 100.0)
                        .frame(height: 110)
                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                            GridRow { Text("Jour"); Text("Moy."); Text("TIR"); Text("<70"); Text("Glucides"); Text("Insuline") }.bold()
                            ForEach(rows.suffix(16)) { r in
                                GridRow {
                                    Text(IAFormat.day.string(from: r.date))
                                    Text(String(format: "%.0f", r.stats.mean))
                                    Text(String(format: "%.0f %%", r.stats.tir))
                                    Text(String(format: "%.1f %%", r.stats.tbr70))
                                    Text(String(format: "%.0f g", r.carbs))
                                    Text(r.tdd > 0 ? String(format: "%.1f U", r.tdd) : "-")
                                }
                            }
                        }
                        .font(.system(size: 8))
                    }
                    if o.hypos {
                        Text("Hypoglycémies (\(hypoEvents.count) épisodes)").font(.system(size: 13, weight: .semibold))
                        let byHour = Dictionary(grouping: hypoEvents) { cal.component(.hour, from: $0.0) }
                        Text("Heures les plus fréquentes : " + byHour.sorted { $0.value.count > $1.value.count }.prefix(3)
                            .map { "\($0.key)h (\($0.value.count))" }.joined(separator: ", "))
                            .font(.system(size: 9))
                        Text(hypoEvents.suffix(12).map { String(format: "%@ mini %.0f, %d min", IAFormat.dayTime.string(from: $0.0), $0.1, $0.2) }
                            .joined(separator: "   ·   "))
                            .font(.system(size: 8))
                    }
                }
            ))
        }

        // Page 3 : repas, réglages, analyse
        if o.meals || o.settings || o.analysis {
            let mealsByHour = Dictionary(grouping: ds.carbs) { cal.component(.hour, from: $0.date) }
            pages.append(AnyView(
                VStack(alignment: .leading, spacing: 12) {
                    if o.meals {
                        Text("Repas").font(.system(size: 13, weight: .semibold))
                        Text(String(format: "%.0f g de glucides par jour en moyenne, %d repas saisis.",
                                    ds.carbs.reduce(0) { $0 + $1.carbs } / days, ds.carbs.count))
                            .font(.system(size: 9))
                        Chart {
                            ForEach(mealsByHour.keys.sorted(), id: \.self) { h in
                                BarMark(x: .value("Heure", h), y: .value("g", mealsByHour[h]!.reduce(0) { $0 + $1.carbs } / days))
                            }
                        }
                        .chartXScale(domain: 0 ... 23)
                        .frame(height: 90)
                    }
                    if o.settings {
                        Text("Réglages actuels de Trio").font(.system(size: 13, weight: .semibold))
                        Text("Basal (U/h) : " + ds.profile.basal.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.2f", $0.value))" }.joined(separator: " · "))
                        Text("Ratio (g/U) : " + ds.profile.cr.map { "\(IAFormat.hm($0.minute)) \(String(format: "%.1f", $0.value))" }.joined(separator: " · "))
                        Text("Sensibilité : " + ds.profile.isf.map { "\(IAFormat.hm($0.minute)) \(IAFormat.isf($0.value, ds.profile.isfUnits))" }.joined(separator: " · "))
                    }
                    if o.analysis, let a = IAAnalysisSettings.last {
                        Text("Propositions de l'analyse automatique").font(.system(size: 13, weight: .semibold))
                        Text(a.summary)
                    }
                }
                .font(.system(size: 9))
            ))
        }
        return pages
    }

    struct Week: Identifiable {
        let start: Date
        let stats: IAStats
        let carbs: Double
        let insulin: Double
        var id: Date { start }
    }

    static func weeks(_ ds: IADataset) -> [Week] {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = .current
        var buckets: [Date: [IAGlucose]] = [:]
        for g in ds.glucose {
            if let w = cal.dateInterval(of: .weekOfYear, for: g.date)?.start { buckets[w, default: []].append(g) }
        }
        return buckets.keys.sorted().compactMap { w -> Week? in
            let g = buckets[w]!
            guard g.count > 288 else { return nil } // au moins une journée de mesures
            let e = w.addingTimeInterval(7 * 86400)
            return Week(start: w, stats: IAStats(g, days: 7),
                        carbs: ds.carbs(from: w, to: e).reduce(0) { $0 + $1.carbs } / 7,
                        insulin: ds.boluses(from: w, to: e).reduce(0) { $0 + $1.units } / 7)
        }
    }

    struct WeekBand: Identifiable {
        let id = UUID()
        let start: Date
        let band: String
        let pct: Double
    }

    static func weeklyPages(_ ds: IADataset) -> [AnyView] {
        let ws = weeks(ds)
        guard ws.count >= 2 else { return [] }
        var bands: [WeekBand] = []
        for w in ws {
            let s = w.stats
            bands += [WeekBand(start: w.start, band: "1 <54", pct: s.tbr54), WeekBand(start: w.start, band: "2 54-69", pct: s.tbr70 - s.tbr54),
                      WeekBand(start: w.start, band: "3 70-180", pct: s.tir), WeekBand(start: w.start, band: "4 181-250", pct: s.tar180 - s.tar250),
                      WeekBand(start: w.start, band: "5 >250", pct: s.tar250)]
        }
        let first = ws.first!.stats, last = ws.last!.stats
        let trend = String(format: "Première semaine : TIR %.0f %%, moyenne %.0f. Dernière semaine : TIR %.0f %%, moyenne %.0f (%+.0f points de TIR).",
                           first.tir, first.mean, last.tir, last.mean, last.tir - first.tir)
        var pages: [AnyView] = []
        pages.append(AnyView(
            VStack(alignment: .leading, spacing: 10) {
                Text("Tendances semaine par semaine").font(.system(size: 13, weight: .semibold))
                Text(trend).font(.system(size: 9))
                Text("Temps passé dans chaque zone (%)").font(.system(size: 10, weight: .medium))
                Chart(bands) { b in
                    BarMark(x: .value("Semaine", b.start, unit: .weekOfYear), y: .value("%", b.pct))
                        .foregroundStyle(by: .value("Zone", b.band))
                }
                .chartForegroundStyleScale([
                    "1 <54": Color(red: 0.6, green: 0, blue: 0), "2 54-69": .red, "3 70-180": .green,
                    "4 181-250": .yellow, "5 >250": .orange
                ])
                .chartYScale(domain: 0.0 ... 100.0)
                .frame(height: 210)
                Text("Glycémie moyenne et GMI par semaine").font(.system(size: 10, weight: .medium))
                Chart(ws) { w in
                    LineMark(x: .value("Semaine", w.start, unit: .weekOfYear), y: .value("Moyenne", w.stats.mean))
                        .foregroundStyle(.blue)
                    PointMark(x: .value("Semaine", w.start, unit: .weekOfYear), y: .value("Moyenne", w.stats.mean))
                        .foregroundStyle(.blue)
                }
                .frame(height: 150)
                Text("Variabilité (CV) par semaine, objectif sous 36 %").font(.system(size: 10, weight: .medium))
                Chart {
                    ForEach(ws) { w in
                        BarMark(x: .value("Semaine", w.start, unit: .weekOfYear), y: .value("CV", w.stats.cv))
                            .foregroundStyle(w.stats.cv > 36 ? Color.orange : Color.teal)
                    }
                    RuleMark(y: .value("Objectif", 36)).lineStyle(StrokeStyle(dash: [4])).foregroundStyle(.gray)
                }
                .frame(height: 110)
            }
        ))
        // Tableau, 24 semaines par page
        for chunk in stride(from: 0, to: ws.count, by: 24).map({ Array(ws[$0 ..< min(ws.count, $0 + 24)]) }) {
            pages.append(AnyView(
                VStack(alignment: .leading, spacing: 8) {
                    Text("Détail par semaine").font(.system(size: 13, weight: .semibold))
                    Grid(alignment: .leading, horizontalSpacing: 9, verticalSpacing: 3) {
                        GridRow {
                            Text("Semaine du"); Text("Moy."); Text("GMI"); Text("CV"); Text("<54"); Text("<70")
                            Text("70-180"); Text(">180"); Text(">250"); Text("Gluc./j"); Text("Ins./j")
                        }.bold()
                        ForEach(chunk) { w in
                            GridRow {
                                Text(IAFormat.dayOnly.string(from: w.start))
                                Text(String(format: "%.0f", w.stats.mean))
                                Text(String(format: "%.1f", w.stats.gmi))
                                Text(String(format: "%.0f", w.stats.cv))
                                Text(String(format: "%.1f", w.stats.tbr54))
                                Text(String(format: "%.1f", w.stats.tbr70))
                                Text(String(format: "%.0f", w.stats.tir))
                                Text(String(format: "%.0f", w.stats.tar180))
                                Text(String(format: "%.0f", w.stats.tar250))
                                Text(String(format: "%.0f", w.carbs))
                                Text(w.insulin > 0 ? String(format: "%.1f", w.insulin) : "-")
                            }
                        }
                    }
                    .font(.system(size: 8))
                    Text("Pourcentages de temps. Glucides et insuline : moyenne par jour (bolus et SMB). GMI : estimation de l'HbA1c.")
                        .font(.system(size: 7)).foregroundStyle(.gray)
                }
            ))
        }
        return pages
    }

    private static func kpi(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.system(size: 8)).foregroundStyle(.gray)
            Text(value).font(.system(size: 14, weight: .semibold))
        }
    }
}


struct IAPDFView: UIViewRepresentable {
    let url: URL

    func makeUIView(context _: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.document = PDFDocument(url: url)
        return v
    }

    func updateUIView(_ v: PDFView, context _: Context) {
        if v.document?.documentURL != url { v.document = PDFDocument(url: url) }
    }
}
