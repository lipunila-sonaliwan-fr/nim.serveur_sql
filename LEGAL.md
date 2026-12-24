# Note juridique complémentaire

**Propriété intellectuelle, interopérabilité et compatibilité avec Microsoft SQL Server**

Document complémentaire à la licence Creative Commons Attribution – Partage dans les mêmes conditions 4.0 International (CC BY-SA 4.0)

Version : 1.0  
Date : 24 décembre 2026  
Champ d'application : Documentation, spécifications et éléments du projet expressément placés sous licence CC BY-SA 4.0.

## Article 1. Objet

La présente note précise le cadre juridique applicable à un projet logiciel indépendant visant à assurer une compatibilité fonctionnelle, syntaxique, sémantique et protocolaire avec Microsoft SQL Server.

Cette compatibilité peut notamment concerner :

- Le langage Transact-SQL (T-SQL).
- La création et la gestion de bases de données.
- Les instructions de définition et de manipulation des données.
- Les procédures stockées, fonctions, déclencheurs et transactions.
- Les types de données et fonctions système.
- Les interfaces de communication avec les applications clientes.
- Le protocole Tabular Data Stream (TDS).
- Les comportements observables nécessaires à l'interopérabilité.

Le projet poursuit un objectif d'interopérabilité et de compatibilité technique, sans prétendre reproduire ou distribuer le logiciel propriétaire Microsoft SQL Server.

## Article 2. Indépendance de l'implémentation

Le projet repose sur le principe d'une implémentation logicielle indépendante.

Ses composants peuvent comprendre notamment :

- Un moteur de stockage et de gestion des données.
- Un analyseur lexical et syntaxique T-SQL.
- Un moteur d'interprétation et d'exécution des instructions SQL.
- Un système de gestion des transactions.
- Un serveur de communication compatible TDS.
- Des interfaces de programmation et de connexion.
- Des mécanismes de compatibilité avec les comportements documentés de SQL Server.

La recherche d'une compatibilité avec un logiciel tiers n'implique ni la reproduction de son code source ni l'utilisation de ses composants propriétaires.

Les éventuels composants tiers intégrés au projet demeurent soumis à leurs licences respectives.

## Article 3. Langages de programmation et compatibilité fonctionnelle

La Cour de justice de l'Union européenne, dans son arrêt du 2 mai 2012, affaire C-406/10, SAS Institute Inc. contre World Programming Ltd, a précisé que les fonctionnalités d'un programme informatique, son langage de programmation et les formats de fichiers utilisés pour exploiter certaines de ses fonctions ne constituent pas, en tant que tels, des formes d'expression protégées par le droit d'auteur sur les programmes d'ordinateur.

Cette jurisprudence permet d'envisager la réalisation indépendante d'un logiciel reproduisant des fonctionnalités et acceptant un langage de programmation existant, sous réserve du respect des autres droits applicables.

Elle ne constitue toutefois pas une autorisation de reproduire le code propriétaire, les éléments originaux protégés d'une documentation ou toute autre œuvre protégée.

Référence juridique : CJUE, 2 mai 2012, C-406/10, ECLI:EU:C:2012:259.

## Article 4. Utilisation du langage Transact-SQL

Le projet peut viser la reconnaissance, l'analyse, l'interprétation et l'exécution des constructions syntaxiques du langage Transact-SQL.

Cette compatibilité peut comprendre :

- Les mots-clés et structures grammaticales.
- Les instructions SQL et leurs extensions.
- Les structures de contrôle procédurales.
- Les procédures stockées et fonctions.
- Les expressions et opérateurs.
- Les règles de conversion et de comparaison.
- Les mécanismes de gestion des erreurs.
- Les comportements nécessaires à l'exécution de programmes T-SQL existants.

L'implémentation de ces fonctionnalités doit être réalisée dans le respect du droit applicable, notamment des droits d'auteur, des brevets éventuels et des obligations contractuelles légitimement opposables.

La compatibilité syntaxique ou fonctionnelle ne saurait être assimilée à une reproduction autorisée du code interne de Microsoft SQL Server.

## Article 5. Protocole Tabular Data Stream (TDS)

Le projet peut comporter une implémentation indépendante du protocole Tabular Data Stream, destiné aux échanges entre applications clientes et serveurs de bases de données.

Microsoft publie les spécifications techniques de ce protocole dans le cadre de son programme Open Specifications, notamment sous la référence [MS-TDS].

