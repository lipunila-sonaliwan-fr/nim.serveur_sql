-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select ClientId, count(*) as n into #avant
from dbo.Commande where year(Jour) = 2025 and month(Jour) = 3 group by ClientId;
select ClientId, count(*) as n into #apres
from dbo.Commande where Jour >= '20250301' and Jour < '20250401' group by ClientId;
select (select count(*) from #avant) as LignesAvant,
       (select count(*) from #apres) as LignesApres,
       (select count(*) from (select * from #avant
                              except select * from #apres) x) as Disparues,
       (select count(*) from (select * from #apres
                              except select * from #avant) x) as Apparues;
GO
