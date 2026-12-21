# Trio IA+ (branche photo-glucides)

Module personnel ajouté à Trio 1.1.0 par Aurélien Mathiron, en test dans mon coin. Ce n'est pas une version officielle de Trio et ce n'est pas proposé en PR.

## Le principe

Trio IA+ ne touche ni au traitement du diabète ni à l'insuline.

- L'algorithme de Trio (oref, SMB, basal temporaire) n'est pas modifié.
- L'IA ne commande jamais la pompe, n'envoie aucun bolus et ne change aucun réglage.
- Tout ce que fait l'IA est une suggestion, une aide au choix. C'est toujours l'utilisateur qui décide, valide et injecte.
- La suggestion de dose IA est bornée dans le code autour de la recommandation Trio (±20 % par défaut, 30 % maximum), jamais au-dessus du bolus max, et jamais plus haute que Trio si la glycémie est sous la cible, prévue sous la cible ou en baisse.
- L'analyse des réglages propose des valeurs, elle ne les applique pas.
- Les photos ne sont pas enregistrées. Les clés API sont dans le trousseau iOS.
- L'IA est facultative. Sans IA configurée, le suivi du site, des piles, le bilan et les analyses chiffrées marchent quand même.

## Ce qui est ajouté par rapport à Trio original

### Repas
- Bouton appareil photo à côté des glucides, une ou plusieurs photos, aliments entourés sur la photo, estimation glucides, lipides et protéines, pré-saisie facultative.
- Produits emballés (nombre d'unités, % du paquet ou grammes), photo d'étiquette nutritionnelle, % mangé par aliment.
- Description en texte, sans photo.
- Option pour noter les aliments dans la note du repas Trio.

### Dose
- Suggestion IA sous la recommandation Trio, avec explication, facteurs détectés (usure ou démarrage du site, résistance, sport, maladie probable…) et détail du calcul. Choix Trio, IA ou aucune.

### Menu Trio IA+
Dans les Réglages, entre Configuration de Trio et Assistance et communauté.
- Questions à l'IA spécialisée diabète, réponses courtes (constat, pourquoi, à faire).
- Analyse des réglages basal, ratio, ISF, % du bolus et DIA. Méthode détaillée, traçable et répétable, propositions limitées à 10 %, jamais appliquées automatiquement.
- Mémoire des repas.
- Usure du site de perfusion (voir plus bas).
- Analyse du pompage (glycémie en yoyo) sur 90 jours, causes et leviers temporaires.
- Bilan PDF pour le diabétologue, de 7 jours à 1 an ou dates au choix, tendances par semaine, données Nightscout au-delà de 90 jours.
- Réglages IA (Claude, OpenAI, Gemini, Ollama local, toute API compatible OpenAI), modèle de secours, bouton de test.

### Site de perfusion
- Jauge sous les piles sur l'accueil, 100 % neuf à 0 % usé, avec la durée de vie restante estimée à côté (ou « à changer »).
- Lien automatique avec l'amorce de canule de la pompe (Medtronic), réinitialisation manuelle possible.
- 3 phases, apprises rétroactivement sur les sites des 30 derniers jours.
  - Démarrage. Durée et surplus d'insuline appris, pas compté comme de l'usure.
  - Stable. La jauge baisse déjà avec l'âge, et l'absorption est comparée à la phase stable des sites précédents puis à celle du site en cours.
  - Usure. Début d'usure appris (première période de 12 h où le besoin dépasse de 15 % la phase stable du même site).
- Durée de vie restante. Temps jusqu'au début d'usure habituel, raccourci si le besoin dérive plus vite que d'habitude.
- Score 40 % âge, 40 % absorption, 20 % stabilité, détaillé dans la fiche. Recalcul toutes les 6 h (2 h pendant le démarrage).
- Barre en 3 couleurs avec « tu es ici », alerte facultative une seule fois par site.

### Piles
- Pile de la pompe avec symbole pompe, pile du RileyLink / OrangeLink avec symbole antenne, sur l'accueil.
- Au toucher, courbe, consommation moyenne par jour, date et heure estimées à 10 %, piles précédentes, bouton « pile changée ».
- **Piles rechargeables 1,5 V régulées (Li-ion).** Leur tension reste fixe jusqu'au bout, donc le pourcentage de la pompe est faux (bloqué vers 50 %) et l'alerte de pile faible n'arrive pas.
  - Nouveau type « Rechargeable 1,5 V (Li-ion) » dans le choix Alcaline / Lithium des réglages Medtronic (petit patch du module MinimedKit, dans `IAPlusPatches/`, appliqué par le lanceur). Aussi activable depuis la fiche de la pile.
  - Sur l'accueil, durée d'utilisation depuis la recharge à la place du pourcentage, pile et durée colorées vert, orange ou rouge.
  - Recharges passées retrouvées dans l'historique (90 jours) grâce aux petites remontées de niveau, marquées « détectée », sensibilité réglable. Une date notée à la main l'emporte.
  - Seuils appris sur les charges (vert jusqu'à 70 % de la durée habituelle, rappel dès 80 %, rouge dès 90 %), ou fixes au choix. Couleurs réglables.
  - Fin de charge estimée (date, heure, jours restants) selon la durée habituelle.
  - Rappels toutes les X heures jusqu'au soir, et les jours suivants tant que la recharge n'est pas notée.
  - Alerte de baisse inhabituelle si le niveau passe sous le plateau de la charge en cours.
- Même suivi en jours possible pour l'OrangeLink, dont la recharge est détectée toute seule.

### Écran d'accueil
- Bouton « IA » sur la courbe. Petit chat en bas, courbe toujours visible, zone à entourer au doigt pour demander la cause d'une hausse ou d'une baisse.
- Barre de quota IA en haut des Réglages.

### Sauvegarde
- Case « Données IA » dans l'export des réglages, pour changer de téléphone sans perdre réglages et historiques Trio IA+.

### Batterie du téléphone et fluidité
- Recherches rapides dans l'historique, calques IA de la courbe mis à jour seulement quand le chat est ouvert, grosse analyse différée si la batterie du téléphone est faible.

## Fichiers et mise à jour

Code dans `Trio/Sources/IAPlus/`. Quelques lignes d'accroche dans les écrans existants de Trio (accueil, bolus, réglages, export). Mise à jour avec le lanceur « Mise a jour Trio.command », qui lance le script officiel BuildTrio puis greffe la branche.

---

**EN.** Trio IA+ is a personal add-on to Trio 1.1.0. AI meal photos, advisory AI dose suggestion clamped around Trio's own recommendation, settings analysis (suggestions only), infusion site wear in 3 phases learned from past sites with estimated remaining site life, pump and OrangeLink battery tracking including a « Rechargeable 1.5 V » battery type with days-since-charge display, learned thresholds and end-of-charge forecast, PDF report and chart chat. It does not change Trio's algorithm, never controls the pump and never changes settings. Everything the AI gives is a suggestion to help the user choose; the user always decides and doses. Use at your own risk.
