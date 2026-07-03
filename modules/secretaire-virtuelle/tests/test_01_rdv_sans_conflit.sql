-- ============================================================================
-- TEST 01 — Prise de RDV sans conflit
-- Vérifie : réservation OK, double réservation refusée (pré-contrôle P0004),
-- course concurrente refusée par la contrainte d'exclusion (P0005),
-- créneau adjacent accepté, relance J-1 planifiée, audit écrit.
-- Exécuté en tant que rôle applicatif (RLS active).
-- ============================================================================
\set ON_ERROR_STOP on

SET ROLE secretaire_app;
SET app.tenant_id = '11111111-1111-1111-1111-111111111111';

DO $$
DECLARE
  v_agenda uuid := 'aaaaaaaa-1111-1111-1111-111111111111';
  v_jour date;
  v_debut timestamptz;
  v_fin timestamptz;
  v_conv conversations;
  v_rdv1 rdv;
  v_rdv3 rdv;
  v_nb_creneaux_avant int;
  v_nb_creneaux_apres int;
  v_erreur_attendue boolean;
BEGIN
  -- Lundi de la semaine prochaine (toujours dans le futur), 08:00 Douala
  v_jour  := current_date + ((8 - EXTRACT(isodow FROM current_date))::int % 7 + 7);
  v_debut := (v_jour::text || ' 08:00')::timestamp AT TIME ZONE 'Africa/Douala';
  v_fin   := v_debut + interval '30 minutes';

  INSERT INTO conversations (tenant_id, canal, contact_externe, contact_nom, etat)
  VALUES (current_tenant_id(), 'whatsapp', '+237690000001', 'Alice Test', 'rdv')
  RETURNING * INTO v_conv;

  SELECT count(*) INTO v_nb_creneaux_avant FROM fn_creneaux_disponibles(v_agenda, v_jour);
  IF v_nb_creneaux_avant < 2 THEN
    RAISE EXCEPTION 'ECHEC: attendu >= 2 creneaux disponibles le %, obtenu %', v_jour, v_nb_creneaux_avant;
  END IF;
  RAISE NOTICE 'OK 01.1 — % creneaux disponibles le %', v_nb_creneaux_avant, v_jour;

  -- 1) Réservation du créneau de 08:00 → doit réussir
  v_rdv1 := fn_prendre_rdv(v_agenda, v_conv.id, 'Alice Test', '+237690000001',
                           'consultation', v_debut, v_fin);
  IF v_rdv1.statut <> 'confirme' THEN
    RAISE EXCEPTION 'ECHEC: statut attendu confirme, obtenu %', v_rdv1.statut;
  END IF;
  RAISE NOTICE 'OK 01.2 — RDV confirme a % (id %)', v_debut, v_rdv1.id;

  -- 2) Le créneau réservé ne doit plus être proposé
  SELECT count(*) INTO v_nb_creneaux_apres FROM fn_creneaux_disponibles(v_agenda, v_jour);
  IF v_nb_creneaux_apres <> v_nb_creneaux_avant - 1 THEN
    RAISE EXCEPTION 'ECHEC: attendu % creneaux apres reservation, obtenu %',
      v_nb_creneaux_avant - 1, v_nb_creneaux_apres;
  END IF;
  RAISE NOTICE 'OK 01.3 — creneau retire des disponibilites (% restants)', v_nb_creneaux_apres;

  -- 3) Double réservation du même créneau → refus P0004 (pré-contrôle)
  v_erreur_attendue := false;
  BEGIN
    PERFORM fn_prendre_rdv(v_agenda, v_conv.id, 'Bob Doublon', '+237690000002',
                           'consultation', v_debut, v_fin);
  EXCEPTION WHEN sqlstate 'P0004' THEN
    v_erreur_attendue := true;
  END;
  IF NOT v_erreur_attendue THEN
    RAISE EXCEPTION 'ECHEC: la double reservation aurait du etre refusee (P0004)';
  END IF;
  RAISE NOTICE 'OK 01.4 — double reservation refusee par le pre-controle (P0004)';

  -- 4) Chevauchement en mode urgence (contourne la grille horaire) → la
  --    CONTRAINTE D'EXCLUSION doit bloquer (P0005). C'est la garantie contre
  --    deux workflows n8n concurrents.
  v_erreur_attendue := false;
  BEGIN
    PERFORM fn_prendre_rdv(v_agenda, v_conv.id, 'Charlie Course', '+237690000003',
                           'urgence', v_debut + interval '15 minutes',
                           v_fin + interval '15 minutes', p_urgence => true);
  EXCEPTION WHEN sqlstate 'P0005' THEN
    v_erreur_attendue := true;
  END;
  IF NOT v_erreur_attendue THEN
    RAISE EXCEPTION 'ECHEC: le chevauchement aurait du etre bloque par la contrainte (P0005)';
  END IF;
  RAISE NOTICE 'OK 01.5 — chevauchement concurrent bloque par la contrainte d''exclusion (P0005)';

  -- 5) Créneau adjacent (08:30) → doit réussir (les bornes ne se chevauchent pas)
  v_rdv3 := fn_prendre_rdv(v_agenda, v_conv.id, 'Diane Suivante', '+237690000004',
                           'suivi', v_fin, v_fin + interval '30 minutes');
  RAISE NOTICE 'OK 01.6 — creneau adjacent accepte (id %)', v_rdv3.id;

  -- 6) Relance J-1 planifiée automatiquement pour le premier RDV
  IF NOT EXISTS (SELECT 1 FROM relances WHERE cible_ref = v_rdv1.id::text
                 AND type = 'rappel_rdv' AND statut = 'planifiee'
                 AND echeance = v_debut - interval '24 hours') THEN
    RAISE EXCEPTION 'ECHEC: relance J-1 non planifiee';
  END IF;
  RAISE NOTICE 'OK 01.7 — relance J-1 planifiee automatiquement';

  -- 7) Audit : la création du RDV est tracée
  IF NOT EXISTS (SELECT 1 FROM audit_log WHERE action = 'rdv_cree'
                 AND entite_id = v_rdv1.id::text) THEN
    RAISE EXCEPTION 'ECHEC: audit rdv_cree absent';
  END IF;
  RAISE NOTICE 'OK 01.8 — action tracee dans audit_log';

  -- 8) Annulation → libère le créneau et abandonne la relance
  PERFORM fn_annuler_rdv(v_rdv1.id);
  IF NOT EXISTS (SELECT 1 FROM fn_creneaux_disponibles(v_agenda, v_jour) c
                 WHERE c.debut = v_debut) THEN
    RAISE EXCEPTION 'ECHEC: creneau non libere apres annulation';
  END IF;
  IF EXISTS (SELECT 1 FROM relances WHERE cible_ref = v_rdv1.id::text AND statut = 'planifiee') THEN
    RAISE EXCEPTION 'ECHEC: relance non abandonnee apres annulation';
  END IF;
  RAISE NOTICE 'OK 01.9 — annulation: creneau libere, relance abandonnee';

  RAISE NOTICE 'TEST 01: 9/9 assertions passees';
END $$;

RESET ROLE;
