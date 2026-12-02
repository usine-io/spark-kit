#!/usr/bin/env bash
# deploy/scripts/init-env.sh — cree le .env d'un site depuis deploy/env.example.
#
# Usage : init-env.sh --prefix <prefix> --domain <domain> [--port 18080] [--force] <chemin/.env>
#         init-env.sh --sync <chemin/.env>
#
# --sync : mise a jour du kit sur un site existant. Ajoute a la fin du .env les variables que
# env.example a et que le .env n'a pas (valeur du gabarit ; les secrets nouveaux sont generes,
# SPARK_UID/SPARK_GID poses), ainsi que les lignes commentees `#NOM=valeur` du gabarit (ex.
# `#COMPOSE_FILE=compose.yml:compose.runners.yml`, a decommenter pour le sidecar) quand le .env
# n'a ni `NOM=` ni `#NOM=`, sans toucher aux lignes existantes ; affiche les noms ajoutes.
#
# Copie le gabarit, renseigne SPARK_PREFIX / SPARK_DOMAIN / SPARK_HOST_HTTP_PORT, SPARK_UID / SPARK_GID
# (utilisateur courant, pour le conteneur cloudflared) et genere les secrets d'infrastructure vides
# (6 secrets + le jeton du sidecar runner). Alphabet URL-safe uniquement (A-Za-z0-9) : un mot de passe
# avec des caracteres speciaux d'URL a deja fait boucler un service. Refuse d'ecraser un .env
# existant sans --force, et sort en code 2 avec un message clair si le repertoire de destination
# n'existe pas. Le fichier est cree en 600. Aucun secret n'est affiche.
# Compatible bash 3.2 (macOS) et bash 5 (Linux).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Gabarit : a cote du repertoire scripts/ (deploy/env.example dans le kit, infra/env.example sur un site).
TEMPLATE="${SPARK_ENV_TEMPLATE:-$SCRIPT_DIR/../env.example}"

usage() {  # [code de sortie] : 0 pour --help, 1 (defaut) sur une erreur d'appel
  sed -n '2,/^[^#]/{/^#/p;}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

prefix="" domain="" port="18080" force=0 target="" sync=0
while [ $# -gt 0 ]; do
  case "$1" in
    --sync) sync=1; shift ;;
    --prefix|--domain|--port)
      [ $# -ge 2 ] || { printf '%s attend une valeur\n' "$1" >&2; usage; }
      case "$1" in --prefix) prefix="$2" ;; --domain) domain="$2" ;; --port) port="$2" ;; esac
      shift 2 ;;
    --force) force=1; shift ;;
    -h|--help) usage 0 ;;
    -*) printf 'option inconnue : %s\n' "$1" >&2; usage ;;
    *) target="$1"; shift ;;
  esac
done

[ -f "$TEMPLATE" ] || { printf 'gabarit introuvable : %s\n' "$TEMPLATE" >&2; exit 2; }
# Lecture bornee de /dev/urandom puis cut : aucun SIGPIPE dans la chaine (set -o pipefail).
gen_secret() {
  local s
  s="$(head -c 2048 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c "1-$1")"
  [ "${#s}" -eq "$1" ] || { printf 'generation de secret trop courte\n' >&2; exit 2; }
  printf '%s' "$s"
}
gen_hex() { openssl rand -hex "$1"; }

if [ "$sync" -eq 1 ]; then
  [ -n "$target" ] || usage
  [ -f "$target" ] || { printf '%s introuvable : --sync complete un .env existant\n' "$target" >&2; exit 2; }
  [ -w "$target" ] || { printf '%s non inscriptible\n' "$target" >&2; exit 2; }
  added=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      [A-Z_0-9]*=*) commented=0 ;;
      '#'[A-Z_0-9]*=*) commented=1 ;;   # option documentee du gabarit (ex. #COMPOSE_FILE=...)
      *) continue ;;
    esac
    name="${line%%=*}"; name="${name#\#}"
    case "$name" in *[!A-Z0-9_]*) continue ;; esac
    grep -q "^#\{0,1\}${name}=" "$target" && continue
    if [ "$commented" -eq 1 ]; then
      [ -n "$added" ] || printf '\n# --- Ajoute par init-env.sh --sync (variables nouvelles du kit) ---\n' >> "$target"
      printf '%s\n' "$line" >> "$target"
      added="$added #$name"
      continue
    fi
    case "$name" in
      N8N_RUNNERS_AUTH_TOKEN) value="$(gen_hex 32)" ;;
      SPARK_OWNER_PASSWORD|APP_RW_PASSWORD|APP_RO_PASSWORD) value="$(gen_secret 32)" ;;
      SPARK_UID) value="$(id -u)" ;;
      SPARK_GID) value="$(id -g)" ;;
      *) value="${line#*=}" ;;
    esac
    [ -n "$added" ] || printf '\n# --- Ajoute par init-env.sh --sync (variables nouvelles du kit) ---\n' >> "$target"
    printf '%s=%s\n' "$name" "$value" >> "$target"
    added="$added $name"
  done < "$TEMPLATE"
  chmod 600 "$target"
  if [ -n "$added" ]; then printf '%s complete :%s\n' "$target" "$added"; else printf '%s deja a jour (aucune variable manquante)\n' "$target"; fi
  exit 0
