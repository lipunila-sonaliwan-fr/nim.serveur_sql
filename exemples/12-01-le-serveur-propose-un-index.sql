-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
set statistics tree on;
GO
drop index if exists IX_Commande_Statut on dbo.Commande;
select CommandeId, Jour from dbo.Commande
where Statut = 'NOUVELLE' and Port = 3;
GO
set statistics tree off;
exec sp_atlas_conseils;
GO
