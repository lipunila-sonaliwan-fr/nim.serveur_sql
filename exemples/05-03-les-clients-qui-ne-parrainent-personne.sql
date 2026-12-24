-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n from dbo.Client
where ClientId not in (select ParrainId from dbo.Client);
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as n from dbo.Client c
where not exists (select 1 from dbo.Client f where f.ParrainId = c.ClientId);
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