Cette documentation permet d'étudier les mécanismes de communication nécessaires à l'interopérabilité.

La publication de ces spécifications ne signifie cependant pas que l'ensemble des technologies décrites est exempt de droits de propriété intellectuelle.

En particulier :

- Les documents techniques peuvent être protégés par le droit d'auteur.
- Certaines inventions peuvent être couvertes par des brevets.
- Certaines spécifications peuvent bénéficier d'engagements particuliers de Microsoft relatifs aux brevets.
- Les marques et dénominations commerciales demeurent protégées.

Toute implémentation et distribution doivent respecter les droits effectivement applicables aux technologies utilisées.

Référence technique : [Microsoft Open Specifications, MS-TDS](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/b46a581a-39de-4745-b076-ec4dbb7d13ec).

## Article 6. Compatibilité avec les logiciels tiers

Le projet peut rechercher une compatibilité avec des applications, bibliothèques et pilotes conçus pour communiquer avec Microsoft SQL Server.

Cette compatibilité peut notamment permettre :

- L'établissement de connexions réseau.
- L'authentification des utilisateurs.
- L'envoi de requêtes SQL.
- L'exécution de procédures stockées.
- La récupération de résultats.
- La gestion des transactions.
- L'utilisation d'applications existantes sans modification de leur code source.

La mention d'une compatibilité ne constitue pas une garantie de fonctionnement avec tous les produits, pilotes ou versions disponibles.

Les niveaux de compatibilité annoncés doivent correspondre aux fonctionnalités effectivement implémentées et vérifiées.

## Article 7. Respect des droits de propriété intellectuelle

Le projet ne revendique aucun droit de propriété sur :

- Microsoft SQL Server.
- Les composants logiciels propriétaires de Microsoft.
- Le code source ou le code objet de Microsoft SQL Server.
- Les marques et logos appartenant à Microsoft.
- Les documentations ou autres créations protégées appartenant à des tiers.

Les droits de propriété intellectuelle attachés aux éléments originaux du projet appartiennent à leurs titulaires respectifs et sont concédés selon les licences expressément applicables.

Aucune disposition de la présente note ne doit être interprétée comme accordant une licence sur des droits appartenant à Microsoft ou à un autre tiers.

## Article 8. Marques et dénominations commerciales

Les termes « Microsoft », « SQL Server », « Transact-SQL » et les autres dénominations de produits éventuellement protégées sont employés exclusivement à des fins d'identification technique, de description et d'indication de compatibilité.

Le projet est indépendant de Microsoft.

Il n'est ni développé, ni édité, ni certifié, ni approuvé par Microsoft, sauf accord exprès établissant le contraire.

Les références aux produits Microsoft ne doivent pas laisser supposer l'existence d'une affiliation commerciale ou institutionnelle.

## Article 9. Licence Creative Commons CC BY-SA 4.0

Les éléments expressément désignés comme étant soumis à la licence Creative Commons Attribution – Partage dans les mêmes conditions 4.0 International peuvent être utilisés conformément à cette licence.

Celle-ci autorise notamment la reproduction, la redistribution, l'adaptation et l'utilisation commerciale des éléments couverts, sous réserve du respect de ses conditions.

Ces conditions comprennent notamment :

- L'attribution appropriée des auteurs.
- La référence à la licence applicable.
- L'indication des modifications apportées.
- Le partage des adaptations selon les conditions prévues par la licence.

La présente note n'ajoute aucune restriction aux libertés accordées par CC BY-SA 4.0 et ne modifie pas ses dispositions.

