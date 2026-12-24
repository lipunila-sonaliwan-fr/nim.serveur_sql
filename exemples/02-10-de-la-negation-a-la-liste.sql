-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop index if exists IX_Commande_Statut on dbo.Commande;
create index IX_Commande_Statut on dbo.Commande(Statut) include (ClientId);
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n, count(distinct ClientId) as Clients
from dbo.Commande where Statut <> 'LIVREE';
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as n, count(distinct ClientId) as Clients from (
    select ClientId from dbo.Commande where Statut = 'NOUVELLE'
    union all
    select ClientId from dbo.Commande where Statut = 'ANNULEE') x;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
