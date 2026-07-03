#!/usr/bin/env bash
# ============================================================================
# Onboarding d'un nouveau client (tenant) en < 30 minutes.
# Usage interactif : ./onboard_tenant.sh
# Usage fichier    : ./onboard_tenant.sh chemin/vers/tenant.json
#   (format JSON : voir config/tenant.exemple.json — le même format que
#    l'export, donc un tenant s'exporte/réimporte à l'identique)
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a

PSQL="docker compose exec -T postgres psql -U postgres -d secretaire -v ON_ERROR_STOP=1 -q"

if [[ $# -ge 1 ]]; then
  FICHIER="$1"
else
  # --- Mode interactif -------------------------------------------------------
  echo "== Onboarding d'un nouveau tenant =="
  read -rp "Slug (minuscules, tirets, ex. clinique-sainte-marie) : " SLUG
  read -rp "Nom affiché : " NOM
  read -rp "Secteur (clinique|immobilier|ecole) : " SECTEUR
  read -rp "Fuseau horaire [Africa/Douala] : " FUSEAU_T; FUSEAU_T="${FUSEAU_T:-Africa/Douala}"
  read -rp "Email d'escalade humaine : " EMAIL_ESC
  read -rp "Nom du premier agenda (ex. Dr Mballa) : " AGENDA
  read -rp "Durée d'un créneau en minutes [30] : " DUREE; DUREE="${DUREE:-30}"
  read -rp "WhatsApp phone_number_id (vide si pas encore) : " WA_ID
  read -rsp "WhatsApp token permanent (vide si pas encore) : " WA_TOKEN; echo
  read -rp "Fichier CSV base de connaissances 'question;réponse;tags' (vide = aucun) : " CSV_FAQ

  FICHIER="$(mktemp)"
  trap 'rm -f "$FICHIER"' EXIT
  python3 - "$FICHIER" <<PYEOF
import json, sys, csv, os
faq = []
csv_path = """${CSV_FAQ}""".strip()
if csv_path and os.path.exists(csv_path):
    with open(csv_path, newline='', encoding='utf-8') as f:
        for row in csv.reader(f, delimiter=';'):
            if len(row) >= 2:
                faq.append({"question": row[0], "reponse": row[1],
                            "tags": [t.strip() for t in (row[2] if len(row) > 2 else '').split(',') if t.strip()]})
doc = {
  "tenant": {
    "slug": """${SLUG}""", "nom": """${NOM}""", "secteur": """${SECTEUR}""",
    "fuseau": """${FUSEAU_T}""",
    "horaires": {"lun": [["08:00","12:00"],["14:00","17:00"]],
                 "mar": [["08:00","12:00"],["14:00","17:00"]],
                 "mer": [["08:00","12:00"],["14:00","17:00"]],
                 "jeu": [["08:00","12:00"],["14:00","17:00"]],
                 "ven": [["08:00","12:00"]]},
    "regles_metier": {}, "contact_escalade": {"email": """${EMAIL_ESC}"""},
    "seuil_confiance_faq": 0.05, "rate_limit_msg_par_min": 20
  },
  "agendas": [{"nom": """${AGENDA}""", "duree_creneau_min": int("""${DUREE}""" or 30)}],
  "canaux": ([{"canal": "whatsapp", "identifiant_externe": """${WA_ID}"""}] if """${WA_ID}""" else []),
  "secrets": ({"whatsapp_token": """${WA_TOKEN}"""} if """${WA_TOKEN}""" else {}),
  "base_connaissances": faq
}
json.dump(doc, open(sys.argv[1], 'w'), ensure_ascii=False, indent=2)
PYEOF
  echo ">> Modifiez les horaires par défaut ensuite si besoin (UPDATE tenants SET horaires=...)."
fi

# --- Import du JSON (mode fichier ET fin du mode interactif) -------------------
echo ">> Import du tenant depuis ${FICHIER}…"
CONTENU="$(cat "$FICHIER")"
$PSQL -v doc="$CONTENU" -v cle="$APP_ENCRYPTION_KEY" <<'SQL'
-- Les variables psql ne s'interpolent pas dans un bloc DO $$ :
-- on passe par des variables de session.
SELECT set_config('import.doc', :'doc', false);
SELECT set_config('import.cle', :'cle', false);
DO $$
DECLARE
  v_doc jsonb := current_setting('import.doc')::jsonb;
  v_cle text := current_setting('import.cle');
  v_tenant_id uuid;
  v_item jsonb;
  v_secret record;
BEGIN
  INSERT INTO tenants (slug, nom, secteur, fuseau, horaires, regles_metier,
                       contact_escalade, seuil_confiance_faq, rate_limit_msg_par_min)
  VALUES (v_doc->'tenant'->>'slug', v_doc->'tenant'->>'nom',
          (v_doc->'tenant'->>'secteur')::secteur_activite,
          COALESCE(v_doc->'tenant'->>'fuseau', 'Europe/Paris'),
          COALESCE(v_doc->'tenant'->'horaires', '{}'),
          COALESCE(v_doc->'tenant'->'regles_metier', '{}'),
          COALESCE(v_doc->'tenant'->'contact_escalade', '{}'),
          COALESCE((v_doc->'tenant'->>'seuil_confiance_faq')::numeric, 0.05),
          COALESCE((v_doc->'tenant'->>'rate_limit_msg_par_min')::int, 20))
  ON CONFLICT (slug) DO UPDATE SET
    nom = EXCLUDED.nom, fuseau = EXCLUDED.fuseau, horaires = EXCLUDED.horaires,
    regles_metier = EXCLUDED.regles_metier, contact_escalade = EXCLUDED.contact_escalade,
    seuil_confiance_faq = EXCLUDED.seuil_confiance_faq,
    rate_limit_msg_par_min = EXCLUDED.rate_limit_msg_par_min
  RETURNING id INTO v_tenant_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(COALESCE(v_doc->'agendas', '[]')) LOOP
    INSERT INTO agendas (tenant_id, nom, duree_creneau_min)
    SELECT v_tenant_id, v_item->>'nom', COALESCE((v_item->>'duree_creneau_min')::int, 30)
    WHERE NOT EXISTS (SELECT 1 FROM agendas WHERE tenant_id = v_tenant_id AND nom = v_item->>'nom');
  END LOOP;

  FOR v_item IN SELECT * FROM jsonb_array_elements(COALESCE(v_doc->'canaux', '[]')) LOOP
    INSERT INTO tenant_canaux (tenant_id, canal, identifiant_externe, config)
    VALUES (v_tenant_id, (v_item->>'canal')::canal_type, v_item->>'identifiant_externe',
            COALESCE(v_item->'config', '{}'))
    ON CONFLICT (canal, identifiant_externe) DO NOTHING;
  END LOOP;

  FOR v_item IN SELECT * FROM jsonb_array_elements(COALESCE(v_doc->'base_connaissances', '[]')) LOOP
    INSERT INTO base_connaissances (tenant_id, question, reponse, tags)
    SELECT v_tenant_id, v_item->>'question', v_item->>'reponse',
           COALESCE(ARRAY(SELECT jsonb_array_elements_text(v_item->'tags')), '{}')
    WHERE NOT EXISTS (SELECT 1 FROM base_connaissances
                      WHERE tenant_id = v_tenant_id AND question = v_item->>'question');
  END LOOP;

  -- Secrets : chiffrés au repos avec la clé applicative
  PERFORM set_config('app.tenant_id', v_tenant_id::text, true);
  FOR v_secret IN SELECT key AS k, value AS v FROM jsonb_each_text(COALESCE(v_doc->'secrets', '{}')) LOOP
    PERFORM fn_set_secret(v_secret.k, v_secret.v, v_cle);
  END LOOP;

  INSERT INTO audit_log (tenant_id, acteur, action, details)
  VALUES (v_tenant_id, 'systeme', 'tenant_onboarde',
          jsonb_build_object('slug', v_doc->'tenant'->>'slug'));

  RAISE NOTICE 'Tenant % pret (id %)', v_doc->'tenant'->>'slug', v_tenant_id;
END $$;
SQL

echo ""
echo ">> Tenant importé. Dernières étapes côté Meta (si WhatsApp) :"
echo "   - Webhook URL : https://${DOMAINE}/webhook/secretaire/whatsapp"
echo "   - Verify token : ${WHATSAPP_VERIFY_TOKEN}"
echo "   - S'abonner au champ 'messages' de l'app WhatsApp Business"
echo ">> Formulaire web : POST https://${DOMAINE}/webhook/secretaire/formulaire"
echo "   avec {token, nom, email, message} — token = identifiant_externe du canal."
