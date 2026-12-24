-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
set nocount on;
declare @t table(Jour date); declare @j date = '20250101';
while @j < '20260101'
begin
    insert @t values (@j);
    set @j = dateadd(day, 1, @j);
end;
select count(*) as Jours, min(Jour) as Debut, max(Jour) as Fin from @t;
GO
exec sp_atlas_conseils;
GO
-- APRES
select count(*) as Jours, min(Jour) as Debut, max(Jour) as Fin
from (select dateadd(day, n - 1, cast('20250101' as date)) as Jour
      from dbo.Nombre where n <= 365) x;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
