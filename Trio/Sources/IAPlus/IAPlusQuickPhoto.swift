import AppIntents
import Foundation
import Swinject

// Trio IA+ : raccourci « Repas photo IA » (écran verrouillé, bouton Action, Centre de contrôle, Siri).
// Ouvre Trio sur l'écran des glucides avec l'appareil photo ; l'analyse IA se lance après la photo.
// Rien n'est injecté : tu valides les glucides puis le bolus comme d'habitude.

enum IAQuickPhoto {
    static var pending = false

    /// Vrai une seule fois après le raccourci
    static func consume() -> Bool {
        defer { pending = false }
        return pending
    }
}

extension Notification.Name {
    static let iaQuickPhoto = Notification.Name("iaplus.quickPhoto")
}

@available(iOS 16.0, *) struct PhotoMealIntent: AppIntent {
    static var title: LocalizedStringResource = "Repas photo IA"
    static var description = IntentDescription("Ouvre Trio sur l'appareil photo du repas par IA, puis l'écran des glucides et du bolus.")
    static var openAppWhenRun: Bool = true

    @MainActor func perform() async throws -> some IntentResult {
        IAQuickPhoto.pending = true
        Foundation.NotificationCenter.default.post(name: .iaQuickPhoto, object: nil)
        if let router = TrioApp.resolver.resolve(Router.self) {
            router.mainModalScreen.send(.treatmentView)
        }
        return .result()
    }
}
