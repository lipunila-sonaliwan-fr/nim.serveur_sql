-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n
from dbo.Commande o, dbo.Client c
where o.CommandeId <= 5 and c.Ville = 'Brest';
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as n
from dbo.Commande o
join dbo.Client c on c.ClientId = o.ClientId
where o.CommandeId <= 5 and c.Ville = 'Brest';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
