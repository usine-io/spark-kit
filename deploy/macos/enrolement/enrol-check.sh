#!/bin/bash
# deploy/macos/enrolement/enrol-check.sh — ou en est un Mac Spark ? Diagnostic en LECTURE SEULE.
#
# Usage (depuis l'orchestrateur) : enrol-check.sh <cible ssh> [options]   ex. enrol-check.sh spark@mac-acme
#        (sur le Mac lui-meme)    : enrol-check.sh --local [options]
# Options : --profil disponibilite|confidentialite   profil de demarrage attendu (defaut disponibilite)
#           --root <chemin>                          racine du site sur le Mac (defaut ~/spark)
#           --json                                   une ligne JSON par controle au lieu du tableau
# Le script s'envoie lui-meme au Mac par `ssh <cible> bash -s` et s'y execute : rien n'est installe ni
# modifie, aucun sudo, aucun secret lu ni affiche (les fichiers sensibles sont controles par leur
# presence seulement). Compatible avec le bash 3.2 de macOS.
# Chaque controle rend un etat :
#   OK       conforme
#   KO       a corriger (le detail dit quoi)
#   ATTENTE  etape pas encore faite (normal en cours d'enrolement)
#   INFO     constat sans jugement
# Code de sortie : 0 sans KO, 1 s'il y a au moins un KO, 2 si la cible est injoignable ou l'usage faux.
set -u

if [ "${1:-}" != "--sonde" ]; then
  case "${1:-}" in
    ''|-h|--help) sed -n '2,/^[^#]/{/^#/p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --local) shift; exec bash "$0" --sonde "$@" ;;
    -*) printf 'ERREUR: cible ssh attendue en premier argument (ou --local)\n' >&2; exit 2 ;;
  esac
  cible="$1"; shift
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$cible" true 2>/dev/null \
    || { printf 'ERREUR: %s injoignable en SSH par cle (Session a distance active ? cle deposee ?)\n' "$cible" >&2; exit 2; }
  # shellcheck disable=SC2029
  ssh -o BatchMode=yes "$cible" bash -s -- --sonde --distant "$@" < "$0"
  exit $?
fi

# ---------------------------------------------------------------- sonde (sur le Mac)
shift
profil=disponibilite root="$HOME/spark" json=0 distant=0
while [ $# -gt 0 ]; do
  case "$1" in
    --profil) profil="${2:-}"; shift 2 ;;
    --root) root="${2:-}"; shift 2 ;;
    --json) json=1; shift ;;
    --distant) distant=1; shift ;;
    *) printf 'ERREUR: option inconnue : %s\n' "$1" >&2; exit 2 ;;
  esac
done
case "$profil" in disponibilite|confidentialite) ;; *) printf 'ERREUR: --profil disponibilite|confidentialite\n' >&2; exit 2 ;; esac
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
infra="$root/infra"
nko=0
r() {  # etat, id, detail
  [ "$1" = KO ] && nko=$((nko + 1))
  if [ "$json" -eq 1 ]; then
    printf '{"etat":"%s","id":"%s","detail":"%s"}\n' "$1" "$2" "$(printf '%s' "$3" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  else
    printf '  %-8s %-22s %s\n' "$1" "$2" "$3"
  fi
}
has() { command -v "$1" >/dev/null 2>&1; }
age_h() { # age en heures d'un fichier, vide s'il n'existe pas
  [ -f "$1" ] || return 0
  echo $(( ( $(date +%s) - $(stat -f %m "$1") ) / 3600 ))
}

[ "$json" -eq 1 ] || printf '== Mac %s (%s), profil attendu : %s\n' "$(scutil --get LocalHostName 2>/dev/null || hostname)" "$(whoami)" "$profil"

