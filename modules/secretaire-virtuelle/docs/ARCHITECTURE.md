# Architecture — Secrétaire Virtuelle IA

## Vue d'ensemble

```mermaid
flowchart LR
    subgraph Canaux entrants
        WA[WhatsApp Business\nCloud API]
        FORM[Formulaire web]
        MAIL[Email entrant\nrelais fournisseur]
    end

    subgraph VPS [Docker Compose]
        CADDY[Caddy\nHTTPS Lets Encrypt]
        subgraph N8N [n8n — workflow 01 Réception]
            NORM[Normalisation\nmulticanal]
            TENANT[Résolution tenant\nfn_resoudre_tenant]
            RATE[Rate limit +\nidempotence webhook]
            CTX[Contexte IA :\nprompt secteur, FAQ+seuil,\nhistorique, créneaux]
            IA[Claude API\nsortie JSON structurée]
            PARSE[Garde-fous :\nseuil confiance,\ntransitions valides]
            ROUTE{Routeur\nd'actions}
        end
        subgraph SOUS [Sous-workflows n8n]
            W02[02 Qualification\nde lead]
            W03[03 Prise de RDV\nanti-conflit]
            W05[05 Escalade\nhumaine]
        end
        W04[04 Relances\ncron 15 min]
        PG[(PostgreSQL 16\nRLS multi-tenant\nmachine à états\naudit append-only)]
    end

    subgraph Sorties
        WAOUT[WhatsApp sortant]
        SMTP[Email SMTP]
        HUM[Équipe humaine\nemail d'alerte]
    end

    WA --> CADDY
    FORM --> CADDY
    MAIL --> CADDY
    CADDY --> NORM --> TENANT --> RATE --> CTX --> IA --> PARSE --> ROUTE
    TENANT <--> PG
    RATE <--> PG
    CTX <--> PG
    ROUTE -->|repondre / cloturer| PG
    ROUTE -->|qualifier_lead| W02 --> PG
    ROUTE -->|prendre_rdv| W03 --> PG
    ROUTE -->|escalader| W05 --> PG
    W02 -->|lead qualifié| HUM
    W05 -->|résumé contexte| HUM
    W04 <--> PG
    W04 --> WAOUT & SMTP
    PG -->|réponse validée| WAOUT & SMTP
```

## Machine à états par conversation

Chaque conversation a un état explicite, stocké en base et **imposé par la
base** (`fn_transition_etat` rejette toute transition absente de la table
`etats_transitions`, code erreur `P0003`). L'IA propose une transition ; la
base la valide.

```mermaid
stateDiagram-v2
    [*] --> accueil
    accueil --> qualification
    accueil --> faq
    accueil --> rdv
    accueil --> escalade
    accueil --> cloture
    qualification --> rdv
    qualification --> faq
    qualification --> escalade
    qualification --> cloture
    faq --> faq
    faq --> qualification
    faq --> rdv
    faq --> escalade
    faq --> cloture
    rdv --> faq
    rdv --> escalade
    rdv --> cloture
    escalade --> cloture : humain uniquement
    cloture --> accueil : réouverture
```

Point clé : une fois en `escalade`, **l'agent ne peut pas reprendre la main**
— la seule sortie est `cloture`, décidée par un humain.

## Où vit la logique métier (et pourquoi)

| Garantie | Mécanisme | Où |
|---|---|---|
| Isolation multi-tenant | Row Level Security (`FORCE`), rôle applicatif sans bypass, `app.tenant_id` fixé par transaction | PostgreSQL |
| Anti-conflit RDV | Contrainte d'exclusion GiST sur `tstzrange(debut, fin)` par agenda | PostgreSQL |
| Transitions d'état | Table `etats_transitions` + `fn_transition_etat` | PostgreSQL |
| Seuil de confiance FAQ | `ts_rank` plein-texte français vs `tenants.seuil_confiance_faq` ; double seuil côté IA (`confiance < 0.6` → escalade forcée) | PostgreSQL + workflow 01 |
| Audit | Table `audit_log` append-only (UPDATE/DELETE révoqués pour le rôle applicatif) | PostgreSQL |
| Secrets tenants | `pgp_sym_encrypt` avec clé applicative hors base | PostgreSQL + env n8n |
| Rate limiting | Compteur par fenêtre glissante d'une minute, par tenant | PostgreSQL |
| Idempotence webhooks | Contrainte unique `(tenant, canal, ref_externe)` sur les messages | PostgreSQL |
| Anti-injection / anti-hallucination | Prompt (balises `<message_client>`, réponse JSON structurée `output_config`), validation de la transition proposée, fallback escalade sur toute erreur de parsing | Prompts + workflow 01 |

Le principe directeur : **n8n orchestre, PostgreSQL garantit**. Deux exécutions
concurrentes de workflows ne peuvent ni réserver le même créneau, ni voir les
données d'un autre tenant, ni contourner la machine à états — même si un
workflow est bugué ou si l'IA propose une action invalide.

## Interface n8n ↔ base : la couche `fn_api_*`

Chaque nœud Postgres exécute **une seule requête paramétrée** (`$1, $2…`) qui
appelle une fonction `fn_api_*` (migration 004). Ces fonctions :

1. fixent `app.tenant_id` en portée transaction (`set_config(..., true)`),
2. exécutent la logique sous RLS (SECURITY INVOKER, rôle `secretaire_app`),
3. convertissent les erreurs métier en JSON (`{"ok": false, "erreur": ...}`)
   pour que le workflow reformule au client au lieu de planter.

Le `tenant_id` passé provient exclusivement de `fn_resoudre_tenant`, qui le
dérive de l'identifiant technique du canal (phone_number_id Meta, adresse
email, token de formulaire) — jamais du contenu du message.

## Agendas externes (Google Calendar / CalDAV)

Le MVP utilise l'agenda **interne** (table `rdv` + contrainte d'exclusion),
qui est la source de vérité anti-conflit. La table `agendas` porte déjà
`fournisseur` (`interne` | `google` | `caldav`) et `ref_externe` : le miroir
vers Google Calendar se branche en ajoutant deux nœuds n8n (nœud Google
Calendar natif) après `fn_prendre_rdv` / `fn_annuler_rdv`, sans toucher au
schéma. Voir docs/LIMITES.md.
