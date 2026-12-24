-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select ClientId, count(*) as Nb, sum(Port) as Port into #v
from dbo.Commande group by ClientId;
select max(Nb) as MaxNb, max(Port) as MaxPort,
       sum(case when Nb > 20 then 1 else 0 end) as Fideles from #v;
select count(*) as SansPort from #v where Port = 0;
drop table #v;
GO
