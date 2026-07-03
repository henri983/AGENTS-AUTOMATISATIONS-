#!/usr/bin/env bash
# ============================================================================
# Sauvegarde chiffrée : dump PostgreSQL (métier + n8n) + workflows + .env
# → archive tar.gz chiffrée GPG (symétrique, BACKUP_PASSPHRASE du .env).
# Usage : ./backup.sh [dossier_destination]   (défaut: ./backups)
# Rotation : conserve les 14 dernières sauvegardes.
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a

DEST="${1:-./backups}"
mkdir -p "$DEST"
HORODATAGE="$(date +%Y%m%d_%H%M%S)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo ">> Dump PostgreSQL (base complète : données métier + état n8n)…"
docker compose exec -T postgres pg_dump -U postgres --clean --if-exists secretaire \
  | gzip > "$TMP/secretaire.sql.gz"

echo ">> Copie des workflows et de la configuration…"
cp -r n8n "$TMP/n8n"
cp .env "$TMP/env.backup"
cp docker-compose.yml Caddyfile "$TMP/"

echo ">> Chiffrement (gpg symétrique AES256)…"
ARCHIVE="$DEST/secretaire_${HORODATAGE}.tar.gz.gpg"
tar -czf - -C "$TMP" . \
  | gpg --batch --yes --symmetric --cipher-algo AES256 \
        --passphrase "$BACKUP_PASSPHRASE" -o "$ARCHIVE"
chmod 600 "$ARCHIVE"

# Rotation : 14 sauvegardes max
ls -1t "$DEST"/secretaire_*.tar.gz.gpg 2>/dev/null | tail -n +15 | xargs -r rm -f

echo ">> Sauvegarde OK : $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
echo ">> ATTENTION : sans BACKUP_PASSPHRASE, cette archive est irrécupérable."
echo ">> Copiez l'archive ET la passphrase hors de cette machine."
