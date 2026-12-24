-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select distinct p.Famille, o.ClientId into #u
from dbo.Ligne l
join dbo.Commande o on o.CommandeId = l.CommandeId
join dbo.Produit p on p.ProduitId = l.ProduitId
where o.CommandeId <= 3000;
select isnull(Famille, '(total)') as Famille, count(distinct ClientId) as Clients
from #u group by rollup(Famille) order by grouping(Famille), Famille;
select sum(n) as SommeFausse
from (select count(distinct ClientId) as n from #u group by Famille) x;
GO