Texte officiel : [Licence CC BY-SA 4.0 en français](https://creativecommons.org/licenses/by-sa/4.0/legalcode.fr).

## Article 10. Composants logiciels et licences distinctes

Les composants logiciels, bibliothèques, outils et dépendances du projet peuvent être distribués sous des licences distinctes de celle applicable à la documentation.

Leur utilisation, modification et redistribution sont régies par les licences qui leur sont propres.

L'application de CC BY-SA 4.0 à la documentation ne doit pas être interprétée comme entraînant automatiquement l'application de cette licence aux composants logiciels indépendants qui l'accompagnent.

Réciproquement, aucune licence relative au projet ne saurait modifier les droits attachés aux composants tiers.

## Article 11. Absence de garantie de compatibilité intégrale

Le projet peut poursuivre un objectif de compatibilité complète avec une version déterminée de Microsoft SQL Server.

Cet objectif peut porter sur :

- La compatibilité du code source T-SQL.
- La compatibilité des résultats.
- La compatibilité des comportements observables.
- La compatibilité des interfaces de communication.
- La compatibilité des applications clientes.

Toutefois, la poursuite de cet objectif ne constitue pas, à elle seule, une garantie de compatibilité intégrale.

Les engagements de compatibilité éventuellement formulés dans la documentation commerciale ou technique doivent être appréciés au regard des fonctionnalités réellement disponibles.

## Article 12. Absence de garantie juridique générale

La présente note constitue une déclaration d'intention et une information relative au cadre juridique du projet.

Elle ne constitue :

- Ni une autorisation délivrée par Microsoft.
- Ni une licence sur des brevets appartenant à des tiers.
- Ni une garantie d'absence de contrefaçon.
- Ni une certification de conformité juridique.
- Ni une dérogation aux lois applicables.

Les droits et obligations résultant des licences, des lois et des éventuels accords contractuels demeurent applicables indépendamment de cette note.

## Article 13. Prévalence de la licence principale

La présente note est exclusivement complémentaire et informative.

Elle ne constitue pas une modification de la licence Creative Commons CC BY-SA 4.0.

En cas de divergence entre les dispositions de la présente note et celles de la licence CC BY-SA 4.0, cette dernière prévaut pour les éléments auxquels elle s'applique.

Aucune disposition de cette note ne saurait limiter les droits expressément accordés aux utilisateurs par la licence principale.

## Article 14. Déclaration de non-affiliation à Microsoft

Le présent projet est développé, édité et distribué de manière entièrement indépendante de Microsoft Corporation et de ses filiales.

Il n'existe aucune affiliation, association, relation de partenariat, de représentation, de parrainage, de certification ou d'approbation entre le projet, ses auteurs, ses contributeurs ou ses distributeurs et Microsoft Corporation, sauf mention expresse et vérifiable du contraire.

Les références à Microsoft SQL Server, Transact-SQL (T-SQL), Tabular Data Stream (TDS), ainsi qu'à tout autre produit, technologie, protocole ou dénomination appartenant à Microsoft, sont utilisées exclusivement à des fins d'identification, de description technique, d'interopérabilité et d'indication de compatibilité.

La reproduction indépendante de fonctionnalités, de comportements observables, de syntaxes ou de protocoles de communication ne constitue ni une affiliation à Microsoft ni une reconnaissance, une certification ou une approbation du projet par cette société.

Le projet ne prétend pas être une version officielle, une déclinaison, une distribution ou un produit dérivé autorisé de Microsoft SQL Server.

Les marques, noms commerciaux, logos et autres signes distinctifs de Microsoft demeurent la propriété de leurs titulaires respectifs.

Aucune mention de compatibilité avec les technologies Microsoft ne doit être interprétée comme impliquant une quelconque participation, validation, garantie ou responsabilité de Microsoft Corporation dans le développement, la maintenance, la distribution ou le fonctionnement du projet.

La présente déclaration est fournie à titre d'information et ne modifie ni les dispositions de la licence CC BY-SA 4.0 ni les droits légalement reconnus aux titulaires des marques concernées.

## Références juridiques et documentaires

- [CJUE, affaire C-406/10, SAS Institute contre World Programming](https://eur-lex.europa.eu/legal-content/EN/TXT/HTML/?uri=CELEX:62010CJ0406_SUM).
- [Creative Commons CC BY-SA 4.0, texte juridique officiel](https://creativecommons.org/licenses/by-sa/4.0/legalcode.fr).
- [Microsoft, spécification du protocole MS-TDS](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/b46a581a-39de-4745-b076-ec4dbb7d13ec).
- [Microsoft, programme Open Specifications](https://learn.microsoft.com/en-us/openspecs/main/ms-openspeclp/3589baea-5b22-48f2-9d43-f5bea4960ddb).

## Avis de non-affiliation

Ce logiciel est un projet indépendant, sans affiliation avec Microsoft Corporation. Il n'est ni développé, ni approuvé, ni certifié, ni sponsorisé par Microsoft.

Les références à Microsoft SQL Server, T-SQL et TDS sont exclusivement destinées à décrire les technologies avec lesquelles le logiciel vise à assurer une compatibilité.

Microsoft et SQL Server sont des marques de leurs titulaires respectifs. Leur mention n'implique aucune relation commerciale ou institutionnelle avec Microsoft Corporation.

