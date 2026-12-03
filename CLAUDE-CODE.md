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

Les skills de reference n8n (patterns de workflows, configuration des nodes, expressions) ne sont plus fournies par le kit depuis le retrait du MCP n8n : les installer separement si on le souhaite, elles ne sont pas necessaires a `n8n-api.sh`.

---

## Piloter n8n : `infra/scripts/n8n-api.sh`

L'agent agit sur n8n par **l'API publique de n8n**, avec un seul outil en ligne de commande fourni par le kit (copie a l'etape 2 des guides avec les autres scripts). Il tourne **sur le serveur**, lit `N8N_API_KEY` dans `infra/.env` sans jamais l'afficher, et passe par Caddy en local : rien ne sort sur Internet. Il remplace le serveur MCP n8n, retire du kit (une image et un conteneur de moins, aucune configuration `.mcp.json`).

```bash
cd "$SPARK_ROOT"
infra/scripts/n8n-api.sh workflows                         # id, actif, nom
infra/scripts/n8n-api.sh get 'executions?limit=5'          # dernieres executions
infra/scripts/n8n-api.sh post workflows workflow.json      # creer un workflow depuis un fichier
infra/scripts/n8n-api.sh post workflows/<id>/activate      # publier
infra/scripts/n8n-api.sh --help                            # toutes les commandes
```

Claude Code peut tourner sur le serveur (dans `$SPARK_ROOT`) ou sur un poste d'administration : il appelle alors le meme script a distance (`ssh <serveur> /opt/spark/infra/scripts/n8n-api.sh ...`). Dans les deux cas, la cle reste sur le serveur.

---

## Base metier

La base `spark` se lit et s'ecrit **depuis n8n** : une credential Postgres `app_rw` (ecriture) ou `app_ro` (lecture seule), hote `postgres`, port `5432`, base `spark`. Le kit les cree sans afficher les mots de passe (lus dans le `.env`) :

```bash
infra/scripts/n8n-api.sh credential-postgres spark-app-rw app_rw
infra/scripts/n8n-api.sh credential-postgres spark-app-ro app_ro
```

Rejouer une commande ne cree pas de doublon (« deja present : rien a faire »). Ni `app_rw` ni `app_ro` ne creent de table : le schema se modifie avec `spark_owner` (voir [`SECURITY.md`](SECURITY.md) §2.3). Les tables creees par `spark_owner` sont lisibles par `app_ro` et modifiables par `app_rw` sans GRANT manuel.

---

## Resume outillage

| Outil | Type | Ce qu'il fait | Ou il vit |
|-------|------|---------------|-----------|
| `n8n-api.sh` | Script du kit | Lire/ecrire workflows, publier, lire les executions, creer les credentials Postgres | infra/scripts/ (sur le serveur) |
| `CLAUDE.md` | Guide agent | Vocabulaire, principes, conventions | racine du repo |

**Regles** :
- n8n : passer par `infra/scripts/n8n-api.sh` ; jamais de `curl` avec la cle API ecrite en clair, jamais d'affichage du `.env`.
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
2. Verifie ton outillage : skills installes, `infra/scripts/n8n-api.sh workflows` repond, credentials Postgres `app_rw` et `app_ro` creees dans n8n (`n8n-api.sh credential-postgres`).
3. Lance le smoke test n8n → Postgres (insertion puis relecture avec `app_rw`).
Rapport a chaque etape.
```

S'il passe, la stack est operationnelle et l'agent est pret a builder.
