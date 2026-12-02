# Travailler avec Claude Code

> Spark est concu pour etre opere avec un agent IA. Ce guide configure l'outillage Claude Code et valide la liaison avec un smoke test.

Pre-requis : stack installee et premier acces fait ([INSTALL.md](INSTALL.md) ou [INSTALL-LINUX.md](INSTALL-LINUX.md)). Retour au [README](README.md) pour le contexte.

**Racine du site.** Les deux parcours n'ont pas la meme arborescence : `~/spark/` sur le Mac (bac a sable), `/opt/spark/` sur Linux (home de l'utilisateur `spark`, qui lance Claude Code). Les commandes ci-dessous ecrivent `$SPARK_ROOT` ; poser une fois par shell :

```bash
SPARK_ROOT=~/spark        # macOS (INSTALL.md)
SPARK_ROOT=/opt/spark     # Linux (INSTALL-LINUX.md), dans le shell de l'utilisateur spark
```

---

## Installer les skills

Les skills donnent a l'agent la doc de reference. Elles sont embarquees dans le repo templates :

```bash
cd "$SPARK_ROOT/templates/skills"
cp -R spark-* ~/.claude/skills/
```

> Les skills s'installent dans `~/.claude/skills/` et sont disponibles dans toutes les sessions Claude Code. A faire une seule fois par poste.

Les 7 skills n8n (`n8n-workflow-patterns`, `n8n-node-configuration`, etc.) sont fournies automatiquement par le serveur MCP n8n — pas besoin de les installer separement.

---

## Configurer le MCP n8n

Le MCP n8n est lance **a la demande** par Claude Code (via `docker run`, pas dans le compose — ca economise ~512 Mo de RAM permanente). Le script de connexion est fourni par le kit ; il reste a configurer Claude Code.

Pour la base metier `spark`, **pas de MCP** : l'agent passe par des workflows n8n (credentials Postgres `app_rw` ou `app_ro`) et jamais par un acces direct a Postgres.

### Le script wrapper vient du kit

**`infra/scripts/mcp-n8n.sh`** est l'un des scripts de `deploy/scripts/` copies a l'etape 2 des guides (`cp .../deploy/scripts/*.sh infra/scripts/`) : rien a ecrire a la main. Il lit `N8N_API_KEY` dans `infra/.env` (passe au conteneur par `-e N8N_API_KEY`, jamais sur la ligne de commande), rejoint le reseau du projet compose (`<name>_spark`, deduit de `compose.yml`) et lance l'image `ghcr.io/czlonkowski/n8n-mcp`, **figee par tag et digest** comme celles du compose (jamais `:latest`). Verifier qu'il est en place :

```bash
cd "$SPARK_ROOT"
test -x infra/scripts/mcp-n8n.sh && echo "mcp-n8n.sh: OK" || echo "mcp-n8n.sh: ABSENT (refaire l'etape 2 des guides : cp deploy/scripts/*.sh)"
grep -o 'n8n-mcp:[^@"]*' infra/scripts/mcp-n8n.sh     # version figee
```

> Monter la version du MCP = changer la ligne `N8N_MCP_IMAGE` dans `deploy/scripts/mcp-n8n.sh` du kit, puis `deploy/scripts/pin-digests.sh deploy/scripts/mcp-n8n.sh`, puis recopier le script dans `infra/scripts/` (section « Mettre a jour la stack depuis le kit » des guides).

### Creer .mcp.json

Creer `.mcp.json` a la racine du site (`$SPARK_ROOT`, gitignored) — uniquement n8n. C'est un fichier local de Claude Code, pas un fichier d'infra : il reste en heredoc.

```bash
cd "$SPARK_ROOT"
cat > .mcp.json <<'JSON'
{
  "mcpServers": {
    "n8n-mcp": {
      "command": "bash",
      "args": ["infra/scripts/mcp-n8n.sh"]
    }
  }
}
JSON
```

Au demarrage d'une session Claude Code dans ce repo, le MCP n8n apparait automatiquement comme tool provider.

---

## Base metier

La base `spark` se lit et s'ecrit **depuis n8n** : une credential Postgres `app_rw` (ecriture) ou `app_ro` (lecture seule) dans n8n > Credentials, hote `postgres`, port `5432`, base `spark`. Les mots de passe sont ceux du `.env` (`APP_RW_PASSWORD`, `APP_RO_PASSWORD`) ; on les saisit dans n8n, on ne les affiche pas. Ni `app_rw` ni `app_ro` ne creent de table : le schema se modifie avec `spark_owner` (voir [`SECURITY.md`](SECURITY.md) §2.3). Les tables creees par `spark_owner` sont lisibles par `app_ro` et modifiables par `app_rw` sans GRANT manuel.

---

## Resume outillage

| Outil | Type | Ce qu'il fait | Ou il vit |
|-------|------|---------------|-----------|
| [`n8n-mcp`](https://github.com/czlonkowski/n8n-mcp) | MCP server | Lire/ecrire workflows, activer, executer | infra/scripts/mcp-n8n.sh (lance a la demande via `docker run`) |
| `n8n-*` skills (x7) | Reference | Config nodes, patterns workflow, expressions, code JS/Python, validation | fournies par le MCP n8n |
| `CLAUDE.md` | Guide agent | Vocabulaire, principes, conventions | racine du repo |

**Regles** :
- n8n : utiliser le MCP pour agir sur les instances live ; ne jamais `curl` quand le MCP peut le faire.
- Base `spark` : passer par un workflow n8n et une credential `app_rw` / `app_ro` ; jamais de lecture brute du `.env`, jamais le superutilisateur `postgres` pour une application.
- Skills : pour comprendre la syntaxe et les patterns en amont de l'action.

---

## Installer Claude Code

```bash
npm install -g @anthropic-ai/claude-code
```

Puis lancer une premiere fois pour s'authentifier :

```bash
claude
```

Claude Code ouvre le navigateur pour le login Anthropic. Une fois connecte, quitter avec `/exit` — l'authentification est persistante, les lancements suivants n'en auront plus besoin.

---

## Smoke test

Le smoke test est un test de plomberie : il verifie que **n8n et Postgres se parlent** a travers la stack qu'on vient d'installer. Concretement, n8n insere une ligne dans une table temporaire de la base `spark` avec la credential `app_rw`, puis la relit. Le tout prend quelques minutes et se nettoie ensuite. (Le scenario du depot `templates/crash-test/` est encore ecrit pour l'ancien parcours : son adaptation fait partie des lots a venir, voir `ROADMAP.md`.)

Copier le briefing agent depuis le repo templates, puis ouvrir Claude Code :

```bash
cp "$SPARK_ROOT/templates/CLAUDE.md" "$SPARK_ROOT/CLAUDE.md"
cd "$SPARK_ROOT"
claude
```

Claude Code charge le `CLAUDE.md` a la racine et a acces a toute l'arborescence : `infra/` (stack live), `templates/` (methodologie, scripts, skills), `discovery/` (fiches projet).

Premier prompt a coller :

```
Nouveau site Spark, la plomberie est posee (infra/, tunnel, containers up).
Avant de builder quoi que ce soit :
1. Lis templates/GETTING-STARTED.md et templates/CLAUDE.md — c'est ta reference.
2. Verifie ton outillage : skills installes, MCP n8n connecte, credentials Postgres `app_rw` et `app_ro` creees dans n8n.
3. Lance le smoke test n8n → Postgres (insertion puis relecture avec `app_rw`).
Rapport a chaque etape.
```

S'il passe, la stack est operationnelle et l'agent est pret a builder.
