-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
if exists (select count(*) from dbo.Client where Ville = 'Tokyo') select 'oui' as Reponse
else select 'non' as Reponse;
GO
exec sp_atlas_conseils;
GO
-- APRES
if exists (select 1 from dbo.Client where Ville = 'Tokyo') select 'oui' as Reponse
else select 'non' as Reponse;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
