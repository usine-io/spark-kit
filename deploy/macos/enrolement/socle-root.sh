#!/bin/bash
# deploy/macos/enrolement/socle-root.sh — la passe sudo UNIQUE de l'enrolement d'un Mac Spark.
#
# Lance par l'humain, jamais par un agent : il tape lui-meme
#   sudo ./socle-root.sh --nom <nom-du-mac> [options]
# Sans sudo, le script affiche son plan (etat actuel -> etat vise, bloc par bloc) et sort en code 3 :
# c'est ce que l'agent peut lancer pour preparer la passe. --print affiche les commandes exactes.
#
# Options : --nom <nom>              nom de la machine (ComputerName, LocalHostName, HostName ; a-z0-9-)
#           --utilisateur <compte>   compte qui portera la stack (defaut : celui qui lance sudo)
#           --tailscale-pkg <url>    paquet Tailscale (variante Standalone) a installer ; sans cette option,
#                                    le bloc est saute (Tailscale deja installe, ou installe a la main)
#           --tailscale-team <id>    identifiant d'equipe Apple attendu sur la signature du paquet
#                                    (defaut W5364U7YZB : « Developer ID Installer: Tailscale Inc. », verifie sur le paquet officiel)
#           --furtif                 mode furtif du pare-feu (ne repond pas au ping)
#           --oui                    ne pas demander de confirmation (o/n)
#           --print                  afficher les commandes, ne rien faire
# Blocs, chacun teste son etat avant d'agir (rejouable sans effet) :
#   nom, energie (jamais de veille, redemarrage apres coupure), pare-feu, ssh (mot de passe refuse,
#   root refuse, seul <compte> autorise : SEULEMENT si <compte> a deja une cle dans authorized_keys,
#   et configuration validee par `sshd -t`), mises-a-jour (securite automatique, pas de mise a niveau
#   majeure automatique), outils-ligne-de-commande (Command Line Tools sans fenetre), tailscale.
# Ne fait JAMAIS : partage d'ecran, ouverture de session automatique, FileVault, creation d'utilisateur,
# Homebrew (il ne s'installe pas en root : commande affichee a la fin).
# Codes : 0 tout OK ou SAUTE, 1 au moins un bloc KO, 2 usage, 3 plan seul (lance sans sudo).
set -u
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/libexec"

nom="" utilisateur="${SUDO_USER:-}" ts_pkg="" ts_team=W5364U7YZB furtif=0 oui=0 print=0
while [ $# -gt 0 ]; do
  case "$1" in
    --nom) nom="${2:-}"; shift 2 ;;
    --utilisateur) utilisateur="${2:-}"; shift 2 ;;
    --tailscale-pkg) ts_pkg="${2:-}"; shift 2 ;;
    --tailscale-team) ts_team="${2:-}"; shift 2 ;;
    --furtif) furtif=1; shift ;;
    --oui) oui=1; shift ;;
    --print) print=1; shift ;;
    -h|--help) sed -n '2,/^[^#]/{/^#/p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'ERREUR: option inconnue : %s (--help)\n' "$1" >&2; exit 2 ;;
  esac
done
[ "$(uname -s)" = Darwin ] || { printf 'ERREUR: ce script ne tourne que sur macOS\n' >&2; exit 2; }
[ -n "$nom" ] || { printf 'ERREUR: --nom requis\n' >&2; exit 2; }
case "$nom" in *[!a-z0-9-]*|-*) printf 'ERREUR: --nom en a-z0-9- seulement\n' >&2; exit 2 ;; esac
[ -n "$utilisateur" ] || utilisateur="$(stat -f %Su /dev/console 2>/dev/null)"
home_u="$(dscl . -read "/Users/$utilisateur" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -n "$home_u" ] || { printf 'ERREUR: utilisateur introuvable : %s\n' "$utilisateur" >&2; exit 2; }
SSHD_CONF=/etc/ssh/sshd_config.d/100-spark.conf
SU=/Library/Preferences/com.apple.SoftwareUpdate

