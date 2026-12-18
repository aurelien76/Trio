import Charts
import CoreData
import HealthKit
import LoopKitUI
import PhotosUI
import Security
import SwiftUI
import Swinject

extension Treatments {
    struct RootView: BaseView {
        enum FocusedField {
            case carbs
            case fat
            case protein
            case bolus
        }

        @FocusState private var focusedField: FocusedField?

        let resolver: Resolver

        @State var state = StateModel()

        @State private var showPresetSheet = false
        @State private var autofocus: Bool = true
        @State private var calculatorDetent = PresentationDetent.large
        @State private var pushed: Bool = false
        @State private var debounce: DispatchWorkItem?
        @State private var showFatProteinOrderBanner = false
        @State private var showCarbPhotoSheet = false

        /// Check whether the on-screen keyboard is currently up.
        @State private var isKeyboardVisible = false

        /// Que scroll target
        @State private var pendingScrollTarget: FocusedField?

        private enum Config {
            static let dividerHeight: CGFloat = 2
            static let spacing: CGFloat = 3
        }

        @Environment(\.colorScheme) var colorScheme
        @Environment(AppState.self) var appState

        private var formatter: NumberFormatter {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.maximumIntegerDigits = 2
            formatter.maximumFractionDigits = 3
            return formatter
        }

        private var bolusProgressFormatter: NumberFormatter {
            let fractionDigits: Int = switch state.settingsManager.preferences.bolusIncrement {
            case 0.1: 1
            case 0.025: 3
            default: 2
            }

            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.minimum = 0
            formatter.maximumFractionDigits = fractionDigits
            formatter.minimumFractionDigits = fractionDigits
            formatter.allowsFloats = true
            formatter.roundingIncrement = Double(state.settingsManager.preferences.bolusIncrement) as NSNumber
            return formatter
        }

        private var mealFormatter: NumberFormatter {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.maximumIntegerDigits = 3
            formatter.maximumFractionDigits = 0
            return formatter
        }

        /// Handles macro input (carb, fat, protein) in a debounced fashion.
        func handleDebouncedInput() {
            debounce?.cancel()
            debounce = DispatchWorkItem { [self] in
                Task {
                    await state.updateForecasts()
                    state.insulinCalculated = await state.calculateInsulin()
                }
            }
            if let debounce = debounce {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: debounce)
            }
        }

        @ViewBuilder private func proteinAndFat() -> some View {
            HStack {
                HStack {
                    Text("Fat")
                    TextFieldWithToolBar(
                        text: $state.fat,
                        placeholder: "0",
                        keyboardType: .numberPad,
                        numberFormatter: mealFormatter,
                        showArrows: true,
                        previousTextField: { focusedField = previousField(from: .fat) },
                        nextTextField: { focusedField = nextField(from: .fat) },
                        unitsText: String(localized: "g", comment: "Units for carbs")
                    )
                    .focused($focusedField, equals: .fat)
                }

                Divider().foregroundStyle(.primary).fontWeight(.bold).frame(width: 10)

                HStack {
                    Text("Protein")
                    TextFieldWithToolBar(
                        text: $state.protein,
                        placeholder: "0",
                        keyboardType: .numberPad,
                        numberFormatter: mealFormatter,
                        showArrows: true,
                        previousTextField: { focusedField = previousField(from: .protein) },
                        nextTextField: { focusedField = nextField(from: .protein) },
                        unitsText: String(localized: "g", comment: "Units for carbs")
                    )
                    .focused($focusedField, equals: .protein)
                }
            }
        }

        private var reminderMinutesBinding: Binding<Int> {
            Binding(
                get: { min(max(Int(state.mealTimeReminderMinutes), 0), 60) },
                set: { state.mealTimeReminderMinutes = Decimal($0) }
            )
        }

        /// Checking the box arms the reminder at the first preset; unchecking it is the "off"
        /// state (minutes = 0), which all the downstream scheduling logic keys off.
        private var remindMeToEatBinding: Binding<Bool> {
            Binding(
                get: { state.mealTimeReminderMinutes > 0 },
                set: { isOn in
                    if isOn, state.mealTimeReminderMinutes <= 0 {
                        state.mealTimeReminderMinutes = state.mealTimeReminderPresets.first ?? 15
                    } else if !isOn {
                        state.mealTimeReminderMinutes = 0
                    }
                }
            )
        }

