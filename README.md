```
   _._   
 o|- -|o 
  ( l )  http://sonaliwan.fr - SIRET 13033319800013
    =    Author: jean-marc "jihem" quere 2026          
```
> Pour tout renseignement, contactez **metalab (at) sonaliwan.fr**.

# Serveur SQL en Nim, compatible avec le protocole de SQL Server 2019

[Atlas SQL](https://github.com/lipunila-sonaliwan-fr/lexis.atlassql), [SQL Studio](https://github.com/lipunila-sonaliwan-fr/lexis.sqlstudio) et **maintenent** un serveur SQL pas tout à fait comme les autres... Ou comment explorer les entrailles de SQL Server, comprendre l'incompréhensible et reprendre le contrôle sur l'exécution du T-SQL.

Au fil de mes multiples vies professionnelles, j'ai passé un temps considérable en compagnie de Microsoft SQL Server. Une fréquentation assidue, bien que mes préférences personnelles m'aient toujours porté davantage vers CouchDB, DuckDB et Firebird, ce dernier, héritier d'InterBase, méritant à mon sens bien plus d'attention qu'on ne lui en accorde généralement. Cette longue cohabitation avec SQL Server m'a conduit à développer une multitude d'applications reposant sur ce moteur, mais également quelques outils connexes destinés à pallier certains de ses manques, limitations et faiblesses. Plus récemment, à l'occasion de la conception du langage **Lexis+** ([wdLexis](https://github.com/lipunila-sonaliwan-fr/nim.wdlexis) et de son compilateur [clxe](https://github.com/orgs/lipunila-sonaliwan-fr/repositories)(), nos chemins se sont à nouveau croisés.

Cette fois, il s'agissait de prendre en charge un patrimoine logiciel hérité de plusieurs générations de développeurs, chacun ayant laissé son empreinte, avec des méthodes, des habitudes et des approches aussi variées que les outils dont il disposait. Autant dire que le terrain était fertile. Et parfois franchement accidenté.

## Cartographier l'existant : entre terres connues et territoires inexplorés

Face à un patrimoine informatique dont la maîtrise était, disons, variable, une nécessité s'est rapidement imposée : cartographier l'existant pour comprendre ce qui fonctionne, ce qui ne fonctionne plus et, surtout, ce dont personne ne sait vraiment pourquoi cela fonctionne encore.

Il fallait distinguer trois territoires :

- Le connu : ce que l'on maîtrise, ou du moins ce que l'on pense maîtriser.
- L'inconnu connu : ce dont on connaît l'existence, mais qui reste à explorer, comprendre et documenter.
- L'inconnu inconnaissable : cet univers fascinant, aussi riche en découvertes qu'en aléas, où chaque investigation peut révéler une merveille d'ingéniosité… ou une catastrophe patiemment dissimulée sous plusieurs couches de correctifs.

C'est de ce besoin qu'est né Atlas SQL, un outil capable de produire une photographie normalisée, structurée et rigoureuse d'un patrimoine SQL Server, même gigantesque.

Puis est venu SQL Studio, conçu pour parcourir cette cartographie avec aisance, bénéficier d'une assistance à l'analyse et, surtout, entreprendre les travaux de remise en état.

Pour reprendre une métaphore ferroviaire qui me semble particulièrement adaptée, il s'agit de :

- Repérer les voies abandonnées et les gares désaffectées.
- Identifier les aiguillages douteux et les itinéraires devenus incohérents.
- Sécuriser les zones dangereuses.
- Supprimer les détours inutiles et les ralentissements inexpliqués.
- Fluidifier les circulations sur les lignes les plus fréquentées.

L'objectif est simple : faire en sorte que tous les trains arrivent à destination, à l'heure, avec l'ensemble des passagers attendus. Et, si possible, sans découvrir au dernier moment qu'une correspondance essentielle repose sur un aiguillage bricolé il y a quinze ans par un développeur parti depuis longtemps à la retraite.

## SQL Server : ça marche, c'est lent… ou ça ne marche pas !

Lorsqu'on teste une application utilisant SQL Server, le diagnostic se résume encore trop souvent à trois observations :

- Ça marche.
- C'est lent.
- Ça ne marche pas.

Entre ces trois états, il existe pourtant un univers entier de comportements, de traitements et d'interactions qu'il serait particulièrement intéressant de pouvoir observer.

Certes, SQL Server dispose d'outils de diagnostic, de profilage et d'analyse des performances. Mais lorsqu'il s'agit de comprendre précisément ce qui se produit, instruction après instruction, de mesurer finement le temps consacré à chaque opération et de déboguer « à chaud » du T-SQL, les possibilités ne répondent pas toujours aux besoins. Je voulais aller plus loin. Beaucoup plus loin.

Je voulais pouvoir **observer l'exécution d'un traitement comme on examine un mécanisme d'horlogerie**, en interrompre le fonctionnement, inspecter chaque rouage, comprendre les interactions et reprendre l'exécution exactement là où je l'avais arrêtée. Et cela, aussi bien du côté client que du côté serveur.

## Et si l'on simulait le fonctionnement d'un serveur SQL ?

C'est ainsi qu'a germé une idée un peu particulière : reproduire le fonctionnement d'un serveur SQL, en m'appuyant sur mon expérience, mes observations et la représentation que je m'étais progressivement construite de ses mécanismes internes.

L'objectif n'était pas simplement d'exécuter des requêtes SQL.

Il s'agissait de pouvoir reproduire des traitements dans des conditions d'utilisation aussi proches que possible de celles rencontrées avec SQL Server, tout en disposant d'une maîtrise complète de leur déroulement.

Autrement dit, pouvoir :

- Exécuter les traitements pas à pas.
- Observer précisément le comportement de chaque instruction T-SQL.
- Inspecter les données et les états intermédiaires.
- Comprendre les interactions entre le client et le serveur.
- Identifier les opérations coûteuses et les ralentissements.
- Interrompre, analyser et reprendre une exécution.
- Expérimenter des situations particulières dans un environnement contrôlé.

Le tout avec une granularité d'observation suffisamment fine pour examiner des phénomènes qui échappent généralement aux outils traditionnels.

## Un serveur SQL, une console d'analyse et une loupe microscopique

Le projet, développé en Nim parce que ses premières fondations remontent déjà à quelque temps, repose sur deux composants principaux :

1. Un serveur SQL doté d'outils de mesure pour expérimenter

Il reproduit les mécanismes nécessaires à l'exécution et à l'analyse des traitements, tout en offrant des possibilités d'instrumentation particulièrement poussées.

2. Une console spécialisée

Elle permet de piloter le serveur, d'examiner son fonctionnement et d'analyser de manière presque microscopique les différentes étapes d'exécution. L'idée est de ne plus simplement constater qu'un traitement est lent ou qu'il échoue, mais de comprendre exactement ce qui se passe, où, quand et pourquoi. Le serveur prend également en charge le protocole TDS (Tabular Data Stream), utilisé pour les communications avec SQL Server. Cette compatibilité ouvre la possibilité de connecter de nombreux clients existants :

- Applications internes développées sur mesure.
- Logiciels commerciaux utilisant les pilotes compatibles.
- Environnements de développement.
- Outils d'administration et d'exploration de bases de données, tels que DataGrip ou DBeaver.

Il devient ainsi possible d'interroger le serveur, de récupérer des données et d'explorer les traitements "à chaud" (avant l'éruption), sans nécessairement développer un client spécifique pour chaque situation. La compatibilité effective dépend naturellement des fonctionnalités du protocole et des comportements implémentés.

## Attention : ceci n'est pas un remplaçant de Microsoft SQL Server !

Je préfère être parfaitement clair sur ce point. Ce serveur n'a absolument pas vocation à remplacer Microsoft SQL Server dans un environnement de production. Enfin... pas nécessairement. Dans certains contextes, notamment lorsque SQL Server Express est utilisé, il pourrait éventuellement constituer une alternative intéressante, sans reproduire certaines des limitations propres à cette édition. Encore faut-il, naturellement, que les fonctionnalités nécessaires soient prises en charge et que les conditions d'exploitation s'y prêtent. **Mais ce n'est pas sa raison d'être.** 

Sa véritable vocation est ailleurs : il s'agit avant tout de proposer un environnement de mise au point, d'observation et d'expérimentation, permettant d'accéder à un niveau de compréhension du fonctionnement des traitements T-SQL que les outils habituels ne rendent pas toujours accessible. Un environnement dans lequel on peut véritablement « voir » ce qui se passe lorsqu'une instruction est exécutée. Et cette capacité prend tout son sens lorsque les performances deviennent critiques, que les temps de réponse se dégradent ou qu'un comportement inexpliqué résiste obstinément aux investigations classiques. En somme, je ne cherche pas à remplacer la locomotive. (Quelle bon choix, cette métaphore avec le ferrovière, n'est-ce pas ?) Je veux pouvoir démonter le moteur, observer chaque pièce en mouvement et comprendre pourquoi le train ralentit dans une côte qu'il franchissait parfaitement la veille.

## Publier ou ne pas publier ? Première hésitation…

J'ai longtemps hésité à distribuer ce serveur et sa console. La première raison est assez simple : la valeur ajoutée de cet ensemble n'est pas négligeable. Le temps consacré à sa conception, à son développement et à l'exploration des mécanismes sous-jacents représente un investissement considérable. Il aurait donc été parfaitement envisageable d'en réserver l'utilisation à quelques projets ou d'en faire un produit commercial. Mais cette approche se heurte à une conviction à laquelle je suis profondément attaché :
- La connaissance est le seul bien que l'on puisse offrir sans jamais en déposséder celui qui la partage.
- Mieux encore, une connaissance partagée peut s'enrichir de l'expérience de ceux qui la reçoivent.

C'est cette philosophie qui m'a finalement conduit à envisager une diffusion plus large du projet.

## Deuxième hésitation : en face, il y a tout de même Microsoft…

La seconde raison de mes hésitations est d'une tout autre nature. Car, de l'autre côté, il y a Microsoft. Un mastodonte de l'industrie logicielle, disposant de moyens techniques, financiers et juridiques sans commune mesure avec les miens. Et même si la démarche est fondamentalement technique, expérimentale et tournée vers l'amélioration des pratiques de développement, rien ne garantit qu'elle soit accueillie avec le même enthousiasme par tout le monde. Autant dire que je n'ai aucune envie de me retrouver dans une situation où le rapport de force serait aussi déséquilibré qu'un combat entre un moustique et une grosse Big Boy (série 4000 de la compagnie américaine Union Pacific) lancée à toute vapeur.

Il a donc fallu prendre le temps d'examiner soigneusement la validité de la démarche, les questions de propriété intellectuelle, les conditions de licence et le cadre juridique européen applicable, notamment en matière d'interopérabilité. L'objectif est de sécuriser autant que possible la diffusion du projet, en distinguant clairement ce qui relève d'une implémentation indépendante, de l'observation des comportements et de l'interopérabilité avec un environnement existant. Il ne s'agit ni de reproduire le code de Microsoft, ni de s'approprier ses technologies propriétaires, mais de proposer un outil indépendant répondant à des besoins spécifiques d'analyse, de compréhension et de mise au point. Et, surtout, de pouvoir partager ce travail sereinement.

## Alors, profitez-en !

Vous comprendrez donc que la mise à disposition de ce projet ne résulte pas d'une décision prise à la légère. Elle est le fruit d'un long travail, de nombreuses expérimentations et de quelques interrogations qui dépassent largement le seul cadre de la programmation. Je ne saurais donc trop vous conseiller de profiter de ce dépôt tant qu'il est disponible. Non que j'aie l'intention de le retirer demain matin, mais il m'arrive parfois de prendre des décisions pour des raisons que la raison elle-même peine à comprendre.

Et puisque nous parlons de partage, si ce travail vous intéresse, vous rend service ou vous permet simplement d'apprendre quelque chose, n'hésitez pas à le faire savoir. Une étoile sur le dépôt, c'est déjà une belle marque d'encouragement. Et si, dans un élan de générosité parfaitement incontrôlé, vous décidez de glisser un euro dans la cagnotte, je vous en serai tout aussi reconnaissant.

Car si la connaissance ne s'appauvrit jamais lorsqu'on la partage, le café qui accompagne les longues nuits de développement, lui, n'est malheureusement pas gratuit. Bonnes explorations, et surtout, bon débogage !

Banc de mesure pour T-SQL : on y exécute ses procédures, on lit l'arbre des volumes, on corrige, puis on valide sur le vrai SQL Server.
Nim pur, bibliothèque standard seulement (environ 20 800 lignes). Deux programmes : `serveur` et `console`.

**Ce n'est pas un remplaçant de SQL Server en production** : lisez « Ce qui manque » avant de l'utiliser.

## Démarrer

    bin/serveur --mot_de_passe=VotreMotDePasse                    (Linux)
    bin/serveur --mot_de_passe=VotreMotDePasse                    (macOS)    
    bin\serveur.exe --mot_de_passe=VotreMotDePasse                (Windows)

Ou renseignez `serveur.ini` (toute clé s'écrit aussi `--cle=valeur`). Autres options :

| Option | Effet |
|---|---|
| `--script f.sql` (répétable) | exécute un script avec ses `GO` avant d'écouter |
| `--sans-serveur` | s'arrête après les scripts |
| `--dossier=memoire` | rien n'est écrit sur disque |
| `--config f.ini` | autre fichier de configuration |
| `--memoire_max_mo=512` | mémoire du serveur, cache compris (`auto` : moitié de la mémoire vive ; `0` : sans limite) |
| `--reparer=oui` | journal abîmé : garde ce qui précède la partie illisible et copie l'original |

Connexion : `Server=127.0.0.1,1433;User Id=sa;Password=…;TrustServerCertificate=yes` (chiffrée), ou `Encrypt=no` (en clair).

## Chiffrement TLS

`chiffrement` dans `serveur.ini`, ou `--chiffrement=…` :

| Valeur | Effet |
|---|---|
| `non` | jamais de chiffrement |
| `possible` (défaut) | le client choisit ; celui qui ne demande rien parle en clair |
| `obligatoire` | tout est chiffré ; un client qui ne sait pas chiffrer est refusé |

Le chiffrement est confié à **OpenSSL** (3 ou 1.1), non fourni. Placez ses deux bibliothèques dans le dossier de votre système :

| Dossier | Système | Fichiers attendus |
|---|---|---|
| `linOS` | Linux | `libcrypto.so.3`, `libssl.so.3` |
| `macOS` | macOS | `libcrypto.3.dylib`, `libssl.3.dylib` |
| `winOS` | Windows | `libcrypto-3-x64.dll`, `libssl-3-x64.dll` |

Le dossier est cherché à côté du programme, puis un niveau au-dessus (à la racine quand le programme est dans `bin`). `dossier_openssl` passe avant. Ensuite viennent les emplacements habituels : bibliothèques du système sous Linux, Homebrew (`brew install openssl@3`) et MacPorts sous macOS.
Les deux fichiers doivent être de la même version et du même processeur que le programme. La console suit les mêmes règles ; le démarrage affiche le dossier retenu.

S'il manque, `possible` prévient et continue en clair, `obligatoire` refuse de démarrer.

Sans réglage, le serveur crée un certificat auto-signé, `certificat.pem` et `cle.pem` dans le dossier des données. Avec `certificat` et `cle_privee`, il présente le vôtre.
Un certificat auto-signé protège d'une écoute, pas d'un faux serveur : pour cela, donnez `certificat.pem` au client (`ServerCertificate=` avec `Encrypt=strict` en ODBC 18, `--certificat` dans la console), ou employez un certificat signé par une autorité connue.

TLS 1.2 en mode habituel, TLS 1.2 ou 1.3 en mode strict (TDS 8, `Encrypt=strict`). TLS 1.0 et 1.1 sont refusés.
Console : chiffrée d'office si le serveur le permet ; `-N` exige un certificat vérifié, `-N -C` l'accepte sans vérifier, `-Ns` emploie le mode strict, `-Nn` reste en clair.
Contrôle : `select encrypt_option, encrypt_protocol from sys.dm_exec_connections where session_id = @@spid`.

## Comptes et droits

Le compte de `serveur.ini` (`sa`) a tous les droits. Les autres se créent en T-SQL :

    create login ana with password = 'Un-Mot-De-Passe';
    use MaBase;
    create user ana for login ana;
    create role lecture; alter role lecture add member ana;
    grant select on schema::dbo to lecture;
    deny select on dbo.Salaire(Montant) to ana;

Rôles fixes du serveur et des bases, `GRANT`, `DENY`, `REVOKE` (serveur, base, schéma, objet, colonne), `WITH GRANT OPTION`, `EXECUTE AS`, chaînes de propriété, masques de colonnes (`MASKED WITH`, permission `UNMASK`).
Les mots de passe sont conservés hachés (PBKDF2-HMAC-SHA-512, 100 000 tours). Les comptes sont dans `donnees.sdb` ; les utilisateurs et droits d'une base suivent ses sauvegardes.
Un schéma appartient à `dbo`, ou à l'utilisateur nommé par `CREATE SCHEMA … AUTHORIZATION` ; ses objets avec lui. `ALTER AUTHORIZATION` est refusé, sauf par `sp_changedbowner` pour une base.

## Charger des fichiers

    bulk insert dbo.Client from 'clients.csv' with (format = 'CSV', firstrow = 2);
    select * from openrowset(bulk 'ventes*.parquet', format = 'PARQUET') v;
    select * from openrowset(bulk 'clients.csv', format = 'CSV', header_row = true) c;

CSV, textes délimités (UTF-8, UTF-16, Windows-1252 reconnus) et Parquet (Snappy, Gzip ou sans compression). Un chemin relatif part du dossier `imports`. Réservé à `sysadmin` et `bulkadmin`.

## Historique des requêtes

    exec sp_atlas_historique;                          les plus coûteuses, avec un constat et le script d'index
    exec sp_atlas_historique @tri = 'evolution';       celles qui ralentissent
    exec sp_atlas_historique @id = 12;                 une requête, heure par heure, et l'arbre de ses volumes

Aussi par `sys.dm_exec_query_stats` et `sys.query_store_*`. Le suivi coûte environ une microseconde par requête.

## La console

    bin/console -S 127.0.0.1,1433 -U sa -d MaBase [fichiers.sql]
    bin/console -S 127.0.0.1,1433 -d MaBase -Q "select 1"         (texte, pour les scripts ; -i fichier.sql)

Le mot de passe est demandé, ou lu dans la variable `SQLNIM_MDP`. Il faut un terminal ; sous Windows, Windows 10 ou plus récent.
F1 affiche toutes les touches. La souris fonctionne : sélection, onglets, molette, marge pour les points d'arrêt.

| Touche | Action |
|---|---|
| F5 ; Échap | exécuter le script ou la sélection ; annuler |
| F7 | statistiques : onglets Arbre et Conseils |
| F8, F6 | explorateur ; zone suivante |
| Ctrl+Espace ; F12 | saisie assistée ; définition de l'objet sous le curseur |
| Ctrl+S dans un résultat | exporter en csv, tsv ou json |

### Déboguer

1. Ouvrez la procédure (Entrée dans l'explorateur) et posez un point d'arrêt : F9. Maj+F9 y ajoute une condition, par exemple `@i = 10`.
2. Dans un script, écrivez l'appel (`exec dbo.ma_procedure …`) et faites Alt+F5.
3. Avancez : F10 pas principal, F11 entrer, Maj+F11 sortir, F5 continuer, Maj+F5 arrêter.

Si le terminal garde F10 ou F11 pour lui : Alt+N, Alt+I, Alt+O.

On entre dans les procédures, fonctions, déclencheurs et le SQL dynamique. À chaque pause :

- **Variables** : valeurs, tables temporaires, `inserted` et `deleted`. Entrée sur une variable la modifie.
- **Pile d'appels** : Entrée sur un appelant montre sa source et ses variables.
- **Flux** : chaque instruction exécutée, avec lignes lues, lignes touchées et durée hors pauses.
- **Alt+E** évalue une expression ou une requête, y compris sur les tables `#temporaires` ; **Alt+W** surveille une expression.

Une erreur provoque aussi une pause, à l'endroit exact. Pendant une pause, la session garde ses verrous.
Le débogueur ne fonctionne qu'avec ce serveur ; n'importe quel client peut le piloter par `sp_debug_attacher`, `sp_debug_commande`, `sp_debug_etat`, `sp_debug_point`, `sp_debug_evaluer` et `sp_debug_source`.

## Le stockage

| Fichier | Contenu |
|---|---|
| `donnees.sdb` | tables, index, procédures, vues, fonctions, déclencheurs, en pages de 8 Ko |
| `journal-N.wal` | modifications depuis le dernier point de contrôle, y compris celles des transactions en cours |
| `tempdb/session-N.sdb` | tables temporaires et débordements d'une session, supprimé à sa déconnexion |

- **Données** : par colonne, en segments de 4 096 lignes compressés (écart au minimum, dictionnaire). Une requête ne lit que les pages des colonnes et des lignes utiles.
- **Index** : B+tree. Recherche par égalité sur les premières colonnes, puis intervalle sur la suivante.
- **Cache** : pages chargées à la demande, évincées quand la limite est atteinte.
- **Sûreté** : une page valide n'est jamais réécrite sur place, chaque page porte une somme de contrôle, et le point de contrôle n'écrit que ce qui a changé.

Commandes : `EXEC sp_atlas_stockage ['table']` (occupation, niveaux de B+tree, part en cache), `EXEC sp_spaceused 'table'`, `DBCC CHECKDB`, `DBCC DROPCLEANBUFFERS` (mesurer à froid), `CHECKPOINT`.

Un dossier créé par la version précédente est converti au premier démarrage ; l'ancien journal est gardé sous le nom `journal.wal.importe`.

## Tris, jointures et tables temporaires

Aucune étape d'une requête n'a besoin de tenir en mémoire. Au-delà de `memoire_tri_ko` (par défaut un quart du cache) :

| Opération | Méthode |
|---|---|
| ORDER BY, fenêtres | suites triées écrites sur disque, puis fusionnées ; `TOP` et `OFFSET … FETCH` ne gardent que le nécessaire |
| Jointures | partitionnées sur disque par clé, puis jointes partition par partition |
| GROUP BY, DISTINCT, UNION, INTERSECT, EXCEPT | partitionnés de la même façon |

L'arbre signale chaque débordement (« tri externe, N suites sur disque », « partitions sur disque »).
Un cache trop petit coûte du temps : la procédure de test à 8,3 millions de lignes passe de 25 s à 118 s avec un cache de 100 Mo.

Chaque session a son espace temporaire : ses tables, son fichier, son quota (`temp_session_max_mo`, erreur 1105 si dépassé).

- Deux sessions peuvent créer `#t` avec des colonnes différentes.
- Une table `#t` créée dans une procédure disparaît à la sortie ; les procédures appelées la voient.
- `##t` est visible de toutes les sessions et disparaît avec celle qui l'a créée.
- `tempdb.sys.tables`, `tempdb.sys.columns` et `object_id('tempdb..#t')` fonctionnent.
- `EXEC sp_atlas_temporaires` montre l'espace et les tables de chaque session ; `sys.dm_db_session_space_usage` existe aussi.

## Accès concurrents

`SET TRANSACTION ISOLATION LEVEL` décide de ce qu'une lecture fait devant une ligne qu'une autre transaction est en train de modifier :

| Niveau | Ligne en cours de modification | Verrous gardés jusqu'au COMMIT |
|---|---|---|
| READ UNCOMMITTED, `NOLOCK` | lue telle quelle, même si elle est annulée ensuite | aucun |
| READ COMMITTED (défaut) | attend | aucun |
| READ COMMITTED avec `READ_COMMITTED_SNAPSHOT` | lit la dernière valeur validée au début de l'instruction, sans attendre | aucun |
| REPEATABLE READ | attend | lignes lues |
| SERIALIZABLE | attend | lignes lues et intervalles de clés : aucune ligne ne peut y apparaître |
| SNAPSHOT | lit l'état du début de la transaction, sans attendre | aucun ; erreur 3960 si l'on modifie une ligne changée depuis |

    ALTER DATABASE MaBase SET READ_COMMITTED_SNAPSHOT ON
    ALTER DATABASE MaBase SET ALLOW_SNAPSHOT_ISOLATION ON

- **Écritures** : verrou exclusif par ligne. Deux sessions modifient la même table en même temps si les lignes diffèrent.
- **Escalade** : au-delà de `escalade_verrous` lignes (5 000), un verrou de table les remplace si personne d'autre n'y travaille.
- **Indications** : `UPDLOCK`, `XLOCK`, `HOLDLOCK`, `TABLOCK`, `TABLOCKX`, `READPAST`, `NOWAIT`, `READCOMMITTEDLOCK` et les noms de niveaux. `ROWLOCK` et `PAGLOCK` sont sans effet.
- **Interblocage** : la victime (erreur 1205) est la session de plus faible `DEADLOCK_PRIORITY`, puis celle qui a le moins modifié.
- **Suivi** : `EXEC sp_atlas_verrous` (qui tient quoi, qui attend qui), `sp_lock`, `sys.dm_tran_locks`, `sys.dm_os_waiting_tasks`. `KILL n` coupe une session et annule sa transaction.

Différences avec SQL Server :

- Un lecteur n'attend une ligne modifiée que si elle répond à ses critères, avant ou après la modification. SQL Server peut attendre davantage, selon le plan.
- Il n'y a pas de verrou de page. Sans index utilisable, SERIALIZABLE verrouille la table en lecture.
- MERGE verrouille toute la table cible.
- `FOR SYSTEM_TIME` attend la fin de toute modification en cours sur la table.

## Plusieurs cœurs

- **Sessions simultanées** : les `select`, les variables, les curseurs et le travail dans les tables `#temporaires` de sessions différentes s'exécutent en même temps. Une écriture dans une table permanente ne retient que ceux qui emploient cette table ; plusieurs `commit` proches partagent la même attente du disque.
- **Une seule grosse requête** : parcours, filtres, jointures, agrégats exacts, calculs et tris de plus de `seuil_parallele` lignes (20 000) se partagent entre les cœurs libres. L'arbre des volumes indique le nombre de fils.
- **Par lots** : au-delà de 512 lignes, filtres et agrégats traitent 1 024 lignes à la fois, au fil de la lecture, sans garder les lignes. En cas de doute (dépassement, division par zéro), le calcul est refait ligne par ligne.
- **Même résultat** : lignes, ordre, volumes et erreurs ne dépendent pas du nombre de cœurs. Les sommes de `float`, sensibles à l'ordre des additions, restent sur un seul.
- **Réglages** : `coeurs` dans `serveur.ini` (`"auto"`, ou un nombre ; `1` : une instruction à la fois), `option (maxdop n)` pour une requête. État : `sys.dm_os_schedulers`, `sys.dm_os_workers`.
- `kill`, `sp_who`, les connexions et `sp_atlas_verrous` n'attendent plus la fin d'une longue lecture.

## Sauvegarde et recompactage

    backup database Boutique to disk = 'boutique-noel' with init, stats = 10;
    restore verifyonly from disk = 'boutique-noel';
    restore database Copie from disk = 'boutique-noel';

- Une sauvegarde est un dossier : un fichier **Parquet** par table, lisible par DuckDB, pandas ou Spark, et `catalogue.parquet` pour tout le reste (index, contraintes, vues, procédures…). Chemins relatifs : clé `dossier_sauvegardes`.
- Elle se fait serveur en marche et ne contient que des données validées, du même instant. Les écritures dans la base attendent, pas les lectures.
- `restore` vérifie toutes les sommes de contrôle, puis publie la base d'un coup. `with replace` remplace une base que personne n'utilise ; `with no_checksum` accepte des fichiers modifiés par un autre outil.
- `restore headeronly` et `restore filelistonly` décrivent une sauvegarde.
- **Différentielle** : `backup database … with differential`. **Journal** : `alter database … set recovery full`, une complète, puis `backup log …`. Retour à un instant : `restore database … with norecovery`, puis `restore log … with stopat = '…'`, `stopatmark` ou `stopbeforemark`. En modèle `full`, le journal gardé grossit tant que `backup log` ne passe pas.
- **Arrêt brutal** : le serveur note la cause, la requête en cours et la suite des appels dans `arret.log`, dans le dossier de données. C'est le fichier à joindre à un signalement.
- **`.bak` de SQL Server** : `restore database Ventes from disk = 'C:\transferts\Ventes.bak'`. Les messages énumèrent ce qui n'a pas pu être repris.
- **Recompactage** de `donnees.sdb` : `bin/serveur --compacter` (serveur arrêté), `exec sp_atlas_compacter` ou `dbcc shrinkdatabase(Base)` (en marche). Sans risque en cas de coupure.

## Très grosses transactions

Un `UPDATE` ou un `DELETE` peut dépasser de loin la mémoire vive. Rien de ce qu'il produit n'a besoin d'y rester :

| Donnée | En mémoire | Sur disque |
|---|---|---|
| Journal | le dernier Mo (`memoire_journal_ko`) | `journal-N.wal`, au fil de l'eau, avant le COMMIT |
| De quoi annuler | dans le cache | `tempdb/annulation-N.sdb`, supprimé au COMMIT ou au ROLLBACK |
| Anciennes versions (SNAPSHOT) | dans le cache | `tempdb/versions-N.sdb`, supprimé dès que plus personne ne les lit |
| `inserted`, `deleted`, OUTPUT | dans le cache | fichier temporaire de la session |

- **Arrêt brutal** : au redémarrage, une transaction sans COMMIT dans le journal est ignorée.
- **Disque plein** : l'instruction échoue (erreur 1105 ou 9002) et le ROLLBACK aboutit quand même. Sans `SET XACT_ABORT ON`, le lot continue après l'erreur, comme dans SQL Server.
- **Place à prévoir** : le journal ne se vide qu'au point de contrôle, impossible tant qu'une transaction est ouverte. Ne laissez pas de transaction ouverte sans raison.
- **Mémoire restante** : environ 4 octets par ligne modifiée. Si une autre session empêche le verrou de table, les verrous de lignes s'y ajoutent, environ 250 octets par ligne.
- `EXEC sp_atlas_transactions` montre, pour chaque transaction ouverte, ce qui est écrit, ce qui attend en mémoire et la taille de l'annulation.

Mesure avec 64 Mo de cache, 4 millions de lignes modifiées, dont une colonne indexée : pic de 190 Mo, contre 2 254 Mo dans la version précédente. L'instruction prend 39 s au lieu de 21 s, car elle respecte désormais le cache. ROLLBACK : 18 s.

## Compiler (Nim 2.2 ou plus récent)

Essayé avec Nim 2.2.8 et 2.4.2. Nim 2.4.2 a un défaut : `for (a, b) in CONSTANTE: for r in runes(b)` écrit dans une constante et arrête le programme (« bus error » sous macOS). Depuis la version 1.20.0, les sources évitent cette écriture.

    nimble build -d:release

Les exécutables arrivent dans `bin`. Sans nimble :

    nim c -d:release -o:bin/serveur src/serveur.nim
    nim c -d:release -o:bin/console src/console.nim

Les mêmes commandes servent sous Linux, macOS et Windows. Il n'y a aucune dépendance. Les options nécessaires sont dans `nim.cfg`.
Sous macOS, il faut les outils en ligne de commande de Xcode (`xcode-select --install`).

- `nimble windows` : compile les `.exe` depuis Linux (MinGW requis).
- `nimble test` : essais du tri externe et du B+tree.
- `nimble clean` : supprime les exécutables.

L'archive contient des exécutables Linux et Windows. Sous macOS, compilez avant de lancer : `bin/serveur` y est au format Linux.

## Recherche Lucene

    CREATE LUCENE INDEX ix_articles ON dbo.article (id, titre, corps, prix)     -- la clé, puis les champs
    SELECT * FROM lucene(ix_articles, N'titre:chat AND corps:"canapé rouge"~3 AND prix:[10 TO 20]')
    SELECT id, score FROM lucene(ix_articles, N'chien~1 OR chat*', 1) ORDER BY score DESC
    DROP LUCENE INDEX ix_articles ON dbo.article

La fonction rend la clé et la valeur de chaque champ des lignes trouvées ; un troisième argument à 1 ajoute la colonne `score`. Sans champ précisé, un mot est cherché partout. `WITH (ANALYSEUR = 'francais')` ou `'anglais'` compare les racines des mots. C'est le langage de recherche de l'analyseur classique de Lucene, réécrit en Nim : les fichiers d'index de Lucene ne sont ni lus ni produits.

## Mesurer un traitement

    SET STATISTICS TREE ON          -- alias : ARBRE
    EXEC dbo.ma_procedure           -- un jeu de résultats « arbre » s'ajoute à la fin du lot
    SET STATISTICS TREE OFF
    EXEC sp_atlas_conseils          -- améliorations proposées pour la dernière mesure
    EXEC sp_atlas_arbre             -- relit le dernier arbre

L'option vaut pour la session. L'arbre descend dans les procédures, fonctions, déclencheurs, boucles et SQL dynamique.

| Colonne | Sens |
|---|---|
| `Acces`, `Objet` | parcours retenu et table lue |
| `LignesLues`, `LignesFiltrees`, `LignesProduites` | volumes du nœud |
| `Conversions`, `Fonctions` | conversions de type, fonctions T-SQL et nombre d'appels |
| `Cumul…` | total du nœud et de tous ses descendants (lues, filtrées, agrégées, calculées, pages estimées, pages lues sur disque, conversions) |
| `Provenance` | lignes lues par table, descendants compris |
| `DureeMs`, `DureePropreMs` | avec et sans les descendants |

Conseils produits : index manquant (avec le script), filtre non indexable, conversion implicite, fonction scalaire par ligne, jointure sans égalité, jointure multipliante, dédoublonnage coûteux, UPDATE après SELECT INTO, UPDATE multiples, curseur, traitement ligne à ligne.

**Ce qui se transpose à SQL Server : les volumes et la structure.** Les durées ne se transposent pas, les pages sont estimées, et le parcours choisi peut différer du plan réel. Confirmez toujours sur le vrai serveur.

`SET STATISTICS IO` et `TIME` existent aussi. Pour un plan au format de SQL Server : `SET SHOWPLAN_XML ON` (estimé, rien n'est exécuté) ou `SET STATISTICS XML ON` (réel). Les coûts y sont indicatifs.

## SQL Agent

    EXEC msdb.dbo.sp_add_job @job_name = N'Nuit'
    EXEC msdb.dbo.sp_add_jobstep @job_name = N'Nuit', @step_name = N'1', @database_name = N'Atelier', @command = N'DBCC CHECKDB'
    EXEC msdb.dbo.sp_add_jobschedule @job_name = N'Nuit', @name = N'2 h', @freq_type = 4, @freq_interval = 1, @active_start_time = 020000
    EXEC msdb.dbo.sp_add_jobserver @job_name = N'Nuit'

Étapes T-SQL seulement, exécutées avec les droits du propriétaire du travail. `agent = "non"` dans `serveur.ini` arrête l'horloge.

## Ce qui fonctionne

| Domaine | Pris en charge |
|---|---|
| Programmation | procédures (OUTPUT, RETURN, paramètres table), fonctions scalaires, inline et multi-instructions, déclencheurs AFTER et INSTEAD OF, curseurs, TRY/CATCH, THROW, SQL dynamique, séquences |
| Accès par index | égalité, plage, `LIKE 'abc%'` ; TOP trié, MIN, MAX et EXISTS s'arrêtent dès que possible ; les filtres entrent dans les vues, CTE et fonctions en ligne |
| Requêtes | CTE récursives, CTE modifiables (UPDATE, DELETE), fenêtres, PIVOT, UNPIVOT, APPLY, ROLLUP, CUBE, GROUPING SETS, MERGE, OUTPUT |
| Transactions | COMMIT, ROLLBACK, points de sauvegarde, cinq niveaux d'isolation, verrous de lignes et de tables, versions de lignes, interblocage (1205), LOCK_TIMEOUT (1222) |
| Contraintes | clés, clés étrangères avec cascade, CHECK, DEFAULT, IDENTITY |
| Tables temporelles | FOR SYSTEM_TIME |
| Fonctions récentes | GENERATE_SERIES, GREATEST, LEAST, DATE_BUCKET, STRING_SPLIT avec `ordinal`, PARSE, TRY_PARSE, COMPRESS, BASE64_ENCODE, REGEXP_LIKE et les autres REGEXP_…, fonctions de bits |
| JSON et XML | JSON_VALUE, JSON_QUERY, JSON_MODIFY, JSON_OBJECT, JSON_ARRAY, JSON_OBJECTAGG, JSON_ARRAYAGG, JSON_CONTAINS, OPENJSON, FOR JSON ; .value, .query, .exist, .nodes, .modify, FOR XML, WITH XMLNAMESPACES ; XQuery avec typeswitch, treat as et validate |
| Vecteurs, géographie | VECTOR_DISTANCE, VECTOR_NORM, VECTOR_NORMALIZE, VECTORPROPERTY, VECTOR_SEARCH, TOP … WITH APPROXIMATE, CREATE VECTOR INDEX ; méthodes de geometry et geography : STDistance, STArea, STIntersects, STContains, STUnion, STBuffer…, Point, Parse, STGeomFromText, UnionAggregate ; CREATE SPATIAL INDEX |
| Index JSON | CREATE JSON INDEX : égalité, IN et intervalles de nombres sur JSON_VALUE, JSON_CONTAINS, JSON_PATH_EXISTS |
| Plans | SET SHOWPLAN_XML, _TEXT, _ALL ; SET STATISTICS XML, PROFILE ; sys.dm_exec_query_plan |
| SQL Agent | travaux, étapes T-SQL, planifications, historique, rôles de msdb |
| Schémas XML | CREATE, ALTER, DROP XML SCHEMA COLLECTION ; colonnes, variables et paramètres `xml(collection)` contrôlés, valeurs par défaut posées, types vus par XQuery ; include (dossier des imports), key, unique, keyref ; pas redefine |
| Imports | BULK INSERT et OPENROWSET(BULK) : textes, CSV, format natif de bcp, fichiers de format .fmt et XML, Parquet (Zstandard, LZ4, Snappy, Gzip) |
| Serveurs liés | noms à quatre éléments, OPENQUERY, EXEC … AT, procédures distantes, vers un serveur TDS |
| Transactions réparties | validation en deux temps entre exemplaires de ce serveur, reprise après panne des deux côtés ; un vrai SQL Server n'y entre qu'en dernier et sans garantie complète (option `one phase commit`) |
| Déclencheurs DDL et LOGON | ON DATABASE, ON ALL SERVER, FOR LOGON, EVENTDATA() |
| Audit | CREATE SERVER AUDIT vers un fichier, spécifications de serveur et de base, filtre WHERE, rotation, ON_FAILURE, sys.fn_get_audit_file |
| Échecs de connexion | blocage par compte et par adresse, ALTER LOGIN … UNLOCK, LOGINPROPERTY |
| Curseurs de l'API | sp_cursoropen, sp_cursorfetch, sp_cursor et les autres ; essayés avec le pilote ODBC de Microsoft |
| Plein texte | CONTAINS, FREETEXT, CONTAINSTABLE, FREETEXTTABLE, par index inversé ; racines de mots en français et en anglais, LANGUAGE, FORMSOF |
| Lucene | CREATE LUCENE INDEX sur une table ou une vue, fonction table lucene(index, expression) |
| Opérateurs et chiffrement | `<<`, `>>`, `\|\|` ; ENCRYPTBYPASSPHRASE au format de SQL Server 2017, relecture de celui de 2008 |
| Reprise | journal contrôlé ; après un arrêt brutal, seules les transactions validées reviennent |

## Accepté, mais pas comme dans SQL Server

| Fonction | Réalité ici |
|---|---|
| Columnstore, compression | syntaxe et catalogue ; toutes les tables sont déjà rangées en colonnes compressées sur disque, donc aucun gain supplémentaire |
| Partitionnement | fonctions, schémas, `$PARTITION`, SWITCH, TRUNCATE par partition ; pas d'élimination de partition dans les lectures |
| In-Memory OLTP | tables et procédures natives acceptées, jamais évincées du cache, limite mémoire appliquée (erreur 41805) ; pas de moteur séparé, mêmes verrous que les autres tables |
| Vues indexées | résultat exact, mais recalculé en entier à chaque changement de la table |
| Full-text | CONTAINS, FREETEXT, préfixes, NEAR ; l'index inversé est gardé dans `donnees.sdb` ; pas de dictionnaire de synonymes |
| Index vectoriels, spatiaux, JSON | réels, gardés sur disque ; l'index vectoriel est approché |
| Curseur DYNAMIC | rendu en KEYSET : la liste des lignes est figée à l'ouverture, leur contenu est relu |
| Collations | règles de casse, d'accents et binaires réelles ; un seul ordre alphabétique pour toutes, celui du français. `_KS`, `_WS`, `_VSS` sont ignorés. Deux collations de mêmes règles se comparent sans erreur 468 |
| Synonymes | réels, y compris vers une autre base ; GRANT sur un synonyme porte sur l'objet désigné |
| WITH ENCRYPTION | texte masqué partout et brouillé sur disque, comme dans SQL Server : un voile, pas un chiffrement |
| Statistiques, événements étendus | acceptés avec le message « sans effet » ; réglage `sans_effet` |
| Tables externes, files, services, assemblages | **refusés** (erreur 40517) : la suite du script les chercherait en vain |
| Politiques de sécurité, certificats, clés, `SET ENCRYPTION ON` | **refusés** (erreur 40517), pour ne pas faire croire à une protection |

## Ce qui manque

- **Chiffrement des données sur disque** : fichiers et sauvegardes sont en clair ; le chiffrement TLS ne couvre que le réseau.
- **Authentification Windows ou externe** : comptes à mot de passe seulement, sans date d'expiration. Pas de sécurité au niveau des lignes.
- **Fichiers importés** : ni Parquet en Brotli ou à colonnes imbriquées, ni adresses `https:`.
- **Types** : pas de `hierarchyid`, ni d'arcs de cercle dans `geometry` et `geography`. Pas de tables de graphe, d'OPENXML, d'instantanés de base ni de registres (`LEDGER`).
- **Pilotes** : pas d'événements étendus. Un SELECT d'une seule table envoie ses lignes à mesure ; jointures, regroupements et tris sont calculés en entier avant la première ligne.
- **Écritures simultanées** : dans des tables différentes, ensemble, déclencheurs et cascades compris ; dans la même table, la recherche des lignes se fait ensemble, l'écriture elle-même une instruction à la fois, et une longue jointure ou un long regroupement retient les écritures. Seuls les changements de structure, les écritures à travers une vue et les déclencheurs qui exécutent un texte SQL prennent encore tout le serveur.
- **Sauvegardes de SQL Server** : seuls les `.bak` complets se lisent (2008 à 2022 ; essayé sur 2016, 2017 et 2022), sans rejouer le journal joint ; ni tables compressées par ligne ou par page, ni columnstore, ni TDE. Aucun `.bak` n'est écrit.
- **Taille d'une table** : 2,1 milliards de lignes au plus.
- Canaux nommés, mémoire partagée, SQL Browser (nom `serveur\instance`) : utilisez l'adresse et le port.
- Réplication, CLR, MS DTC, clés et certificats.
- SQL Agent : ni courrier, ni opérateurs, ni étapes CmdExec ou PowerShell.
- Index spéciaux : ni intervalles sur du JSON, ni tri par distance entre formes.

**Identification.** Le serveur annonce la version que vous configurez, pour que les pilotes et outils l'acceptent. Il reste reconnaissable : `SERVERPROPERTY('moteur')` le nomme, et les manques ci-dessus se voient. SQL Server Management Studio et Azure Data Studio n'ont pas été essayés.

## Essais

    pip install python-tds pymssql duckdb pyarrow pyte
    bin/serveur --dossier=essai --mot_de_passe=Test-1234 --port=14330 &
    python3 tests/differentiel.py 1500 1     requêtes aléatoires comparées à DuckDB
    python3 tests/acces.py 1500 1            mêmes requêtes avec et sans index, vues, CTE, TOP trié, MIN, MAX
    python3 tests/debogueur.py               pas à pas, points d'arrêt, pile, évaluation
    python3 tests/console.py                 parcours de la console dans un terminal émulé
    python3 tests/verrous.py                 niveaux d'isolation, verrous, versions, virements simultanés
    python3 tests/sauvegarde.py              BACKUP, RESTORE, fichiers abîmés, arrêts brutaux, recompactage (DuckDB conseillé)
    python3 tests/journaux.py                différentielles, journal, retour à un instant, arrêts brutaux
    python3 tests/bak.py bin/serveur 1 X.bak lecture des .bak de SQL Server, copies abîmées (fichiers à fournir)
    python3 tests/multicoeur.py              1 et 4 fils comparés, lectures et écritures simultanées, KILL
    python3 tests/temporaires.py             tables temporaires par session
    python3 tests/sessions.py                débordements sur disque dans six sessions
    python3 tests/pannes_concurrentes.py 25  arrêts brutaux pendant des transactions simultanées
    python3 tests/grosses_transactions.py 1000000 64   UPDATE plus gros que la mémoire (Linux)
    python3 tests/collation.py               COLLATE : colonnes, expressions, index, jointures, base
    python3 tests/masse.py                   BULK INSERT et OPENROWSET, fichiers de DuckDB et pyarrow
    python3 tests/droits.py                  comptes, rôles, permissions, EXECUTE AS, masques
    python3 tests/reprise.py                 collations et droits après arrêt brutal, sauvegarde, restauration
    python3 tests/historique.py              historique des requêtes et vues Query Store
    python3 tests/fonctions.py               fonctions du langage comparées à Python (paquet google-re2 conseillé)
    python3 tests/trompeurs.py               synonymes, WITH ENCRYPTION, SHOWPLAN, XQuery ; arrêt brutal et sauvegarde compris
    python3 tests/langage.py                 varchar, opérateurs, chiffrement, curseurs, XML, plein texte, déclencheurs DDL (lxml et cryptography conseillés)
    python3 tests/lies.py                    serveurs liés : deux serveurs, types, écritures, attentes, pannes
    python3 tests/securite.py                blocage après des échecs, audit, déclencheurs LOGON
    python3 tests/schemas.py                 schémas XML, typeswitch, documents au hasard (lxml conseillé)
    python3 tests/curseurs.py                curseurs de l'API, par leur nom et par ODBC (mssql-python conseillé)
    python3 tests/lucene.py                  index Lucene et index inversé, requêtes au hasard
    python3 tests/index_disque.py            index inversés sur disque : redémarrages, arrêts brutaux, cache étroit
    python3 tests/imports.py                 format natif, fichiers de format, Parquet Zstandard et LZ4 (pyarrow conseillé)
    python3 tests/jointures.py               jointures au hasard, comparées à DuckDB
    python3 tests/lots.py                    calcul par lots contre calcul ligne par ligne ; à refaire avec --memoire_tri_ko=64
    python3 tests/objets.py                  json, vector, geometry, geography
    python3 tests/pilotes.py                 ce que JDBC, SqlClient, ODBC et SMO attendent ; valeurs publiées de SQL Server
    python3 tests/flot.py                    lignes envoyées à mesure : verrous, erreurs, écritures pendant la lecture
    python3 tests/coupures.py                clients qui coupent en pleine réponse ou cessent de lire
    python3 tests/fuseaux.py                 AT TIME ZONE comparé à Python ; réponses relevées sur SQL Server 2025
    python3 tests/vues.py                    modifier par une vue ou une CTE, comparé à la table
    python3 tests/dynamiques.py              curseurs dynamiques pendant des écritures ; jointures envoyées à mesure
    python3 tests/index_speciaux.py          index vectoriels, spatiaux et JSON, avec et sans
    python3 tests/speciaux_disque.py         ces index sur disque : arrêts brutaux, cache étroit, compactage
    python3 tests/ecritures_simultanees.py   sessions qui écrivent ensemble : rien de perdu, qui attend qui
    python3 tests/ecritures_liees.py         déclencheurs, cascades, historique, séquences : comptes exacts, arrêts brutaux
    python3 tests/racines.py                 racines de mots, langues, mots vides
    python3 tests/plans.py                   plans au format SQL Server, estimés et réels
    python3 tests/agent.py                   SQL Agent : calendriers, reprises, droits
    python3 tests/memoire.py                 requêtes répétées sans que la mémoire grandisse (Linux)
    python3 tests/tpch.py 1                  les 22 requêtes de TPC-H, durées et réponses (tpchgen-cli, duckdb)
    python3 tests/reparties.py               transactions réparties : trois serveurs, liaisons coupées, arrêts brutaux
    python3 tests/tls.py                     chiffrement TLS, trois modes, écoute du réseau, messages malformés
    python3 tests/robustesse.py              verrous, interblocage, annulation, reprise
    python3 tests/ecritures.py 5 1           écritures aléatoires et arrêts brutaux
    python3 tests/arbre.py BASE "exec dbo.proc"
    nim c -r -d:release tests/tri.nim        tri externe
    nim c -r -d:release tests/btree.nim      ordre des clés et B+tree sous pression mémoire
    nim c -d:panne -d:release -d:useMalloc -o:/tmp/spanne src/serveur.nim
    python3 tests/pannes.py 60 1             arrêt brutal au milieu d'une écriture de page
    python3 tests/pannes_index.py            la même chose pour les index inversés

## Remplacer @@version

La clé `texte_version` de `serveur.ini` remplace le texte de `@@version` (`\n` : à la ligne, `\t` : tabulation). Les textes de SQL Server 2016 à 2025 et d'Azure SQL y figurent en commentaire. Accordez aussi `version`, le numéro annoncé à la connexion.

## Licences

Copyright (C) 2026 Jean-Marc Quéré, http://sonaliwan.fr

| Quoi | Licence | Texte |
|---|---|---|
| Code source, exécutables, scripts, essais | **AGPL-3.0-only** | `LICENSE.txt` |
| Documentation (PDF, `LISEZMOI.md`, `LEGAL.md`) | **CC BY-SA 4.0** | `LICENSE-documentation.txt` |
| Bibliothèque standard de Nim, liée aux exécutables | MIT | nim-lang.org |
| OpenSSL, chargé s'il est présent, jamais fourni | Apache-2.0 (version 3) | openssl.org |

`LEGAL.md` est une note juridique sur l'interopérabilité et la non-affiliation à Microsoft. `bin/serveur --licence` et `bin/console --licence` affichent la mention courte.

### Obtenir les sources

    bin/serveur --sources DOSSIER                              depuis l'exécutable
    bin/console -S machine,1433 -U sa --sources DOSSIER        depuis un serveur, par le réseau
    exec sp_sources;                                           depuis n'importe quel client SQL

Les sources sont copiées dans l'exécutable à la compilation : une version modifiée distribue donc les siennes.

### Avis de non-affiliation

Ce logiciel est un projet indépendant, sans affiliation avec Microsoft Corporation. Il n'est ni développé, ni approuvé, ni certifié, ni sponsorisé par Microsoft.

Les références à Microsoft SQL Server, T-SQL et TDS sont exclusivement destinées à décrire les technologies avec lesquelles le logiciel vise à assurer une compatibilité.

Microsoft et SQL Server sont des marques de leurs titulaires respectifs. Leur mention n'implique aucune relation commerciale ou institutionnelle avec Microsoft Corporation.

### Encore une chose !
Un p'tit geste qui peut - grandement - nous aider... \[La caféïne c'est important pour une équipe de neuro-atypiques : TSA, TDAH, TAG, HPI et/ou THPI (membres de **mensa.fr** et de **triplenine.org**).\]

[![Buy Me a Coffee](buymeacoffe-fre.png)](https://buymeacoffee.com/sonaliwan.fr)
