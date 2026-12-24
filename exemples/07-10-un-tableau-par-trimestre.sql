-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select Statut,
       sum(case when datepart(quarter, Jour) = 1 then 1 else 0 end) as T1,
       sum(case when datepart(quarter, Jour) = 2 then 1 else 0 end) as T2,
       sum(case when datepart(quarter, Jour) = 3 then 1 else 0 end) as T3,
       sum(case when datepart(quarter, Jour) = 4 then 1 else 0 end) as T4
from dbo.Commande where Jour < '20260101'
group by Statut order by Statut;
GO
