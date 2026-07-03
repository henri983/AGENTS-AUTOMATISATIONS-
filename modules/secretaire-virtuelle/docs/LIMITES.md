# Limites connues et périmètre validé — état honnête

## Validé par tests automatisés (voir tests/RESULTATS_TESTS.md)

Exécutés contre un PostgreSQL 16 réel, sous le rôle applicatif (RLS active) :

- prise de RDV sans conflit, y compris course concurrente bloquée par la
  contrainte d'exclusion (pas seulement par le pré-contrôle) ;
- isolation multi-tenant en lecture ET en écriture, zéro ligne visible sans
  tenant de session, secrets chiffrés au repos et invisibles inter-tenants ;
- machine à états : transitions interdites rejetées, verrou d'escalade ;
- seuil de confiance FAQ : question hors base → aucune réponse exploitable ;
- couche API n8n : idempotence des webhooks, rate limiting par tenant,
  conflit RDV converti en erreur JSON, score de lead progressif ;
- journal d'audit inaltérable par le rôle applicatif.

## Non validable hors déploiement réel (à tester à la mise en production)

| Sujet | Pourquoi | Comment valider |
|---|---|---|
| WhatsApp Business Cloud API | Nécessite une app Meta approuvée, un numéro réel et un webhook public | Envoyer un message test après l'étape 4 de l'onboarding ; vérifier la ligne `message_envoye` dans `audit_log` |
| Let's Encrypt / HTTPS | Nécessite un domaine pointant vers la machine | `curl -I https://DOMAINE` après propagation DNS |
| Appels Claude API | Nécessitent une clé et du réseau ; le format de requête suit la référence API (sorties structurées `output_config`) mais n'a pas été appelé depuis cet environnement | Exécution manuelle du workflow 01 avec un message épinglé |
| Import n8n | Les JSON sont conformes au format n8n 1.x ; l'import réel et la liaison des sous-workflows se font à la main (IDs générés à l'import) | Étape 5-6 de docs/ONBOARDING.md |
| SMTP / email entrant | Dépend du fournisseur choisi | Envoi test après configuration du credential |

## Limites de conception assumées (MVP)

- **Agenda interne uniquement.** La table `rdv` + contrainte d'exclusion est la
  source de vérité. Google Calendar/CalDAV : colonnes prévues
  (`agendas.fournisseur`, `ref_externe`) mais synchronisation non implémentée.
  Tant qu'un praticien prend aussi des RDV hors système, des conflits réels
  peuvent exister — brancher le nœud Google Calendar n8n après
  `fn_prendre_rdv` avant d'activer ce cas.
- **WhatsApp texte uniquement.** Audio, images et documents sont ignorés par
  la normalisation (MVP). Le client ne reçoit pas de message d'erreur — à
  améliorer (réponse « je ne lis que le texte pour l'instant »).
- **FAQ par recherche plein-texte** (tsvector français + unaccent), pas
  d'embeddings. Suffisant pour 10-50 entrées par tenant ; au-delà ou pour des
  formulations très éloignées, prévoir pgvector.
- **Fenêtres de webhook formulaire sans réponse synchrone** : la réponse part
  par email ; pas de widget de chat temps réel.
- **Un agenda actif par tenant utilisé par l'IA** (le premier par ordre
  alphabétique). Multi-praticiens : le schéma le permet, le prompt et
  `fn_api_contexte` doivent être étendus pour proposer le choix du praticien.
- **Relances paiement/devis** : la mécanique (table `relances`, poller,
  `fn_marquer_relance`) est en place et testée ; la *création* de ces relances
  suppose une intégration facturation qui n'existe pas encore — seules les
  relances liées aux RDV sont créées automatiquement.
- **Escalade → retour humain** : la clôture d'un ticket est une opération SQL
  documentée (ONBOARDING), pas encore une interface. Un mini-workflow n8n
  « boîte de réception des escalades » est une suite logique.
- **`fn_relances_a_traiter` / `fn_marquer_relance` sont SECURITY DEFINER**
  (le poller est cross-tenant par nature). Portée limitée à la lecture des
  relances dues et au marquage de leur résultat ; le reste du module ne
  contourne jamais la RLS.
- **Sauvegardes chiffrées par passphrase symétrique** (gpg AES-256). La
  passphrase vit dans `.env` : la protection vaut pour un stockage externe
  des archives, pas contre un attaquant qui a déjà la machine.
- **Coût IA non plafonné par tenant** : le rate limit (messages/min) borne le
  débit, pas le budget mensuel. Ajouter un compteur de tokens par tenant si
  besoin de facturation à l'usage.
