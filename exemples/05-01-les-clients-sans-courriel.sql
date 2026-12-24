-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n from dbo.Client where Courriel = null;
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as n from dbo.Client where Courriel is null;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
