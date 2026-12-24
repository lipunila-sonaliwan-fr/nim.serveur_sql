-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Essai;
create table dbo.Essai(Id int primary key);
GO
set xact_abort off;
begin tran;
insert dbo.Essai values (1);
insert dbo.Essai values (1);
insert dbo.Essai values (2);
commit;
GO
select count(*) as LignesValidees from dbo.Essai;
GO
