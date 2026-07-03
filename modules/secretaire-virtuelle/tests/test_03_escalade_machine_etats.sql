-- ============================================================================
-- TEST 03 — Escalade humaine + machine à états + seuil de confiance FAQ
-- Vérifie : FAQ hors base → aucune réponse inventée, escalade créée avec
-- transition d'état, transitions interdites rejetées, sortie d'escalade
-- réservée à la clôture, audit complet.
-- ============================================================================
\set ON_ERROR_STOP on

SET ROLE secretaire_app;
SET app.tenant_id = '11111111-1111-1111-1111-111111111111';

DO $$
DECLARE
  v_conv conversations;
  v_esc escalades;
  v_nb int;
  v_erreur_attendue boolean;
  v_rank numeric;
BEGIN
  INSERT INTO conversations (tenant_id, canal, contact_externe, contact_nom)
  VALUES (current_tenant_id(), 'whatsapp', '+237690000010', 'Emile Escalade')
  RETURNING * INTO v_conv;

  -- 1) Question DANS la base : réponse trouvée avec confiance au-dessus du seuil
  SELECT confiance INTO v_rank
  FROM fn_recherche_faq('quels sont vos horaires d''ouverture')
  ORDER BY confiance DESC LIMIT 1;
  IF v_rank IS NULL THEN
    RAISE EXCEPTION 'ECHEC: question connue sans reponse FAQ';
  END IF;
  RAISE NOTICE 'OK 03.1 — question connue: reponse trouvee (confiance %)', round(v_rank, 4);

  -- 2) Question HORS base (« faites-vous des greffes de rein ? ») :
  --    aucune réponse au-dessus du seuil → l'agent doit escalader, pas inventer
  SELECT count(*) INTO v_nb
  FROM fn_recherche_faq('faites-vous des greffes de rein transplantation')
  WHERE NOT sous_seuil;
  IF v_nb <> 0 THEN
    RAISE EXCEPTION 'ECHEC: reponse au-dessus du seuil pour une question hors base';
  END IF;
  RAISE NOTICE 'OK 03.2 — question hors base: aucune reponse exploitable (escalade requise)';

  -- 3) Escalade sur cas hors périmètre : état + ticket + audit en une transaction
  v_esc := fn_escalader(v_conv.id, 'hors_perimetre',
    'Patient demande une greffe de rein — hors périmètre de l''agent. Contact: +237690000010.');
  IF NOT EXISTS (SELECT 1 FROM conversations WHERE id = v_conv.id AND etat = 'escalade') THEN
    RAISE EXCEPTION 'ECHEC: conversation non passee en etat escalade';
  END IF;
  RAISE NOTICE 'OK 03.3 — escalade creee (id %), conversation en etat escalade', v_esc.id;

  -- 4) Depuis 'escalade', l'agent NE PEUT PAS reprendre la main (escalade → rdv interdit)
  v_erreur_attendue := false;
  BEGIN
    PERFORM fn_transition_etat(v_conv.id, 'rdv');
  EXCEPTION WHEN sqlstate 'P0003' THEN
    v_erreur_attendue := true;
  END;
  IF NOT v_erreur_attendue THEN
    RAISE EXCEPTION 'ECHEC: transition escalade -> rdv acceptee';
  END IF;
  RAISE NOTICE 'OK 03.4 — transition escalade -> rdv rejetee (P0003)';

  -- 5) Transition fantaisiste également rejetée (cloture -> rdv)
  v_erreur_attendue := false;
  PERFORM fn_transition_etat(v_conv.id, 'cloture');  -- seule sortie autorisée
  BEGIN
    PERFORM fn_transition_etat(v_conv.id, 'rdv');
  EXCEPTION WHEN sqlstate 'P0003' THEN
    v_erreur_attendue := true;
  END;
  IF NOT v_erreur_attendue THEN
    RAISE EXCEPTION 'ECHEC: transition cloture -> rdv acceptee';
  END IF;
  RAISE NOTICE 'OK 03.5 — cloture puis reouverture seule via accueil (cloture -> rdv rejetee)';

  -- 6) Réouverture autorisée : cloture -> accueil
  PERFORM fn_transition_etat(v_conv.id, 'accueil', '{"reouverture": true}');
  RAISE NOTICE 'OK 03.6 — reouverture cloture -> accueil acceptee';

  -- 7) Motif d'urgence médicale : escalade immédiate possible depuis accueil
  v_esc := fn_escalader(v_conv.id, 'urgence_medicale',
    'Le patient decrit une douleur thoracique aigue. Escalade immediate.');
  IF v_esc.statut <> 'ouverte' THEN
    RAISE EXCEPTION 'ECHEC: escalade urgence non ouverte';
  END IF;
  RAISE NOTICE 'OK 03.7 — urgence medicale: escalade immediate depuis accueil';

  -- 8) Audit : chaque transition et chaque escalade sont tracées
  SELECT count(*) INTO v_nb FROM audit_log
  WHERE entite = 'conversations' AND entite_id = v_conv.id::text AND action = 'transition_etat';
  IF v_nb < 4 THEN
    RAISE EXCEPTION 'ECHEC: attendu >= 4 transitions tracees, obtenu %', v_nb;
  END IF;
  SELECT count(*) INTO v_nb FROM audit_log
  WHERE action = 'escalade_ouverte'
    AND details->>'motif' IN ('hors_perimetre', 'urgence_medicale');
  IF v_nb < 2 THEN
    RAISE EXCEPTION 'ECHEC: escalades non tracees dans audit_log';
  END IF;
  RAISE NOTICE 'OK 03.8 — transitions et escalades tracees dans audit_log';

  RAISE NOTICE 'TEST 03: 8/8 assertions passees';
END $$;

RESET ROLE;
