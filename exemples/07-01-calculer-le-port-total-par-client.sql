-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Cumul;
create table dbo.Cumul(ClientId int primary key, Port decimal(12,2) not null);
insert dbo.Cumul select ClientId, 0 from dbo.Client where ClientId <= 300;
GO
-- AVANT
set statistics tree on;
GO
set nocount on;
declare @c int, @p decimal(12,2);
declare x cursor local fast_forward for
    select ClientId from dbo.Client where ClientId <= 300;
open x;
fetch next from x into @c;
while @@fetch_status = 0
begin
    set @p = (select sum(Port) from dbo.Commande where ClientId = @c);
    update dbo.Cumul set Port = isnull(@p, 0) where ClientId = @c;
    fetch next from x into @c;
end;
close x; deallocate x;
select count(*) as n, sum(Port) as Total from dbo.Cumul;
GO
exec sp_atlas_conseils;
GO
drop table if exists dbo.Cumul;
create table dbo.Cumul(ClientId int primary key, Port decimal(12,2) not null);
insert dbo.Cumul select ClientId, 0 from dbo.Client where ClientId <= 300;
GO
-- APRES
set nocount on;
update t set Port = o.Port
from dbo.Cumul t
join (select ClientId, sum(Port) as Port from dbo.Commande
      where ClientId <= 300 group by ClientId) o on o.ClientId = t.ClientId;
select count(*) as n, sum(Port) as Total from dbo.Cumul;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
