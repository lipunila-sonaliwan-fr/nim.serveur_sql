-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
declare @j date = '20250610';
select CommandeId, ClientId from dbo.Commande
where cast(Jour as date) = @j;
GO
exec sp_atlas_conseils;
GO
-- APRES
declare @j date = '20250610';
select CommandeId, ClientId from dbo.Commande
where Jour >= @j and Jour < dateadd(day, 1, @j);
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
