-- ============================================================================
-- Données de démonstration : tenant pilote "Clinique Sainte-Marie" (Douala)
-- + un second tenant (agence immo, Lyon) pour prouver l'isolation multi-tenant.
-- À exécuter en tant qu'administrateur (la RLS bloque le rôle applicatif).
-- ============================================================================

INSERT INTO tenants (id, slug, nom, secteur, fuseau, horaires, regles_metier, contact_escalade, seuil_confiance_faq)
VALUES
  ('11111111-1111-1111-1111-111111111111', 'clinique-sainte-marie',
   'Clinique Sainte-Marie', 'clinique', 'Africa/Douala',
   '{"lun":[["08:00","12:00"],["14:00","17:00"]],
     "mar":[["08:00","12:00"],["14:00","17:00"]],
     "mer":[["08:00","12:00"],["14:00","17:00"]],
     "jeu":[["08:00","12:00"],["14:00","17:00"]],
     "ven":[["08:00","12:00"]],
     "sam":[["09:00","12:00"]]}',
   '{"motifs_rdv": ["consultation", "suivi", "urgence"],
     "rappel_avant_heures": 24,
     "urgence_escalade_immediate": true,
     "champs_qualification": ["nom", "telephone", "motif"]}',
   '{"email": "accueil@clinique-sainte-marie.example", "whatsapp": "+237600000001"}',
   0.05),
  ('22222222-2222-2222-2222-222222222222', 'agence-lyon-sud',
   'Agence Lyon Sud Immobilier', 'immobilier', 'Europe/Paris',
   '{"lun":[["09:00","18:00"]], "mar":[["09:00","18:00"]], "mer":[["09:00","18:00"]],
     "jeu":[["09:00","18:00"]], "ven":[["09:00","17:00"]]}',
   '{"motifs_rdv": ["visite", "estimation", "signature"],
     "champs_qualification": ["nom", "telephone", "budget", "type_bien", "zone"]}',
   '{"email": "contact@agence-lyon-sud.example"}',
   0.05)
ON CONFLICT (id) DO NOTHING;

INSERT INTO agendas (id, tenant_id, nom, duree_creneau_min) VALUES
  ('aaaaaaaa-1111-1111-1111-111111111111', '11111111-1111-1111-1111-111111111111', 'Dr Mballa — Médecine générale', 30),
  ('aaaaaaaa-2222-2222-2222-222222222222', '22222222-2222-2222-2222-222222222222', 'Visites — Lyon Sud', 60)
ON CONFLICT (id) DO NOTHING;

INSERT INTO tenant_canaux (tenant_id, canal, identifiant_externe, config) VALUES
  ('11111111-1111-1111-1111-111111111111', 'whatsapp', '100000000000001',
   '{"affichage": "Clinique Sainte-Marie"}'),
  ('11111111-1111-1111-1111-111111111111', 'formulaire_web', 'form_csm_7f3a9b',
   '{}'),
  ('22222222-2222-2222-2222-222222222222', 'whatsapp', '100000000000002',
   '{"affichage": "Agence Lyon Sud"}'),
  ('22222222-2222-2222-2222-222222222222', 'email', 'contact@agence-lyon-sud.example',
   '{}')
ON CONFLICT DO NOTHING;

-- Base de connaissances — clinique
INSERT INTO base_connaissances (tenant_id, question, reponse, tags) VALUES
  ('11111111-1111-1111-1111-111111111111',
   'Quels sont vos horaires d''ouverture ?',
   'La clinique est ouverte du lundi au jeudi de 8h à 12h et de 14h à 17h, le vendredi de 8h à 12h, et le samedi de 9h à 12h.',
   '{horaires,ouverture}'),
  ('11111111-1111-1111-1111-111111111111',
   'Quel est le tarif d''une consultation ?',
   'Une consultation de médecine générale coûte 10 000 FCFA. Les consultations spécialisées sont à partir de 15 000 FCFA.',
   '{tarifs,prix,consultation}'),
  ('11111111-1111-1111-1111-111111111111',
   'Où se trouve la clinique ?',
   'La clinique Sainte-Marie est située au 45 rue de la Réunification, quartier Bonapriso, Douala. Parking gratuit sur place.',
   '{adresse,localisation,acces}'),
  ('11111111-1111-1111-1111-111111111111',
   'Acceptez-vous les assurances santé ?',
   'Oui, nous acceptons les principales assurances (Activa, Saham, Ascoma). Merci de vous munir de votre carte d''assuré.',
   '{assurance,mutuelle,paiement}')
ON CONFLICT DO NOTHING;

-- Base de connaissances — agence immo (pour le test d'isolation)
INSERT INTO base_connaissances (tenant_id, question, reponse, tags) VALUES
  ('22222222-2222-2222-2222-222222222222',
   'Quels sont vos frais d''agence ?',
   'Nos honoraires sont de 4 % du prix de vente, à la charge du vendeur.',
   '{tarifs,frais,honoraires}')
ON CONFLICT DO NOTHING;
