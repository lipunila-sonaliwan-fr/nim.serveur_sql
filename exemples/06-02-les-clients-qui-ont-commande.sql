-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select distinct c.ClientId, c.Nom
from dbo.Client c
join dbo.Commande o on o.ClientId = c.ClientId
where c.Ville = 'Lille';
GO
exec sp_atlas_conseils;
GO
-- APRES
select c.ClientId, c.Nom
from dbo.Client c
where c.Ville = 'Lille'
  and exists (select 1 from dbo.Commande o where o.ClientId = c.ClientId);
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
