-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select Famille, sum(Prix) as Total,
       count(case when Prix > 200 then 1 end) as Chers,
       sum(case when Prix > 200 then Prix end)
           / nullif(count(case when Prix > 200 then 1 end), 0) as MoyenneDesChers
from dbo.Produit group by Famille order by Famille;
GO