# --- Systeme
if [ "$(uname -s)" != Darwin ]; then r KO systeme "pas un Mac ($(uname -s))"; exit 1; fi
r INFO macos "$(sw_vers -productVersion) $(uname -m), $(sysctl -n hw.memsize | awk '{printf "%d Go", $1/1073741824}'), $(df -h / | awk 'NR==2{print $4" libres"}')"
if [ "$distant" -eq 1 ]; then r OK ssh "session a distance active, connexion par cle"; else r INFO ssh "controle local (pas de test SSH)"; fi
pa="$(cat /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk 'tolower($1)=="passwordauthentication"{print tolower($2)}' | tail -1)"
case "$pa" in no) r OK ssh-mot-de-passe "connexion par mot de passe refusee" ;; *) r ATTENTE ssh-mot-de-passe "mot de passe encore accepte en SSH (durci par la passe sudo)" ;; esac

# --- Energie et demarrage
pm="$(pmset -g 2>/dev/null)"
sl="$(printf '%s\n' "$pm" | awk '$1=="sleep"{print $2}')"
ar="$(printf '%s\n' "$pm" | awk '$1=="autorestart"{print $2}')"
if [ "$sl" = 0 ]; then r OK veille "jamais de veille"; else r ATTENTE veille "veille = ${sl:-?} min (attendu 0)"; fi
if [ "$ar" = 1 ]; then r OK redemarrage-coupure "redemarre apres une coupure de courant"; else r ATTENTE redemarrage-coupure "autorestart = ${ar:-?} (attendu 1)"; fi
fv="$(fdesetup status 2>/dev/null | head -1)"
al="$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true)"
case "$profil:$fv" in
  disponibilite:*Off*) r OK filevault "desactive (profil disponibilite)" ;;
  disponibilite:*On*) r KO filevault "actif : incompatible avec l'ouverture de session automatique du profil disponibilite" ;;
  confidentialite:*On*) r OK filevault "actif (profil confidentialite)" ;;
  confidentialite:*) r ATTENTE filevault "inactif (attendu pour le profil confidentialite)" ;;
  *) r INFO filevault "etat illisible : ${fv:-?}" ;;
esac
case "$profil" in
  disponibilite) if [ "$al" = "$(whoami)" ]; then r OK session-auto "ouverture de session automatique : $al"; else r ATTENTE session-auto "ouverture de session automatique : ${al:-aucune} (attendu $(whoami))"; fi ;;
  confidentialite) if [ -z "$al" ]; then r OK session-auto "aucune (profil confidentialite)"; else r KO session-auto "session automatique ($al) avec le profil confidentialite"; fi ;;
esac
fw="$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null)"
case "$fw" in *enabled*|*"State = 1"*|*"State = 2"*) r OK pare-feu "pare-feu applicatif actif" ;; *) r ATTENTE pare-feu "pare-feu applicatif inactif" ;; esac

# --- Tailscale
ts=""
for c in tailscale /Applications/Tailscale.app/Contents/MacOS/Tailscale; do has "$c" && { ts="$c"; break; }; [ -x "$c" ] && { ts="$c"; break; }; done
if [ -z "$ts" ]; then
  r ATTENTE tailscale "non installe"
