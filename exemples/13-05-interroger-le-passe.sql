-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
if object_id('dbo.Prix') is not null alter table dbo.Prix set (system_versioning = off);
drop table if exists dbo.Prix; drop table if exists dbo.PrixHisto;
create table dbo.Prix(
    ProduitId int primary key, Montant decimal(9,2) not null,
    Du datetime2 generated always as row start, Au datetime2 generated always as row end,
    period for system_time (Du, Au))
with (system_versioning = on (history_table = dbo.PrixHisto));
GO
insert dbo.Prix(ProduitId, Montant) values (1, 10);
GO
waitfor delay '00:00:00.200';
declare @avant datetime2 = sysutcdatetime();
waitfor delay '00:00:00.200';
update dbo.Prix set Montant = 12 where ProduitId = 1;
select 'maintenant' as Quand, Montant from dbo.Prix
union all select 'avant', Montant from dbo.Prix for system_time as of @avant;
GO
