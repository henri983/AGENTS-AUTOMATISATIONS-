-- ============================================================================
-- Migration 003 — Prompts système en base + fonctions du poller de relances
-- Les prompts (prompts/*.md) sont chargés dans prompts_systeme par install.sh :
-- les workflows n8n les lisent en base, la source de vérité reste le repo.
-- ============================================================================

CREATE TABLE IF NOT EXISTS prompts_systeme (
  secteur  secteur_activite PRIMARY KEY,
  contenu  text NOT NULL,
  maj_le   timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON prompts_systeme TO secretaire_app;

-- ----------------------------------------------------------------------------
-- Poller de relances : tourne toutes les 15 min, TOUS tenants confondus.
-- La RLS interdit ça au rôle applicatif → fonctions SECURITY DEFINER à portée
-- minimale (lecture des relances dues + marquage du résultat, rien d'autre).
-- FOR UPDATE SKIP LOCKED : deux exécutions n8n concurrentes ne traitent
-- jamais la même relance.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_relances_a_traiter(p_limite integer DEFAULT 50)
RETURNS TABLE (
  relance_id uuid, tenant_id uuid, type_relance type_relance, cible_ref text,
  message_modele text, tentatives integer, max_tentatives integer,
  canal canal_type, contact_externe text, contact_nom text,
  conversation_id uuid, rdv_debut timestamptz, fuseau text, tenant_nom text
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN QUERY
  WITH dues AS (
    SELECT r.id FROM relances r
    WHERE r.statut = 'planifiee' AND r.echeance <= now()
      AND r.tentatives < r.max_tentatives
    ORDER BY r.echeance
    LIMIT p_limite
    FOR UPDATE SKIP LOCKED
  )
  SELECT r.id, r.tenant_id, r.type, r.cible_ref, r.message_modele,
         r.tentatives, r.max_tentatives,
         c.canal, c.contact_externe, c.contact_nom,
         r.conversation_id, v.debut, t.fuseau, t.nom
  FROM relances r
  JOIN dues ON dues.id = r.id
  JOIN tenants t ON t.id = r.tenant_id
  LEFT JOIN conversations c ON c.id = r.conversation_id
  LEFT JOIN rdv v ON r.type IN ('rappel_rdv','confirmation_rdv')
                 AND v.id::text = r.cible_ref;
END $$;

CREATE OR REPLACE FUNCTION fn_marquer_relance(
  p_relance_id uuid,
  p_envoyee boolean,
  p_prochaine_tentative interval DEFAULT interval '24 hours'
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_rel relances;
BEGIN
  SELECT * INTO v_rel FROM relances WHERE id = p_relance_id FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;

  IF p_envoyee THEN
    UPDATE relances
       SET tentatives = tentatives + 1,
           statut = CASE WHEN tentatives + 1 >= max_tentatives
                         THEN 'abandonnee'::statut_relance
                         ELSE 'planifiee'::statut_relance END,
           echeance = now() + p_prochaine_tentative
     WHERE id = p_relance_id;
    -- Un rappel de RDV ne s'envoie qu'une fois
    IF v_rel.type = 'rappel_rdv' THEN
      UPDATE relances SET statut = 'envoyee' WHERE id = p_relance_id;
      UPDATE rdv SET rappel_envoye = true WHERE id::text = v_rel.cible_ref;
    END IF;
  ELSE
    -- Échec d'envoi : nouvelle tentative dans 1h sans consommer le compteur
    UPDATE relances SET echeance = now() + interval '1 hour' WHERE id = p_relance_id;
  END IF;

  INSERT INTO audit_log (tenant_id, acteur, action, entite, entite_id, details)
  VALUES (v_rel.tenant_id, 'systeme', 'relance_traitee', 'relances', p_relance_id::text,
          jsonb_build_object('envoyee', p_envoyee, 'type', v_rel.type));
END $$;

REVOKE ALL ON FUNCTION fn_relances_a_traiter(integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_marquer_relance(uuid, boolean, interval) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_relances_a_traiter(integer) TO secretaire_app;
GRANT EXECUTE ON FUNCTION fn_marquer_relance(uuid, boolean, interval) TO secretaire_app;
