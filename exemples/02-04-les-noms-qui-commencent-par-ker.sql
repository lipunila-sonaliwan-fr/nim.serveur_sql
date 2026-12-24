-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select ClientId, Nom from dbo.Client
where left(Nom, 3) = N'Ker';
GO
exec sp_atlas_conseils;
GO
-- APRES
select ClientId, Nom from dbo.Client
where Nom like N'Ker%';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
