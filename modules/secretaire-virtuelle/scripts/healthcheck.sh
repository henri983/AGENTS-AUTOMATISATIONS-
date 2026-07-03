#!/usr/bin/env bash
# ============================================================================
# Healthcheck du module : conteneurs, base, n8n, HTTPS, santé des canaux,
# retard de relances, escalades non prises en charge.
# Usage : ./healthcheck.sh [--alerte]
#   --alerte : envoie un email (via sendmail du système ou msmtp) si KO.
# Code retour : 0 = tout va bien, 1 = au moins un problème.
# Pensé pour cron : */5 * * * * /opt/secretaire/scripts/healthcheck.sh --alerte
# ============================================================================
set -uo pipefail
cd "$(dirname "$0")/.."
set -a; source .env 2>/dev/null; set +a

PROBLEMES=()
ok()  { echo "  [OK] $1"; }
ko()  { echo "  [KO] $1"; PROBLEMES+=("$1"); }

echo "== Healthcheck Secrétaire Virtuelle — $(date -Is) =="

# 1. Conteneurs
for c in secretaire_postgres secretaire_n8n secretaire_caddy; do
  etat="$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null || echo absent)"
  [[ "$etat" == "running" ]] && ok "conteneur $c" || ko "conteneur $c ($etat)"
done

# 2. PostgreSQL répond + RLS toujours active (défense en profondeur)
if docker compose exec -T postgres pg_isready -U postgres -d secretaire >/dev/null 2>&1; then
  ok "postgresql répond"
  rls="$(docker compose exec -T postgres psql -U postgres -d secretaire -tAc \
    "SELECT count(*) FROM pg_class c JOIN pg_policies p ON p.tablename = c.relname WHERE c.relrowsecurity" 2>/dev/null)"
  [[ "${rls:-0}" -gt 0 ]] && ok "row level security active" || ko "RLS INACTIVE — isolation tenants compromise"
else
  ko "postgresql injoignable"
fi

# 3. n8n healthz
if docker compose exec -T n8n wget -qO- http://localhost:5678/healthz 2>/dev/null | grep -q ok; then
  ok "n8n healthz"
else
  ko "n8n healthz KO"
fi

# 4. HTTPS public (uniquement si le domaine résout)
if [[ -n "${DOMAINE:-}" ]] && getent hosts "$DOMAINE" >/dev/null 2>&1; then
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://${DOMAINE}/healthz" || echo 000)"
  [[ "$code" == "200" ]] && ok "https://${DOMAINE} ($code)" || ko "https://${DOMAINE} répond $code"
else
  echo "  [--] HTTPS non testé (domaine non résolu — normal hors production)"
fi

# 5. Canaux en panne (>= 3 échecs consécutifs signalés par les workflows)
pannes="$(docker compose exec -T postgres psql -U postgres -d secretaire -tAc \
  "SELECT string_agg(canal || ' (' || echecs_consecutifs || ' échecs)', ', ')
   FROM canaux_sante WHERE echecs_consecutifs >= 3" 2>/dev/null | tr -d ' \n')"
[[ -z "$pannes" ]] && ok "canaux d'envoi" || ko "canaux en panne: $pannes"

# 6. Relances en retard (> 1h après échéance = le workflow 04 ne tourne plus ?)
retard="$(docker compose exec -T postgres psql -U postgres -d secretaire -tAc \
  "SELECT count(*) FROM relances WHERE statut='planifiee' AND echeance < now() - interval '1 hour'" 2>/dev/null | tr -d ' \n')"
[[ "${retard:-0}" == "0" ]] && ok "relances à l'heure" || ko "$retard relance(s) en retard de plus d'1h"

# 7. Escalades ouvertes depuis plus de 2h sans prise en charge
esc="$(docker compose exec -T postgres psql -U postgres -d secretaire -tAc \
  "SELECT count(*) FROM escalades WHERE statut='ouverte' AND cree_le < now() - interval '2 hours'" 2>/dev/null | tr -d ' \n')"
[[ "${esc:-0}" == "0" ]] && ok "escalades prises en charge" || ko "$esc escalade(s) sans réponse humaine depuis 2h"

echo ""
if [[ ${#PROBLEMES[@]} -eq 0 ]]; then
  echo "RÉSULTAT : sain."
  exit 0
fi

echo "RÉSULTAT : ${#PROBLEMES[@]} problème(s)."
if [[ "${1:-}" == "--alerte" && -n "${EMAIL_ACME:-}" ]]; then
  {
    echo "Subject: [ALERTE] Secretaire Virtuelle — ${#PROBLEMES[@]} probleme(s)"
    echo "To: ${EMAIL_ACME}"
    echo ""
    printf '%s\n' "${PROBLEMES[@]}"
  } | sendmail "${EMAIL_ACME}" 2>/dev/null \
    || echo "(envoi d'alerte impossible : sendmail absent — configurer msmtp ou un cron externe)"
fi
exit 1
