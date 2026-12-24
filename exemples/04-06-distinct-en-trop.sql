-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select distinct ClientId, count(*) as n
from dbo.Commande
where Jour >= '20250601' and Jour < '20250701'
  and ClientId in (select distinct ClientId from dbo.Client where Ville = 'Brest')
group by ClientId;
GO
exec sp_atlas_conseils;
GO
-- APRES
select ClientId, count(*) as n
from dbo.Commande
where Jour >= '20250601' and Jour < '20250701'
  and ClientId in (select ClientId from dbo.Client where Ville = 'Brest')
group by ClientId;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
