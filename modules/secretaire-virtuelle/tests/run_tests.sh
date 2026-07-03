#!/usr/bin/env bash
# ============================================================================
# Suite de tests du module Secrétaire Virtuelle IA
# - Par défaut : démarre un PostgreSQL éphémère (cluster local jetable),
#   applique schéma + seed, exécute les tests, détruit le cluster.
# - Avec PG_URL défini : utilise l'instance fournie (ex. le conteneur Docker
#   du déploiement) SANS la détruire — les tests créent leurs propres données.
# Usage : ./run_tests.sh [--keep]
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")"

KEEP=false
[[ "${1:-}" == "--keep" ]] && KEEP=true

DB_DIR="$(mktemp -d /tmp/secretaire_test_pg.XXXXXX)"
PORT=54329
EPHEMERAL=false

cleanup() {
  if $EPHEMERAL && ! $KEEP; then
    ${AS_PG:-} "${PGBIN:-}/pg_ctl" -D "$DB_DIR/data" stop -m immediate >/dev/null 2>&1 || true
    rm -rf "$DB_DIR"
  fi
}
trap cleanup EXIT

if [[ -z "${PG_URL:-}" ]]; then
  EPHEMERAL=true
  PGBIN="$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1)"
  export PATH="$PGBIN:$PATH"
  # postgres refuse de tourner en root : on délègue à l'utilisateur postgres
  AS_PG=""
  if [[ $EUID -eq 0 ]]; then
    AS_PG="runuser -u postgres --"
    chown -R postgres "$DB_DIR"
  fi
  echo "== Cluster PostgreSQL éphémère ($PGBIN, port $PORT) =="
  $AS_PG "$PGBIN/initdb" -D "$DB_DIR/data" -U postgres --auth=trust --encoding=UTF8 --locale=C.UTF-8 >/dev/null
  $AS_PG "$PGBIN/pg_ctl" -D "$DB_DIR/data" -o "-p $PORT -k $DB_DIR -c listen_addresses=''" -l "$DB_DIR/pg.log" start >/dev/null
  PG_URL="postgresql://postgres@/secretaire?host=$DB_DIR&port=$PORT"
  psql "postgresql://postgres@/postgres?host=$DB_DIR&port=$PORT" -qc "CREATE DATABASE secretaire" >/dev/null
fi

echo "== Application des migrations (db/0*.sql) =="
for m in ../db/0*.sql; do
  echo "   -> $m"
  psql "$PG_URL" -v ON_ERROR_STOP=1 -q -f "$m"
done

FAILED=0
for t in test_*.sql; do
  echo ""
  echo "======================================================================"
  echo "== $t"
  echo "======================================================================"
  if psql "$PG_URL" -v ON_ERROR_STOP=1 -q -f "$t"; then
    echo ">> $t : PASSÉ"
  else
    echo ">> $t : ÉCHEC"
    FAILED=1
  fi
done

echo ""
if [[ $FAILED -eq 0 ]]; then
  echo "RÉSULTAT GLOBAL : tous les tests sont passés."
else
  echo "RÉSULTAT GLOBAL : au moins un test a échoué." >&2
fi
exit $FAILED
