-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Mesure;
if exists (select 1 from sys.partition_schemes where name = 'PS_Trim')
    drop partition scheme PS_Trim;
if exists (select 1 from sys.partition_functions where name = 'PF_Trim')
    drop partition function PF_Trim;
GO
create partition function PF_Trim(date) as range right
    for values ('20250401', '20250701');
create partition scheme PS_Trim as partition PF_Trim all to ([primary]);
create table dbo.Mesure(Jour date not null, Id int not null, Valeur int,
    constraint PK_Mesure primary key (Jour, Id)) on PS_Trim(Jour);
insert dbo.Mesure
select dateadd(day, n % 270, '20250101'), n, n from dbo.Nombre where n <= 9000;
GO
truncate table dbo.Mesure with (partitions (1));
select $partition.PF_Trim(Jour) as Partition_, count(*) as Lignes
from dbo.Mesure group by $partition.PF_Trim(Jour) order by 1;
GO
