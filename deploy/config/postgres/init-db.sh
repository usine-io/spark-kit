#!/bin/bash
# deploy/config/postgres/init-db.sh — cree les bases, les roles et leurs droits.
# Execute par l'image postgres au PREMIER demarrage seulement (volume vide) : il ne rejoue
# jamais sur un volume existant. Changer un mot de passe ensuite = ALTER ROLE ... PASSWORD.
#
# Bases et roles :
#   n8n   (base n8n)    proprietaire de sa base, seul a s'y connecter.
#   spark (base spark)  base metier du site. Proprietaire : spark_owner (migrations, DDL).
#     spark_owner  cree et modifie les tables ; ses mots de passe ne servent pas aux applications.
#     app_rw       SELECT, INSERT, UPDATE, DELETE ; aucun DDL (ni CREATE, ni DROP, ni ALTER).
#     app_ro       SELECT seul.
#   Les tables et sequences creees PLUS TARD par spark_owner sont accordees a app_rw et app_ro
#   par ALTER DEFAULT PRIVILEGES : aucun GRANT manuel apres une migration.
#   PUBLIC n'a ni CONNECT ni TEMP sur n8n et spark, ni CREATE sur le schema public de spark.
#   app_rw et app_ro ont un statement_timeout : une requete qui s'emballe est coupee.
set -euo pipefail

: "${N8N_DB_PASSWORD:?N8N_DB_PASSWORD manquant (lu depuis .env par le compose)}"
: "${SPARK_OWNER_PASSWORD:?SPARK_OWNER_PASSWORD manquant (lu depuis .env par le compose)}"
: "${APP_RW_PASSWORD:?APP_RW_PASSWORD manquant (lu depuis .env par le compose)}"
: "${APP_RO_PASSWORD:?APP_RO_PASSWORD manquant (lu depuis .env par le compose)}"

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<-EOSQL
    CREATE ROLE n8n LOGIN PASSWORD '${N8N_DB_PASSWORD}';
    CREATE DATABASE n8n OWNER n8n;
    REVOKE CONNECT, TEMPORARY ON DATABASE n8n FROM PUBLIC;
    GRANT CONNECT ON DATABASE n8n TO n8n;

    CREATE ROLE spark_owner LOGIN PASSWORD '${SPARK_OWNER_PASSWORD}';
    CREATE ROLE app_rw LOGIN PASSWORD '${APP_RW_PASSWORD}';
    CREATE ROLE app_ro LOGIN PASSWORD '${APP_RO_PASSWORD}';
    ALTER ROLE app_rw SET statement_timeout = '30s';
    ALTER ROLE app_ro SET statement_timeout = '30s';

    CREATE DATABASE spark OWNER spark_owner;
    REVOKE CONNECT, TEMPORARY ON DATABASE spark FROM PUBLIC;
    GRANT CONNECT ON DATABASE spark TO spark_owner, app_rw, app_ro;
EOSQL

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname spark <<-EOSQL
    REVOKE ALL ON SCHEMA public FROM PUBLIC;
    GRANT USAGE, CREATE ON SCHEMA public TO spark_owner;
    GRANT USAGE ON SCHEMA public TO app_rw, app_ro;

    ALTER DEFAULT PRIVILEGES FOR ROLE spark_owner IN SCHEMA public
        GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app_rw;
    ALTER DEFAULT PRIVILEGES FOR ROLE spark_owner IN SCHEMA public
        GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO app_rw;
    ALTER DEFAULT PRIVILEGES FOR ROLE spark_owner IN SCHEMA public
        GRANT SELECT ON TABLES TO app_ro;
    ALTER DEFAULT PRIVILEGES FOR ROLE spark_owner IN SCHEMA public
        GRANT SELECT ON SEQUENCES TO app_ro;
EOSQL
