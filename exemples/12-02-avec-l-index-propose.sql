-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select CommandeId, Jour from dbo.Commande where Statut = 'NOUVELLE' and Port = 3;
GO
exec sp_atlas_conseils;
GO
create index IX_Commande_Statut_Port on dbo.Commande(Statut, Port) include (Jour);
GO
-- APRES
select CommandeId, Jour from dbo.Commande where Statut = 'NOUVELLE' and Port = 3;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
