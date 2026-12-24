create database T1
go
use T1
go
create table dbo.Cli(id int identity(1,1) primary key, nom nvarchar(50) not null, ville varchar(20) null constraint DF_v default 'Paris', solde decimal(12,2) not null check (solde>=0))
create table dbo.Cmd(id int primary key, cli int not null references dbo.Cli(id) on delete cascade, m money, d date)
create table dbo.Journal(n int identity, op varchar(10), id int, avant nvarchar(50), apres nvarchar(50))
go
create trigger dbo.tr_cli on dbo.Cli after insert, update, delete as
begin
  set nocount on
  insert Journal(op,id,avant,apres)
  select case when d.id is null then 'I' when i.id is null then 'D' else 'U' end, coalesce(i.id,d.id), d.nom, i.nom
  from inserted i full join deleted d on d.id=i.id
end
go
insert dbo.Cli(nom,solde) values(N'Éric',10),(N'Zoé',20.5),(N'Ana',0)
insert dbo.Cli values(N'Bob','Lyon',5)
update dbo.Cli set nom=N'Zoë' where nom=N'Zoé'
insert dbo.Cmd values(1,1,12.5,'20240131'),(2,1,7,'20240229'),(3,2,100,'20240310')
delete dbo.Cli where id=1
select 'journal' t,* from dbo.Journal
select 'cascade' t,* from dbo.Cmd
go
begin try insert dbo.Cli(nom,solde) values('x',-1) end try begin catch select 'check' t, error_number() n, error_message() m end catch
begin try insert dbo.Cmd values(9,99,1,'20240101') end try begin catch select 'fk' t, error_number() n, error_message() m end catch
begin try insert dbo.Cmd values(3,2,1,'20240101') end try begin catch select 'pk' t, error_number() n, error_message() m end catch
go
create view dbo.v_cli with schemabinding as select ville, count_big(*) n, sum(solde) s from dbo.Cli group by ville
go
create unique clustered index ix_v on dbo.v_cli(ville)
go
insert dbo.Cli values('Luc','Lyon',7)
select 'vue indexee' t,* from dbo.v_cli with(noexpand) order by ville
go
create view dbo.v2 as select id,nom from dbo.Cli
go
create trigger dbo.tr_v2 on dbo.v2 instead of insert as insert dbo.Cli(nom,solde) select upper(nom),1 from inserted
go
insert dbo.v2(id,nom) values(0,'via vue')
select 'instead of' t,* from dbo.Cli where nom='VIA VUE'
go
create function dbo.f_sc(@x int) returns int as begin declare @r int=0; while @x>0 begin set @r+=@x; set @x-=1 end; return @r end
go
create function dbo.f_in(@v varchar(20)) returns table as return (select id,nom from dbo.Cli where ville=@v)
go
create function dbo.f_ms(@n int) returns @t table(i int primary key, c int) as begin declare @i int=1; while @i<=@n begin insert @t values(@i,@i*@i); set @i+=1 end; return end
go
select 'fonctions' t, dbo.f_sc(10) a, (select count(*) from dbo.f_in('Lyon')) b, (select sum(c) from dbo.f_ms(4)) c
select 'apply' t, c.id, x.i from dbo.Cli c cross apply dbo.f_ms(c.id%3) x order by c.id,x.i
go
create partition function pf(int) as range right for values(10,20,30)
create partition scheme ps as partition pf all to ([primary])
create table dbo.Part(k int not null, v varchar(10), constraint pk_part primary key(k)) on ps(k)
insert dbo.Part select n, 'v'+cast(n as varchar) from (select top 40 row_number() over(order by (select 1)) n from sys.all_objects a cross join sys.all_objects b) a
select 'partitions' t, $partition.pf(k) p, count(*) n from dbo.Part group by $partition.pf(k) order by 2
select 'sys.partitions' t, partition_number, rows, data_compression_desc from sys.partitions where object_id=object_id('dbo.Part') order by 2
create table dbo.Arch(k int not null, v varchar(10), constraint pk_arch primary key(k)) on ps(k)
alter table dbo.Part switch partition 2 to dbo.Arch partition 2
select 'switch' t, (select count(*) from dbo.Part) a, (select count(*) from dbo.Arch) b
alter table dbo.Part rebuild partition=all with(data_compression=page)
select 'compression' t, partition_number, data_compression_desc from sys.partitions where object_id=object_id('dbo.Part')
truncate table dbo.Part with (partitions(1,3 to 4))
select 'truncate part' t, count(*) n from dbo.Part
go
create table dbo.Fact(a int, b int, c float)
create clustered columnstore index cci on dbo.Fact with(data_compression=columnstore_archive)
insert dbo.Fact values(1,1,1),(1,2,2),(2,1,4)
create nonclustered columnstore index ncc on dbo.Cli(ville,solde)
select 'columnstore' t, name, type_desc from sys.indexes where type in(5,6)
select 'rollup' t, a,b,sum(c) s, grouping_id(a,b) g from dbo.Fact group by rollup(a,b) order by g,a,b
select 'gsets' t, a,b,sum(c) s from dbo.Fact group by grouping sets((a),(b),()) order by a,b
select 'pivot' t,* from (select a,b,c from dbo.Fact) s pivot(sum(c) for b in([1],[2])) p
select 'unpivot' t,* from (select 1 id, 5 x, 6 y) s unpivot(v for col in(x,y)) u
go
