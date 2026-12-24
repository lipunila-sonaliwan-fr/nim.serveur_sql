-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Suivi1, dbo.Suivi2, dbo.Mvt;
create table dbo.Mvt(Id int primary key, Qte int);
create table dbo.Suivi1(Id int); create table dbo.Suivi2(Id int);
GO
create trigger dbo.Mvt_faux on dbo.Mvt after insert as
begin
    declare @id int;
    select @id = Id from inserted;
    insert dbo.Suivi1 values (@id);
end;
GO
create trigger dbo.Mvt_juste on dbo.Mvt after insert as
begin
    if not exists (select 1 from inserted) return;
    set nocount on;
    insert dbo.Suivi2(Id) select Id from inserted;
end;
GO
insert dbo.Mvt values (1, 5), (2, 5), (3, 5);
select (select count(*) from dbo.Suivi1) as Fautif,
       (select count(*) from dbo.Suivi2) as Juste;
GO
