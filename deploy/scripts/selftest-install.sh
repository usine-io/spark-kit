#!/usr/bin/env bash
# deploy/scripts/selftest-install.sh — rejoue l'installation du guide dans un repertoire temporaire.
#
# Usage : selftest-install.sh [--up] [--keep]
#   (defaut) copie deploy/ comme le guide le demande, cree un .env de test, puis :
#            `docker compose config` sans variable manquante (sans profil, puis avec les profils
#            tunnel et runners et l'override compose.runners.yml), `caddy validate` avec sites.d/
#            vide puis avec un fichier, `caddy fmt --diff` sans ecart, verifie que chaque chemin
#            monte existe (test -f), puis teste check-env.sh (valeurs vides, espaces, un caractere,
#            variable exportee mais ligne absente, coherence des profils : tunnel sans config.yml,
#            runners sans override et l'inverse), init-env.sh --sync (variable nouvelle et ligne
#            commentee #COMPOSE_FILE ajoutees, rejeu « deja a jour »), la priorite environnement >
#            .env de lib.sh, le verrou d'execution, l'alerte de backup.sh quand il s'arrete avant
#            d'avoir commence (.env absent : ligne ALERTE ; variable manquante : ligne ALERTE + POST
#            recu par un webhook local), tunnel-config.sh (config ecrite depuis le .env, --check), et
#            les scripts passes a shellcheck s'il est installe (sinon une ligne INFO, pas un echec).
#   --up     demarre ensuite la stack sous le projet compose `spark-selftest` (port hote 18090),
#            verifie que cloudflared et runners ne demarrent PAS sans profil, attend que -n8n
#            (/healthz/readiness) repond via Caddy avec un MARQUEUR dans le corps, que les
#            trois services deviennent `healthy` (postgres, n8n, caddy), qu'un Host inconnu et l'ancien
#            vhost -db recoivent 404, que les roles Postgres tiennent leurs droits (app_ro
#            lit sans ecrire ; app_rw ecrit sans DDL ; une table creee par spark_owner est accordee
#            sans GRANT ; PUBLIC sans CONNECT sur spark et n8n), que les en-tetes de
#            securite sont la sur chaque vhost ET sur les reponses d'erreur (404
#            de l'attrape-tout, 404 de file_server sur -app : sans `Server: Caddy`), que le drapeau
#            MAINTENANCE donne 503 partout puis se retire, que le journal d'acces s'ecrit, que la
#            config cloudflared generee passe `cloudflared tunnel ingress validate`, que le sidecar
#            runners demarre avec son profil ; puis, si `age` est installe, joue backup.sh et
#            restore-test.sh sur cette stack et verifie que le nombre de volumes Docker anonymes est
#            le meme avant et apres (restore-test.sh ne laisse rien), puis detruit tout.
#   --keep   conserve le repertoire temporaire (affiche) pour inspection.
# Sortie 0 si tout passe, 1 sinon. Ne touche pas a une stack `spark` deja presente sur la machine.
# Se lance depuis le DEPOT DU KIT (spark-kit/deploy/scripts/) : la copie dans infra/scripts/ n'a pas
# deploy/ a cote d'elle et s'arrete avec un message explicite.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
if [ ! -f "$KIT_DIR/deploy/compose.yml" ] || [ ! -f "$KIT_DIR/deploy/env.example" ]; then
  printf 'selftest-install.sh : pas de deploy/ a cote de ce script (%s).\n' "$SCRIPT_DIR" >&2
  printf 'Il se lance depuis le depot du kit, pas depuis la copie infra/scripts/ :\n' >&2
  printf '  Linux : ~/spark-kit/deploy/scripts/selftest-install.sh --up\n  macOS : ~/spark/spark-kit/deploy/scripts/selftest-install.sh --up\n' >&2
  exit 1
fi
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

up=0 keep=0
for arg in "$@"; do
  case "$arg" in
    --up) up=1 ;;
    --keep) keep=1 ;;
    -h|--help) sed -n '2,/^[^#]/{/^#/p;}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'option inconnue : %s\n' "$arg" >&2; exit 1 ;;
  esac
done