# ------------------------------------------------------------------ etats (lecture seule)
etat_nom() { [ "$(scutil --get ComputerName 2>/dev/null)" = "$nom" ] && [ "$(scutil --get LocalHostName 2>/dev/null)" = "$nom" ] && [ "$(scutil --get HostName 2>/dev/null)" = "$nom" ]; }
pm() { pmset -g 2>/dev/null | awk -v k="$1" '$1==k{print $2}'; }
etat_energie() { [ "$(pm sleep)" = 0 ] && [ "$(pm disksleep)" = 0 ] && [ "$(pm autorestart)" = 1 ]; }
etat_parefeu() { /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -q -E 'enabled|State = [12]'; }
cles_ok() { [ -s "$home_u/.ssh/authorized_keys" ] && grep -q -E '^(ssh-|ecdsa-|sk-)' "$home_u/.ssh/authorized_keys" 2>/dev/null; }
contenu_sshd() { printf '# Spark : SSH par cle seulement (socle-root.sh)\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin no\nAllowUsers %s\n' "$utilisateur"; }
etat_ssh() { [ -f "$SSHD_CONF" ] && [ "$(cat "$SSHD_CONF")" = "$(contenu_sshd)" ]; }
lire_su() { defaults read "$SU" "$1" 2>/dev/null; }
etat_maj() { [ "$(lire_su AutomaticCheckEnabled)" = 1 ] && [ "$(lire_su CriticalUpdateInstall)" = 1 ] && [ "$(lire_su ConfigDataInstall)" = 1 ] && [ "$(lire_su AutomaticallyInstallMacOSUpdates)" = 0 ]; }
etat_clt() { xcode-select -p >/dev/null 2>&1; }
etat_tailscale() { [ -d /Applications/Tailscale.app ]; }

# ------------------------------------------------------------------ actions (root)
faire_nom() { scutil --set ComputerName "$nom" && scutil --set LocalHostName "$nom" && scutil --set HostName "$nom"; }
faire_energie() { pmset -a sleep 0 disksleep 0 displaysleep 10 autorestart 1 powernap 0 womp 1; }
faire_parefeu() {
  /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on >/dev/null || return 1
  if [ "$furtif" -eq 1 ]; then /usr/libexec/ApplicationFirewall/socketfilterfw --setstealthmode on >/dev/null; fi
}
faire_ssh() {
  local tmp="$SSHD_CONF.tmp"
  mkdir -p /etc/ssh/sshd_config.d && contenu_sshd > "$tmp" && chmod 644 "$tmp" && mv "$tmp" "$SSHD_CONF" || return 1
  if ! sshd -t 2>/dev/null; then rm -f "$SSHD_CONF"; printf '    sshd -t refuse la configuration : fichier retire\n'; return 1; fi
}
faire_maj() {
  defaults write "$SU" AutomaticCheckEnabled -bool true && defaults write "$SU" AutomaticDownload -bool true \
    && defaults write "$SU" CriticalUpdateInstall -bool true && defaults write "$SU" ConfigDataInstall -bool true \
    && defaults write "$SU" AutomaticallyInstallMacOSUpdates -bool false
}
faire_clt() {
  local flag=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress label rc
  touch "$flag"
  label="$(softwareupdate -l 2>/dev/null | sed -n 's/^\* Label: \(Command Line Tools.*\)$/\1/p' | tail -1)"
  if [ -z "$label" ]; then rm -f "$flag"; printf '    aucun paquet Command Line Tools propose : lancer « xcode-select --install » au clavier du Mac\n'; return 1; fi
  softwareupdate -i "$label" >/dev/null 2>&1; rc=$?
  rm -f "$flag"
  [ "$rc" -eq 0 ] && etat_clt
}
faire_tailscale() {
  local tmp team
  tmp="$(mktemp -d)" || return 1
  curl -fsSL -m 300 -o "$tmp/ts.pkg" "$ts_pkg" || { rm -rf "$tmp"; printf '    telechargement impossible\n'; return 1; }
  team="$(pkgutil --check-signature "$tmp/ts.pkg" 2>/dev/null | sed -n 's/.*(\([A-Z0-9]\{10\}\)).*/\1/p' | head -1)"
  if [ "$team" != "$ts_team" ]; then rm -rf "$tmp"; printf '    signature inattendue (equipe %s, attendu %s) : rien installe\n' "${team:-aucune}" "$ts_team"; return 1; fi
  installer -pkg "$tmp/ts.pkg" -target / >/dev/null; local rc=$?
  rm -rf "$tmp"
  [ "$rc" -eq 0 ] && etat_tailscale
}

# ------------------------------------------------------------------ plan
# bloc : id | libelle | etat | action | commande affichee | condition (vide = toujours)
BLOCS="nom energie parefeu ssh maj clt tailscale"
libelle() { case "$1" in
  nom) echo "nom de la machine : $nom" ;;
  energie) echo "jamais de veille, redemarrage apres coupure" ;;
  parefeu) echo "pare-feu applicatif$([ "$furtif" -eq 1 ] && echo ', mode furtif')" ;;
  ssh) echo "SSH par cle seulement, root refuse, seul $utilisateur" ;;
  maj) echo "mises a jour de securite automatiques, pas de mise a niveau majeure" ;;
  clt) echo "Command Line Tools (sans fenetre)" ;;
  tailscale) echo "Tailscale (paquet signe)" ;;