        /// "Remind Me to Eat" row: a checkbox that reveals preset buttons (the values configured
        /// in settings) on the left and a minutes wheel for fine control on the right.
        /// The checkbox starts unchecked every time the calculator opens.
        @ViewBuilder private func mealTimeReminderRow() -> some View {
            HStack {
                Text("Remind Me to Eat")
                Spacer()
                Toggle("", isOn: remindMeToEatBinding).toggleStyle(CheckboxToggleStyle())
            }
            .onChange(of: state.mealTimeReminderMinutes) {
                // Ask for the alarm permission only when the user actually arms a reminder.
                if state.mealTimeReminderMinutes > 0 {
                    Task { await state.mealTimeReminderService.requestAuthorization() }
                }
            }

            if state.mealTimeReminderMinutes > 0 {
                HStack(alignment: .center, spacing: 12) {
                    VStack(spacing: 8) {
                        ForEach(state.mealTimeReminderPresets, id: \.self) { preset in
                            reminderPresetPill(
                                minutes: Int(preset),
                                label: "\(Int(preset)) " +
                                    String(localized: "min", comment: "Units for meal-time reminder lead time")
                            )
                        }
                    }

                    Picker(
                        selection: reminderMinutesBinding,
                        label: Text("Remind Me to Eat")
                    ) {
                        ForEach(1 ... 60, id: \.self) { minute in
                            Text("\(minute) " + String(localized: "min", comment: "Units for meal-time reminder lead time"))
                                .tag(minute)
                        }
                    }
                    .pickerStyle(.wheel)
                    .frame(maxWidth: .infinity)
                    .clipped()
                }
            }
        }

