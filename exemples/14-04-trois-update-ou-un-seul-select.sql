-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
set nocount on;
select ClientId, cast(null as int) as Nb, cast(null as datetime) as Der,
       cast(null as varchar(9)) as Seg
into #r from dbo.Client;
update r set Nb = o.n from #r r
join (select ClientId, count(*) as n from dbo.Commande group by ClientId) o
     on o.ClientId = r.ClientId;
update r set Der = o.d from #r r
join (select ClientId, max(Jour) as d from dbo.Commande group by ClientId) o
     on o.ClientId = r.ClientId;
update #r set Seg = case when Nb >= 22 then 'fidele'
                         when Nb > 0 then 'actif' else 'dormant' end;
select Seg, count(*) as n, max(Der) as Der from #r group by Seg;
GO
exec sp_atlas_conseils;
GO
drop table if exists #r;
GO
-- APRES
set nocount on;
select c.ClientId, o.n as Nb, o.d as Der,
       case when o.n >= 22 then 'fidele'
            when o.n > 0 then 'actif' else 'dormant' end as Seg
into #r
from dbo.Client c
left join (select ClientId, count(*) as n, max(Jour) as d
           from dbo.Commande group by ClientId) o on o.ClientId = c.ClientId;
select Seg, count(*) as n, max(Der) as Der from #r group by Seg;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
