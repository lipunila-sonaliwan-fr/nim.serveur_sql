-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Trace;
select n as TraceId, dateadd(minute, -n, '20260101') as Quand into dbo.Trace
from dbo.Nombre where n <= 20000;
create unique clustered index PK_Trace on dbo.Trace(Quand, TraceId);
GO
set nocount on;
declare @lot int = 4000, @n int = 1, @tours int = 0;
while @n > 0
begin
    delete top (@lot) from dbo.Trace where Quand < '20251225';
    set @n = @@rowcount;
    if @n > 0 set @tours += 1;
end;
select @tours as Lots, (select count(*) from dbo.Trace) as Restantes;
GO
