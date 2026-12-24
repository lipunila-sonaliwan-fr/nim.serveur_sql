-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select top (20) CommandeId, Statut from dbo.Commande
order by newid();
GO
exec sp_atlas_conseils;
GO
-- APRES
declare @max int = (select max(CommandeId) from dbo.Commande);
select o.CommandeId, o.Statut
from (select top (20) 1 + abs(checksum(newid()) % @max) as Cle
      from dbo.Nombre order by n) t
join dbo.Commande o on o.CommandeId = t.Cle;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
