-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select top (3) CommandeId, Statut from dbo.Commande
where ClientId = 101;
GO
exec sp_atlas_conseils;
GO
-- APRES
select top (3) CommandeId, Statut from dbo.Commande
where ClientId = 101
order by Jour desc, CommandeId desc;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
