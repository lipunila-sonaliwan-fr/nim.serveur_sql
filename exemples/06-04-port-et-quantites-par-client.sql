-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select sum(o.Port) as Port, sum(l.Quantite) as Quantite
from dbo.Commande o
join dbo.Ligne l on l.CommandeId = o.CommandeId
where o.ClientId = 101;
GO
exec sp_atlas_conseils;
GO
-- APRES
select sum(o.Port) as Port, sum(l.Quantite) as Quantite
from dbo.Commande o
join (select CommandeId, sum(Quantite) as Quantite from dbo.Ligne group by CommandeId) l
     on l.CommandeId = o.CommandeId
where o.ClientId = 101;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
