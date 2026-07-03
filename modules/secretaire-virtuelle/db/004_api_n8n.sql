-- ============================================================================
-- Migration 004 — Couche API pour n8n
-- Chaque nœud Postgres n8n appelle UNE fonction avec des paramètres liés
-- ($1, $2…) : pas de concaténation SQL, pas d'injection possible.
-- Les fonctions sont SECURITY INVOKER : elles tournent sous le rôle
-- secretaire_app, fixent app.tenant_id en LOCAL (transaction courante),
-- et la RLS s'applique normalement à tout ce qu'elles font.
-- Le tenant_id passé provient toujours de fn_resoudre_tenant (dérivé du
-- canal entrant), jamais du contenu du message.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Entrée d'un message : rate limit + upsert conversation + insertion message.
-- Idempotent sur (canal, ref_externe) : un webhook rejoué renvoie nouveau=false.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_api_message_entrant(
  p_tenant_id uuid, p_canal canal_type, p_contact_externe text,
  p_contact_nom text, p_contenu text, p_ref_externe text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_conv conversations;
  v_rate_ok boolean;
  v_msg_id bigint;
BEGIN
  PERFORM set_config('app.tenant_id', p_tenant_id::text, true);

  v_rate_ok := fn_check_rate_limit();
  IF NOT v_rate_ok THEN
    INSERT INTO audit_log (tenant_id, acteur, action, details)
    VALUES (p_tenant_id, 'systeme', 'rate_limit_depasse',
            jsonb_build_object('canal', p_canal, 'contact', p_contact_externe));
    RETURN jsonb_build_object('rate_ok', false, 'nouveau', false);
  END IF;

  INSERT INTO conversations (tenant_id, canal, contact_externe, contact_nom)
  VALUES (p_tenant_id, p_canal, p_contact_externe, p_contact_nom)
  ON CONFLICT (tenant_id, canal, contact_externe)
  DO UPDATE SET derniere_activite = now(),
                contact_nom = COALESCE(EXCLUDED.contact_nom, conversations.contact_nom)
  RETURNING * INTO v_conv;

  -- Réouverture automatique d'une conversation clôturée
  IF v_conv.etat = 'cloture' THEN
    v_conv := fn_transition_etat(v_conv.id, 'accueil', '{"reouverture": true}');
  END IF;

  INSERT INTO messages (tenant_id, conversation_id, direction, canal, contenu, ref_externe)
  VALUES (p_tenant_id, v_conv.id, 'entrant', p_canal, p_contenu, p_ref_externe)
  ON CONFLICT (tenant_id, canal, ref_externe) DO NOTHING
  RETURNING id INTO v_msg_id;

  RETURN jsonb_build_object(
    'rate_ok', true,
    'nouveau', v_msg_id IS NOT NULL,
    'conversation_id', v_conv.id,
    'etat', v_conv.etat,
    'contexte', v_conv.contexte
  );
END $$;

-- ---------------------------------------------------------------------------
-- Contexte complet pour l'appel IA : prompt système, FAQ pertinente avec
-- seuil de confiance, historique, créneaux disponibles, RDV à venir,
-- transitions autorisées depuis l'état courant, secrets du canal sortant.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_api_contexte(
  p_tenant_id uuid, p_conversation_id uuid, p_question text, p_cle_chiffrement text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_tenant tenants;
  v_conv conversations;
  v_agenda agendas;
  v_creneaux jsonb;
BEGIN
  PERFORM set_config('app.tenant_id', p_tenant_id::text, true);

  SELECT * INTO v_tenant FROM tenants WHERE id = p_tenant_id;
  SELECT * INTO v_conv FROM conversations WHERE id = p_conversation_id;
  SELECT * INTO v_agenda FROM agendas WHERE tenant_id = p_tenant_id AND actif
   ORDER BY nom LIMIT 1;

  -- Créneaux des 7 prochains jours (borné à 15 propositions)
  SELECT COALESCE(jsonb_agg(jsonb_build_object('debut', c.debut, 'fin', c.fin)), '[]')
    INTO v_creneaux
  FROM (
    SELECT cd.debut, cd.fin
    FROM generate_series(current_date, current_date + 6, interval '1 day') j
    CROSS JOIN LATERAL fn_creneaux_disponibles(v_agenda.id, j::date) cd
    ORDER BY cd.debut LIMIT 15
  ) c;

  RETURN jsonb_build_object(
    'tenant', jsonb_build_object(
      'nom', v_tenant.nom, 'secteur', v_tenant.secteur, 'fuseau', v_tenant.fuseau,
      'horaires', v_tenant.horaires, 'regles_metier', v_tenant.regles_metier,
      'contact_escalade', v_tenant.contact_escalade),
    'etat', v_conv.etat,
    'contexte_conversation', v_conv.contexte,
    'contact', jsonb_build_object('externe', v_conv.contact_externe, 'nom', v_conv.contact_nom),
    'prompt_systeme', (SELECT contenu FROM prompts_systeme WHERE secteur = v_tenant.secteur),
    'transitions_autorisees', (
      SELECT COALESCE(jsonb_agg(vers), '[]') FROM etats_transitions WHERE depuis = v_conv.etat),
    'faq', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'question', f.question_ref, 'reponse', f.reponse,
        'confiance', f.confiance, 'sous_seuil', f.sous_seuil)), '[]')
      FROM fn_recherche_faq(p_question) f),
    'historique', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('direction', h.direction, 'contenu', h.contenu)
                                ORDER BY h.cree_le), '[]')
      FROM (SELECT direction, contenu, cree_le FROM messages
            WHERE conversation_id = p_conversation_id
            ORDER BY cree_le DESC LIMIT 10) h),
    'agenda_id', v_agenda.id,
    'creneaux_disponibles', v_creneaux,
    'rdv_a_venir', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('id', r.id, 'debut', r.debut,
                                                   'motif', r.motif, 'statut', r.statut)), '[]')
      FROM rdv r WHERE r.conversation_id = p_conversation_id
        AND r.statut IN ('demande','confirme') AND r.debut > now()),
    'whatsapp', jsonb_build_object(
      'phone_number_id', (SELECT identifiant_externe FROM tenant_canaux
                          WHERE tenant_id = p_tenant_id AND canal = 'whatsapp' AND actif LIMIT 1),
      'token', fn_get_secret('whatsapp_token', p_cle_chiffrement))
  );
