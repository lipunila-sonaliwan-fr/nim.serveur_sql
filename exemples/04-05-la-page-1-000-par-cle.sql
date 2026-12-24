-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select CommandeId, Statut from dbo.Commande
order by CommandeId offset 49950 rows fetch next 50 rows only;
GO
exec sp_atlas_conseils;
GO
-- APRES
declare @dernier int = 49950;     -- dernière clé de la page précédente
select top (50) CommandeId, Statut from dbo.Commande
where CommandeId > @dernier
order by CommandeId;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
