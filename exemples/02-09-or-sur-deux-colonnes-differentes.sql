-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select ClientId, Nom from dbo.Client
where Code = 'C00042' or Nom = N'Kerann 503';
GO
exec sp_atlas_conseils;
GO
-- APRES
select ClientId, Nom from dbo.Client where Code = 'C00042'
union all
select ClientId, Nom from dbo.Client where Nom = N'Kerann 503' and Code <> 'C00042';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
