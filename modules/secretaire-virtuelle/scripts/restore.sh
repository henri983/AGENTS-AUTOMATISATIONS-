#!/usr/bin/env bash
# ============================================================================
# Restauration depuis une sauvegarde chiffrée produite par backup.sh.
# Usage : ./restore.sh chemin/vers/secretaire_YYYYMMDD_HHMMSS.tar.gz.gpg
# La passphrase est lue depuis BACKUP_PASSPHRASE (.env) ou demandée.
# DESTRUCTIF : remplace la base actuelle (une sauvegarde de précaution est
# faite avant).
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

ARCHIVE="${1:?usage: restore.sh <archive.tar.gz.gpg>}"
[[ -f "$ARCHIVE" ]] || { echo "archive introuvable: $ARCHIVE" >&2; exit 1; }

if [[ -f .env ]]; then set -a; source .env; set +a; fi
if [[ -z "${BACKUP_PASSPHRASE:-}" ]]; then
  read -rsp "Passphrase de la sauvegarde : " BACKUP_PASSPHRASE; echo
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo ">> Déchiffrement et extraction…"
gpg --batch --yes --decrypt --passphrase "$BACKUP_PASSPHRASE" "$ARCHIVE" \
  | tar -xzf - -C "$TMP"
[[ -f "$TMP/secretaire.sql.gz" ]] || { echo "archive invalide (dump absent)" >&2; exit 1; }

# .env absent (machine neuve) : restaurer celui de la sauvegarde d'abord
if [[ ! -f .env ]]; then
  cp "$TMP/env.backup" .env && chmod 600 .env
  set -a; source .env; set +a
  echo ">> .env restauré depuis la sauvegarde"
fi

echo ">> Sauvegarde de précaution de l'état actuel…"
docker compose up -d postgres
sleep 3
./scripts/backup.sh ./backups/avant_restore || echo "   (pas d'état antérieur à sauvegarder)"

echo ">> Arrêt de n8n pendant la restauration…"
docker compose stop n8n

echo ">> Restauration de la base…"
gunzip -c "$TMP/secretaire.sql.gz" \
  | docker compose exec -T postgres psql -U postgres -d secretaire -v ON_ERROR_STOP=0 -q

echo ">> Restauration des workflows exportés…"
rm -rf n8n && cp -r "$TMP/n8n" n8n

echo ">> Redémarrage complet…"
docker compose up -d

echo ">> Restauration terminée. Vérifier avec scripts/healthcheck.sh"
