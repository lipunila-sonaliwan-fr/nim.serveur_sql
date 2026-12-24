-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select p.Famille, year(o.Jour) as An, sum(l.Quantite * l.Prix) as Total
from dbo.Ligne l
join dbo.Commande o on o.CommandeId = l.CommandeId
join dbo.Produit p on p.ProduitId = l.ProduitId
join dbo.Client c on c.ClientId = o.ClientId
where o.Jour >= '20261124'
group by p.Famille, year(o.Jour);
GO
exec sp_atlas_conseils;
GO
-- APRES
select CommandeId, year(Jour) as An into #cmd
from dbo.Commande where Jour >= '20261124';
create unique clustered index PK on #cmd(CommandeId);
select l.ProduitId, c.An, sum(l.Quantite * l.Prix) as Total into #tot
from #cmd c join dbo.Ligne l on l.CommandeId = c.CommandeId
group by l.ProduitId, c.An;
select p.Famille, t.An, sum(t.Total) as Total
from #tot t join dbo.Produit p on p.ProduitId = t.ProduitId
group by p.Famille, t.An;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