fi
if [ -z "$prefix" ] || [ -z "$domain" ] || [ -z "$target" ]; then usage; fi
printf '%s' "$prefix" | grep -Eq '^[a-z0-9][a-z0-9-]*$' || { printf 'prefix invalide (a-z0-9-) : %s\n' "$prefix" >&2; exit 2; }
# Domaine : etiquettes de 1 a 63 caracteres a-z0-9, tiret ni en tete ni en queue, TLD alphabetique.
printf '%s' "$domain" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$' || { printf 'domaine invalide (ex. acme.example) : %s\n' "$domain" >&2; exit 2; }
if ! printf '%s' "$port" | grep -Eq '^[0-9]{1,5}$' || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
  printf 'port invalide (1-65535) : %s\n' "$port" >&2; exit 2
fi
target_dir="$(dirname "$target")"
[ -d "$target_dir" ] || { printf 'repertoire de destination introuvable : %s (creer l arborescence infra/ d abord)\n' "$target_dir" >&2; exit 2; }
[ -w "$target_dir" ] || { printf 'repertoire de destination non inscriptible : %s\n' "$target_dir" >&2; exit 2; }
if [ -e "$target" ] && [ "$force" -ne 1 ]; then
  printf '%s existe deja ; --force pour l ecraser (les secrets actuels seraient perdus)\n' "$target" >&2
  exit 2
fi

# Valeur a poser pour une variable du gabarit ; vide = recopier la ligne telle quelle.
value_for() {
  case "$1" in
    SPARK_PREFIX) printf '%s' "$prefix" ;;
    SPARK_DOMAIN) printf '%s' "$domain" ;;
    SPARK_HOST_HTTP_PORT) printf '%s' "$port" ;;
    POSTGRES_ROOT_PASSWORD|N8N_DB_PASSWORD|SPARK_OWNER_PASSWORD|APP_RW_PASSWORD|APP_RO_PASSWORD) gen_secret 32 ;;
    N8N_ENCRYPTION_KEY|N8N_RUNNERS_AUTH_TOKEN) gen_hex 32 ;;
    # Utilisateur hote du conteneur cloudflared (profil tunnel) : celui qui installe le site.
    SPARK_UID) id -u ;;
    SPARK_GID) id -g ;;
    *) printf '' ;;
  esac
}
# Variables qui DOIVENT exister dans le gabarit (ancre bloquante : le script s'arrete si l'une manque).
REQUIRED="SPARK_PREFIX SPARK_DOMAIN SPARK_HOST_HTTP_PORT POSTGRES_ROOT_PASSWORD N8N_DB_PASSWORD SPARK_OWNER_PASSWORD APP_RW_PASSWORD APP_RO_PASSWORD N8N_ENCRYPTION_KEY N8N_RUNNERS_AUTH_TOKEN SPARK_UID SPARK_GID"

umask 077
tmp="$(mktemp "${target}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    [A-Z_0-9]*=*)
      name="${line%%=*}"
      value="$(value_for "$name")"
      if [ -n "$value" ]; then
        printf '%s=%s\n' "$name" "$value"
        continue
      fi
      ;;
  esac
  printf '%s\n' "$line"
done < "$TEMPLATE" > "$tmp"

for name in $REQUIRED; do
  grep -q "^${name}=." "$tmp" || { printf 'gabarit sans ligne %s= : abandon\n' "$name" >&2; exit 2; }
done

mv "$tmp" "$target"
chmod 600 "$target"
trap - EXIT
printf '%s cree (600) : prefix=%s domain=%s port=%s, uid/gid=%s/%s, 7 secrets generes\n' "$target" "$prefix" "$domain" "$port" "$(id -u)" "$(id -g)"
