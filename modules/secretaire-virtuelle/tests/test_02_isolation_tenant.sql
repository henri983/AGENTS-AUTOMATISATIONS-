-- ============================================================================
-- TEST 02 — Isolation multi-tenant (Row Level Security)
-- Vérifie : aucun accès croisé en lecture, écriture croisée refusée,
-- aucune ligne visible sans tenant de session, rate limiting par tenant,
-- secrets chiffrés au repos et inaccessibles à l'autre tenant.
-- ============================================================================
\set ON_ERROR_STOP on

SET ROLE secretaire_app;

DO $$
DECLARE
  v_clinique uuid := '11111111-1111-1111-1111-111111111111';
  v_agence   uuid := '22222222-2222-2222-2222-222222222222';
  v_nb int;
  v_erreur_attendue boolean;
  v_secret text;
BEGIN
  -- 1) Sans tenant de session : AUCUNE donnée visible
  PERFORM set_config('app.tenant_id', '', true);
  SELECT count(*) INTO v_nb FROM base_connaissances;
  IF v_nb <> 0 THEN
    RAISE EXCEPTION 'ECHEC: % lignes visibles sans tenant de session', v_nb;
  END IF;
  SELECT count(*) INTO v_nb FROM conversations;
  IF v_nb <> 0 THEN
    RAISE EXCEPTION 'ECHEC: conversations visibles sans tenant de session';
  END IF;
  RAISE NOTICE 'OK 02.1 — zero ligne visible sans tenant de session';

  -- 2) Tenant clinique : voit SA base de connaissances (4 entrées), pas celle de l'agence
  PERFORM set_config('app.tenant_id', v_clinique::text, true);
  SELECT count(*) INTO v_nb FROM base_connaissances;
  IF v_nb <> 4 THEN
    RAISE EXCEPTION 'ECHEC: attendu 4 entrees FAQ clinique, obtenu %', v_nb;
  END IF;
  SELECT count(*) INTO v_nb FROM base_connaissances WHERE tenant_id = v_agence;
  IF v_nb <> 0 THEN
    RAISE EXCEPTION 'ECHEC: FAQ agence visible depuis la clinique';
  END IF;
  RAISE NOTICE 'OK 02.2 — clinique: 4 FAQ visibles, 0 fuite depuis l''agence';

  -- 3) La recherche FAQ ne remonte que les réponses du tenant courant
  IF EXISTS (SELECT 1 FROM fn_recherche_faq('quels sont vos frais d''agence honoraires')
             WHERE reponse ILIKE '%4 %du prix de vente%') THEN
    RAISE EXCEPTION 'ECHEC: la recherche FAQ clinique remonte une reponse agence';
  END IF;
  RAISE NOTICE 'OK 02.3 — recherche FAQ etanche entre tenants';

  -- 4) Écriture croisée refusée : insérer une conversation pour l'AUTRE tenant
  v_erreur_attendue := false;
  BEGIN
    INSERT INTO conversations (tenant_id, canal, contact_externe)
    VALUES (v_agence, 'whatsapp', '+33600000099');
  EXCEPTION WHEN insufficient_privilege OR check_violation THEN
    v_erreur_attendue := true;
  WHEN others THEN
    IF SQLSTATE = '42501' THEN v_erreur_attendue := true; ELSE RAISE; END IF;
  END;
  IF NOT v_erreur_attendue THEN
    RAISE EXCEPTION 'ECHEC: insertion cross-tenant acceptee (fuite RLS WITH CHECK)';
  END IF;
  RAISE NOTICE 'OK 02.4 — insertion cross-tenant refusee par la RLS';

  -- 5) Secrets : chiffrés au repos, lisibles uniquement par le bon tenant + la bonne clé
  PERFORM fn_set_secret('whatsapp_token', 'TOKEN-CLINIQUE-SECRET', 'cle-de-test');
  SELECT fn_get_secret('whatsapp_token', 'cle-de-test') INTO v_secret;
  IF v_secret <> 'TOKEN-CLINIQUE-SECRET' THEN
    RAISE EXCEPTION 'ECHEC: dechiffrement du secret incorrect';
  END IF;
  -- La valeur stockée ne contient pas le secret en clair
  IF EXISTS (SELECT 1 FROM tenant_secrets
             WHERE convert_from(valeur_chiffree, 'LATIN1') LIKE '%TOKEN-CLINIQUE-SECRET%') THEN
    RAISE EXCEPTION 'ECHEC: secret stocke en clair';
  END IF;
  RAISE NOTICE 'OK 02.5 — secret chiffre au repos (pgp_sym_encrypt)';

  -- 6) L'agence ne voit pas le secret de la clinique
  PERFORM set_config('app.tenant_id', v_agence::text, true);
  SELECT fn_get_secret('whatsapp_token', 'cle-de-test') INTO v_secret;
  IF v_secret IS NOT NULL THEN
    RAISE EXCEPTION 'ECHEC: secret clinique visible depuis l''agence';
  END IF;
  SELECT count(*) INTO v_nb FROM tenant_secrets;
  IF v_nb <> 0 THEN
    RAISE EXCEPTION 'ECHEC: lignes tenant_secrets clinique visibles depuis l''agence';
  END IF;
  RAISE NOTICE 'OK 02.6 — secrets invisibles pour l''autre tenant';

  -- 7) Rate limiting compté par tenant : 20/min pour la clinique
  PERFORM set_config('app.tenant_id', v_clinique::text, true);
  SELECT count(*) FILTER (WHERE ok) INTO v_nb
  FROM (SELECT fn_check_rate_limit() AS ok FROM generate_series(1, 25)) t;
  IF v_nb <> 20 THEN
    RAISE EXCEPTION 'ECHEC: attendu 20 messages acceptes sur 25, obtenu %', v_nb;
  END IF;
  -- ...et le compteur de la clinique n'affecte pas l'agence
  PERFORM set_config('app.tenant_id', v_agence::text, true);
  IF NOT fn_check_rate_limit() THEN
    RAISE EXCEPTION 'ECHEC: rate limit clinique applique a l''agence';
  END IF;
  RAISE NOTICE 'OK 02.7 — rate limiting independant par tenant (20/25 acceptes)';

  -- 8) Le rôle applicatif ne peut ni modifier ni effacer l'audit
  v_erreur_attendue := false;
  BEGIN
    DELETE FROM audit_log WHERE true;
  EXCEPTION WHEN insufficient_privilege THEN
    v_erreur_attendue := true;
  END;
  IF NOT v_erreur_attendue THEN
    RAISE EXCEPTION 'ECHEC: le role applicatif peut effacer l''audit';
  END IF;
  RAISE NOTICE 'OK 02.8 — journal d''audit inalterable par le role applicatif';

  RAISE NOTICE 'TEST 02: 8/8 assertions passees';
END $$;

RESET ROLE;
