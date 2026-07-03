#!/usr/bin/env bash
# ============================================================================
# Exporte un tenant (config + base de connaissances + règles métier) en JSON
# portable, réimportable tel quel via onboard_tenant.sh sur une autre machine.
# Les secrets NE SONT PAS exportés (ils sont chiffrés avec la clé locale) —
# ils sont à ressaisir à l'import, c'est volontaire.
# Usage : ./export_tenant.sh <slug> [fichier_sortie.json]
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

SLUG="${1:?usage: export_tenant.sh <slug> [sortie.json]}"
SORTIE="${2:-tenant_${SLUG}_$(date +%Y%m%d).json}"

docker compose exec -T postgres psql -U postgres -d secretaire -tA \
  -v slug="$SLUG" <<'SQL' > "$SORTIE"
SELECT jsonb_pretty(jsonb_build_object(
  'tenant', (SELECT jsonb_build_object(
      'slug', slug, 'nom', nom, 'secteur', secteur, 'fuseau', fuseau,
      'horaires', horaires, 'regles_metier', regles_metier,
      'contact_escalade', contact_escalade,
      'seuil_confiance_faq', seuil_confiance_faq,
      'rate_limit_msg_par_min', rate_limit_msg_par_min)
    FROM tenants WHERE slug = :'slug'),
  'agendas', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'nom', a.nom, 'duree_creneau_min', a.duree_creneau_min,
      'fournisseur', a.fournisseur, 'ref_externe', a.ref_externe)), '[]')
    FROM agendas a JOIN tenants t ON t.id = a.tenant_id WHERE t.slug = :'slug'),
  'canaux', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'canal', c.canal, 'identifiant_externe', c.identifiant_externe, 'config', c.config)), '[]')
    FROM tenant_canaux c JOIN tenants t ON t.id = c.tenant_id WHERE t.slug = :'slug'),
  'secrets', '{}'::jsonb,
  'base_connaissances', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'question', b.question, 'reponse', b.reponse, 'tags', to_jsonb(b.tags))), '[]')
    FROM base_connaissances b JOIN tenants t ON t.id = b.tenant_id
    WHERE t.slug = :'slug' AND b.actif)
));
SQL

if [[ ! -s "$SORTIE" ]] || grep -q '"tenant": null' "$SORTIE"; then
  rm -f "$SORTIE"
  echo "Tenant '$SLUG' introuvable." >&2
  exit 1
fi
echo ">> Export : $SORTIE"
echo ">> Rappel : les secrets (token WhatsApp…) sont à ressaisir à l'import."
