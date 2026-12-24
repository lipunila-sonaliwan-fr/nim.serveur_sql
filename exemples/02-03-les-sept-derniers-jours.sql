-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
declare @ref datetime = '20261126 10:00';
select count(*) as n from dbo.Commande
where datediff(day, Jour, @ref) < 7;
GO
exec sp_atlas_conseils;
GO
-- APRES
declare @ref datetime = '20261126 10:00';
select count(*) as n from dbo.Commande
where Jour >= dateadd(day, -6, cast(@ref as date));
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