esac; }
commande() { case "$1" in
  nom) echo "scutil --set ComputerName|LocalHostName|HostName $nom" ;;
  energie) echo "pmset -a sleep 0 disksleep 0 displaysleep 10 autorestart 1 powernap 0 womp 1" ;;
  parefeu) echo "/usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on$([ "$furtif" -eq 1 ] && echo ' ; --setstealthmode on')" ;;
  ssh) echo "ecrire $SSHD_CONF (PasswordAuthentication no, KbdInteractiveAuthentication no, PermitRootLogin no, AllowUsers $utilisateur) ; sshd -t" ;;
  maj) echo "defaults write $SU AutomaticCheckEnabled/AutomaticDownload/CriticalUpdateInstall/ConfigDataInstall true, AutomaticallyInstallMacOSUpdates false" ;;
  clt) echo "softwareupdate -l (libelle Command Line Tools) ; softwareupdate -i <libelle>" ;;
  tailscale) echo "curl $ts_pkg ; pkgutil --check-signature (equipe $ts_team) ; installer -pkg ... -target /" ;;
esac; }
# statut d'un bloc avant action : FAIT, A_FAIRE ou SAUTE:<raison>
statut() { case "$1" in
  ssh) if etat_ssh; then echo FAIT; elif ! cles_ok; then echo "SAUTE:aucune cle dans $home_u/.ssh/authorized_keys (ssh-copy-id d'abord, sinon enfermement)"; else echo A_FAIRE; fi ;;
  tailscale) if etat_tailscale; then echo FAIT; elif [ -z "$ts_pkg" ]; then echo "SAUTE:pas de --tailscale-pkg"; else echo A_FAIRE; fi ;;
  *) if "etat_$1"; then echo FAIT; else echo A_FAIRE; fi ;;
esac; }

printf '== socle-root : Mac %s, compte %s\n' "$(scutil --get LocalHostName 2>/dev/null)" "$utilisateur"
afaire=0
for b in $BLOCS; do
  s="$(statut "$b")"
  case "$s" in
    FAIT) printf '  %-9s %-11s %s\n' "deja fait" "$b" "$(libelle "$b")" ;;
    A_FAIRE) afaire=$((afaire + 1)); printf '  %-9s %-11s %s\n' "a faire" "$b" "$(libelle "$b")"
             [ "$print" -eq 1 ] && printf '            -> %s\n' "$(commande "$b")" ;;
    SAUTE:*) printf '  %-9s %-11s %s\n' "saute" "$b" "${s#SAUTE:}" ;;
  esac
done
[ "$print" -eq 1 ] && exit 0
if [ "$(id -u)" -ne 0 ]; then
  printf '\nPlan seul (lance sans sudo). Pour appliquer, au clavier ou en SSH interactif :\n  sudo %s --nom %s%s\n' "$0" "$nom" "$([ -n "$ts_pkg" ] && printf ' --tailscale-pkg %s' "$ts_pkg")"
  exit 3
fi
if [ "$afaire" -eq 0 ]; then printf '\nRien a faire.\n'; exit 0; fi
if [ "$oui" -eq 0 ]; then
  printf '\nAppliquer ces %d bloc(s) ? [o/N] ' "$afaire"
  read -r rep </dev/tty || rep=""
  case "$rep" in o|O|oui) ;; *) printf 'Abandon : rien n a ete modifie.\n'; exit 0 ;; esac
fi

# ------------------------------------------------------------------ application
nko=0
printf '\n'
for b in $BLOCS; do
  s="$(statut "$b")"
  case "$s" in
    FAIT) printf '  OK      %-11s deja fait\n' "$b" ;;
    SAUTE:*) printf '  SAUTE   %-11s %s\n' "$b" "${s#SAUTE:}" ;;
    A_FAIRE)
      if "faire_$b" && "etat_$b"; then printf '  OK      %-11s %s\n' "$b" "$(libelle "$b")"
      else nko=$((nko + 1)); printf '  KO      %-11s %s\n' "$b" "$(libelle "$b")"; fi ;;
  esac
done
printf '\n'
if etat_ssh; then
  printf 'SSH durci : AVANT de fermer cette session, ouvrir une SECONDE connexion par cle (ssh %s@<mac> true).\n' "$utilisateur"
  printf 'En cas d echec : rm %s depuis cette session, puis recommencer.\n' "$SSHD_CONF"
fi
printf 'Ensuite, dans la session de %s (pas en root) : Homebrew (sudo -v puis installeur NONINTERACTIVE), voir la methode.\n' "$utilisateur"
[ "$nko" -eq 0 ]
