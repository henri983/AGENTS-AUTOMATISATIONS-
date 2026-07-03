-- ============================================================================
-- Module Secrétaire Virtuelle IA — Schéma PostgreSQL
-- Multi-tenant strict (RLS), machine à états, anti-conflit RDV, audit complet.
-- Cible : PostgreSQL >= 15. Idempotent (rejouable).
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;    -- chiffrement secrets au repos + gen_random_uuid
CREATE EXTENSION IF NOT EXISTS btree_gist;  -- contrainte d'exclusion anti-conflit RDV
CREATE EXTENSION IF NOT EXISTS unaccent;    -- recherche FAQ insensible aux accents

-- ----------------------------------------------------------------------------
-- Rôle applicatif : n8n se connecte avec ce rôle, JAMAIS en superuser.
-- La RLS s'applique à lui ; l'isolation tenant ne dépend pas du code applicatif.
-- ----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'secretaire_app') THEN
    CREATE ROLE secretaire_app LOGIN PASSWORD 'CHANGEME_via_install_sh';
  END IF;
END $$;

-- Configuration de recherche français + unaccent pour la FAQ
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_ts_config WHERE cfgname = 'fr_unaccent') THEN
    CREATE TEXT SEARCH CONFIGURATION fr_unaccent (COPY = french);
    ALTER TEXT SEARCH CONFIGURATION fr_unaccent
      ALTER MAPPING FOR hword, hword_part, word WITH unaccent, french_stem;
  END IF;
END $$;

-- ============================================================================
-- TYPES
-- ============================================================================
DO $$ BEGIN
  CREATE TYPE secteur_activite AS ENUM ('clinique', 'immobilier', 'ecole');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE canal_type AS ENUM ('whatsapp', 'email', 'formulaire_web');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  -- Machine à états d'une conversation
  CREATE TYPE etat_conversation AS ENUM
    ('accueil', 'qualification', 'faq', 'rdv', 'escalade', 'cloture');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE direction_message AS ENUM ('entrant', 'sortant');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE statut_rdv AS ENUM ('demande', 'confirme', 'annule', 'reporte', 'termine', 'no_show');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE statut_lead AS ENUM ('nouveau', 'en_qualification', 'qualifie', 'transfere', 'converti', 'perdu');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE motif_escalade AS ENUM
    ('plainte', 'urgence_medicale', 'demande_complexe', 'confiance_faible',
     'demande_humain', 'hors_perimetre', 'echec_technique');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE statut_escalade AS ENUM ('ouverte', 'prise_en_charge', 'resolue');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE type_relance AS ENUM ('confirmation_rdv', 'rappel_rdv', 'paiement', 'devis');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE statut_relance AS ENUM ('planifiee', 'envoyee', 'repondue', 'abandonnee');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- ============================================================================
-- TABLES
-- ============================================================================

-- ---- Tenants (clients de l'agence) -----------------------------------------
CREATE TABLE IF NOT EXISTS tenants (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug          text NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9][a-z0-9_-]{1,48}$'),
  nom           text NOT NULL,
  secteur       secteur_activite NOT NULL,
  fuseau        text NOT NULL DEFAULT 'Europe/Paris',
  langue        text NOT NULL DEFAULT 'fr',
  -- Horaires d'ouverture : {"lun":[["08:00","12:00"],["14:00","18:00"]], ...}
  horaires      jsonb NOT NULL DEFAULT '{}',
  -- Règles métier par secteur (durée créneau, motifs, champs de qualification…)
  regles_metier jsonb NOT NULL DEFAULT '{}',
  -- Coordonnées d'escalade humaine
  contact_escalade jsonb NOT NULL DEFAULT '{}',  -- {"email": "...", "whatsapp": "..."}
  -- Seuil de confiance FAQ (ts_rank) en dessous duquel on escalade au lieu de répondre
  seuil_confiance_faq numeric NOT NULL DEFAULT 0.05,
  -- Rate limiting : messages entrants max par fenêtre glissante
  rate_limit_msg_par_min integer NOT NULL DEFAULT 20,
  actif         boolean NOT NULL DEFAULT true,
  cree_le       timestamptz NOT NULL DEFAULT now()
);

