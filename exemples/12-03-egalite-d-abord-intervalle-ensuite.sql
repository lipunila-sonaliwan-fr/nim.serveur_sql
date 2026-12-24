-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Vente;
select CommandeId, ClientId, Jour into dbo.Vente from dbo.Commande;
GO
-- AVANT
set statistics tree on;
GO
create index IX_JourClient on dbo.Vente(Jour, ClientId) include (CommandeId);
select CommandeId from dbo.Vente
where ClientId = 101 and Jour >= '20250101' and Jour < '20260601';
GO
exec sp_atlas_conseils;
GO
drop table if exists dbo.Vente;
select CommandeId, ClientId, Jour into dbo.Vente from dbo.Commande;
GO
-- APRES
create index IX_ClientJour on dbo.Vente(ClientId, Jour) include (CommandeId);
select CommandeId from dbo.Vente
where ClientId = 101 and Jour >= '20250101' and Jour < '20260601';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
