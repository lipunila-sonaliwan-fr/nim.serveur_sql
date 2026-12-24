-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
if (select count(*) from dbo.Commande where Port = 3) > 0
    select 'à traiter' as Etat;
GO
exec sp_atlas_conseils;
GO
-- APRES
if exists (select 1 from dbo.Commande where Port = 3)
    select 'à traiter' as Etat;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
