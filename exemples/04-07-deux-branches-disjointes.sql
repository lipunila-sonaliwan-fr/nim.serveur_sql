-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select CommandeId from dbo.Commande where CommandeId <= 1000
union
select CommandeId from dbo.Commande where CommandeId > 99000;
GO
exec sp_atlas_conseils;
GO
-- APRES
select CommandeId from dbo.Commande where CommandeId <= 1000
union all
select CommandeId from dbo.Commande where CommandeId > 99000;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