-- ---- Secrets par tenant, chiffrés au repos (pgp_sym_encrypt) ----------------
-- La clé de chiffrement (APP_ENCRYPTION_KEY) vit dans l'environnement n8n,
-- jamais en base. Un dump SQL ne révèle donc aucun secret en clair.
CREATE TABLE IF NOT EXISTS tenant_secrets (
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  cle           text NOT NULL,          -- ex. 'whatsapp_token', 'google_refresh_token'
  valeur_chiffree bytea NOT NULL,       -- pgp_sym_encrypt(valeur, APP_ENCRYPTION_KEY)
  maj_le        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, cle)
);

-- ---- Canaux par tenant (routage entrant) ------------------------------------
CREATE TABLE IF NOT EXISTS tenant_canaux (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  canal         canal_type NOT NULL,
  -- Identifiant externe : phone_number_id WhatsApp, adresse email, token formulaire
  identifiant_externe text NOT NULL,
  config        jsonb NOT NULL DEFAULT '{}',
  actif         boolean NOT NULL DEFAULT true,
  UNIQUE (canal, identifiant_externe)
);

-- ---- Agendas (un tenant peut avoir plusieurs praticiens/agents) --------------
CREATE TABLE IF NOT EXISTS agendas (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  nom           text NOT NULL,               -- "Dr Mballa", "Agence centre-ville"
  -- 'interne' = agenda géré en base ; 'google'/'caldav' = miroir externe
  fournisseur   text NOT NULL DEFAULT 'interne' CHECK (fournisseur IN ('interne','google','caldav')),
  ref_externe   text,                        -- calendarId Google / URL CalDAV
  duree_creneau_min integer NOT NULL DEFAULT 30,
  actif         boolean NOT NULL DEFAULT true
);

-- ---- Conversations : la machine à états -------------------------------------
CREATE TABLE IF NOT EXISTS conversations (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  canal         canal_type NOT NULL,
  -- Identité du contact côté canal : numéro WhatsApp, email…
  contact_externe text NOT NULL,
  contact_nom   text,
  etat          etat_conversation NOT NULL DEFAULT 'accueil',
  -- Contexte accumulé par la machine à états (champs qualifiés, RDV en cours…)
  contexte      jsonb NOT NULL DEFAULT '{}',
  derniere_activite timestamptz NOT NULL DEFAULT now(),
  cree_le       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, canal, contact_externe)
);
CREATE INDEX IF NOT EXISTS idx_conversations_tenant_etat ON conversations (tenant_id, etat);
CREATE INDEX IF NOT EXISTS idx_conversations_activite ON conversations (derniere_activite);

-- ---- Messages ----------------------------------------------------------------
CREATE TABLE IF NOT EXISTS messages (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  conversation_id uuid NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  direction     direction_message NOT NULL,
  canal         canal_type NOT NULL,
  contenu       text NOT NULL,
  -- id message WhatsApp, Message-ID email… pour idempotence
  ref_externe   text,
  meta          jsonb NOT NULL DEFAULT '{}',
  cree_le       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, canal, ref_externe)
);
CREATE INDEX IF NOT EXISTS idx_messages_conversation ON messages (conversation_id, cree_le);

-- ---- Rendez-vous ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS rdv (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  agenda_id     uuid NOT NULL REFERENCES agendas(id) ON DELETE CASCADE,
  conversation_id uuid REFERENCES conversations(id) ON DELETE SET NULL,
  contact_nom   text NOT NULL,
  contact_externe text NOT NULL,
  motif         text NOT NULL,                -- 'consultation_suivi', 'visite_bien', 'rdv_parents'…
  urgence       boolean NOT NULL DEFAULT false,
  debut         timestamptz NOT NULL,
  fin           timestamptz NOT NULL,
  statut        statut_rdv NOT NULL DEFAULT 'demande',
  rappel_envoye boolean NOT NULL DEFAULT false,
  notes         text,
  cree_le       timestamptz NOT NULL DEFAULT now(),
  CHECK (fin > debut),
  -- ANTI-CONFLIT : deux RDV actifs ne peuvent pas se chevaucher sur le même agenda.
  -- Garantie par la base, pas par le code : deux workflows n8n concurrents ne
  -- peuvent PAS réserver le même créneau.
  CONSTRAINT rdv_sans_chevauchement EXCLUDE USING gist (
    agenda_id WITH =,
    tstzrange(debut, fin) WITH &&
  ) WHERE (statut IN ('demande', 'confirme'))
);
CREATE INDEX IF NOT EXISTS idx_rdv_tenant_debut ON rdv (tenant_id, debut);
CREATE INDEX IF NOT EXISTS idx_rdv_rappels ON rdv (debut) WHERE statut = 'confirme' AND NOT rappel_envoye;

