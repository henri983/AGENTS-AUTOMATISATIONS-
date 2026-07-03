#!/usr/bin/env bash
# ============================================================================
# Installation du module Secrétaire Virtuelle IA
# - Génère les secrets manquants dans .env
# - Démarre la stack (Postgres + n8n + Caddy)
# - Applique les migrations, fixe le mot de passe du rôle applicatif
# - Charge les prompts système (garde-fous + secteur) dans la base
# Idempotent : relançable sans casser l'existant.
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

ENV_FILE=".env"
[[ -f "$ENV_FILE" ]] || { cp .env.example "$ENV_FILE"; echo ">> .env créé depuis .env.example — renseignez DOMAINE/EMAIL_ACME/SMTP_FROM"; }

# --- Génération des secrets manquants ---------------------------------------
gen() { openssl rand -hex 32; }
ensure_secret() {
  local cle="$1"
  if ! grep -qE "^${cle}=.+" "$ENV_FILE"; then
    sed -i "s|^${cle}=.*|${cle}=$(gen)|" "$ENV_FILE"
    echo ">> ${cle} généré"
  fi
}
for s in POSTGRES_ADMIN_PASSWORD POSTGRES_APP_PASSWORD N8N_ENCRYPTION_KEY \
         APP_ENCRYPTION_KEY BACKUP_PASSPHRASE WHATSAPP_VERIFY_TOKEN; do
  ensure_secret "$s"
done
chmod 600 "$ENV_FILE"
set -a; source "$ENV_FILE"; set +a

# --- Démarrage de la stack ----------------------------------------------------
echo ">> Démarrage docker compose…"
docker compose up -d
echo ">> Attente de PostgreSQL…"
for i in $(seq 1 30); do
  docker compose exec -T postgres pg_isready -U postgres -d secretaire >/dev/null 2>&1 && break
  sleep 2
done

PSQL="docker compose exec -T postgres psql -U postgres -d secretaire -v ON_ERROR_STOP=1"

# --- Migrations (rejouables) ---------------------------------------------------
echo ">> Application des migrations db/0*.sql…"
for m in db/0*.sql; do
  echo "   -> $m"
  $PSQL -q < "$m"
done

# --- Mot de passe réel du rôle applicatif --------------------------------------
$PSQL -qc "ALTER ROLE secretaire_app WITH PASSWORD '${POSTGRES_APP_PASSWORD}';"

# --- Chargement des prompts système (garde-fous + secteur) ----------------------
echo ">> Chargement des prompts système…"
for secteur in clinique immobilier ecole; do
  contenu="$(cat prompts/garde_fous_communs.md "prompts/system_${secteur}.md")"
  docker compose exec -T postgres psql -U postgres -d secretaire -v ON_ERROR_STOP=1 -q \
    -v contenu="$contenu" \
    -c "INSERT INTO prompts_systeme (secteur, contenu) VALUES ('${secteur}', :'contenu')
        ON CONFLICT (secteur) DO UPDATE SET contenu = EXCLUDED.contenu, maj_le = now();"
done

echo ""
echo "=================================================================="
echo "Installation terminée."
echo "Étapes manuelles restantes (une seule fois) :"
echo "  1. Ouvrir https://${DOMAINE} et créer le compte propriétaire n8n"
echo "  2. Créer les credentials n8n :"
echo "     - 'Postgres Secretaire'        (host=postgres, db=secretaire,"
echo "        user=secretaire_app, mdp=POSTGRES_APP_PASSWORD du .env)"
echo "     - 'Anthropic API (x-api-key)'  (Header Auth: x-api-key = votre clé)"
echo "     - 'SMTP Secretaire'            (votre serveur SMTP)"
echo "  3. Importer les 5 workflows n8n/workflows/*.json puis lier les"
echo "     nœuds 'Sous-workflow' (voir docs/ONBOARDING.md)"
echo "  4. Onboarder le premier client : scripts/onboard_tenant.sh"
echo "=================================================================="