        private func reminderPresetPill(minutes: Int, label: String) -> some View {
            let isSelected = Int(state.mealTimeReminderMinutes) == minutes

            return Button {
                state.mealTimeReminderMinutes = Decimal(minutes)
            } label: {
                Text(label)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 72, minHeight: 36)
                    .background(isSelected ? Color.accentColor : Color(.secondarySystemFill))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                        }
                    }
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.15), value: isSelected)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        }

        @ViewBuilder private func carbsTextField() -> some View {
            HStack {
                Text("Carbs")
                Button {
                    focusedField = nil
                    showCarbPhotoSheet = true
                } label: {
                    Image(systemName: "camera.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Estimer les glucides par photo")
                Spacer()
                TextFieldWithToolBar(
                    text: $state.carbs,
                    placeholder: "0",
                    keyboardType: .numberPad,
                    numberFormatter: mealFormatter,
                    showArrows: true,
                    previousTextField: { focusedField = previousField(from: .carbs) },
                    nextTextField: { focusedField = nextField(from: .carbs) },
                    unitsText: String(localized: "g", comment: "Units for carbs")
                )
                .focused($focusedField, equals: .carbs)
                .onChange(of: state.carbs) {
                    handleDebouncedInput()
                }
            }
        }

        /// Determines the next field to focus on based on the current focused field.
        private func nextField(from current: FocusedField) -> FocusedField? {
            // If fat/protein fields are hidden, skip them in navigation
            let showFPU = state.useFPUconversion

            switch current {
            case .fat:
                return .protein
            case .protein:
                return .bolus
            case .carbs:
                return showFPU ? .fat : .bolus
            case .bolus:
                return .carbs
            }
        }

        /// Determines the previous field to focus on based on the current focused field.
        private func previousField(from current: FocusedField) -> FocusedField? {
            let showFPU = state.useFPUconversion

            switch current {
            case .fat:
                return .carbs
            case .protein:
                return .fat
            case .carbs:
                return .bolus
            case .bolus:
                return showFPU ? .protein : .carbs
            }
        }

        /// Scrolls the currently focused input row so it stays visible above the on-screen keyboard.
        private func scrollFocusedFieldIntoView(_ field: FocusedField?, proxy: ScrollViewProxy) {
            guard let field else {
                // drop any queued target so it can't be acted on later by an unrelated keyboard appearance.
                pendingScrollTarget = nil
                return
            }

            // Fat and Protein share a single row, which is tagged with `.fat`.
            let targetID: FocusedField = (field == .protein) ? .fat : field

            if isKeyboardVisible {
                // The keyboard is already on screen (e.g. the user is tabbing between fields with the
                // arrow buttons) - there's no animation to wait for, so scroll right away.
                withAnimation {
                    proxy.scrollTo(targetID, anchor: .center)
                }
            } else {
                // Queue the target
                pendingScrollTarget = targetID
            }
        }

        /// Performs the scroll queued by `scrollFocusedFieldIntoView`
        private func handleKeyboardWillShow(_ notification: Notification, proxy: ScrollViewProxy) {
            isKeyboardVisible = true

            guard let target = pendingScrollTarget else { return }
            pendingScrollTarget = nil

            // Confirm queued target is still in focus
            let currentTarget: FocusedField? = focusedField.map { $0 == .protein ? .fat : $0 }
            guard currentTarget == target else { return }

            let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            withAnimation(.easeInOut(duration: duration)) {
                proxy.scrollTo(target, anchor: .center)
            }
        }

        /// Own view for Reduced Bolus / Super Bolus toggles, the recommendation readout and the Bolus field
        @ViewBuilder private var bolusSection: some View {
            if state.fattyMeals || state.sweetMeals {
                HStack(spacing: 10) {
                    if state.fattyMeals {
                        Toggle(isOn: $state.useFattyMealCorrectionFactor) {
                            Text("Reduced Bolus")
                        }
                        .toggleStyle(RadioButtonToggleStyle())
                        .font(.footnote)
                        .onChange(of: state.useFattyMealCorrectionFactor) {
                            Task {
                                state.insulinCalculated = await state.calculateInsulin()
                                if state.useFattyMealCorrectionFactor {
                                    state.useSuperBolus = false
                                }
                            }
                        }
                    }
                    if state.sweetMeals {
                        Toggle(isOn: $state.useSuperBolus) {
                            Text("Super Bolus")
                        }
                        .toggleStyle(RadioButtonToggleStyle())
                        .font(.footnote)
                        .onChange(of: state.useSuperBolus) {
                            Task {
                                state.insulinCalculated = await state.calculateInsulin()
                                if state.useSuperBolus {
                                    state.useFattyMealCorrectionFactor = false
                                }
                            }
                        }
                    }
                }
            }

            HStack {
                HStack {
                    Text("Recommendation")
                    Button(action: {
                        state.showInfo.toggle()
                    }, label: {
                        Image(systemName: "info.circle")
                    })
                        .foregroundStyle(.blue)
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityLabel(Text("About the recommendation"))
                }
                Spacer()
                Button {
                    state.amount = state.insulinCalculated
                } label: {
                    HStack {
                        Text(state.insulinCalculated.formatted(.insulin))

                        Text(
                            String(
                                localized:
                                " U",
                                comment: "Unit in number of units delivered (keep the space character!)"
                            )
                        ).foregroundColor(.secondary)
                    }
                }
                .disabled(state.insulinCalculated == 0 || state.amount == state.insulinCalculated)
                .buttonStyle(.bordered).padding(.trailing, -10)
                .accessibilityLabel(Text(
                    "Use recommended bolus, "
                        + state.insulinCalculated.formatted(.insulin)
                        + " " + String(localized: "units", comment: "Insulin units, spoken")
                ))
                .accessibilityHint(Text("Copies the recommended amount into the bolus field"))
            }

            if InsulinAISettings.enabled {
                InsulinAISuggestionRow(state: state, formatter: formatter)
            }

            HStack {
                Text("Bolus")
                Spacer()
                TextFieldWithToolBar(
                    text: $state.amount,
                    placeholder: "0",
                    textColor: colorScheme == .dark ? .white : .blue,
                    maxLength: 5,
                    numberFormatter: formatter,
                    showArrows: true,
                    previousTextField: { focusedField = previousField(from: .bolus) },
                    nextTextField: { focusedField = nextField(from: .bolus) },
                    unitsText: String(localized: "U", comment: "Units for bolus amount")
                ).focused($focusedField, equals: .bolus)
                    .onChange(of: state.amount) {
                        Task {
                            await state.updateForecasts()
                        }
                    }
            }
            .id(FocusedField.bolus)

            if state.mealTimeReminderEnabled {
                mealTimeReminderRow()
            }

            HStack {
                Text("External Insulin")
                Spacer()
                Toggle("", isOn: $state.externalInsulin).toggleStyle(CheckboxToggleStyle())
            }
        }

        var body: some View {
            ZStack(alignment: .center) {
                VStack {
                    ScrollViewReader { proxy in
                        List {
                            Section {
                                ForecastChart(state: state)
                                    .padding(.vertical)
                            }.listRowBackground(Color.chart)

                            Section {
                                carbsTextField()
                                    .id(FocusedField.carbs)

                                if state.useFPUconversion {
                                    proteinAndFat()
                                        .id(FocusedField.fat)

                                    if showFatProteinOrderBanner {
                                        HStack {
                                            Image(systemName: "arrow.left.arrow.right")
                                            Text("The order of Fat and Protein inputs has changed.").font(.callout)
                                            Spacer()
                                            Button {
                                                PropertyPersistentFlags.shared.hasSeenFatProteinOrderChange = true
                                                withAnimation { showFatProteinOrderBanner = false }
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(Text("Dismiss"))
                                        }
                                        .listRowBackground(Color.orange.opacity(0.75))
                                        .transition(.opacity)
                                    }
                                }

                                // Time
                                HStack {
                                    // Semi-hacky workaround to make sure the List renders the horizontal divider properly between the `Time` and `Note` rows within the Section
                                    HStack {
                                        Text("")
                                        Image(systemName: "clock").padding(.leading, -7)
                                    }

                                    Spacer()
                                    if !pushed {
                                        Button {
                                            pushed = true
                                        } label: { Text("Now") }.buttonStyle(.borderless).foregroundColor(.secondary)
                                            .padding(.trailing, 5)
                                    } else {
                                        Button { state.date = state.date.addingTimeInterval(-15.minutes.timeInterval) }
                                        label: { Image(systemName: "minus.circle") }.tint(.blue).buttonStyle(.borderless)
                                            .accessibilityLabel(Text("15 minutes earlier"))

                                        DatePicker(
                                            "Time",
                                            selection: $state.date,
                                            displayedComponents: [.hourAndMinute]
                                        ).controlSize(.mini)
                                            .labelsHidden()
                                            .onChange(of: state.date) { _, _ in
                                                // Trigger simulation when date changes to update forecasts for backdated carbs
                                                Task {
                                                    // `updateForecasts()` does update the `simulatedDetermination` of type `Determination?` var on the main thread, so I can use this to pass its cob value into the bolus calc manager
                                                    await state.updateForecasts()
                                                    state.insulinCalculated = await state.calculateInsulin()
                                                }
                                            }
                                        Button {
                                            state.date = state.date.addingTimeInterval(15.minutes.timeInterval)
                                        }
                                        label: { Image(systemName: "plus.circle") }.tint(.blue).buttonStyle(.borderless)
                                            .accessibilityLabel(Text("15 minutes later"))
                                    }
                                }

                                // Notes
                                HStack {
                                    Image(systemName: "square.and.pencil")
                                    TextFieldWithToolBarString(
                                        text: $state.note,
                                        placeholder: String(localized: "Note..."),
                                        maxLength: 25
                                    )
                                }
                            }.listRowBackground(Color.chart)

                            Section {
                                bolusSection
                            }.listRowBackground(Color.chart)

                            treatmentButton
                        }
                        .listSectionSpacing(sectionSpacing)
                        // iOS's default on iPhone; iPhone Duo defaults to 0, which put the first row under the sheet's bar
                        .contentMargins(.top, 35, for: .scrollContent)
                        .onChange(of: focusedField) { _, newValue in
                            scrollFocusedFieldIntoView(newValue, proxy: proxy)
                        }
                        .onReceive(
                            Foundation.NotificationCenter.default
                                .publisher(for: UIResponder.keyboardWillShowNotification)
                        ) { notification in
                            handleKeyboardWillShow(notification, proxy: proxy)
                        }
                        .onReceive(
                            Foundation.NotificationCenter.default
                                .publisher(for: UIResponder.keyboardWillHideNotification)
                        ) { _ in
                            isKeyboardVisible = false
                            // Belt-and-suspenders alongside the staleness check in handleKeyboardWillShow:
                            // if the keyboard went away before a queued target was ever consumed, drop it.
                            pendingScrollTarget = nil
                        }
                    }
                }
                .blur(radius: state.isAwaitingDeterminationResult ? 5 : 0)

                if state.isAwaitingDeterminationResult {
                    CustomProgressView(text: progressText.displayName)
                }
            }
            .padding(.top)
            .ignoresSafeArea(edges: .top)
            .scrollContentBackground(.hidden).background(appState.trioBackgroundColor(for: colorScheme))
            .blur(radius: state.showInfo ? 3 : 0)
            .navigationTitle("Treatments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(content: {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        state.hideModal()
                    } label: {
                        Text("Close")
                    }
                }
                if state.displayPresets {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: {
                            showPresetSheet = true
                        }, label: {
                            HStack {
                                Text("Presets")
                                Image(systemName: "plus")
                            }
                        })
                    }
                }
            })
            .onAppear {
                configureView {
                    state.isActive = true
                    Task { @MainActor in
                        state.insulinCalculated = await state.calculateInsulin()
                    }

                    if PropertyPersistentFlags.shared.hasSeenFatProteinOrderChange != true {
                        showFatProteinOrderBanner = true
                    }
                }
            }
            .onDisappear {
                state.isActive = false
                state.addButtonPressed = false

                // Cancel all Combine subscriptions and unregister State from broadcaster
                state.cleanupTreatmentState()
            }
            .sheet(isPresented: $showCarbPhotoSheet) {
                CarbPhotoEstimatorView(onUse: { carbs, fat, protein in
                    state.carbs = carbs
                    if state.useFPUconversion {
                        state.fat = fat
                        state.protein = protein
                    }
                }, withFatProtein: state.useFPUconversion)
            }
            .sheet(isPresented: $state.showInfo) {
                PopupView(state: state)
            }
            .sheet(isPresented: $showPresetSheet, onDismiss: {
                showPresetSheet = false
            }) {
                MealPresetView(state: state)
            }
            .alert("Error while processing Treatment", isPresented: $state.showDeterminationFailureAlert) {
                Button("OK", role: .cancel) {
                    state.hideModal()
                }
            } message: {
                Text("\(state.determinationFailureMessage)")
            }
        }

        var progressText: ProgressText {
            switch (state.amount > 0, state.carbs > 0) {
            case (true, true):
                return .updatingIOBandCOB
            case (false, true):
                return .updatingCOB
            case (true, false):
                return .updatingIOB
            default:
                return .updatingTreatments
            }
        }

        @State private var showConfirmDialogForBolusing = false

        private var bolusWarning: (shouldConfirm: Bool, warningMessage: String, color: Color) {
            let isGlucoseVeryLow = state.currentBG < 54
            let isForecastVeryLow = state.minPredBG < 54

            // Only warn when enacting a bolus via pump
            guard !state.externalInsulin, state.amount > 0 else {
                return (false, "", .primary)
            }

            let warningMessage = isGlucoseVeryLow ? String(localized: "Glucose is very low.") :
                isForecastVeryLow ? String(localized: "Glucose forecast is very low.") :
                ""

            let warningColor: Color = isGlucoseVeryLow ? .red : colorScheme == .dark ? .orange : .accentColor

            let shouldConfirm = state.confirmBolus && (isGlucoseVeryLow || isForecastVeryLow)

            return (shouldConfirm, warningMessage, warningColor)
        }

        var treatmentButton: some View {
            let shouldDisplayBolusProgress = bolusInProgressForEntry

            var treatmentButtonBackground = Color(.systemBlue)
            if limitExceeded {
                treatmentButtonBackground = Color(.systemRed)
            } else if disableTaskButton {
                treatmentButtonBackground = Color(.systemGray)
            }

            return Section {
                if shouldDisplayBolusProgress {
                    bolusInProgressView
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                } else {
                    Button {
                        if bolusWarning.shouldConfirm {
                            showConfirmDialogForBolusing = true
                        } else {
                            state.invokeTreatmentsTask()
                        }
                    } label: {
                        HStack {
                            taskButtonLabel
                        }
                        .font(.headline)
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .frame(height: 35)
                    }
                    .disabled(disableTaskButton)
                    .listRowBackground(treatmentButtonBackground)
                    .shadow(radius: 3)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .glassActionSheet(
                        Text(bolusWarning.warningMessage + " Bolus \(state.amount.formatted(.insulin)) U?"),
                        isPresented: $showConfirmDialogForBolusing,
                        actions: [
                            GlassSheetAction(
                                verbatim: bolusWarning.warningMessage
                                    .isEmpty ? String(localized: "Enact Bolus") :
                                    String(localized: "Ignore Warning and Enact Bolus"),
                                role: bolusWarning.warningMessage.isEmpty ? nil : .destructive
                            ) {
                                state.invokeTreatmentsTask()
                            }
                        ]
                    )
                }
            } header: {
                if !bolusWarning.warningMessage.isEmpty {
                    Text(bolusWarning.warningMessage)
                        .textCase(nil)
                        .font(.subheadline)
                        .foregroundColor(bolusWarning.color)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, -22)
                }
            }
        }

        /// Card-style in-progress visualizer matching Home's `bolusView` look:
        /// insulin-tinted background, cross.vial.fill icon, "Bolusing" + "X of Y U" text,
        /// xmark.app cancel, gradient progress bar overlaid at the bottom.
        @ViewBuilder private var bolusInProgressView: some View {
            let progress = state.bolusProgress ?? 0
            let bolusTotal = state.lastPumpBolus?.bolus?.amount as Decimal?
            let bolusFraction = (bolusTotal ?? 0) * progress
            let bolusString: String = {
                guard let bolusTotal = bolusTotal else { return String(localized: "Bolus In Progress...") }
                return (bolusProgressFormatter.string(from: bolusFraction as NSNumber) ?? "0")
                    + String(localized: " of ", comment: "Bolus string partial message: 'x U of y U' in home view")
                    + bolusTotal.formatted(.insulin)
                    + String(localized: " U", comment: "Insulin unit")
            }()
            let bolusLabel = state.bolusStatus == .inProgress ? String(localized: "Bolusing") : String(localized: "Initiating…")

            ZStack {
                // background card
                RoundedRectangle(cornerRadius: 15)
                    .fill(
                        colorScheme == .dark
                            ? Color(red: 0.03921568627, green: 0.133333333, blue: 0.2156862745)
                            : Color.insulin.opacity(0.2)
                    )
                    .frame(height: 56)
                    .shadow(
                        color: colorScheme == .dark
                            ? Color(red: 0.02745098039, green: 0.1098039216, blue: 0.1411764706)
                            : Color.black.opacity(0.33),
                        radius: 3
                    )

                // bolus content
                HStack {
                    Image(systemName: "cross.vial.fill")
                        .font(.system(size: 25))

                    Spacer()

                    VStack {
                        Text(bolusLabel)
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(bolusString)
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 5)

                    Spacer()

                    if state.bolusStatus == .inProgress {
                        Button { state.cancelBolus() } label: {
                            Image(systemName: "xmark.app")
                                .font(.system(size: 25))
                        }.tint(Color.tabBar)
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Cancel bolus")
                    } else if state.bolusStatus == .initiating {
                        ProgressView()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.trailing, 8)
            }
            .padding(.horizontal, 10)
            .overlay(alignment: .bottom) {
                BolusProgressBar(progress: progress)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 15))
        }

        private var taskButtonLabel: some View {
            if pumpBolusLimitExceeded {
                return Text("Max Bolus of \(state.maxBolus.formatted(.insulin)) U Exceeded")
            } else if externalBolusLimitExceeded {
                return Text("Max External Bolus of \(state.maxExternal.formatted(.insulin)) U Exceeded")
            } else if carbLimitExceeded {
                return Text("Max Carbs of \(state.maxCarbs.description) g Exceeded")
            } else if fatLimitExceeded {
                return Text("Max Fat of \(state.maxFat.description) g Exceeded")
            } else if proteinLimitExceeded {
                return Text("Max Protein of \(state.maxProtein.description) g Exceeded")
            }

            let hasInsulin = state.amount > 0
            let hasCarbs = state.carbs > 0
            let hasFatOrProtein = state.fat > 0 || state.protein > 0
            let bolusString = state.externalInsulin ? String(localized: "External Insulin") : String(localized: "Enact Bolus")

            // Note: when a pump bolus is in progress, the row is rendered by `bolusInProgressView`
            // (Home-style card), so this label's in-progress branch is intentionally absent.

            switch (hasInsulin, hasCarbs, hasFatOrProtein) {
            case (true, true, true):
                return Text("Log Meal and \(bolusString)")
            case (true, true, false):
                return Text("Log Carbs and \(bolusString)")
            case (true, false, true):
                return Text("Log FPU and \(bolusString)")
            case (true, false, false):
                return Text(state.externalInsulin ? String(localized: "Log External Insulin") : String(localized: "Enact Bolus"))
            case (false, true, true):
                return Text("Log Meal")
            case (false, true, false):
                return Text("Log Carbs")
            case (false, false, true):
                return Text("Log FPU")
            default:
                return Text(
                    state.mealTimeReminderMinutes > 0
                        ? String(localized: "Start Meal-Time Reminder")
                        : String(localized: "Continue Without Treatment")
                )
            }
        }

        private var pumpBolusLimitExceeded: Bool {
            !state.externalInsulin && state.amount > state.maxBolus
        }

        private var externalBolusLimitExceeded: Bool {
            state.externalInsulin && state.amount > state.maxExternal
        }

        private var carbLimitExceeded: Bool {
            state.carbs > state.maxCarbs
        }

        private var fatLimitExceeded: Bool {
            state.fat > state.maxFat
        }

        private var proteinLimitExceeded: Bool {
            state.protein > state.maxProtein
        }

        private var limitExceeded: Bool {
            pumpBolusLimitExceeded || externalBolusLimitExceeded || carbLimitExceeded || fatLimitExceeded || proteinLimitExceeded
        }

        private var bolusInProgressForEntry: Bool {
            // .initiating covers pumps that take a few seconds before reporting progress
            (state.bolusProgress != nil || state.bolusStatus == .initiating) &&
                state.amount > 0 && !state.externalInsulin
        }

        private var disableTaskButton: Bool {
            bolusInProgressForEntry || state.addButtonPressed || limitExceeded
        }
    }

    struct DividerDouble: View {
        var body: some View {
            VStack(spacing: 2) {
                Rectangle()
                    .frame(height: 1)
                    .foregroundColor(.gray.opacity(0.65))
                Rectangle()
                    .frame(height: 1)
                    .foregroundColor(.gray.opacity(0.65))
            }
            .frame(height: 4)
            .padding(.vertical)
        }
    }

    struct DividerCustom: View {
        var body: some View {
            Rectangle()
                .frame(height: 1)
                .foregroundColor(.gray.opacity(0.65))
                .padding(.vertical)
        }
    }
}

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

        let (data, resp) = try await URLSession.shared.data(for: req)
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
        key = CarbAISettings.key(provider)
        testResult = nil
    }

    private func save() {
        CarbAISettings.provider = provider
        CarbAISettings.setURL(url, provider)
        CarbAISettings.setModel(model, provider)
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
    /// Glucides, lipides, protéines en grammes
    let onUse: (Decimal, Decimal, Decimal) -> Void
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
                            onUse(Decimal(totals.c), Decimal(totals.f), Decimal(totals.p))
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
            if let site = pe.last(where: { siteTypes.contains($0.type ?? "") })?.timestamp {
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
