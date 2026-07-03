-- ============================================================================
-- TEST 04 — Couche API n8n (fn_api_*)
-- Vérifie le parcours complet tel que l'exécutent les workflows :
-- message entrant (idempotence + rate limit) → contexte IA → réponse →
-- RDV avec erreur métier convertie en JSON → lead → escalade.
-- ============================================================================
\set ON_ERROR_STOP on

-- Chargé normalement par install.sh depuis prompts/*.md (réservé à l'admin)
INSERT INTO prompts_systeme (secteur, contenu) VALUES ('clinique', 'PROMPT TEST CLINIQUE')
ON CONFLICT (secteur) DO NOTHING;

-- Le test 02 sature volontairement le rate limit du tenant dans la même
-- minute : on repart d'un compteur vierge (opération admin).
DELETE FROM rate_limit_compteurs;

SET ROLE secretaire_app;

DO $$
DECLARE
  v_tenant uuid := '11111111-1111-1111-1111-111111111111';
  v_agenda uuid := 'aaaaaaaa-1111-1111-1111-111111111111';
  v_res jsonb;
  v_conv uuid;
  v_ctx jsonb;
  v_jour date;
  v_debut timestamptz;
BEGIN
  -- 1) Message entrant : conversation créée, message enregistré
  v_res := fn_api_message_entrant(v_tenant, 'whatsapp', '+237690000020',
                                  'Fatou Test', 'Bonjour, quels sont vos horaires ?',
                                  'wamid.TEST001');
  IF NOT (v_res->>'rate_ok')::boolean OR NOT (v_res->>'nouveau')::boolean THEN
    RAISE EXCEPTION 'ECHEC: message entrant non accepte: %', v_res;
  END IF;
  v_conv := (v_res->>'conversation_id')::uuid;
  RAISE NOTICE 'OK 04.1 — message entrant accepte (conversation %)', v_conv;

  -- 2) Idempotence : le même webhook rejoué ne crée pas de doublon
  v_res := fn_api_message_entrant(v_tenant, 'whatsapp', '+237690000020',
                                  'Fatou Test', 'Bonjour, quels sont vos horaires ?',
                                  'wamid.TEST001');
  IF (v_res->>'nouveau')::boolean THEN
    RAISE EXCEPTION 'ECHEC: webhook rejoue traite comme nouveau message';
  END IF;
  RAISE NOTICE 'OK 04.2 — webhook rejoue ignore (idempotence sur ref_externe)';

  -- 3) Contexte IA : prompt système, FAQ pertinente, transitions, créneaux
  v_ctx := fn_api_contexte(v_tenant, v_conv, 'quels sont vos horaires', 'cle-de-test');
  IF v_ctx->>'prompt_systeme' IS NULL THEN
    RAISE EXCEPTION 'ECHEC: prompt systeme absent du contexte';
  END IF;
  IF jsonb_array_length(v_ctx->'faq') = 0 THEN
    RAISE EXCEPTION 'ECHEC: FAQ pertinente absente du contexte';
  END IF;
  IF jsonb_array_length(v_ctx->'transitions_autorisees') = 0 THEN
    RAISE EXCEPTION 'ECHEC: transitions autorisees absentes';
  END IF;
  IF jsonb_array_length(v_ctx->'creneaux_disponibles') = 0 THEN
    RAISE EXCEPTION 'ECHEC: aucun creneau disponible dans le contexte';
  END IF;
  RAISE NOTICE 'OK 04.3 — contexte IA complet (FAQ: %, creneaux: %)',
    jsonb_array_length(v_ctx->'faq'), jsonb_array_length(v_ctx->'creneaux_disponibles');

  -- 4) Réponse sortante avec transition accueil -> faq
  v_res := fn_api_repondre(v_tenant, v_conv, 'faq',
                           'Nous sommes ouverts du lundi au jeudi de 8h a 17h.', 'whatsapp');
  IF NOT (v_res->>'ok')::boolean OR v_res->>'etat' <> 'faq' THEN
    RAISE EXCEPTION 'ECHEC: reponse sortante: %', v_res;
  END IF;
  RAISE NOTICE 'OK 04.4 — reponse enregistree, etat -> faq';

  -- 5) RDV via l'API : réservation OK puis conflit converti en JSON (pas d'exception)
  v_debut := ((v_ctx->'creneaux_disponibles'->0->>'debut'))::timestamptz;
  PERFORM fn_transition_etat(v_conv, 'rdv');
  v_res := fn_api_rdv(v_tenant, v_conv, 'reserver', v_agenda, 'Fatou Test',
                      '+237690000020', 'consultation', v_debut, v_debut + interval '30 minutes');
  IF NOT (v_res->>'ok')::boolean THEN
    RAISE EXCEPTION 'ECHEC: reservation API: %', v_res;
  END IF;
  v_res := fn_api_rdv(v_tenant, v_conv, 'reserver', v_agenda, 'Autre Patient',
                      '+237690000021', 'consultation', v_debut, v_debut + interval '30 minutes');
  IF (v_res->>'ok')::boolean OR v_res->>'erreur' <> 'creneau_indisponible' THEN
    RAISE EXCEPTION 'ECHEC: conflit non converti en erreur JSON: %', v_res;
  END IF;
  RAISE NOTICE 'OK 04.5 — RDV reserve, conflit renvoye en JSON (creneau_indisponible)';

  -- 6) Lead : upsert progressif et score
  v_res := fn_api_lead(v_tenant, v_conv, '{"nom":"Fatou Test","telephone":"+237690000020"}');
  IF NOT (v_res->>'ok')::boolean OR (v_res->>'qualifie')::boolean THEN
    RAISE EXCEPTION 'ECHEC: lead partiel marque qualifie: %', v_res;
  END IF;
  v_res := fn_api_lead(v_tenant, v_conv, '{"besoin":"consultation generale","urgence":"ce_mois"}');
  IF NOT (v_res->>'qualifie')::boolean OR (v_res->>'score')::int <= 0 THEN
    RAISE EXCEPTION 'ECHEC: lead complet non qualifie: %', v_res;
  END IF;
  RAISE NOTICE 'OK 04.6 — lead qualifie progressivement (score %)', v_res->>'score';

  -- 7) Escalade : ticket + coordonnées humaines renvoyées pour notification
  v_res := fn_api_escalader(v_tenant, v_conv, 'demande_humain',
                            'Le patient souhaite parler a un humain.');
  IF NOT (v_res->>'ok')::boolean
     OR v_res->'contact_escalade'->>'email' IS NULL THEN
    RAISE EXCEPTION 'ECHEC: escalade API: %', v_res;
  END IF;
  RAISE NOTICE 'OK 04.7 — escalade creee, contact humain renvoye (%)',
    v_res->'contact_escalade'->>'email';

  -- 8) Santé des canaux
  IF fn_api_sante_canal('whatsapp', false) <> 1 OR fn_api_sante_canal('whatsapp', false) <> 2 THEN
    RAISE EXCEPTION 'ECHEC: compteur echecs canaux';
  END IF;
  IF fn_api_sante_canal('whatsapp', true) <> 0 THEN
    RAISE EXCEPTION 'ECHEC: reset compteur echecs apres succes';
  END IF;
  RAISE NOTICE 'OK 04.8 — suivi de sante des canaux (echecs consecutifs + reset)';

  RAISE NOTICE 'TEST 04: 8/8 assertions passees';
END $$;

RESET ROLE;
