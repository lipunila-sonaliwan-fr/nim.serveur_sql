-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n from dbo.Commande
where Jour between '20250601' and '20250630';
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as n from dbo.Commande
where Jour >= '20250601' and Jour < '20250701';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
