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

## Ce qui est ajouté par rapport à Trio original

**Repas**
- Bouton appareil photo à côté des glucides, une ou plusieurs photos, aliments entourés sur la photo, estimation glucides, lipides et protéines, pré-saisie facultative.
- Produits emballés (nombre d'unités, % du paquet ou grammes), photo d'étiquette nutritionnelle, % mangé par aliment.
- Description en texte sans photo.
- Option pour noter les aliments dans la note du repas Trio.

**Dose**
- Suggestion IA sous la recommandation Trio, avec explication, facteurs détectés (usure du site, résistance, sport…) et détail du calcul. Choix Trio, IA ou aucune.

**Menu Trio IA+** (Réglages, entre Configuration de Trio et Assistance et communauté)
- Questions à l'IA spécialisée diabète, réponses courtes (constat, pourquoi, à faire).
- Analyse des réglages basal, ratio, ISF, % du bolus et DIA, méthode détaillée, traçable et répétable, propositions limitées à 10 %.
- Mémoire des repas.
- Usure du site en 3 phases (démarrage appris sur les sites précédents, stable, usure), jauge 100 % neuf à 0 % usé, alerte facultative, lien avec l'amorce de canule de la pompe.
- Analyse du pompage (glycémie en yoyo) sur 90 jours, causes et leviers temporaires.
- Bilan PDF pour le diabétologue, de 7 jours à 1 an ou dates au choix, tendances par semaine, données Nightscout au-delà de 90 jours.
- Réglages IA (Claude, OpenAI, Gemini, Ollama local, toute API compatible OpenAI), bouton de test.

**Autres écrans**
- Barre de quota IA en haut des Réglages.
- Jauge du site sous la pile de la pompe, pile du RileyLink / OrangeLink, graphique de la pile au toucher (baisse moyenne, % par jour, date estimée à 10 %), mode pile rechargeable 1,5 V régulée suivie en jours avec couleurs et rappels réglables.
- Bouton « IA » sur la courbe d'accueil, petit chat en bas, zone à entourer au doigt pour demander la cause.
- Case « Données IA » dans l'export des réglages pour changer de téléphone.

## Fichiers

Code dans `Trio/Sources/IAPlus/` (11 fichiers). Quelques lignes d'accroche dans les écrans existants de Trio. Mise à jour avec le lanceur « Mise a jour Trio.command » qui lance le script officiel BuildTrio puis greffe la branche.

---

**EN.** Trio IA+ is a personal add-on. It does not change Trio's algorithm, never controls the pump and never changes settings. Everything the AI gives is a suggestion to help the user choose; the user always decides and doses. Use at your own risk.
