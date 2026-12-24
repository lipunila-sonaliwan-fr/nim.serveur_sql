-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
set nocount on;
select CommandeId, ClientId, Port into #c from dbo.Commande where ClientId <= 1000;
select top (40) ClientId into #k from dbo.Client where ClientId <= 1000 order by ClientId;
select k.ClientId, x.n, x.p from #k k
cross apply (select count(*) as n, sum(Port) as p from #c
             where ClientId + 0 = k.ClientId) x;
GO
exec sp_atlas_conseils;
GO
drop table if exists #c, #k;
GO
-- APRES
set nocount on;
select CommandeId, ClientId, Port into #c from dbo.Commande where ClientId <= 1000;
create clustered index IX on #c(ClientId);
select top (40) ClientId into #k from dbo.Client where ClientId <= 1000 order by ClientId;
select k.ClientId, x.n, x.p from #k k
cross apply (select count(*) as n, sum(Port) as p from #c
             where ClientId = k.ClientId) x;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
