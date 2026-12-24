-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select o.ClientId, o.CommandeId, o.Jour
from dbo.Commande o
where o.ClientId <= 200
  and o.Jour = (select max(x.Jour) from dbo.Commande x where x.ClientId = o.ClientId);
GO
exec sp_atlas_conseils;
GO
-- APRES
select ClientId, CommandeId, Jour
from (select ClientId, CommandeId, Jour,
             row_number() over (partition by ClientId order by Jour desc) as rang
      from dbo.Commande where ClientId <= 200) x
where rang = 1;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
