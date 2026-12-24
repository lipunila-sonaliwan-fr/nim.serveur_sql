-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n from dbo.Commande where CommandeId + 100 > 99990;
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as n from dbo.Commande where CommandeId > 99990 - 100;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
