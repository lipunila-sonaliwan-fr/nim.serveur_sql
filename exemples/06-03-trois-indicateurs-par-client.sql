-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select c.ClientId,
       (select count(*) from dbo.Commande o where o.ClientId = c.ClientId)  as Nb,
       (select max(Jour) from dbo.Commande o where o.ClientId = c.ClientId) as Derniere,
       (select sum(Port) from dbo.Commande o where o.ClientId = c.ClientId) as Port
from dbo.Client c where c.Ville = 'Brest';
GO
exec sp_atlas_conseils;
GO
-- APRES
select c.ClientId, isnull(x.Nb, 0) as Nb, x.Derniere, x.Port
from dbo.Client c
outer apply (select count(*) as Nb, max(o.Jour) as Derniere, sum(o.Port) as Port
             from dbo.Commande o where o.ClientId = c.ClientId) x
where c.Ville = 'Brest';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
