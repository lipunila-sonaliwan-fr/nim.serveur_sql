-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Vente;
select CommandeId, ClientId, Jour, Statut, Port into dbo.Vente from dbo.Commande;
create unique clustered index PK_Vente on dbo.Vente(CommandeId);
GO
-- AVANT
set statistics tree on;
GO
create index IX_V1 on dbo.Vente(ClientId);
select Jour, Port from dbo.Vente where ClientId = 101;
GO
exec sp_atlas_conseils;
GO
drop table if exists dbo.Vente;
select CommandeId, ClientId, Jour, Statut, Port into dbo.Vente from dbo.Commande;
create unique clustered index PK_Vente on dbo.Vente(CommandeId);
GO
-- APRES
create index IX_V2 on dbo.Vente(ClientId) include (Jour, Port);
select Jour, Port from dbo.Vente where ClientId = 101;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