END $$;

-- ---------------------------------------------------------------------------
-- Réponse sortante : transition d'état + enregistrement du message + audit.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_api_repondre(
  p_tenant_id uuid, p_conversation_id uuid, p_etat_suivant etat_conversation,
  p_reponse text, p_canal canal_type, p_meta jsonb DEFAULT '{}'
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_conv conversations;
BEGIN
  PERFORM set_config('app.tenant_id', p_tenant_id::text, true);
  v_conv := fn_transition_etat(p_conversation_id, p_etat_suivant);
  INSERT INTO messages (tenant_id, conversation_id, direction, canal, contenu, meta)
  VALUES (p_tenant_id, p_conversation_id, 'sortant', p_canal, p_reponse, p_meta);
  INSERT INTO audit_log (tenant_id, action, entite, entite_id, details)
  VALUES (p_tenant_id, 'message_envoye', 'conversations', p_conversation_id::text,
          jsonb_build_object('canal', p_canal, 'etat', p_etat_suivant));
  -- reponse/canal renvoyés pour que le nœud d'envoi n8n suivant les réutilise
  RETURN jsonb_build_object('ok', true, 'etat', v_conv.etat,
                            'reponse', p_reponse, 'canal', p_canal);
END $$;

-- ---------------------------------------------------------------------------
-- Prise / annulation / report de RDV — erreurs métier converties en JSON
-- (le workflow n8n reformule au client au lieu de planter).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_api_rdv(
  p_tenant_id uuid, p_conversation_id uuid, p_sous_action text,
  p_agenda_id uuid, p_contact_nom text, p_contact_externe text,
  p_motif text, p_debut timestamptz, p_fin timestamptz, p_rdv_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_rdv rdv;
BEGIN
  PERFORM set_config('app.tenant_id', p_tenant_id::text, true);
  IF p_sous_action = 'reserver' THEN
    v_rdv := fn_prendre_rdv(p_agenda_id, p_conversation_id, p_contact_nom,
                            p_contact_externe, p_motif, p_debut, p_fin);
  ELSIF p_sous_action = 'annuler' THEN
    v_rdv := fn_annuler_rdv(p_rdv_id);
  ELSIF p_sous_action = 'reporter' THEN
    v_rdv := fn_reporter_rdv(p_rdv_id, p_debut, p_fin);
  ELSE
    RETURN jsonb_build_object('ok', false, 'erreur', 'sous_action inconnue');
  END IF;
  RETURN jsonb_build_object('ok', true, 'rdv', jsonb_build_object(
    'id', v_rdv.id, 'debut', v_rdv.debut, 'fin', v_rdv.fin,
    'motif', v_rdv.motif, 'statut', v_rdv.statut));
EXCEPTION WHEN SQLSTATE 'P0004' OR SQLSTATE 'P0005' THEN
  RETURN jsonb_build_object('ok', false, 'erreur', 'creneau_indisponible',
                            'detail', SQLERRM);
WHEN SQLSTATE 'P0002' THEN
  RETURN jsonb_build_object('ok', false, 'erreur', 'introuvable', 'detail', SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- Qualification de lead.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_api_lead(
  p_tenant_id uuid, p_conversation_id uuid, p_champs jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_lead leads;
BEGIN
  PERFORM set_config('app.tenant_id', p_tenant_id::text, true);
  v_lead := fn_upsert_lead(p_conversation_id, p_champs);
  RETURN jsonb_build_object('ok', true, 'lead_id', v_lead.id,
    'statut', v_lead.statut, 'score', v_lead.score_priorite,
    'qualifie', v_lead.statut = 'qualifie');
END $$;

-- ---------------------------------------------------------------------------
-- Escalade : ticket + transition + coordonnées humaines pour la notification.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_api_escalader(
  p_tenant_id uuid, p_conversation_id uuid, p_motif motif_escalade, p_resume text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_esc escalades;
BEGIN
  PERFORM set_config('app.tenant_id', p_tenant_id::text, true);
  v_esc := fn_escalader(p_conversation_id, p_motif, p_resume);
  RETURN jsonb_build_object('ok', true, 'escalade_id', v_esc.id,
    'contact_escalade', (SELECT contact_escalade FROM tenants WHERE id = p_tenant_id),
    'tenant_nom', (SELECT nom FROM tenants WHERE id = p_tenant_id));
END $$;

-- ---------------------------------------------------------------------------
-- Canal WhatsApp d'un tenant (utilisé par le workflow de relances, qui
-- traite plusieurs tenants et doit récupérer le token de chacun).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_api_canal_whatsapp(p_tenant_id uuid, p_cle_chiffrement text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.tenant_id', p_tenant_id::text, true);
  RETURN jsonb_build_object(
    'phone_number_id', (SELECT identifiant_externe FROM tenant_canaux
                        WHERE tenant_id = p_tenant_id AND canal = 'whatsapp' AND actif LIMIT 1),
    'token', fn_get_secret('whatsapp_token', p_cle_chiffrement));
END $$;

-- ---------------------------------------------------------------------------
-- Marquage santé des canaux (healthcheck / alerte panne) — table simple.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS canaux_sante (
  canal canal_type PRIMARY KEY,
  dernier_succes timestamptz,
  dernier_echec timestamptz,
  echecs_consecutifs integer NOT NULL DEFAULT 0
);
GRANT SELECT, INSERT, UPDATE ON canaux_sante TO secretaire_app;

CREATE OR REPLACE FUNCTION fn_api_sante_canal(p_canal canal_type, p_succes boolean)
RETURNS integer LANGUAGE sql AS $$
  INSERT INTO canaux_sante (canal, dernier_succes, dernier_echec, echecs_consecutifs)
  VALUES (p_canal,
          CASE WHEN p_succes THEN now() END,
          CASE WHEN NOT p_succes THEN now() END,
          CASE WHEN p_succes THEN 0 ELSE 1 END)
  ON CONFLICT (canal) DO UPDATE SET
    dernier_succes = CASE WHEN p_succes THEN now() ELSE canaux_sante.dernier_succes END,
    dernier_echec  = CASE WHEN NOT p_succes THEN now() ELSE canaux_sante.dernier_echec END,
    echecs_consecutifs = CASE WHEN p_succes THEN 0 ELSE canaux_sante.echecs_consecutifs + 1 END
  RETURNING echecs_consecutifs;
$$;
