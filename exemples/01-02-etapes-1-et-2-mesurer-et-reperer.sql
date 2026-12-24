-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
set statistics tree on;
GO
select c.Nom, count(*) as Commandes
from dbo.Client c
join dbo.Commande o on o.ClientId = c.ClientId
where o.Statut = 'NOUVELLE' and c.Ville = 'Brest'
group by c.Nom;
GO
set statistics tree off;
exec sp_atlas_conseils;
GO
