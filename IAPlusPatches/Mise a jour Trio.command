#!/bin/bash
# Trio + Trio IA+ (branche photo-glucides)
# 1. Nouvelle version : script officiel Loop and Learn, puis greffe de Trio IA+
# 2. Greffe de Trio IA+ sur un dossier Trio original déjà téléchargé
# Double-clique sur ce fichier pour le lancer.

BUILD="$HOME/Downloads/BuildTrio"
PATCH="$BUILD/trio-photo-glucides.patch"
FORK="https://github.com/aurelien76/Trio"
GIT_ID=(-c user.name="Aurelien Mathiron" -c user.email="aurelien@local")

front() { osascript -e 'tell application "Terminal" to activate' >/dev/null 2>&1; printf '\a'; }

# Greffe de Trio IA+ sur le dossier Trio donné en argument
graft() {
    local DIR="$1"
    echo
    echo "Fermeture d'Xcode pendant la greffe…"
    osascript -e 'tell application "Xcode" to quit' >/dev/null 2>&1
    sleep 3
    cd "$DIR" || return 1
    git checkout -q -b photo-glucides 2>/dev/null || git checkout -q photo-glucides
    BASE=$(git rev-parse HEAD)
    OK=0

    echo "Récupération de la dernière version de Trio IA+ sur ton GitHub…"
    if git fetch -q "$FORK" photo-glucides 2>/dev/null; then
        COMMITS=$(git log --reverse --format=%H --author="Aurelien Mathiron" FETCH_HEAD)
        OK=1
        for C in $COMMITS; do
            if ! git "${GIT_ID[@]}" cherry-pick "$C" >/dev/null 2>&1; then
                # le projet Xcode synchronise le dossier tout seul : on garde celui de Trio
                git checkout --ours Trio.xcodeproj/project.pbxproj >/dev/null 2>&1
                git add Trio.xcodeproj/project.pbxproj >/dev/null 2>&1
                if [ -n "$(git diff --name-only --diff-filter=U)" ] || \
                   ! GIT_EDITOR=true git "${GIT_ID[@]}" cherry-pick --continue >/dev/null 2>&1; then
                    OK=0; break
                fi
            fi
        done
        if [ -n "$COMMITS" ] && [ "$OK" = "1" ]; then
            echo "✅ Trio IA+ ajouté depuis GitHub."
        else
            OK=0
            git cherry-pick --abort >/dev/null 2>&1
            git reset -q --hard "$BASE"
            echo "⚠️  La version GitHub ne s'applique pas directement, essai avec la sauvegarde locale…"
        fi
    else
        echo "⚠️  GitHub injoignable, essai avec la sauvegarde locale…"
    fi

    if [ "$OK" = "0" ] && [ -f "$PATCH" ]; then
        if git "${GIT_ID[@]}" am -q -3 "$PATCH"; then
            OK=1
            echo "✅ Trio IA+ ajouté depuis $PATCH."
        else
            git am --abort >/dev/null 2>&1
            git reset -q --hard "$BASE"
        fi
    fi

    if [ "$OK" = "1" ]; then
        git format-patch -q --stdout "$BASE"..HEAD > "$PATCH"
        echo "Sauvegarde locale mise à jour : $PATCH"
        # Type de pile « Rechargeable 1,5 V » dans les réglages Medtronic (petit patch du module MinimedKit)
        if [ -f IAPlusPatches/MinimedKit-pile-rechargeable.patch ] && [ -d MinimedKit ]; then
            if git -C MinimedKit apply --reverse --check ../IAPlusPatches/MinimedKit-pile-rechargeable.patch 2>/dev/null; then
                echo "✅ Type de pile « Rechargeable 1,5 V » déjà présent."
            elif git -C MinimedKit apply --check ../IAPlusPatches/MinimedKit-pile-rechargeable.patch 2>/dev/null; then
                git -C MinimedKit apply ../IAPlusPatches/MinimedKit-pile-rechargeable.patch && echo "✅ Type de pile « Rechargeable 1,5 V » ajouté aux réglages de la pompe."
            else
                echo "⚠️  Patch pile rechargeable non appliqué (MinimedKit a changé) : le suivi en jours reste disponible dans la fiche de la pile."
            fi
        fi
        # Changement de pile lu dans l'historique de la pompe (détection fiable des recharges)
        if [ -f IAPlusPatches/MinimedKit-pile-evenement.patch ] && [ -d MinimedKit ]; then
            if git -C MinimedKit apply --reverse --check ../IAPlusPatches/MinimedKit-pile-evenement.patch 2>/dev/null; then
                echo "✅ Lecture des changements de pile déjà présente."
            elif git -C MinimedKit apply --check ../IAPlusPatches/MinimedKit-pile-evenement.patch 2>/dev/null; then
                git -C MinimedKit apply ../IAPlusPatches/MinimedKit-pile-evenement.patch && echo "✅ Changements de pile lus dans l'historique de la pompe."
            else
                echo "⚠️  Patch changement de pile non appliqué (MinimedKit a changé) : détection par le niveau seulement."
            fi
        fi
    else
        echo
        echo "❌ Trio IA+ n'a pas pu être ajouté : cette version de Trio a modifié les mêmes lignes."
        echo "   Trio reste en version officielle, sans Trio IA+."
        echo "   Envoie ce message à Claude pour adapter la greffe."
    fi
    echo
    echo "Ouverture d'Xcode…"
    open "$DIR/Trio.xcworkspace"
}

