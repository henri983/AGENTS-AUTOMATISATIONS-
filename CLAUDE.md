# Projet Atelier — Agence d'automatisation IA

Agence d'automatisation IA ciblant les PME en France et au Cameroun
(cliniques privées, agences immobilières, écoles privées). Le repo est
organisé en **modules portables** : chaque module vit dans `modules/<nom>/`,
embarque sa stack Docker Compose, ses migrations, ses tests et ses scripts
DevOps, et doit pouvoir être redéployé seul sur n'importe quelle machine.

> Note : ce repo était vide au moment de la création du premier module ; il
> n'y a pas (encore) de code « Atelier v3 » antérieur ici. Les conventions
> ci-dessous font office de socle commun pour les modules à venir.

## Modules

| Module | Rôle | Docs |
|---|---|---|
| `modules/secretaire-virtuelle/` | Secrétaire virtuelle IA multicanal (WhatsApp/email/formulaire), multi-tenant, RDV, leads, relances, escalade | `modules/secretaire-virtuelle/README.md` |

## Stack commune

- **n8n** : orchestration des workflows (exportés en JSON dans le repo, source
  de vérité versionnée).
- **PostgreSQL 16** : état, logique métier critique (RLS multi-tenant,
  contraintes, machines à états), audit.
- **Caddy** : HTTPS automatique (Let's Encrypt).
- **Docker Compose** : un `docker-compose.yml` par module.
- **Claude API (Anthropic)** : modèle par défaut `claude-opus-4-8`
  (variable `CLAUDE_MODEL`), sorties structurées JSON (`output_config`).

## Conventions

1. **La base garantit, n8n orchestre.** Toute invariante critique (isolation
   tenant, anti-conflit, transitions d'état) est imposée par PostgreSQL, pas
   par le code de workflow.
2. **Multi-tenant partout** : RLS `FORCE`, rôle applicatif dédié sans bypass,
   `app.tenant_id` fixé en portée transaction par les fonctions `fn_api_*`.
3. **Nœuds Postgres n8n = une requête paramétrée** appelant une fonction
   `fn_api_*` — jamais de SQL concaténé avec du contenu utilisateur.
4. **Secrets** : jamais en clair dans le repo ; `.env` (600, non commité,
   généré par `install.sh`) + secrets tenants chiffrés en base
   (`pgp_sym_encrypt`, clé `APP_ENCRYPTION_KEY` côté application).
5. **Tests exécutables et logs honnêtes** : `tests/run_tests.sh` par module,
   monté sur un PostgreSQL éphémère ; les résultats réels sont commités dans
   `tests/RESULTATS_TESTS.md` et les limites dans `docs/LIMITES.md` — on ne
   prétend jamais avoir validé ce qui exige un déploiement réel (WhatsApp,
   Let's Encrypt…).
6. **DevOps kit par module** : `install.sh` (idempotent), `backup.sh`
   (chiffré gpg), `restore.sh`, `healthcheck.sh` (cron-compatible, `--alerte`),
   `update.sh` (avec rollback automatique).
7. **Portabilité** : configuration client exportable/importable en JSON
   (`export_tenant.sh` / `onboard_tenant.sh`), même format dans les deux sens.
8. **Langue** : code, commentaires, docs et messages en français (cible :
   opérateurs francophones).

## Commandes utiles

```bash
# Tests du module secrétaire (PostgreSQL éphémère, sans Docker)
modules/secretaire-virtuelle/tests/run_tests.sh

# Déploiement complet du module
cd modules/secretaire-virtuelle && scripts/install.sh

# Santé / sauvegarde / mise à jour
scripts/healthcheck.sh [--alerte]
scripts/backup.sh
scripts/update.sh
```

## Pour continuer (backlog connu)

Voir `modules/secretaire-virtuelle/docs/LIMITES.md` : synchronisation Google
Calendar/CalDAV, médias WhatsApp (audio/images), interface de gestion des
escalades, relances paiement/devis branchées sur une facturation, embeddings
(pgvector) pour les grosses bases de connaissances, plafond de coût IA par
tenant.
