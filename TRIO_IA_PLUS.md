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
- Option pour noter les aliments dans la note du repas Trio. Quantités en fractions (1/4, 1/3, 1/2, 2/3, 3/4).
- Portion modifiable après coup depuis l'historique de Trio (éditeur du repas) : glucides, lipides, protéines et note recalculés.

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
- Jauge sous les piles sur l'accueil : efficacité du site par rapport à la normale, avec la durée de vie restante à côté (ou « à changer »).
- **Efficacité = besoin d'insuline normal ÷ besoin actuel** sur 12 h glissantes. Le besoin compte toute l'insuline qui a agi (basal, temporaires, SMB, bolus, moins la variation d'IOB), moins celle des repas (glucides ÷ ratio), plus celle qui aurait manqué pour revenir à la glycémie de départ (écart ÷ sensibilité), rapporté au basal programmé.
- **Normale** = besoin médian de tes sites précédents en début de phase stable, calculé rétroactivement sur 30 jours.
- Démarrage non compté comme de l'usure. Il se termine quand l'efficacité sur 4 h revient à 90 % de la normale (réglable) deux heures de suite, au plus tard après 2 fois le démarrage appris (12 h minimum).
- **Site mauvais dès la pose** : pendant le démarrage, l'efficacité est comparée heure par heure à un démarrage habituel (appris sur les sites précédents). Sous 75 % (réglable) deux heures de suite, « Démarrage anormal », la santé baisse et peut passer à « à changer ». Les sites précédents concernés sont marqués dans la liste.
- Curseur centré sur 100 %, seuil d'usure réglable (80 % par défaut), courbe de l'efficacité du site en cours, tendance en points par jour.
- **Âge** : indicatif seulement, n'entre pas dans la note. Jauge vert / orange autour de la cible (4 j par défaut, ±½ j) / rouge, et « posé depuis X j » sur l'accueil, mis à jour en continu.
- **Yoyo après les repas** : pour chaque repas propre (10 g ou plus avec bolus, pas d'autre repas dans les 4 h), somme des rebonds de 25 mg/dL ou plus dans les 5 h au-delà de la montée et descente normales. Comparé à la normale apprise sur les repas des sites précédents. Beaucoup de yoyo = site probablement usé.

- **Usure ou repas mal déclaré** : en plus de l'efficacité globale, une *efficacité à jeun* est mesurée sur des périodes de 4 h sans glucides, sans bolus manuel et sans montée inexpliquée (souvent la nuit). Les montées sans glucides déclarés (UAM) sont comptées sur 24 h. Diagnostic affiché : *Usure probable* (baisse aussi à jeun), *Déclaration repas* (à jeun normal, la baisse vient des repas oubliés ou sous-estimés, pas d'alerte d'usure), *Indéterminé*. Rétroactif, transmis à l'IA du chat et de la dose.
- **Efficacité des bolus** : pour chaque repas, baisse après le pic rapportée à l'insuline active (IOB × ISF), comparée à l'habitude des sites précédents. Même sous-dosée, l'insuline doit freiner puis faire baisser en proportion. Si c'est normal, le yoyo est peu compté (30 %) ; vers 75–90 %, à 65 % ; en dessous, en entier. Sert aussi à trancher le diagnostic quand l'efficacité à jeun est douteuse.
- **Santé** = la plus basse entre l'efficacité (pondérée selon le diagnostic usure / repas mal déclaré) et le yoyo ; la stabilité glycémique est indicative. **Fin estimée** (jour, heure, reste) affichée en tête de fiche : projection de la note jusqu'à 40 % selon la tendance d'efficacité, sinon durée habituelle des sites précédents. Détail du calcul repliable.
- Liste des sites précédents : efficacité au début, à la fin, plus basse, heure où le seuil a été atteint, pour comparer.
- Lien automatique avec l'amorce de canule de la pompe (Medtronic), réinitialisation manuelle possible, alerte facultative une seule fois par site.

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
- L'OrangeLink suit le type de pile de la pompe : avec « Rechargeable 1,5 V », jours depuis la recharge au lieu du %, mêmes couleurs, détection de recharge, seuils appris et rappels. Badges OrangeLink et site visibles même pendant une perte de signal de la pompe.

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

### Raccourci « Repas photo IA »
Action Raccourcis (et Siri : « Trio photo repas ») qui ouvre Trio sur l'appareil photo du repas par IA ; l'analyse se lance après la photo, puis retour à l'écran des glucides et du bolus. À placer sur l'écran verrouillé (commande « Raccourci »), le bouton Action ou le Centre de contrôle. Rien n'est injecté automatiquement : glucides et bolus restent à valider.

- **Note du site lissée** : calcul toutes les heures, note affichée = moyenne pondérée des calculs des 6 dernières heures (réglable 3 à 24 h, les plus récents pèsent plus), sans jamais remonter sur un même site ; seul un nouveau site remet à 100 %. Les montées sans repas (souvent la nuit) orientent vers l'usure.
- **Note du site (simple)** : performance × facteur d'âge. Performance = moyenne pondérée des montées sans repas (30 %), efficacité à jeun (30 %), efficacité globale (20 %) et yoyo (20 %) ; sans mesure à jeun, son poids passe aux montées sans repas et à l'efficacité. Âge : ×1 jusqu'à la moitié de la cible, ×0,85 à la cible (4 j), ×0,7 à 1,5 fois. Jamais sous 10 %, jamais de remontée, calcul horaire lissé. Usé à 40 % ou moins.
- **Signaux d'usure qui ne dépendent pas des glucides déclarés** : corrections sans repas (baisse obtenue, délai avant que ça baisse, durée de la baisse, comparés aux sites précédents), ratio appliqué par Trio (autosens / ISF dynamique) pris à jeun et entre 80 et 160 mg/dL, jugé sur l'échelle autosens min/max de chacun (1 = normal, max = marche très mal), montées sans repas et efficacité à jeun. Repris directement de Trio : ratio, IOB, profils, réglages autosens, date d'amorçage de canule.


## Calibration des portions estimées (photo et texte)

L'IA a tendance à surestimer (ou sous-estimer) la portion vue. Les glucides, lipides et protéines de chaque aliment estimé à vue sont multipliés par un facteur ; le % mangé n'est pas touché (100 % = toute la portion vue). En mode Auto, ce facteur est la médiane de tes corrections sur les 10 derniers repas IA (portion retenue ÷ portion estimée), y compris celles faites ensuite dans l'historique ; il faut au moins 3 repas. En mode Manuel, tu fixes le facteur (×0,30 à ×1,50). Les étiquettes et les poids saisis ne sont jamais modifiés. Réglage dans Réglages IA, Calibration des portions.

## Détection des changements de pile

Pompe : le changement de pile est lu dans l'historique de la pompe Medtronic (événement « pile retirée / remise », petit patch MinimedKit appliqué par le lanceur). Il compte comme une date notée à la main.
OrangeLink : une coupure de connexion courte (10 s à 30 min) suivie d'un niveau de pile haut (seuil plein moins 10 points) compte comme une recharge. La détection par la remontée du niveau reste en secours.
