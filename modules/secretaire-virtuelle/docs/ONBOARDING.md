# Onboarder un nouveau client en moins de 30 minutes

Prérequis (une seule fois par machine, pas par client) : `scripts/install.sh`
exécuté, credentials n8n créés, workflows importés et liés (section
« Première installation » ci-dessous).

## Checklist client (~25 min)

| # | Étape | Durée | Comment |
|---|---|---|---|
| 1 | Collecter les infos | 5 min | Nom, secteur, horaires d'ouverture, email d'escalade, nom du praticien/agent, durée de créneau |
| 2 | Préparer la FAQ | 10 min | Fichier CSV `question;réponse;tags` (10 à 30 entrées suffisent : horaires, tarifs, adresse, assurances/documents/process) |
| 3 | Créer le tenant | 3 min | `scripts/onboard_tenant.sh` (interactif) ou `scripts/onboard_tenant.sh client.json` |
| 4 | Connecter WhatsApp | 5 min | Voir ci-dessous |
| 5 | Tester | 2 min | Envoyer « Quels sont vos horaires ? » puis « Je veux un rendez-vous » sur le numéro |

Aucune modification de workflow n8n n'est nécessaire par client : le routage
multi-tenant est automatique (résolution par identifiant de canal).

### Étape 4 — WhatsApp Business Cloud API (Meta)

1. Dans [Meta for Developers](https://developers.facebook.com) : app Business
   → produit WhatsApp → récupérer le **phone_number_id** et générer un
   **token permanent** (système user + permission `whatsapp_business_messaging`).
2. Les fournir à `onboard_tenant.sh` (le token est chiffré en base, jamais en
   clair).
3. Configuration → Webhooks :
   - URL de rappel : `https://VOTRE_DOMAINE/webhook/secretaire/whatsapp`
   - Verify token : valeur `WHATSAPP_VERIFY_TOKEN` du `.env`
   - S'abonner au champ **messages**.

Le webhook de vérification (GET) est géré par le workflow 01.

### Formulaire web

Faire pointer le formulaire du site client vers :
`POST https://VOTRE_DOMAINE/webhook/secretaire/formulaire`
avec le JSON `{ "token": "<identifiant_externe du canal>", "nom", "email", "message" }`.
La réponse de l'agent part par email à l'adresse fournie.

### Email entrant

Configurer le relais du fournisseur (Mailgun/SES/Brevo « inbound parse ») vers
`POST https://VOTRE_DOMAINE/webhook/secretaire/email-entrant` avec
`{ to, from, from_name, subject, text, message_id }`, et déclarer l'adresse
destinataire comme canal `email` du tenant.

## Première installation (une fois par machine)

1. `cp .env.example .env` → renseigner `DOMAINE`, `EMAIL_ACME`, `SMTP_FROM`.
2. `scripts/install.sh` (génère les secrets, démarre la stack, applique les
   migrations, charge les prompts).
3. Ouvrir `https://DOMAINE`, créer le compte n8n.
4. Credentials n8n (menu Credentials) :
   - **Postgres Secretaire** : host `postgres`, base `secretaire`,
     user `secretaire_app`, mot de passe = `POSTGRES_APP_PASSWORD` du `.env` ;
   - **Anthropic API (x-api-key)** : type *Header Auth*, nom d'en-tête
     `x-api-key`, valeur = votre clé Anthropic ;
   - **SMTP Secretaire** : votre serveur SMTP.
5. Importer les 5 fichiers `n8n/workflows/*.json` (menu Workflows → Import).
6. Dans « Secrétaire 01 — Réception multicanal » : sélectionner le credential
   sur chaque nœud Postgres/SMTP/HTTP marqué `CONFIGURER`, puis lier les trois
   nœuds « Sous-workflow » aux workflows 02, 03 et 05 importés.
7. Activer les workflows 01 et 04.
8. `scripts/healthcheck.sh` doit répondre « sain » (le test HTTPS ne passe
   qu'une fois le DNS pointé).

## Exploitation courante

- **Sauvegarde** : `scripts/backup.sh` (cron quotidien conseillé) — archive
  chiffrée, à copier hors machine avec la passphrase.
- **Surveillance** : `scripts/healthcheck.sh --alerte` en cron toutes les 5 min.
- **Mise à jour** : `scripts/update.sh` (sauvegarde → update → healthcheck →
  rollback automatique si échec).
- **Migration de machine** : `scripts/export_tenant.sh <slug>` par client +
  `backup.sh`, puis `restore.sh` ou `onboard_tenant.sh fichier.json` sur la
  nouvelle machine (les secrets sont à ressaisir : ils sont chiffrés avec la
  clé locale).
- **Consulter l'audit** :
  `docker compose exec postgres psql -U postgres -d secretaire -c "SELECT cree_le, acteur, action, entite_id, details FROM audit_log ORDER BY cree_le DESC LIMIT 50;"`
- **Clôturer une escalade** (rend la main à l'agent) :
  `UPDATE escalades SET statut='resolue', resolue_le=now(), assignee='<nom>' WHERE id='<ticket>';`
  puis `SELECT fn_transition_etat('<conversation_id>', 'cloture');`