else
  st="$("$ts" status --json 2>/dev/null || true)"
  bs="$(printf '%s' "$st" | sed -n 's/.*"BackendState": *"\([^"]*\)".*/\1/p' | head -1)"
  case "$bs" in
    Running) r OK tailscale "connecte ($(printf '%s' "$st" | sed -n 's/.*"MagicDNSSuffix": *"\([^"]*\)".*/\1/p' | head -1))" ;;
    '') r ATTENTE tailscale "installe, etat illisible (extension systeme a autoriser ?)" ;;
    *) r ATTENTE tailscale "etat $bs (cle d'authentification a saisir ?)" ;;
  esac
fi

# --- Outils
if has brew; then r OK homebrew "$(brew --version 2>/dev/null | head -1)"; else r ATTENTE homebrew "non installe"; fi
manque=""
for t in colima docker docker-compose cloudflared age jq git; do has "$t" || manque="$manque $t"; done
if [ -z "$manque" ]; then r OK outils "colima docker docker-compose cloudflared age jq git"; else r ATTENTE outils "manquants :$manque"; fi

# --- Colima
if has colima; then
  if colima status >/dev/null 2>&1; then
    r OK colima "$(colima list 2>/dev/null | awk 'NR==2{print $4" CPU, "$5" memoire"}')"
  else r ATTENTE colima "arrete"; fi
  if launchctl print "gui/$(id -u)/com.spark.colima" >/dev/null 2>&1; then r OK colima-demarrage "LaunchAgent com.spark.colima charge"
  else r ATTENTE colima-demarrage "LaunchAgent com.spark.colima absent ou non charge"; fi
fi

# --- Stack
if [ ! -f "$infra/compose.yml" ]; then
  r ATTENTE stack "$infra/compose.yml absent (kit pas encore installe)"
else
  if [ -f "$infra/.env" ]; then r OK env "$infra/.env present (non lu)"; else r ATTENTE env ".env absent (init-env.sh)"; fi
  if has docker && docker info >/dev/null 2>&1; then
    ps="$(docker ps -a --filter label=com.docker.compose.project=spark --format '{{.Names}} {{.Status}}' 2>/dev/null)"
    n="$(printf '%s\n' "$ps" | grep -c . || true)"; h="$(printf '%s\n' "$ps" | grep -c '(healthy)' || true)"
    if [ "$n" -eq 0 ]; then r ATTENTE stack "aucun conteneur du projet spark"
    elif printf '%s\n' "$ps" | grep -q -E 'unhealthy|Restarting|Exited'; then r KO stack "$h/$n sains : $(printf '%s\n' "$ps" | grep -E 'unhealthy|Restarting|Exited' | tr '\n' ';')"
    else r OK stack "$n conteneurs, $h sains"; fi
    if printf '%s\n' "$ps" | grep -q '^spark-cloudflared'; then
      rd="$(curl -s -m 5 http://127.0.0.1:2000/ready 2>/dev/null)"
      case "$rd" in *'"readyConnections":0'*|'') r KO tunnel "connecteur sans connexion (/ready : ${rd:-injoignable})" ;; *readyConnections*) r OK tunnel "connecte a Cloudflare" ;; *) r KO tunnel "/ready : $rd" ;; esac
    else r ATTENTE tunnel "connecteur cloudflared pas encore lance"; fi
  else
    r ATTENTE stack "Docker injoignable"
  fi
  # Sauvegardes
  b="$(age_h "$infra/backups/LAST_OK")"; t="$(age_h "$infra/backups/RESTORE_TEST_OK")"
  if [ -z "$b" ]; then r ATTENTE sauvegarde "aucune sauvegarde reussie"
  elif [ "$b" -le 24 ]; then r OK sauvegarde "derniere sauvegarde reussie il y a ${b} h"
  else r KO sauvegarde "derniere sauvegarde reussie il y a ${b} h (> 24 h)"; fi
  if [ -z "$t" ]; then r ATTENTE restauration "aucun test de restauration reussi"
  elif [ "$t" -le 192 ]; then r OK restauration "dernier test de restauration il y a ${t} h"
  else r KO restauration "dernier test de restauration il y a ${t} h (> 8 jours)"; fi
  if grep -l -E 'backup\.sh' "$HOME"/Library/LaunchAgents/*.plist >/dev/null 2>&1; then r OK sauvegarde-planif "LaunchAgent de sauvegarde present"
  else r ATTENTE sauvegarde-planif "aucun LaunchAgent ne lance backup.sh"; fi
fi

# --- Hygiene (presence seulement, jamais le contenu)
if [ -f "$HOME/.cloudflared/cert.pem" ]; then r ATTENTE cert-cloudflare "cert.pem present : a supprimer une fois le tunnel cree"; else r OK cert-cloudflare "aucun cert.pem"; fi
for k in "$HOME/spark-backup.key" "$root/spark-backup.key"; do
  [ -f "$k" ] && r ATTENTE cle-sauvegarde "cle privee age encore sur le Mac ($k) : verifier la copie du coffre (age-keygen -y) puis effacer"
done
if [ -d "$HOME/.claude" ] || has claude; then r INFO claude-code "Claude Code present sur le Mac (mode A) : a retirer a la remise"; fi

[ "$json" -eq 1 ] || { [ "$nko" -eq 0 ] && printf '== aucun KO\n' || printf '== %d KO\n' "$nko"; }
[ "$nko" -eq 0 ]