PROJECT=spark-selftest
PORT=18090
PREFIX=acme
DOMAIN=acme.example
fails=0
ok()   { printf '  OK    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*" >&2; fails=$((fails + 1)); }

work="$(mktemp -d "${TMPDIR:-/tmp}/spark-selftest-XXXXXX")"
INFRA="$work/infra"
cleanup() {
  if [ "$up" -eq 1 ] && [ -f "$INFRA/compose.yml" ]; then
    (cd "$INFRA" && COMPOSE_PROFILES=tunnel,runners spark_compose -p "$PROJECT" -f compose.yml -f compose.runners.yml down -v --remove-orphans >/dev/null 2>&1) || true
  fi
  if [ "$keep" -eq 1 ]; then
    printf 'repertoire conserve : %s\n' "$work"
  else
    rm -rf "$work"
  fi
}
trap cleanup EXIT

printf '== 1. Copies du guide (source : %s/deploy)\n' "$KIT_DIR"
mkdir -p "$INFRA"/{apps,logs,backups,scripts}
cp "$KIT_DIR/deploy/compose.yml" "$INFRA/compose.yml"
cp "$KIT_DIR/deploy/compose.runners.yml" "$INFRA/compose.runners.yml"
cp "$KIT_DIR/deploy/env.example" "$INFRA/env.example"
cp -R "$KIT_DIR/deploy/config" "$INFRA/"
chmod +x "$INFRA/config/postgres/init-db.sh"
cp "$KIT_DIR"/deploy/scripts/*.sh "$INFRA/scripts/"
chmod +x "$INFRA"/scripts/*.sh
"$INFRA/scripts/init-env.sh" --prefix "$PREFIX" --domain "$DOMAIN" --port "$PORT" "$INFRA/.env" >/dev/null
# Un bind mount vers un fichier absent fait creer un REPERTOIRE vide par Docker : test -f, pas -e.
for f in compose.yml compose.runners.yml env.example .env config/postgres/init-db.sh config/caddy/Caddyfile config/caddy/sites.d/.keep config/caddy/app.d/.keep; do
  if [ -f "$INFRA/$f" ]; then ok "$f present"; else fail "$f absent"; fi
done
if [ -d "$INFRA/apps" ]; then ok "apps/ present"; else fail "apps/ absent"; fi
mode="$(stat -c %a "$INFRA/.env" 2>/dev/null || stat -f %Lp "$INFRA/.env")"
if [ "$mode" = "600" ]; then ok ".env en 600"; else fail ".env en $mode, attendu 600"; fi

printf '== 2. docker compose config\n'
cd "$INFRA"
if out="$(spark_compose -p "$PROJECT" config -q 2>&1)"; then
  if printf '%s' "$out" | grep -qi 'variable is not set'; then
    fail "variables manquantes :"; printf '%s\n' "$out" | grep -i 'variable is not set' >&2
  else
    ok "compose config valide, aucune variable manquante"
  fi
else
  fail "compose config : $out"
fi
# Profils et override : tout doit se resoudre aussi (variables du tunnel et du sidecar dans env.example).
if out="$(COMPOSE_PROFILES=tunnel,runners spark_compose -p "$PROJECT" -f compose.yml -f compose.runners.yml config -q 2>&1)" \
   && ! printf '%s' "$out" | grep -qi 'variable is not set'; then
  ok "compose config valide avec les profils tunnel + runners et compose.runners.yml"
else
  fail "compose config (profils + override) : $out"
fi
# Noms d'hote : vides -> <prefix>-n8n / <prefix>-app ; renseignes -> repris tels quels par n8n et Caddy.
cfg="$(spark_compose -p "$PROJECT" config 2>/dev/null)"
if printf '%s' "$cfg" | grep -q "N8N_HOST: $PREFIX-n8n.$DOMAIN" && printf '%s' "$cfg" | grep -q "N8N_WEBHOOK_URL: https://$PREFIX-app.$DOMAIN/"; then
  ok "noms d'hote par defaut : $PREFIX-n8n.$DOMAIN et $PREFIX-app.$DOMAIN"
else
  fail "noms d'hote par defaut absents de compose config"
fi
cfg="$(SPARK_N8N_HOST="n8n.$DOMAIN" SPARK_APP_HOST="outils.$DOMAIN" spark_compose -p "$PROJECT" config 2>/dev/null)"
if printf '%s' "$cfg" | grep -q "N8N_HOST: n8n.$DOMAIN" && printf '%s' "$cfg" | grep -q "N8N_WEBHOOK_URL: https://outils.$DOMAIN/" \
   && printf '%s' "$cfg" | grep -q "SPARK_APP_HOST: outils.$DOMAIN"; then
  ok "SPARK_N8N_HOST / SPARK_APP_HOST renseignes : repris par n8n et Caddy"
else
  fail "SPARK_N8N_HOST / SPARK_APP_HOST renseignes : non repris par compose config"
fi
services="$(spark_compose -p "$PROJECT" config --services 2>/dev/null | sort | tr '\n' ' ')"
case " $services" in
  *" cloudflared "*|*" runners "*) fail "sans profil, cloudflared/runners ne doivent pas etre actifs : $services" ;;
  *) ok "sans profil : $services" ;;
esac

printf '== 3. env.example tel quel (toute variable lue par le compose doit y figurer)\n'
mkdir -p "$work/envcheck/config" && cp "$KIT_DIR/deploy/compose.yml" "$work/envcheck/" \
  && cp "$KIT_DIR/deploy/env.example" "$work/envcheck/.env"
if out="$(cd "$work/envcheck" && spark_compose -p "$PROJECT-env" config -q 2>&1)" \
   && ! printf '%s' "$out" | grep -qi 'variable is not set'; then
  ok "env.example couvre toutes les variables du compose"
else
  fail "env.example incomplet : $(printf '%s' "$out" | grep -i 'variable is not set' || printf '%s' "$out")"
fi

printf '== 4. caddy validate\n'
caddy_image="$(spark_compose -p "$PROJECT" config --images 2>/dev/null | grep '^caddy' || true)"
[ -n "$caddy_image" ] || caddy_image="$(sed -n 's/^[[:space:]]*image:[[:space:]]*\(caddy:[^[:space:]]*\).*/\1/p' compose.yml | head -1)"
caddy_validate() {
  docker run --rm -v "$INFRA/config/caddy:/etc/caddy:ro" \
    -e SPARK_PREFIX="$PREFIX" -e SPARK_DOMAIN="$DOMAIN" \
    -e SPARK_N8N_HOST="$PREFIX-n8n.$DOMAIN" -e SPARK_APP_HOST="$PREFIX-app.$DOMAIN" \
    "$caddy_image" caddy validate --config /etc/caddy/Caddyfile 2>&1
}
if out="$(caddy_validate)"; then ok "Caddyfile valide, sites.d/ vide"; else fail "Caddyfile (sites.d vide) : $out"; fi
# Un vhost de site, ecrit comme le guide le demande : il importe les deux snippets du kit.
printf 'http://%s-selftest.%s {\n\timport maintenance\n\timport securite\n\trespond "selftest" 200\n}\n' "$PREFIX" "$DOMAIN" > "$INFRA/config/caddy/sites.d/selftest.caddy"
if out="$(caddy_validate)"; then ok "Caddyfile valide, un fichier dans sites.d/ (import des snippets)"; else fail "Caddyfile (sites.d/selftest.caddy) : $out"; fi
# Une regle de site sur l'hote apps (app.d/) : page d'accueil. Retiree ensuite, rejouee avec --up.
printf '@racine path /\nredir @racine /selftest-app/ 302\n' > "$INFRA/config/caddy/app.d/selftest.caddy"
if out="$(caddy_validate)"; then ok "Caddyfile valide, un fichier dans app.d/ (page d'accueil de l'hote apps)"; else fail "Caddyfile (app.d/selftest.caddy) : $out"; fi
rm -f "$INFRA/config/caddy/app.d/selftest.caddy"
# Format caddy fmt : seul le diff compte (le code de sortie varie selon la version).
fmt_diff="$(docker run --rm -v "$INFRA/config/caddy:/etc/caddy:ro" "$caddy_image" caddy fmt --diff /etc/caddy/Caddyfile 2>&1 | grep -E '^[+-]' || true)"
if [ -z "$fmt_diff" ]; then ok "Caddyfile au format caddy fmt"; else fail "Caddyfile pas au format caddy fmt :"; printf '%s\n' "$fmt_diff" | head -5 >&2; fi

printf '== 5. Scripts : syntaxe bash (et shellcheck s il est installe)\n'
for s in "$INFRA"/scripts/*.sh; do
  if bash -n "$s"; then ok "$(basename "$s")"; else fail "$(basename "$s") : erreur de syntaxe"; fi
done
if command -v shellcheck >/dev/null 2>&1; then
  if out="$(cd "$KIT_DIR" && shellcheck -x deploy/scripts/*.sh deploy/config/postgres/init-db.sh 2>&1)"; then
    ok "shellcheck sans remarque"
  else
    fail "shellcheck :"; printf '%s\n' "$out" | head -20 >&2
  fi
else
  printf '  INFO  shellcheck absent : non joue (apt install shellcheck / brew install shellcheck)\n'
fi
# Plists launchd : XML bien forme une fois __HOME__ substitue (un `--` dans un commentaire XML suffit
# a les rendre illisibles par launchd ; plutil n'existe que sur macOS, plistlib partout ou python3 est).
if command -v python3 >/dev/null 2>&1; then
  for p in "$KIT_DIR"/deploy/macos/launchd/*.plist; do
    if sed "s|__HOME__|/Users/acme|g" "$p" | python3 -c 'import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); sys.exit(0 if d.get("Label") and d.get("ProgramArguments") else 1)' 2>/dev/null; then
      ok "$(basename "$p") : plist valide (Label, ProgramArguments)"
    else
      fail "$(basename "$p") : plist invalide (XML mal forme ou cle manquante)"
    fi
  done
else
  printf '  INFO  python3 absent : plists launchd non verifies\n'
fi

printf '== 6. check-env.sh : valeur resolue, sans guillemets ni espaces (cas T19)\n'
# Le .env genere est complet ; puis des copies ou SPARK_PREFIX est vide, fait d'espaces, long d'un
# caractere, entre guillemets, ou absent. Jamais de faux vert sur '' ou '  ', jamais de faux rouge sur 'a'.
if out="$("$INFRA/scripts/check-env.sh" --env "$INFRA/.env" 2>&1)"; then ok ".env genere : $(printf '%s' "$out" | grep -c '^OK') variables renseignees"; else fail "check-env sur le .env genere : $out"; fi
env_case() {  # libelle, ligne SPARK_PREFIX a substituer ('' = ligne retiree), resultat attendu (0 ou 1)
  local label="$1" line="$2" want="$3" f="$work/env-case" rc=0 out
  grep -v '^SPARK_PREFIX=' "$INFRA/.env" > "$f"
  [ -n "$line" ] && printf '%s\n' "$line" >> "$f"
  out="$("$INFRA/scripts/check-env.sh" --env "$f" SPARK_PREFIX 2>&1)" || rc=$?
  if [ "$rc" -eq "$want" ]; then ok "SPARK_PREFIX $label -> code $rc ($out)"; else fail "SPARK_PREFIX $label -> code $rc, attendu $want ($out)"; fi
}
env_case "vide (NOM=)" "SPARK_PREFIX=" 1
env_case "guillemets vides" "SPARK_PREFIX=''" 1
env_case "espaces entre guillemets" "SPARK_PREFIX='  '" 1
env_case "espaces nus" "SPARK_PREFIX=   " 1
env_case "un caractere" "SPARK_PREFIX=a" 0
env_case "un caractere entre guillemets" 'SPARK_PREFIX="a"' 0
env_case "ligne absente" "" 1
# Seul le FICHIER compte : une variable exportee dans le shell appelant ne doit pas faire passer une ligne absente.
grep -v '^SPARK_PREFIX=' "$INFRA/.env" > "$work/env-case"
rc=0; out="$(SPARK_PREFIX=exportee "$INFRA/scripts/check-env.sh" --env "$work/env-case" SPARK_PREFIX 2>&1)" || rc=$?
if [ "$rc" -eq 1 ]; then ok "SPARK_PREFIX exportee dans le shell, ligne absente -> code 1 ($out)"; else fail "SPARK_PREFIX exportee, ligne absente -> code $rc, attendu 1 ($out)"; fi
rm -f "$work/env-case"
# Coherence des profils (mode par defaut seulement) : tunnel sans config.yml, runners sans override, override sans profil.
profile_case() {  # libelle, lignes a substituer (COMPOSE_PROFILES, COMPOSE_FILE, SPARK_TUNNEL_*), code attendu, motif attendu
  local label="$1" lines="$2" want="$3" motif="$4" f="$work/env-prof" rc=0 out
  grep -v -E '^#?(COMPOSE_PROFILES|COMPOSE_FILE|SPARK_TUNNEL_ID|SPARK_TUNNEL_DIR)=' "$INFRA/.env" > "$f"
  printf '%s\n' "$lines" >> "$f"
  out="$("$INFRA/scripts/check-env.sh" --env "$f" 2>&1)" || rc=$?
  case "$rc:$out" in "$want":*"$motif"*) ok "profils : $label -> code $rc" ;; *) fail "profils : $label -> code $rc (attendu $want, motif « $motif »), sortie : $(printf '%s' "$out" | grep COMPOSE_PROFILES)" ;; esac
}
profile_case "aucun profil" "COMPOSE_PROFILES=" 0 "COMPOSE_PROFILES coherent (aucun profil)"
profile_case "tunnel sans SPARK_TUNNEL_DIR" "COMPOSE_PROFILES=tunnel" 1 "profil tunnel sans SPARK_TUNNEL_ID ou SPARK_TUNNEL_DIR"
profile_case "tunnel sans config.yml" "$(printf 'COMPOSE_PROFILES=tunnel\nSPARK_TUNNEL_ID=12345678-1234-4123-8123-123456789abc\nSPARK_TUNNEL_DIR=%s' "$work")" 1 "sans $work/config.yml"
printf '# selftest\n' > "$work/config.yml"
profile_case "tunnel avec config.yml" "$(printf 'COMPOSE_PROFILES=tunnel\nSPARK_TUNNEL_ID=12345678-1234-4123-8123-123456789abc\nSPARK_TUNNEL_DIR=%s' "$work")" 0 "COMPOSE_PROFILES coherent (tunnel)"
rm -f "$work/config.yml"
profile_case "runners sans COMPOSE_FILE" "COMPOSE_PROFILES=runners" 1 "profil runners sans COMPOSE_FILE"
profile_case "COMPOSE_FILE sans profil runners" "$(printf 'COMPOSE_PROFILES=\nCOMPOSE_FILE=compose.yml:compose.runners.yml')" 1 "sans le profil runners"
profile_case "runners avec COMPOSE_FILE" "$(printf 'COMPOSE_PROFILES=runners\nCOMPOSE_FILE=compose.yml:compose.runners.yml')" 0 "COMPOSE_PROFILES coherent (runners)"
rm -f "$work/env-prof"
# init-env.sh --sync : ajoute les variables nouvelles ET la ligne commentee #COMPOSE_FILE a un .env qui ne l'a pas.
grep -v -E '^#?(COMPOSE_FILE|APP_RO_PASSWORD)=' "$INFRA/.env" > "$work/env-sync"
if out="$("$INFRA/scripts/init-env.sh" --sync "$work/env-sync" 2>&1)" && grep -q '^APP_RO_PASSWORD=.' "$work/env-sync" \
   && grep -q '^#COMPOSE_FILE=compose.yml:compose.runners.yml$' "$work/env-sync" && [ "$(grep -c '^#\{0,1\}COMPOSE_FILE=' "$work/env-sync")" -eq 1 ]; then
  ok "init-env.sh --sync : $out"
else
  fail "init-env.sh --sync : « $out » (APP_RO_PASSWORD ou #COMPOSE_FILE non ajoutes)"
fi
if out="$("$INFRA/scripts/init-env.sh" --sync "$work/env-sync" 2>&1)" && printf '%s' "$out" | grep -q 'deja a jour'; then ok "init-env.sh --sync rejoue : $out"; else fail "init-env.sh --sync rejoue : « $out »"; fi
rm -f "$work/env-sync"

printf '== 7. lib.sh : priorite de l environnement sur une ligne vide du .env, verrou\n'
printf 'SPARK_ALERT_WEBHOOK=\nOTHER=from-env-file\n' > "$work/env-prec"
out="$(cd "$INFRA/scripts" && SPARK_ALERT_WEBHOOK=http://acme.example/hook OTHER='' bash -c '. ./lib.sh; spark_load_env "$1"; printf "%s|%s" "$SPARK_ALERT_WEBHOOK" "$OTHER"' _ "$work/env-prec")"
if [ "$out" = "http://acme.example/hook|from-env-file" ]; then ok "variable posee gardee, variable vide prise au .env ($out)"; else fail "priorite .env/environnement : « $out »"; fi
if (cd "$INFRA/scripts" && bash -c '. ./lib.sh; spark_load_env "$1" OTHER' _ "$work/env-prec" >/dev/null 2>&1); then ok "spark_load_env accepte une variable renseignee"; else fail "spark_load_env refuse OTHER renseignee"; fi
if (cd "$INFRA/scripts" && bash -c '. ./lib.sh; spark_load_env "$1" SPARK_ALERT_WEBHOOK' _ "$work/env-prec" >/dev/null 2>&1); then fail "spark_load_env accepte une variable vide"; else ok "spark_load_env refuse une variable vide (absente ou vide)"; fi
rm -f "$work/env-prec"
# Verrou : un premier detenteur garde le verrou 3 s, le second doit sortir en 2 avec le message.
(cd "$INFRA/scripts" && bash -c '. ./lib.sh; spark_lock "$1" premier; sleep 3; spark_unlock' _ "$work/lock") &
holder=$!
sleep 1
out="$(cd "$INFRA/scripts" && bash -c '. ./lib.sh; spark_lock "$1" second' _ "$work/lock" 2>&1)" && rc=0 || rc=$?
wait "$holder" || true
case "$rc:$out" in
  2:*"deja en cours d'execution"*) ok "verrou : second lancement refuse ($out)" ;;
  *) fail "verrou : code $rc, sortie « $out »" ;;
esac
if (cd "$INFRA/scripts" && bash -c '. ./lib.sh; spark_lock "$1" apres; spark_unlock' _ "$work/lock" >/dev/null 2>&1); then ok "verrou libere apres la premiere execution"; else fail "verrou non libere"; fi

printf '== 7.b backup.sh : alerte meme quand le script s arrete avant d avoir commence\n'
# .env absent : code 2, ligne ERREUR et ligne ALERTE sur stderr (le journal du timer les garde).
mkdir -p "$work/alert-infra" && cp "$INFRA/compose.yml" "$work/alert-infra/"
rc=0; out="$(SPARK_INFRA_DIR="$work/alert-infra" "$INFRA/scripts/backup.sh" 2>&1)" || rc=$?
case "$rc:$out" in
  2:*"ERREUR: .env introuvable"*"ALERTE ["*"backup.sh"*) ok ".env absent -> code 2, ERREUR puis ALERTE sur stderr" ;;
  *) fail ".env absent -> code $rc, sortie « $out »" ;;
esac
# Variable obligatoire manquante, webhook renseigne dans le .env : ALERTE + POST JSON recu.
if command -v python3 >/dev/null 2>&1; then
  python3 - "$work/hook" > "$work/hook.port" <<'PY' &
import http.server, sys
out = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        open(out, 'wb').write(body)
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
srv = http.server.HTTPServer(('127.0.0.1', 0), H)
print(srv.server_address[1], flush=True)
srv.handle_request()
PY
  hook_pid=$!
  for _ in $(seq 1 50); do [ -s "$work/hook.port" ] && break; sleep 0.1; done
  hook_port="$(cat "$work/hook.port")"
  grep -v -E '^(N8N_ENCRYPTION_KEY|SPARK_ALERT_WEBHOOK)=' "$INFRA/.env" > "$work/alert-infra/.env"
  printf 'SPARK_ALERT_WEBHOOK=http://127.0.0.1:%s/hook\n' "$hook_port" >> "$work/alert-infra/.env"
  rc=0; out="$(SPARK_INFRA_DIR="$work/alert-infra" "$INFRA/scripts/backup.sh" 2>&1)" || rc=$?
  for _ in $(seq 1 50); do { [ -s "$work/hook" ] || ! kill -0 "$hook_pid" 2>/dev/null; } && break; sleep 0.1; done
  body="$(cat "$work/hook" 2>/dev/null || true)"
  case "$rc:$out" in
    2:*"ERREUR: variable N8N_ENCRYPTION_KEY absente"*"ALERTE ["*) ok "N8N_ENCRYPTION_KEY absente -> code 2, ERREUR puis ALERTE" ;;
    *) fail "N8N_ENCRYPTION_KEY absente -> code $rc, sortie « $out »" ;;
  esac
  case "$body" in
    *'"script":"backup.sh"'*N8N_ENCRYPTION_KEY*'"status":"failure"'*) ok "webhook : POST JSON recu, nomme la variable manquante" ;;
    *) fail "webhook : rien recu ou corps inattendu « ${body:0:120} »" ;;
  esac
  kill "$hook_pid" 2>/dev/null || true
else
  printf '  INFO  python3 absent : POST du webhook non teste (la ligne ALERTE l est)\n'
fi
rm -rf "$work/alert-infra" "$work/hook" "$work/hook.port"

printf '== 7.c tunnel-config.sh : config cloudflared ecrite depuis le .env, sans secret\n'
tunnel_id="12345678-1234-4123-8123-123456789abc"
mkdir -p "$work/tunnel-infra" "$work/cfd" && cp "$INFRA/compose.yml" "$work/tunnel-infra/" && cp -R "$INFRA/scripts" "$work/tunnel-infra/"
grep -v -E '^(SPARK_TUNNEL_ID|SPARK_TUNNEL_DIR)=' "$INFRA/.env" > "$work/tunnel-infra/.env"
printf 'SPARK_TUNNEL_ID=%s\nSPARK_TUNNEL_DIR=%s\n' "$tunnel_id" "$work/cfd" >> "$work/tunnel-infra/.env"
rc=0; out="$("$work/tunnel-infra/scripts/tunnel-config.sh" 2>&1)" || rc=$?
case "$rc:$out" in 2:*"identifiants du tunnel absents"*) ok "sans <id>.json : refus explicite (code 2)" ;; *) fail "sans <id>.json : code $rc, « $out »" ;; esac
printf '{}' > "$work/cfd/$tunnel_id.json"
if out="$("$work/tunnel-infra/scripts/tunnel-config.sh" 2>&1)" && [ -f "$work/cfd/config.yml" ] \
   && grep -q "service: http://caddy:80" "$work/cfd/config.yml" && grep -q "credentials-file: /etc/cloudflared/$tunnel_id.json" "$work/cfd/config.yml" \
   && [ "$(grep -c "hostname: $PREFIX-" "$work/cfd/config.yml")" -eq 2 ]; then
  ok "config.yml (conteneur) : 2 ingress vers caddy:80, credentials sous /etc/cloudflared/"
else
  fail "config.yml (conteneur) : $out"
fi
if "$work/tunnel-infra/scripts/tunnel-config.sh" --check >/dev/null 2>&1; then ok "--check : config conforme au .env (code 0)"; else fail "--check devrait sortir 0 sur une config a jour"; fi
if out="$("$work/tunnel-infra/scripts/tunnel-config.sh" --host 2>&1)" && grep -q "service: http://localhost:$PORT" "$work/cfd/config-spark.yml" \
   && grep -q "credentials-file: $work/cfd/$tunnel_id.json" "$work/cfd/config-spark.yml"; then
  ok "config-spark.yml (variante hote) : ingress vers localhost:$PORT"
else
  fail "config-spark.yml (variante hote) : $out"
fi
grep -v -E '^SPARK_(N8N|APP)_HOST=' "$work/tunnel-infra/.env" > "$work/tunnel-infra/.env.hosts"
printf 'SPARK_N8N_HOST=n8n.%s\nSPARK_APP_HOST=outils.%s\n' "$DOMAIN" "$DOMAIN" >> "$work/tunnel-infra/.env.hosts"
mv "$work/tunnel-infra/.env.hosts" "$work/tunnel-infra/.env" && chmod 600 "$work/tunnel-infra/.env"
if out="$("$work/tunnel-infra/scripts/tunnel-config.sh" 2>&1)" && grep -q "hostname: n8n.$DOMAIN" "$work/cfd/config.yml" \
   && grep -q "hostname: outils.$DOMAIN" "$work/cfd/config.yml" && ! grep -q "hostname: $PREFIX-" "$work/cfd/config.yml"; then
  ok "SPARK_N8N_HOST / SPARK_APP_HOST : ingress sur n8n.$DOMAIN et outils.$DOMAIN"
else
  fail "tunnel-config.sh avec noms d'hote renseignes : $out"
fi
if grep -rq -E 'PASSWORD|SECRET|TOKEN' "$work/cfd/config.yml" "$work/cfd/config-spark.yml"; then fail "la config cloudflared contient un nom de secret"; else ok "aucun secret dans la config cloudflared"; fi

if [ "$up" -eq 1 ]; then
  printf '== 8. docker compose up (projet %s, port %s)\n' "$PROJECT" "$PORT"
  spark_compose -p "$PROJECT" up -d --quiet-pull 2>&1 | grep -v -E '^\s*$' | sed 's/^/        /' || true
  running="$(spark_compose -p "$PROJECT" ps --services 2>/dev/null | sort | tr '\n' ' ')"
  case " $running" in
    *" cloudflared "*|*" runners "*) fail "cloudflared ou runners demarre sans profil : $running" ;;
    *) ok "sans profil, services demarres : $running" ;;
  esac
  # Sonde par marqueur : un code 200 ne prouve pas le routage, on exige un fragment du corps propre
  # au service (et, depuis ce lot, un Host inconnu recoit 404).
  probe() {
    curl -s -m 10 -H "Host: $PREFIX-$1.$DOMAIN" "http://127.0.0.1:$PORT$2" 2>/dev/null || true
  }
  code_of() {  # service, chemin [, options curl] -> code HTTP
    local svc="$1" path="$2"; shift 2
    curl -s -m 10 -o /dev/null -w '%{http_code}' -H "Host: $PREFIX-$svc.$DOMAIN" "$@" "http://127.0.0.1:$PORT$path" 2>/dev/null || printf '000'
  }
  headers_of() { curl -s -m 10 -D - -o /dev/null -H "Host: $PREFIX-$1.$DOMAIN" "http://127.0.0.1:$PORT$2" 2>/dev/null || true; }
  wait_marker() {
    local svc="$1" path="$2" marker="$3" body=""
    for _ in $(seq 1 90); do
      body="$(probe "$svc" "$path")"
      case "$body" in *"$marker"*) ok "-$svc repond via Caddy ($path contient $marker)"; return 0 ;; esac
      sleep 2
    done
    fail "-$svc ne repond pas via Caddy ($path, corps : '${body:0:80}')"
  }
  wait_marker n8n /healthz/readiness '"status":"ok"'
  # Fichier de sites.d/ reellement servi (pas seulement valide)
  wait_marker selftest / selftest
  # Attrape-tout : Host inconnu -> 404 (plus jamais 200 et corps vide)
  unknown="$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H "Host: nope.$DOMAIN" "http://127.0.0.1:$PORT/" 2>/dev/null || printf '000')"
  if [ "$unknown" = "404" ]; then ok "Host inconnu -> 404"; else fail "Host inconnu -> $unknown, attendu 404"; fi
  # En-tetes de securite (snippet securite) sur chaque vhost, X-Frame-Options selon le vhost.
  # Les reponses d'ERREUR aussi (SECURITY.md §2.2 vaut pour toute reponse) : 404 de l'attrape-tout, 404
  # de file_server sur -app (/apps/<absent>) : Caddy n'applique pas un bloc `header` differe a une erreur,
  # le kit les pose dans handle_errors ; sans cela, `Server: Caddy` sortait et les en-tetes manquaient.
  check_headers() {  # libelle, en-tetes bruts
    local label="$1" h="$2" missing="" want
    for want in 'strict-transport-security: max-age=63072000; includeSubDomains' 'x-content-type-options: nosniff' 'referrer-policy: strict-origin-when-cross-origin' 'permissions-policy: accelerometer=()'; do
      printf '%s' "$h" | grep -qi "^$want" || missing="$missing [$want]"
    done
    # Via : ajoute par reverse_proxy (`Via: 1.1 Caddy`), meme empreinte que Server ; le snippet le retire.
    if printf '%s' "$h" | grep -qiE '^(server|x-powered-by|via):'; then missing="$missing [Server/X-Powered-By/Via present]"; fi
    if [ -z "$missing" ]; then ok "$label : en-tetes de securite presents, Server, X-Powered-By et Via absents"; else fail "$label : en-tetes manquants$missing"; fi
  }
  # xfo_of : valeur(s) de X-Frame-Options dans des en-tetes bruts, jointes par `+` s'il y en a plusieurs
  # (chaque extraction se termine par `|| true` : un en-tete absent est un FAIL affiche, pas un arret du script)
  xfo_of() { printf '%s' "$1" | { grep -i '^x-frame-options:' || true; } | tr -d '\r' | awk '{print $2}' | tr '\n' '+' | sed 's/+$//'; }
  for svc in n8n app selftest; do
    check_headers "-$svc" "$(headers_of "$svc" /)"
  done
  h_unknown="$(curl -s -m 10 -D - -o /dev/null -H "Host: nope.$DOMAIN" "http://127.0.0.1:$PORT/" 2>/dev/null || true)"
  check_headers "Host inconnu (404 attrape-tout)" "$h_unknown"
  app404="$(code_of app /apps/fichier-absent-selftest)"
  if [ "$app404" = "404" ]; then ok "-app /apps/<absent> -> 404 (file_server)"; else fail "-app /apps/<absent> -> $app404, attendu 404"; fi
  h_app404="$(headers_of app /apps/fichier-absent-selftest)"
  check_headers "-app 404 de file_server (handle_errors)" "$h_app404"
  # Apps a la racine : /<app>/ sert apps/<app>/, /<app> redirige, /apps/<app>/ reste servi,
  # et un dossier d'app nomme comme un chemin de n8n (webhook) ne masque pas n8n.
  mkdir -p "$INFRA/apps/selftest-app" "$INFRA/apps/webhook"
  printf 'marqueur-selftest-app\n' > "$INFRA/apps/selftest-app/index.html"
  printf 'marqueur-masque\n' > "$INFRA/apps/webhook/index.html"
  case "$(probe app /selftest-app/)" in *marqueur-selftest-app*) ok "-app /<app>/ sert apps/<app>/index.html" ;; *) fail "-app /selftest-app/ ne sert pas apps/selftest-app/" ;; esac
  code_redir="$(code_of app /selftest-app)"
  case "$code_redir" in 301|302|307|308) ok "-app /<app> -> $code_redir vers /<app>/" ;; *) fail "-app /selftest-app -> $code_redir, attendu une redirection" ;; esac
  case "$(probe app /apps/selftest-app/)" in *marqueur-selftest-app*) ok "-app /apps/<app>/ (ancienne forme) toujours servi" ;; *) fail "-app /apps/selftest-app/ n'est plus servi" ;; esac
  case "$(probe app /webhook/)" in *marqueur-masque*) fail "-app /webhook/ servi par un dossier d'app : n8n masque" ;; *) ok "-app /webhook/ reste a n8n meme avec un dossier apps/webhook" ;; esac
  # Hote apps restreint : ni l'editeur ni son API ; webhooks, formulaires, /static et sondes restent a n8n.
  c_root="$(code_of app /)"; c_rest="$(code_of app /rest/settings)"; c_assets="$(code_of app /assets/index.js)"
  if [ "$c_root" = 404 ] && [ "$c_rest" = 404 ] && [ "$c_assets" = 404 ]; then ok "-app : / /rest/ /assets/ -> 404 (l'editeur n8n reste sur -n8n)"; else fail "-app : / -> $c_root, /rest/settings -> $c_rest, /assets/ -> $c_assets (attendu 404)"; fi
  case "$(probe app /webhook/selftest-inexistant)" in *webhook*) ok "-app /webhook/<inconnu> repond par n8n" ;; *) fail "-app /webhook/<inconnu> ne passe pas par n8n" ;; esac
  case "$(probe app /healthz/readiness)" in *'"status":"ok"'*) ok "-app /healthz/readiness repond par n8n" ;; *) fail "-app /healthz/readiness" ;; esac
  c_static="$(code_of app /static/n8n-logo.png)"
  if [ "$c_static" = 200 ]; then ok "-app /static/n8n-logo.png -> 200 (logo des formulaires)"; else fail "-app /static/n8n-logo.png -> $c_static"; fi
  # app.d/ : page d'accueil du site, prise en compte au reload, seule la racine exacte redirigee.
  printf '@racine path /\nredir @racine /selftest-app/ 302\n' > "$INFRA/config/caddy/app.d/selftest.caddy"
  spark_compose -p "$PROJECT" exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 || true
  loc="$(curl -s -m 10 -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: $PREFIX-app.$DOMAIN" "http://127.0.0.1:$PORT/" 2>/dev/null || true)"
  c_sub="$(code_of app /selftest-app/)"
  case "$loc:$c_sub" in "302 "*"/selftest-app/:200") ok "app.d : / -> 302 vers /selftest-app/, /selftest-app/ inchange" ;; *) fail "app.d : / -> « $loc », /selftest-app/ -> $c_sub" ;; esac
  rm -f "$INFRA/config/caddy/app.d/selftest.caddy"
  spark_compose -p "$PROJECT" exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 || true
  rm -rf "$INFRA/apps/selftest-app" "$INFRA/apps/webhook"
  # n8n-api.sh : aide, refus sans cle, appel reel via Caddy (cle fausse -> 401) sans que la cle sorte.
  if "$INFRA/scripts/n8n-api.sh" --help >/dev/null 2>&1; then ok "n8n-api.sh --help -> code 0"; else fail "n8n-api.sh --help"; fi
  rc=0; out="$(N8N_API_KEY='' "$INFRA/scripts/n8n-api.sh" workflows 2>&1)" || rc=$?
  case "$rc:$out" in 2:*N8N_API_KEY*) ok "n8n-api.sh sans cle -> code 2 (N8N_API_KEY absente)" ;; *) fail "n8n-api.sh sans cle : code $rc, « $out »" ;; esac
  rc=0; out="$(N8N_API_KEY=cle-selftest-factice SPARK_HOST_HTTP_PORT="$PORT" "$INFRA/scripts/n8n-api.sh" get 'workflows?limit=1' 2>&1)" || rc=$?
  case "$rc:$out" in
    *cle-selftest-factice*) fail "n8n-api.sh : la cle apparait dans la sortie" ;;
    1:*"ERREUR HTTP 401"*) ok "n8n-api.sh joint l'API n8n via Caddy (cle factice -> 401), cle jamais affichee" ;;
    *) fail "n8n-api.sh cle factice : code $rc, « ${out:0:120} »" ;;
  esac
  # X-Frame-Options : par vhost sur les reponses normales (pose avec `>`, apres la reponse de l'amont :
  # sur -app, `/` passe par n8n), DENY sur TOUTE reponse d'erreur (snippet erreurs, attrape-tout).
  xfo_n8n="$(xfo_of "$(headers_of n8n /)")"; xfo_app="$(xfo_of "$(headers_of app /healthz)")"
  if [ "$xfo_n8n" = "DENY" ] && [ "$xfo_app" = "SAMEORIGIN" ]; then ok "X-Frame-Options : DENY sur -n8n, SAMEORIGIN sur -app"; else fail "X-Frame-Options : -n8n « $xfo_n8n », -app « $xfo_app »"; fi
  xfo_unknown="$(xfo_of "$h_unknown")"; xfo_app404="$(xfo_of "$h_app404")"
  if [ "$xfo_unknown" = "DENY" ] && [ "$xfo_app404" = "DENY" ]; then ok "X-Frame-Options : DENY sur les deux reponses 404 (attrape-tout, file_server)"; else fail "X-Frame-Options sur les erreurs : attrape-tout « $xfo_unknown », file_server « $xfo_app404 » (attendu DENY)"; fi
  # Le vhost -db n'existe plus : une requete -db tombe sur l'attrape-tout (404, en-tetes du kit, DENY).
  db404="$(code_of db /api/v1/health)"; h_db="$(headers_of db /api/v1/health)"
  if [ "$db404" = "404" ] && [ "$(xfo_of "$h_db")" = "DENY" ]; then ok "-db ancien vhost : 404 de l'attrape-tout, X-Frame-Options DENY"; else fail "-db ancien vhost : code $db404, X-Frame-Options « $(xfo_of "$h_db") » (attendu 404 DENY)"; fi
  check_headers "-db ancien vhost (404 attrape-tout)" "$h_db"
  # Drapeau MAINTENANCE : 503 + Retry-After sur tous les vhosts (webhook compris), retour apres retrait.
  touch "$INFRA/config/caddy/MAINTENANCE"
  spark_compose -p "$PROJECT" exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 || fail "caddy reload (MAINTENANCE pose)"
  m="$(code_of n8n /rest/settings) $(code_of app /webhook/x -X POST) $(code_of selftest /) $(code_of n8n /healthz/readiness)"
  retry="$(headers_of app / | { grep -i '^retry-after:' || true; } | tr -d '\r' | awk '{print $2}')"
  if [ "$m" = "503 503 503 200" ] && [ "$retry" = "300" ]; then ok "MAINTENANCE pose : 503 sur -n8n, -app (POST /webhook), sites.d, Retry-After 300 ; /healthz/readiness reste servi (200)"; else fail "MAINTENANCE pose : codes « $m » (attendu 503 503 503 200), Retry-After « $retry »"; fi
  rm -f "$INFRA/config/caddy/MAINTENANCE"
  spark_compose -p "$PROJECT" exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 || fail "caddy reload (MAINTENANCE retire)"
  m="$(code_of n8n /healthz/readiness) $(code_of selftest /)"
  if [ "$m" = "200 200" ]; then ok "MAINTENANCE retire : 200 sur -n8n et sites.d"; else fail "MAINTENANCE retire : codes « $m »"; fi
  # Journal d'acces JSON ecrit dans le volume caddy_logs
  if spark_compose -p "$PROJECT" exec -T caddy sh -c 'test -s /var/log/caddy/access.log && head -c 400 /var/log/caddy/access.log | grep -q "\"request\""' >/dev/null 2>&1; then
    ok "journal d'acces JSON ecrit (/var/log/caddy/access.log)"
  else
    fail "journal d'acces absent ou vide"
  fi
  # Healthchecks compose : les trois services passent healthy (start_period n8n 120 s, caddy 150 s)
  n_healthy=0
  for _ in $(seq 1 100); do
    hs="$(spark_compose -p "$PROJECT" ps --format '{{.Service}}={{.Health}}' n8n caddy postgres 2>/dev/null | sort | tr '\n' ' ')"
    # shellcheck disable=SC2086
    n_healthy="$(printf '%s\n' $hs | grep -c '=healthy$' || true)"
    case "$hs" in *unhealthy*) break ;; esac
    [ "$n_healthy" -eq 3 ] && break
    sleep 3
  done
  if [ "$n_healthy" -eq 3 ]; then ok "healthchecks : $hs"; else fail "healthchecks : $hs"; fi
  # Roles Postgres (init-db.sh) : droits verifies par SET ROLE depuis le superutilisateur du conteneur.
  pg() {  # base, role (ou -), SQL -> sortie, erreurs comprises
    local db="$1" role="$2" sql="$3"
    [ "$role" = "-" ] || sql="SET ROLE $role; $sql"
    spark_compose -p "$PROJECT" exec -T postgres psql -U postgres -d "$db" -At -v ON_ERROR_STOP=1 -c "$sql" 2>&1 </dev/null || true
  }
  expect_ok() {  # libelle, base, role, SQL
    local out; out="$(pg "$2" "$3" "$4")"
    case "$out" in *ERROR*|*FATAL*) fail "$1 : « ${out:0:100} »" ;; *) ok "$1" ;; esac
  }
  expect_denied() {
    local out; out="$(pg "$2" "$3" "$4")"
    case "$out" in *"permission denied"*|*"must be owner"*) ok "$1" ;; *) fail "$1 : « ${out:0:100} » (attendu : permission denied)" ;; esac
  }
  expect_ok "spark_owner : CREATE TABLE selftest_t" spark spark_owner "CREATE TABLE selftest_t (id serial PRIMARY KEY, v text)"
  expect_ok "app_ro : SELECT sur une table creee apres coup (sans GRANT manuel)" spark app_ro "SELECT count(*) FROM selftest_t"
  expect_denied "app_ro : INSERT refuse" spark app_ro "INSERT INTO selftest_t (v) VALUES ('x')"
  expect_ok "app_rw : INSERT (sequence comprise), UPDATE, DELETE sans GRANT manuel" spark app_rw "INSERT INTO selftest_t (v) VALUES ('x'); UPDATE selftest_t SET v='y'; DELETE FROM selftest_t"
  expect_denied "app_rw : CREATE TABLE refuse" spark app_rw "CREATE TABLE selftest_x (id int)"
  expect_denied "app_rw : ALTER TABLE refuse" spark app_rw "ALTER TABLE selftest_t ADD COLUMN z int"
  expect_denied "app_rw : DROP TABLE refuse" spark app_rw "DROP TABLE selftest_t"
  expect_denied "app_ro : CREATE TABLE refuse" spark app_ro "CREATE TABLE selftest_x (id int)"
  pg spark spark_owner "DROP TABLE selftest_t" >/dev/null
  pg postgres - "CREATE ROLE selftest_probe LOGIN" >/dev/null
  probe_priv="$(pg postgres - "SELECT has_database_privilege('selftest_probe','spark','CONNECT') OR has_database_privilege('selftest_probe','n8n','CONNECT') OR has_database_privilege('selftest_probe','spark','TEMP') OR has_database_privilege('selftest_probe','n8n','TEMP')")"
  pg postgres - "DROP ROLE selftest_probe" >/dev/null
  if [ "$probe_priv" = "f" ]; then ok "PUBLIC sans CONNECT ni TEMP sur spark et n8n"; else fail "PUBLIC a des droits sur spark ou n8n (« $probe_priv »)"; fi
  rolcfg="$(pg postgres - "SELECT string_agg(rolname || ':' || coalesce(array_to_string(rolconfig, ','), ''), ' ' ORDER BY rolname) FROM pg_roles WHERE rolname IN ('app_rw','app_ro')")"
  case "$rolcfg" in *"app_ro:statement_timeout="*"app_rw:statement_timeout="*) ok "statement_timeout pose sur app_rw et app_ro" ;; *) fail "statement_timeout : « $rolcfg »" ;; esac
  # Config cloudflared generee : validee par l'image du compose, sans jeton ni compte (aucun tunnel ouvert)
  cfd_image="$(spark_compose -p "$PROJECT" --profile tunnel config --images 2>/dev/null | grep '^cloudflare/cloudflared' | head -1 || true)"
  # --user comme le compose (SPARK_UID:SPARK_GID) : config.yml et <id>.json sont en 600, proprietaire = l'installateur.
  # (meme commande que l'etape 4.4 des guides, hors compose : le projet de test n'a pas de SPARK_TUNNEL_DIR
  # dans son .env ; la sortie est gardee pour que l'echec dise pourquoi, jamais un simple « FAIL »)
  if [ -n "$cfd_image" ] && out="$(docker run --rm --user "$(id -u):$(id -g)" -v "$work/cfd:/etc/cloudflared:ro" "$cfd_image" tunnel --config /etc/cloudflared/config.yml ingress validate 2>&1)" \
     && printf '%s' "$out" | grep -qx 'OK'; then
    ok "cloudflared tunnel ingress validate : config.yml acceptee par $cfd_image"
  else
    fail "cloudflared tunnel ingress validate (image « $cfd_image ») : $(printf '%s' "${out:-}" | tail -2 | tr '\n' ' ')"
  fi
  cfd_user="$(docker image inspect --format '{{.Config.User}}' "$cfd_image" 2>/dev/null || true)"
  if [ "$cfd_user" = "65532:65532" ]; then ok "image cloudflared : utilisateur non root ($cfd_user)"; else fail "image cloudflared : utilisateur « $cfd_user »"; fi
  # Sidecar runners : demarre avec son profil et l'override, reste Up (le banc fonctionnel est dans UPGRADES.md)
  if COMPOSE_PROFILES=runners spark_compose -p "$PROJECT" -f compose.yml -f compose.runners.yml up -d --quiet-pull >/dev/null 2>&1; then
    sleep 20
    st="$(spark_compose -p "$PROJECT" --profile runners ps --format '{{.Status}}' runners 2>/dev/null | head -1)"
    case "$st" in Up*) ok "profil runners : sidecar $st" ;; *) fail "profil runners : sidecar « $st »" ;; esac
    if spark_compose -p "$PROJECT" --profile runners logs runners 2>/dev/null | grep -qiE 'registered|connected|ready'; then ok "sidecar : connecte au broker n8n (journal)"; else printf '  INFO  journal du sidecar sans ligne registered/connected (voir docker compose logs runners)\n'; fi
    COMPOSE_PROFILES=runners spark_compose -p "$PROJECT" -f compose.yml -f compose.runners.yml stop runners >/dev/null 2>&1 || true
    spark_compose -p "$PROJECT" up -d >/dev/null 2>&1 || true   # n8n revient en mode interne
    wait_marker n8n /healthz/readiness '"status":"ok"'
  else
    fail "profil runners : up en echec"
  fi
  spark_compose -p "$PROJECT" ps --format 'table {{.Name}}\t{{.Image}}\t{{.Status}}' 2>/dev/null | sed 's/^/        /' || true

  printf '== 9. backup.sh puis restore-test.sh sur la stack de test\n'
  if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
    # n8n repond a /healthz avant d'avoir fini ses migrations : attendre les tables que restore-test.sh compte.
    for _ in $(seq 1 60); do
      n="$(spark_compose -p "$PROJECT" exec -T postgres psql -U postgres -d n8n -Atc "SELECT count(*) FROM migrations WHERE EXISTS (SELECT 1 FROM information_schema.tables WHERE table_name='credentials_entity')" 2>/dev/null </dev/null || true)"
      case "$n" in ''|0|*[!0-9]*) sleep 2 ;; *) break ;; esac
    done
    age-keygen -o "$work/backup.key" 2>/dev/null
    recipient="$(sed -n 's/^# public key: //p' "$work/backup.key")"
    sed -i.bak "s|^BACKUP_AGE_RECIPIENT=.*|BACKUP_AGE_RECIPIENT=$recipient|" "$INFRA/.env" && rm -f "$INFRA/.env.bak"
    anon_volumes() { docker volume ls -q | grep -cE '^[0-9a-f]{64}$' || true; }
    before="$(anon_volumes)"
    # COMPOSE_PROJECT_NAME : les scripts lisent le nom du projet dans compose.yml (`spark`) ; ici la
    # stack de test porte un autre nom, exactement comme `-p` ci-dessus.
    if out="$(COMPOSE_PROJECT_NAME="$PROJECT" "$INFRA/scripts/backup.sh" 2>&1)"; then
      ok "backup.sh : $(printf '%s' "$out" | grep -c 'volume .* -> ') volume(s) + dump + secrets, LAST_OK ecrit"
    else
      fail "backup.sh : $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"
    fi
    if out="$(COMPOSE_PROJECT_NAME="$PROJECT" "$INFRA/scripts/restore-test.sh" 2>&1)"; then
      ok "restore-test.sh : $(printf '%s' "$out" | grep -o 'restauration rejouee[^;]*' | head -1)"
    else
      fail "restore-test.sh : $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"
    fi
    after="$(anon_volumes)"
    if [ "$before" = "$after" ]; then ok "volumes Docker anonymes : $before avant, $after apres (restore-test.sh ne laisse rien)"; else fail "volumes Docker anonymes : $before avant, $after apres (fuite d'un volume par execution)"; fi
    if [ -f "$INFRA/backups/LAST_OK" ] && [ -f "$INFRA/backups/RESTORE_TEST_OK" ]; then ok "LAST_OK et RESTORE_TEST_OK presents"; else fail "LAST_OK ou RESTORE_TEST_OK absent"; fi
    # Dump tronque : refuse avant tout rejeu, code 2.
    dump="$(find "$INFRA/backups" -maxdepth 1 -name 'pg_dumpall-*.sql.gz' | sort | tail -1)"
    { gzip -dc "$dump" 2>/dev/null || true; } | head -n 50 | gzip -c > "$work/tronque.sql.gz"
    rc=0; out="$(COMPOSE_PROJECT_NAME="$PROJECT" "$INFRA/scripts/restore-test.sh" "$work/tronque.sql.gz" 2>&1)" || rc=$?
    case "$rc:$out" in 2:*"tronque"*) ok "dump tronque refuse (code 2)" ;; *) fail "dump tronque : code $rc, « $(printf '%s' "$out" | tail -2 | tr '\n' ' ') »" ;; esac
  else
    printf '  INFO  age absent : backup.sh / restore-test.sh non joues (apt install age / brew install age)\n'
  fi
fi

printf '== Resultat : %d echec(s)\n' "$fails"
[ "$fails" -eq 0 ]
