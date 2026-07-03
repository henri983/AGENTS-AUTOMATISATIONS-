#!/usr/bin/env bash
# ============================================================================
# Mise à jour avec rollback automatique :
#   1. sauvegarde chiffrée complète
#   2. git pull (si repo) + docker compose pull
#   3. migrations + redémarrage
#   4. healthcheck — s'il échoue : restauration de la sauvegarde de l'étape 1
# Usage : ./update.sh
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== 1/4 Sauvegarde de sécurité =="
./scripts/backup.sh ./backups/avant_update
SAUVEGARDE="$(ls -1t ./backups/avant_update/secretaire_*.tar.gz.gpg | head -1)"
echo ">> Point de restauration : $SAUVEGARDE"

echo "== 2/4 Récupération des mises à jour =="
if git rev-parse --git-dir >/dev/null 2>&1; then
  git pull --ff-only || echo ">> git pull impossible (modifications locales ?) — on continue avec le code local"
fi
docker compose pull

echo "== 3/4 Redéploiement + migrations =="
docker compose up -d
sleep 5
for m in db/0*.sql; do
  docker compose exec -T postgres psql -U postgres -d secretaire -v ON_ERROR_STOP=1 -q < "$m"
done

echo "== 4/4 Vérification =="
sleep 10
if ./scripts/healthcheck.sh; then
  echo ">> Mise à jour réussie."
  exit 0
fi

echo ""
echo "!! Healthcheck en échec — ROLLBACK vers $SAUVEGARDE"
./scripts/restore.sh "$SAUVEGARDE"
echo "!! Rollback effectué. Vérifiez les logs : docker compose logs --tail 100"
exit 1
