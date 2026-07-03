# Module Secrétaire Virtuelle IA

Agent d'assistanat automatisé pour PME (cliniques, agences immobilières,
écoles privées) — multicanal (WhatsApp Business, email, formulaire web),
multi-tenant strict, machine à états par conversation, prise de RDV
anti-conflit, qualification de leads, relances automatiques et escalade
humaine. Stack : **n8n + PostgreSQL 16 + Caddy + Docker Compose + Claude API**.

## Démarrage rapide

```bash
cp .env.example .env          # renseigner DOMAINE, EMAIL_ACME, SMTP_FROM
scripts/install.sh            # secrets + stack + migrations + prompts
# puis suivre docs/ONBOARDING.md (credentials n8n, import des workflows)
scripts/onboard_tenant.sh     # premier client en < 30 min
```

## Contenu

| Dossier | Rôle |
|---|---|
| `db/` | Migrations SQL : schéma multi-tenant RLS, machine à états, anti-conflit RDV, audit, couche API n8n (`fn_api_*`) |
| `n8n/workflows/` | 5 workflows importables : réception multicanal, qualification de lead, prise de RDV, relances, escalade |
| `prompts/` | Prompts système par secteur + garde-fous communs (anti-hallucination, anti-injection) — chargés en base par `install.sh` |
| `scripts/` | install, backup chiffré, restore, healthcheck, update avec rollback, onboarding/export/import tenant |
| `tests/` | Suite exécutable (`run_tests.sh`) : 33 assertions sur PostgreSQL réel + logs dans `RESULTATS_TESTS.md` |
| `docs/` | `ARCHITECTURE.md` (diagrammes), `ONBOARDING.md` (client < 30 min), `LIMITES.md` (périmètre honnête) |
| `config/` | `tenant.exemple.json` — format portable d'export/import d'un client |

## Garanties principales (imposées par la base, testées)

- **Isolation multi-tenant** : Row Level Security forcée ; zéro donnée visible
  sans tenant de session ; secrets chiffrés au repos (`pgp_sym_encrypt`).
- **Anti-conflit RDV** : contrainte d'exclusion GiST — deux workflows
  concurrents ne peuvent pas réserver le même créneau.
- **Machine à états** : transitions validées en base ; l'état `escalade` est
  verrouillé jusqu'à clôture humaine.
- **Zéro invention** : FAQ limitée à la base de connaissances du tenant avec
  seuil de confiance ; en dessous du seuil (ou en cas d'erreur technique),
  l'agent escalade au lieu de répondre.
- **Audit** : toute action (RDV, message, escalade, relance, onboarding) est
  tracée dans `audit_log`, inaltérable par le rôle applicatif.

## Tests

```bash
tests/run_tests.sh    # cluster PostgreSQL éphémère, aucune dépendance Docker
```

Voir `tests/RESULTATS_TESTS.md` pour les logs et `docs/LIMITES.md` pour ce qui
ne peut être validé qu'en déploiement réel (WhatsApp, Let's Encrypt, appels
Claude, import n8n).