clear
echo "=============================================="
echo "   Trio  +  Trio IA+"
echo "=============================================="
echo
echo "Trio IA+ : photo des repas, dose IA (suggestion seulement), analyse des réglages,"
echo "bilan PDF, questions IA, usure du site en 3 phases avec durée restante,"
echo "piles pompe et OrangeLink (dont piles rechargeables 1,5 V suivies en jours)."
echo
echo "  1  Nouvelle version de Trio (script officiel Loop and Learn) puis Trio IA+"
echo "  2  Ajouter Trio IA+ sur un dossier Trio original déjà téléchargé"
echo
front
read -p "Ton choix (1/2, Entrée = 1) : " MODE
MODE=${MODE:-1}

if [ "$MODE" = "2" ]; then
    # Dossiers Trio originaux (sans la branche photo-glucides), le plus récent d'abord
    LIST=()
    while IFS= read -r d; do
        [ -d "$d/.git" ] || continue
        if ! git -C "$d" rev-parse -q --verify photo-glucides >/dev/null 2>&1; then LIST+=("$d"); fi
    done < <(ls -dt "$BUILD"/Trio_*/Trio 2>/dev/null)
    if [ ${#LIST[@]} -eq 0 ]; then
        echo
        echo "Aucun dossier Trio original trouvé dans $BUILD (ils ont tous déjà Trio IA+)."
        echo "Choisis 1 pour télécharger une version neuve."
        read -p "Appuie sur Entrée pour fermer… " _
        exit 1
    fi
    echo
    for i in "${!LIST[@]}"; do
        echo "  $((i + 1))  ${LIST[$i]#$BUILD/}  ($(git -C "${LIST[$i]}" log -1 --format=%cd --date=short))"
    done
    front
    read -p "Dossier à utiliser (Entrée = 1, le plus récent) : " N
    N=${N:-1}
    NEW="${LIST[$((N - 1))]}"
    [ -n "$NEW" ] || { echo "Choix invalide."; read -p "Entrée pour fermer… " _; exit 1; }
    echo "Dossier choisi : $NEW"
    graft "$NEW"
else
    echo
    echo "Étape 1 : script officiel Loop and Learn."
    echo "Réponds à ses questions comme d'habitude (branche main, signature automatique…)."
    echo "À la fin il ouvre Xcode tout seul, c'est normal, ne compile pas encore."
    echo
    read -p "Appuie sur Entrée pour commencer… " _

    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/loopandlearn/lnl-scripts/main/TrioBuildSelectScript.sh)"

    NEW=$(ls -dt "$BUILD"/Trio_*/Trio 2>/dev/null | grep -v "photo-glucides" | head -1)
    echo
    if [ -z "$NEW" ] || [ ! -d "$NEW/.git" ]; then
        echo "Je ne trouve pas le dossier Trio que le script vient de créer dans $BUILD."
        read -p "Appuie sur Entrée pour fermer… " _
        exit 1
    fi
    echo "Dossier Trio téléchargé : $NEW"
    echo
    echo "Étape 2 : ajouter Trio IA+ ?"
    front
    read -p "Ajouter Trio IA+ ? (O/n, Entrée = oui) " ANSWER
    ANSWER=${ANSWER:-o}
    if [[ "$ANSWER" =~ ^[oOyY] ]]; then
        graft "$NEW"
    else
        echo "Trio reste en version officielle. Xcode est déjà ouvert sur ce dossier."
    fi
fi

echo
echo "=============================================="
echo " Dans Xcode : attends la fin de « Resolving Package Graph »,"
echo " choisis ton iPhone en haut, puis clique sur ▶ (ou ⌘R)."
echo " Tes réglages Trio et IA sont gardés."
echo " Une fois que tout marche, tu peux supprimer les anciens dossiers Trio_main-…"
echo "=============================================="
read -p "Appuie sur Entrée pour fermer cette fenêtre… " _