-- ---- Leads ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS leads (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  conversation_id uuid REFERENCES conversations(id) ON DELETE SET NULL,
  nom           text,
  telephone     text,
  email         text,
  besoin        text,
  budget        numeric,
  devise        text DEFAULT 'EUR',           -- EUR ou XAF selon le pays du tenant
  urgence       text CHECK (urgence IN ('immediate','ce_mois','ce_trimestre','exploratoire')),
  -- Champs sectoriels supplémentaires (zone recherchée, niveau scolaire…)
  details       jsonb NOT NULL DEFAULT '{}',
  score_priorite integer NOT NULL DEFAULT 0 CHECK (score_priorite BETWEEN 0 AND 100),
  statut        statut_lead NOT NULL DEFAULT 'nouveau',
  transfere_a   text,
  cree_le       timestamptz NOT NULL DEFAULT now(),
  maj_le        timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_leads_tenant_statut ON leads (tenant_id, statut, score_priorite DESC);

-- ---- Base de connaissances (FAQ par tenant) --------------------------------------
-- array_to_string n'est que STABLE ; wrapper IMMUTABLE requis pour la colonne générée.
CREATE OR REPLACE FUNCTION fn_tags_texte(p_tags text[]) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT coalesce(array_to_string(p_tags, ' '), '')
$$;

CREATE TABLE IF NOT EXISTS base_connaissances (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  question      text NOT NULL,
  reponse       text NOT NULL,
  tags          text[] NOT NULL DEFAULT '{}',
  actif         boolean NOT NULL DEFAULT true,
  maj_le        timestamptz NOT NULL DEFAULT now(),
  -- Vecteur de recherche plein-texte français (question + tags pondérés A, réponse B)
  tsv tsvector GENERATED ALWAYS AS (
    setweight(to_tsvector('fr_unaccent', question || ' ' || fn_tags_texte(tags)), 'A') ||
    setweight(to_tsvector('fr_unaccent', reponse), 'B')
  ) STORED
);
CREATE INDEX IF NOT EXISTS idx_bc_tsv ON base_connaissances USING gin (tsv);
CREATE INDEX IF NOT EXISTS idx_bc_tenant ON base_connaissances (tenant_id) WHERE actif;

-- ---- Escalades humaines ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS escalades (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  conversation_id uuid NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  motif         motif_escalade NOT NULL,
  resume        text NOT NULL,               -- résumé du contexte généré pour l'humain
  statut        statut_escalade NOT NULL DEFAULT 'ouverte',
  assignee      text,
  cree_le       timestamptz NOT NULL DEFAULT now(),
  resolue_le    timestamptz
);
CREATE INDEX IF NOT EXISTS idx_escalades_ouvertes ON escalades (tenant_id, cree_le) WHERE statut <> 'resolue';

-- ---- Relances automatiques ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS relances (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  conversation_id uuid REFERENCES conversations(id) ON DELETE CASCADE,
  type          type_relance NOT NULL,
  -- Référence libre : rdv.id, numéro de facture, référence devis…
  cible_ref     text NOT NULL,
  echeance      timestamptz NOT NULL,        -- prochaine tentative
  tentatives    integer NOT NULL DEFAULT 0,
  max_tentatives integer NOT NULL DEFAULT 3,
  statut        statut_relance NOT NULL DEFAULT 'planifiee',
  message_modele text,                       -- gabarit du message de relance
  cree_le       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_relances_dues ON relances (echeance) WHERE statut = 'planifiee';

-- ---- Journal d'audit (append-only) ------------------------------------------------------
CREATE TABLE IF NOT EXISTS audit_log (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id     uuid,                         -- nullable : événements système globaux
  acteur        text NOT NULL DEFAULT 'agent_ia',  -- 'agent_ia', 'humain:<nom>', 'systeme'
  action        text NOT NULL,               -- 'rdv_cree', 'message_envoye', 'escalade_ouverte'…
  entite        text,                        -- table concernée
  entite_id     text,
  details       jsonb NOT NULL DEFAULT '{}',
  cree_le       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_audit_tenant_date ON audit_log (tenant_id, cree_le DESC);

-- Le rôle applicatif ne peut ni modifier ni effacer l'audit.
REVOKE UPDATE, DELETE, TRUNCATE ON audit_log FROM PUBLIC;

-- ---- Rate limiting (fenêtre glissante par tenant) --------------------------------------
CREATE TABLE IF NOT EXISTS rate_limit_compteurs (
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  fenetre       timestamptz NOT NULL,        -- minute tronquée
  compteur      integer NOT NULL DEFAULT 0,
  PRIMARY KEY (tenant_id, fenetre)
);

-- ============================================================================
-- ROW LEVEL SECURITY — isolation multi-tenant garantie par la base
-- n8n exécute `SET app.tenant_id = '<uuid>'` en tête de chaque requête.
-- Sans tenant_id de session, AUCUNE ligne n'est visible.
-- ============================================================================
CREATE OR REPLACE FUNCTION current_tenant_id() RETURNS uuid
LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid
$$;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['conversations','messages','rdv','leads',
                           'base_connaissances','escalades','relances',
                           'tenant_secrets','tenant_canaux','agendas',
                           'rate_limit_compteurs']
  LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS isolation_tenant ON %I', t);
    EXECUTE format(
      'CREATE POLICY isolation_tenant ON %I
         USING (tenant_id = current_tenant_id())
         WITH CHECK (tenant_id = current_tenant_id())', t);
  END LOOP;
END $$;

-- La table tenants elle-même : lecture de SA ligne uniquement pour le rôle app.
ALTER TABLE tenants ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS lecture_son_tenant ON tenants;
CREATE POLICY lecture_son_tenant ON tenants
  FOR SELECT USING (id = current_tenant_id());

-- audit_log : insertion pour tout le monde, lecture restreinte au tenant courant.
ALTER TABLE audit_log ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS audit_insert ON audit_log;
CREATE POLICY audit_insert ON audit_log FOR INSERT
  WITH CHECK (tenant_id IS NOT DISTINCT FROM current_tenant_id() OR tenant_id IS NULL);
DROP POLICY IF EXISTS audit_select ON audit_log;
CREATE POLICY audit_select ON audit_log FOR SELECT
  USING (tenant_id = current_tenant_id());

GRANT USAGE ON SCHEMA public TO secretaire_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO secretaire_app;
REVOKE UPDATE, DELETE ON audit_log FROM secretaire_app;
REVOKE INSERT, UPDATE, DELETE ON tenants FROM secretaire_app;  -- créés par l'admin uniquement
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO secretaire_app;

-- ============================================================================
-- MACHINE À ÉTATS — transitions autorisées, appliquées par la base
-- ============================================================================
CREATE TABLE IF NOT EXISTS etats_transitions (
  depuis etat_conversation NOT NULL,
  vers   etat_conversation NOT NULL,
  PRIMARY KEY (depuis, vers)
);
INSERT INTO etats_transitions (depuis, vers) VALUES
  ('accueil','qualification'), ('accueil','faq'), ('accueil','rdv'),
  ('accueil','escalade'), ('accueil','cloture'),
  ('qualification','rdv'), ('qualification','faq'), ('qualification','escalade'),
  ('qualification','cloture'),
  ('faq','faq'), ('faq','qualification'), ('faq','rdv'), ('faq','escalade'), ('faq','cloture'),
  ('rdv','faq'), ('rdv','escalade'), ('rdv','cloture'),
  ('escalade','cloture'),          -- seule sortie d'escalade : clôture (par un humain)
  ('cloture','accueil')            -- réouverture si le contact revient
ON CONFLICT DO NOTHING;

-- Le rôle applicatif lit la table des transitions mais ne la modifie jamais.
GRANT SELECT ON etats_transitions TO secretaire_app;

CREATE OR REPLACE FUNCTION fn_transition_etat(
  p_conversation_id uuid,
  p_nouvel_etat etat_conversation,
  p_contexte_patch jsonb DEFAULT '{}'
) RETURNS conversations
LANGUAGE plpgsql AS $$
DECLARE
  v_conv conversations;
BEGIN
  SELECT * INTO v_conv FROM conversations WHERE id = p_conversation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation % introuvable (ou hors tenant courant)', p_conversation_id
      USING ERRCODE = 'P0002';
  END IF;

  IF v_conv.etat = p_nouvel_etat THEN
    -- rester dans le même état = autorisé (tour de boucle FAQ, etc.)
    NULL;
  ELSIF NOT EXISTS (SELECT 1 FROM etats_transitions
                    WHERE depuis = v_conv.etat AND vers = p_nouvel_etat) THEN
    RAISE EXCEPTION 'transition interdite: % -> %', v_conv.etat, p_nouvel_etat
      USING ERRCODE = 'P0003';
  END IF;

  UPDATE conversations
     SET etat = p_nouvel_etat,
         contexte = contexte || p_contexte_patch,
         derniere_activite = now()
   WHERE id = p_conversation_id
   RETURNING * INTO v_conv;

  INSERT INTO audit_log (tenant_id, action, entite, entite_id, details)
  VALUES (v_conv.tenant_id, 'transition_etat', 'conversations', v_conv.id::text,
          jsonb_build_object('vers', p_nouvel_etat));
  RETURN v_conv;
END $$;

-- ============================================================================
-- RENDEZ-VOUS — logique métier
-- ============================================================================

-- Créneaux disponibles pour un agenda et un jour donnés, à partir des horaires
-- d'ouverture du tenant (jsonb) moins les RDV actifs. Respecte le fuseau du tenant.
CREATE OR REPLACE FUNCTION fn_creneaux_disponibles(
  p_agenda_id uuid,
  p_jour date
) RETURNS TABLE (debut timestamptz, fin timestamptz)
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_agenda agendas;
  v_tenant tenants;
  v_jour_cle text;
  v_plage jsonb;
BEGIN
  SELECT * INTO v_agenda FROM agendas WHERE id = p_agenda_id AND actif;
  IF NOT FOUND THEN RETURN; END IF;
  SELECT * INTO v_tenant FROM tenants WHERE id = v_agenda.tenant_id;
  IF NOT FOUND THEN RETURN; END IF;  -- RLS : agenda hors tenant courant

  v_jour_cle := (ARRAY['dim','lun','mar','mer','jeu','ven','sam'])
                [EXTRACT(dow FROM p_jour)::int + 1];

  FOR v_plage IN SELECT * FROM jsonb_array_elements(COALESCE(v_tenant.horaires -> v_jour_cle, '[]'))
  LOOP
    RETURN QUERY
    WITH bornes AS (
      SELECT ((p_jour::text || ' ' || (v_plage->>0))::timestamp AT TIME ZONE v_tenant.fuseau) AS ouverture,
             ((p_jour::text || ' ' || (v_plage->>1))::timestamp AT TIME ZONE v_tenant.fuseau) AS fermeture
    ),
    slots AS (
      SELECT gs AS s_debut,
             gs + make_interval(mins => v_agenda.duree_creneau_min) AS s_fin
      FROM bornes,
           generate_series(ouverture,
                           fermeture - make_interval(mins => v_agenda.duree_creneau_min),
                           make_interval(mins => v_agenda.duree_creneau_min)) gs
    )
    SELECT s_debut, s_fin FROM slots
    WHERE s_debut > now()   -- pas de créneau dans le passé
      AND NOT EXISTS (
        SELECT 1 FROM rdv r
        WHERE r.agenda_id = p_agenda_id
          AND r.statut IN ('demande','confirme')
          AND tstzrange(r.debut, r.fin) && tstzrange(slots.s_debut, slots.s_fin)
      )
    ORDER BY s_debut;
  END LOOP;
END $$;

-- Prise de RDV transactionnelle : vérifie horaires + conflits, écrit l'audit.
-- En cas de créneau déjà pris (course entre 2 conversations), la contrainte
-- d'exclusion lève exclusion_violation → convertie en erreur métier lisible.
CREATE OR REPLACE FUNCTION fn_prendre_rdv(
  p_agenda_id uuid,
  p_conversation_id uuid,
  p_contact_nom text,
  p_contact_externe text,
  p_motif text,
  p_debut timestamptz,
  p_fin timestamptz,
  p_urgence boolean DEFAULT false
) RETURNS rdv
LANGUAGE plpgsql AS $$
DECLARE
  v_rdv rdv;
  v_tenant_id uuid;
  v_dans_horaires boolean;
BEGIN
  SELECT tenant_id INTO v_tenant_id FROM agendas WHERE id = p_agenda_id AND actif;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'agenda % introuvable ou inactif', p_agenda_id USING ERRCODE = 'P0002';
  END IF;

  -- Le créneau demandé doit correspondre à un créneau proposable (sauf urgence
  -- clinique, qui peut être hors grille mais reste soumise à l'anti-conflit).
  SELECT EXISTS (
    SELECT 1 FROM fn_creneaux_disponibles(p_agenda_id, (p_debut AT TIME ZONE
      (SELECT fuseau FROM tenants WHERE id = v_tenant_id))::date) c
    WHERE c.debut = p_debut AND c.fin = p_fin
  ) INTO v_dans_horaires;

  IF NOT v_dans_horaires AND NOT p_urgence THEN
    RAISE EXCEPTION 'creneau hors horaires ou deja pris: % -> %', p_debut, p_fin
      USING ERRCODE = 'P0004';
  END IF;

  INSERT INTO rdv (tenant_id, agenda_id, conversation_id, contact_nom,
                   contact_externe, motif, urgence, debut, fin, statut)
  VALUES (v_tenant_id, p_agenda_id, p_conversation_id, p_contact_nom,
          p_contact_externe, p_motif, p_urgence, p_debut, p_fin, 'confirme')
  RETURNING * INTO v_rdv;

  INSERT INTO audit_log (tenant_id, action, entite, entite_id, details)
  VALUES (v_tenant_id, 'rdv_cree', 'rdv', v_rdv.id::text,
          jsonb_build_object('debut', p_debut, 'motif', p_motif, 'urgence', p_urgence));

  -- Relance J-1 planifiée automatiquement
  INSERT INTO relances (tenant_id, conversation_id, type, cible_ref, echeance, message_modele)
  VALUES (v_tenant_id, p_conversation_id, 'rappel_rdv', v_rdv.id::text,
          p_debut - interval '24 hours',
          'Rappel : vous avez rendez-vous demain à {heure}. Répondez OUI pour confirmer, ANNULER pour annuler.');

  RETURN v_rdv;
EXCEPTION
  WHEN exclusion_violation THEN
    RAISE EXCEPTION 'conflit: le creneau % est deja reserve', p_debut USING ERRCODE = 'P0005';
END $$;

CREATE OR REPLACE FUNCTION fn_annuler_rdv(p_rdv_id uuid, p_par text DEFAULT 'agent_ia')
RETURNS rdv LANGUAGE plpgsql AS $$
DECLARE v_rdv rdv;
BEGIN
  UPDATE rdv SET statut = 'annule' WHERE id = p_rdv_id
    AND statut IN ('demande','confirme') RETURNING * INTO v_rdv;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'rdv % introuvable ou non annulable', p_rdv_id USING ERRCODE = 'P0002';
  END IF;
  UPDATE relances SET statut = 'abandonnee'
    WHERE cible_ref = p_rdv_id::text AND statut = 'planifiee';
  INSERT INTO audit_log (tenant_id, acteur, action, entite, entite_id)
  VALUES (v_rdv.tenant_id, p_par, 'rdv_annule', 'rdv', v_rdv.id::text);
  RETURN v_rdv;
END $$;

-- Report = annulation + nouvelle prise (transactionnel, tout ou rien)
CREATE OR REPLACE FUNCTION fn_reporter_rdv(
  p_rdv_id uuid, p_nouveau_debut timestamptz, p_nouvelle_fin timestamptz
) RETURNS rdv LANGUAGE plpgsql AS $$
DECLARE v_ancien rdv; v_nouveau rdv;
BEGIN
  SELECT * INTO v_ancien FROM rdv WHERE id = p_rdv_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'rdv % introuvable', p_rdv_id USING ERRCODE = 'P0002';
  END IF;
  UPDATE rdv SET statut = 'reporte' WHERE id = p_rdv_id;
  v_nouveau := fn_prendre_rdv(v_ancien.agenda_id, v_ancien.conversation_id,
                              v_ancien.contact_nom, v_ancien.contact_externe,
                              v_ancien.motif, p_nouveau_debut, p_nouvelle_fin,
                              v_ancien.urgence);
  INSERT INTO audit_log (tenant_id, action, entite, entite_id, details)
  VALUES (v_ancien.tenant_id, 'rdv_reporte', 'rdv', p_rdv_id::text,
          jsonb_build_object('nouveau_rdv', v_nouveau.id));
  RETURN v_nouveau;
END $$;

-- ============================================================================
-- FAQ — recherche avec seuil de confiance
-- Si le meilleur score est sous le seuil du tenant : réponse vide + escalade
-- recommandée. L'agent NE DOIT PAS inventer.
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_recherche_faq(p_question text)
RETURNS TABLE (reponse text, question_ref text, confiance numeric, sous_seuil boolean)
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_seuil numeric;
BEGIN
  SELECT seuil_confiance_faq INTO v_seuil FROM tenants WHERE id = current_tenant_id();
  RETURN QUERY
  SELECT bc.reponse, bc.question,
         ts_rank(bc.tsv, websearch_to_tsquery('fr_unaccent', p_question))::numeric,
         ts_rank(bc.tsv, websearch_to_tsquery('fr_unaccent', p_question)) < COALESCE(v_seuil, 0.05)
  FROM base_connaissances bc
  WHERE bc.actif
    AND bc.tsv @@ websearch_to_tsquery('fr_unaccent', p_question)
  ORDER BY 3 DESC
  LIMIT 3;
END $$;

-- ============================================================================
-- LEADS — score de priorité
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_score_lead(
  p_urgence text, p_budget numeric, p_completude numeric  -- completude 0..1
) RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT LEAST(100, GREATEST(0,
    CASE p_urgence
      WHEN 'immediate'    THEN 40
      WHEN 'ce_mois'      THEN 30
      WHEN 'ce_trimestre' THEN 15
      ELSE 5 END
    + CASE WHEN p_budget IS NULL THEN 0
           WHEN p_budget <= 0    THEN 0
           ELSE 30 END
    + (COALESCE(p_completude, 0) * 30)::int
  ))
$$;

CREATE OR REPLACE FUNCTION fn_upsert_lead(
  p_conversation_id uuid, p_champs jsonb
) RETURNS leads LANGUAGE plpgsql AS $$
DECLARE
  v_lead leads;
  v_tenant_id uuid;
  v_completude numeric;
BEGIN
  SELECT tenant_id INTO v_tenant_id FROM conversations WHERE id = p_conversation_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation % introuvable', p_conversation_id USING ERRCODE = 'P0002';
  END IF;

  SELECT id INTO v_lead FROM leads
   WHERE conversation_id = p_conversation_id AND statut IN ('nouveau','en_qualification')
   ORDER BY cree_le DESC LIMIT 1;

  IF NOT FOUND THEN
    INSERT INTO leads (tenant_id, conversation_id, statut)
    VALUES (v_tenant_id, p_conversation_id, 'en_qualification')
    RETURNING * INTO v_lead;
  END IF;

  UPDATE leads SET
    nom       = COALESCE(p_champs->>'nom', nom),
    telephone = COALESCE(p_champs->>'telephone', telephone),
    email     = COALESCE(p_champs->>'email', email),
    besoin    = COALESCE(p_champs->>'besoin', besoin),
    budget    = COALESCE((p_champs->>'budget')::numeric, budget),
    urgence   = COALESCE(p_champs->>'urgence', urgence),
    details   = details || COALESCE(p_champs->'details', '{}'),
    maj_le    = now()
  WHERE id = v_lead.id RETURNING * INTO v_lead;

  v_completude := (
    (v_lead.nom IS NOT NULL)::int + (v_lead.telephone IS NOT NULL OR v_lead.email IS NOT NULL)::int
    + (v_lead.besoin IS NOT NULL)::int + (v_lead.urgence IS NOT NULL)::int
  )::numeric / 4;

  UPDATE leads SET
    score_priorite = fn_score_lead(v_lead.urgence, v_lead.budget, v_completude),
    statut = CASE WHEN v_completude >= 1 THEN 'qualifie'::statut_lead ELSE statut END
  WHERE id = v_lead.id RETURNING * INTO v_lead;

  INSERT INTO audit_log (tenant_id, action, entite, entite_id, details)
  VALUES (v_tenant_id, 'lead_maj', 'leads', v_lead.id::text,
          jsonb_build_object('score', v_lead.score_priorite, 'statut', v_lead.statut));
  RETURN v_lead;
END $$;

-- ============================================================================
-- ESCALADE — création + transition d'état en une transaction
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_escalader(
  p_conversation_id uuid, p_motif motif_escalade, p_resume text
) RETURNS escalades LANGUAGE plpgsql AS $$
DECLARE v_esc escalades; v_conv conversations;
BEGIN
  v_conv := fn_transition_etat(p_conversation_id, 'escalade');
  INSERT INTO escalades (tenant_id, conversation_id, motif, resume)
  VALUES (v_conv.tenant_id, p_conversation_id, p_motif, p_resume)
  RETURNING * INTO v_esc;
  INSERT INTO audit_log (tenant_id, action, entite, entite_id, details)
  VALUES (v_conv.tenant_id, 'escalade_ouverte', 'escalades', v_esc.id::text,
          jsonb_build_object('motif', p_motif));
  RETURN v_esc;
END $$;

-- ============================================================================
-- RATE LIMITING — fenêtre glissante d'une minute par tenant
-- Retourne false si la limite est dépassée (le workflow n8n coupe court).
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_check_rate_limit() RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE
  v_limite integer;
  v_compteur integer;
BEGIN
  SELECT rate_limit_msg_par_min INTO v_limite FROM tenants WHERE id = current_tenant_id();
  IF NOT FOUND THEN RETURN false; END IF;

  INSERT INTO rate_limit_compteurs (tenant_id, fenetre, compteur)
  VALUES (current_tenant_id(), date_trunc('minute', now()), 1)
  ON CONFLICT (tenant_id, fenetre) DO UPDATE SET compteur = rate_limit_compteurs.compteur + 1
  RETURNING compteur INTO v_compteur;

  DELETE FROM rate_limit_compteurs
   WHERE tenant_id = current_tenant_id() AND fenetre < now() - interval '10 minutes';

  RETURN v_compteur <= v_limite;
END $$;

-- ============================================================================
-- SECRETS — accès chiffré (la clé vient de l'application, jamais stockée)
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_set_secret(p_cle text, p_valeur text, p_cle_chiffrement text)
RETURNS void LANGUAGE sql AS $$
  INSERT INTO tenant_secrets (tenant_id, cle, valeur_chiffree)
  VALUES (current_tenant_id(), p_cle, pgp_sym_encrypt(p_valeur, p_cle_chiffrement))
  ON CONFLICT (tenant_id, cle)
  DO UPDATE SET valeur_chiffree = EXCLUDED.valeur_chiffree, maj_le = now();
$$;

CREATE OR REPLACE FUNCTION fn_get_secret(p_cle text, p_cle_chiffrement text)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT pgp_sym_decrypt(valeur_chiffree, p_cle_chiffrement)
  FROM tenant_secrets WHERE tenant_id = current_tenant_id() AND cle = p_cle;
$$;

-- ============================================================================
-- Résolution du tenant à partir du canal entrant (exécutée AVANT de fixer
-- app.tenant_id — d'où SECURITY DEFINER, portée minimale en lecture seule).
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_resoudre_tenant(p_canal canal_type, p_identifiant text)
RETURNS TABLE (tenant_id uuid, slug text, secteur secteur_activite, canal_config jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT t.id, t.slug, t.secteur, tc.config
  FROM tenant_canaux tc
  JOIN tenants t ON t.id = tc.tenant_id AND t.actif
  WHERE tc.canal = p_canal AND tc.identifiant_externe = p_identifiant AND tc.actif
$$;
REVOKE ALL ON FUNCTION fn_resoudre_tenant(canal_type, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_resoudre_tenant(canal_type, text) TO secretaire_app;
