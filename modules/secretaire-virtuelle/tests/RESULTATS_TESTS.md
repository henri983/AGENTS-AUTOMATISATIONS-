# Résultats de tests — logs bruts

Environnement : PostgreSQL 16.13 (cluster éphémère `run_tests.sh`), rôle applicatif `secretaire_app` (RLS active).
Date d'exécution : 2026-07-03T07:05:12+00:00

Ces logs sont la sortie réelle de `tests/run_tests.sh` dans l'environnement de développement.
Ce qui n'est PAS couvert ici (WhatsApp réel, Let's Encrypt, appels Claude, import n8n) est listé dans docs/LIMITES.md.

```
== Cluster PostgreSQL éphémère (/usr/lib/postgresql/16/bin, port 54329) ==
== Application des migrations (db/0*.sql) ==
   -> ../db/001_schema.sql
   -> ../db/002_seed_demo.sql
   -> ../db/003_prompts_et_relances.sql
   -> ../db/004_api_n8n.sql

======================================================================
== test_01_rdv_sans_conflit.sql
======================================================================
NOTICE:  OK 01.1 — 14 creneaux disponibles le 2026-07-13
NOTICE:  OK 01.2 — RDV confirme a 2026-07-13 07:00:00+00 (id c7d208cd-4bab-4c98-9989-cad22debcd92)
NOTICE:  OK 01.3 — creneau retire des disponibilites (13 restants)
NOTICE:  OK 01.4 — double reservation refusee par le pre-controle (P0004)
NOTICE:  OK 01.5 — chevauchement concurrent bloque par la contrainte d'exclusion (P0005)
NOTICE:  OK 01.6 — creneau adjacent accepte (id 26dcaaed-aefc-4811-a2d4-4528f9673ed8)
NOTICE:  OK 01.7 — relance J-1 planifiee automatiquement
NOTICE:  OK 01.8 — action tracee dans audit_log
NOTICE:  OK 01.9 — annulation: creneau libere, relance abandonnee
NOTICE:  TEST 01: 9/9 assertions passees
>> test_01_rdv_sans_conflit.sql : PASSÉ

======================================================================
== test_02_isolation_tenant.sql
======================================================================
NOTICE:  OK 02.1 — zero ligne visible sans tenant de session
NOTICE:  OK 02.2 — clinique: 4 FAQ visibles, 0 fuite depuis l'agence
NOTICE:  OK 02.3 — recherche FAQ etanche entre tenants
NOTICE:  OK 02.4 — insertion cross-tenant refusee par la RLS
NOTICE:  OK 02.5 — secret chiffre au repos (pgp_sym_encrypt)
NOTICE:  OK 02.6 — secrets invisibles pour l'autre tenant
NOTICE:  OK 02.7 — rate limiting independant par tenant (20/25 acceptes)
NOTICE:  OK 02.8 — journal d'audit inalterable par le role applicatif
NOTICE:  TEST 02: 8/8 assertions passees
>> test_02_isolation_tenant.sql : PASSÉ

======================================================================
== test_03_escalade_machine_etats.sql
======================================================================
NOTICE:  OK 03.1 — question connue: reponse trouvee (confiance 1.0000)
NOTICE:  OK 03.2 — question hors base: aucune reponse exploitable (escalade requise)
NOTICE:  OK 03.3 — escalade creee (id 61fde530-7155-4076-961c-f60fb9738004), conversation en etat escalade
NOTICE:  OK 03.4 — transition escalade -> rdv rejetee (P0003)
NOTICE:  OK 03.5 — cloture puis reouverture seule via accueil (cloture -> rdv rejetee)
NOTICE:  OK 03.6 — reouverture cloture -> accueil acceptee
NOTICE:  OK 03.7 — urgence medicale: escalade immediate depuis accueil
NOTICE:  OK 03.8 — transitions et escalades tracees dans audit_log
NOTICE:  TEST 03: 8/8 assertions passees
>> test_03_escalade_machine_etats.sql : PASSÉ

======================================================================
== test_04_api_n8n.sql
======================================================================
NOTICE:  OK 04.1 — message entrant accepte (conversation baf132fb-f3f6-4776-9dce-59d030591f6a)
NOTICE:  OK 04.2 — webhook rejoue ignore (idempotence sur ref_externe)
NOTICE:  OK 04.3 — contexte IA complet (FAQ: 1, creneaux: 15)
NOTICE:  OK 04.4 — reponse enregistree, etat -> faq
NOTICE:  OK 04.5 — RDV reserve, conflit renvoye en JSON (creneau_indisponible)
NOTICE:  OK 04.6 — lead qualifie progressivement (score 60)
NOTICE:  OK 04.7 — escalade creee, contact humain renvoye (accueil@clinique-sainte-marie.example)
NOTICE:  OK 04.8 — suivi de sante des canaux (echecs consecutifs + reset)
NOTICE:  TEST 04: 8/8 assertions passees
>> test_04_api_n8n.sql : PASSÉ

RÉSULTAT GLOBAL : tous les tests sont passés.
```
