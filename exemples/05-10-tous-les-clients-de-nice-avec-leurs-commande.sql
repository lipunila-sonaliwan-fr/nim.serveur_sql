-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(distinct c.ClientId) as Clients
from dbo.Client c
left join dbo.Commande o on o.ClientId = c.ClientId
where c.Ville = 'Nice' and o.Statut = 'NOUVELLE';
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(distinct c.ClientId) as Clients
from dbo.Client c
left join dbo.Commande o on o.ClientId = c.ClientId and o.Statut = 'NOUVELLE'
where c.Ville = 'Nice';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
