# Exemples du guide « Bien employer T-SQL »

1. Lancez le serveur : `bin/serveur --mot_de_passe=VotreMotDePasse`
2. Chargez la base (quelques secondes) :
   `bin/console -S 127.0.0.1,1433 -U sa -i 00-base-boutique.sql`
3. Jouez un exemple :
   `bin/console -S 127.0.0.1,1433 -U sa -i 02-01-filtrer-un-mois.sql`

- `CC-NN-titre.sql` : chapitre CC, exemple NN, dans l'ordre du guide.
- Les comparaisons contiennent les deux versions (`-- AVANT`, `-- APRES`), l'arbre des volumes et les conseils.
- Dans un chapitre, certains exemples réutilisent une table créée par un exemple précédent : suivez l'ordre.
- Certains exemples échouent volontairement ; le guide le dit.
- Les scènes à plusieurs sessions (chapitres 8 à 10) se tapent dans deux onglets de la console.
- Pour repartir de zéro, rejouez `00-base-boutique.sql`.

## Licence

Copyright (C) 2026 Jean-Marc Quéré, http://sonaliwan.fr. Ces scripts sont placés sous licence AGPL-3.0-only : voir `LICENSE.txt`. Projet indépendant, sans affiliation avec Microsoft Corporation.
