-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n, sum(Port) as Port
from dbo.Commande
where year(Jour) = 2025 and month(Jour) = 3;
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as n, sum(Port) as Port
from dbo.Commande
where Jour >= '20250301' and Jour < '20250401';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
