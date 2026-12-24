-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select ClientId from dbo.Client where isnull(Ville, '') = 'Brest';
GO
exec sp_atlas_conseils;
GO
-- APRES
select ClientId from dbo.Client where Ville = 'Brest';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
