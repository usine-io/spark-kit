#!/usr/bin/env bash
# deploy/scripts/n8n-api.sh — appelle l'API publique de n8n depuis le serveur, pour Claude Code et les scripts.
#
# Remplace le serveur MCP n8n (retire du kit) : un seul outil, en ligne de commande, qui tourne sur
# le serveur et lit la cle N8N_API_KEY dans infra/.env sans jamais l'afficher (ni sur la sortie, ni
# dans la liste des processus : l'en-tete passe par un fichier temporaire en 600).
# L'appel passe par Caddy en local (127.0.0.1:SPARK_HOST_HTTP_PORT, Host = SPARK_N8N_HOST) : rien ne
# sort sur Internet, Cloudflare Access n'est pas sur le chemin.
#
# Usage : n8n-api.sh get <chemin>                 ex. get workflows?limit=50 ; get executions?limit=5
#         n8n-api.sh post|put|patch <chemin> [<fichier JSON>]   corps lu dans le fichier, sinon sur stdin
#                                                (stdin vide : requete sans corps, ex. post workflows/<id>/activate)
#         n8n-api.sh delete <chemin>
#         n8n-api.sh workflows                    liste resumee : id, actif, nom (jq requis)
#         n8n-api.sh credential-postgres <nom> app_rw|app_ro
#             cree dans n8n un identifiant Postgres vers la base metier `spark` avec ce role ; le mot
#             de passe est lu dans .env (APP_RW_PASSWORD / APP_RO_PASSWORD) et n'est jamais affiche.
#             Refuse si un identifiant de ce nom existe deja (idempotent : code 0, rien n'est cree).
# <chemin> est relatif a /api/v1/ (documentation : https://docs.n8n.io/api/).
# Sortie : le JSON de la reponse sur stdout. Code 0 si HTTP 2xx ; sinon code 1 et le code HTTP plus
# le corps de l'erreur sur stderr. Codes 2 : configuration absente (.env, N8N_API_KEY, jq).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

case "${1:-}" in
  -h|--help|'') sed -n '2,/^[^#]/{/^#/p;}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

INFRA_DIR="$(spark_infra_dir "$SCRIPT_DIR")"
spark_load_env "$INFRA_DIR/.env" SPARK_PREFIX SPARK_DOMAIN N8N_API_KEY
spark_hosts
BASE="http://127.0.0.1:${SPARK_HOST_HTTP_PORT:-18080}/api/v1"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"
( umask 077; printf 'X-N8N-API-KEY: %s\n' "$N8N_API_KEY" > "$work/h" )

# call <methode> <chemin> [fichier corps]
call() {
  local method="$1" path="${2#/}" body="${3:-}" code
  local args=(-s -m 60 -o "$work/out" -w '%{http_code}' -X "$method" -H "@$work/h" -H "Host: $SPARK_N8N_HOST" -H 'Accept: application/json')
  if [ -n "$body" ] && [ -s "$body" ]; then args+=(-H 'Content-Type: application/json' --data-binary "@$body"); fi
  code="$(curl "${args[@]}" "$BASE/$path" 2>/dev/null || printf '000')"
  case "$code" in
    2??) cat "$work/out"; [ -s "$work/out" ] && printf '\n'; return 0 ;;
    *) printf 'ERREUR HTTP %s sur %s /api/v1/%s : %s\n' "$code" "$method" "$path" "$(head -c 500 "$work/out" 2>/dev/null)" >&2; return 1 ;;
  esac
}

need_jq() { command -v jq >/dev/null 2>&1 || { printf 'ERREUR: jq requis pour cette commande\n' >&2; exit 2; }; }

cmd="$1"; shift
case "$cmd" in
  get|delete)
    [ $# -eq 1 ] || spark_die "$cmd attend un chemin"
    call "$(printf '%s' "$cmd" | tr '[:lower:]' '[:upper:]')" "$1" ;;
  post|put|patch)
    [ $# -ge 1 ] || spark_die "$cmd attend un chemin"
    if [ $# -ge 2 ]; then [ -f "$2" ] || spark_die "fichier introuvable : $2"; cp "$2" "$work/body"; else cat > "$work/body"; fi
    call "$(printf '%s' "$cmd" | tr '[:lower:]' '[:upper:]')" "$1" "$work/body" ;;
  workflows)
    need_jq
    call GET 'workflows?limit=250' | jq -r '.data[] | [.id, (if .active then "actif" else "-" end), .name] | @tsv' ;;
  credential-postgres)
    need_jq
    [ $# -eq 2 ] || spark_die "credential-postgres attend <nom> app_rw|app_ro"
    name="$1" role="$2"
    case "$role" in
      app_rw) var=APP_RW_PASSWORD ;;
      app_ro) var=APP_RO_PASSWORD ;;
      *) spark_die "role inconnu : $role (app_rw ou app_ro)" ;;
    esac
    [ -n "$(spark_env_value "$var")" ] || spark_die "$var absente ou vide dans .env"
    # L'API publique ne liste pas les identifiants : la presence se lit dans la base n8n (nom seul).
    exists="$(spark_compose -f "$INFRA_DIR/compose.yml" --project-directory "$INFRA_DIR" exec -T postgres \
      psql -U postgres -d n8n -Atc "SELECT count(*) FROM credentials_entity WHERE name = '${name//\'/\'\'}'" </dev/null 2>/dev/null || printf '?')"
    case "$exists" in
      0) ;;
      ''|*[!0-9]*) spark_die "impossible de verifier les identifiants existants (base n8n injoignable)" ;;
      *) printf 'identifiant « %s » deja present : rien a faire\n' "$name"; exit 0 ;;
    esac
    ( umask 077
      PGPW="${!var}" jq -n --arg name "$name" --arg user "$role" \
        '{name: $name, type: "postgres", data: {host: "postgres", port: 5432, database: "spark", user: $user, password: env.PGPW, ssl: "disable", allowUnauthorizedCerts: false, sshTunnel: false}}' > "$work/body" )
    call POST credentials "$work/body" | jq -r '"identifiant cree : \(.name) (id \(.id), type \(.type))"' ;;
  *) spark_die "commande inconnue : $cmd (voir --help)" ;;
esac
