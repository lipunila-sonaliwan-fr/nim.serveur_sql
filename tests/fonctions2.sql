use T1
go
create table dbo.Mem(id int not null primary key nonclustered hash with(bucket_count=1000), v varchar(50)) with(memory_optimized=on, durability=schema_and_data)
insert dbo.Mem values(1,'a'),(2,'b')
select 'memoire' t, name, is_memory_optimized, durability_desc from sys.tables where name='Mem'
go
create procedure dbo.pnat @x int with native_compilation, schemabinding as begin atomic with(transaction isolation level=snapshot, language=N'french') insert dbo.Mem values(@x,'natif'); end
go
exec dbo.pnat 3
select 'natif' t,* from dbo.Mem
go
create table dbo.Doc(id int not null constraint pk_doc primary key, txt nvarchar(max), x xml, j nvarchar(max))
insert dbo.Doc values(1,N'Le chat noir dort sur le canapé',N'<r><a id="1">un</a><a id="2">deux</a></r>',N'{"p":{"n":"Ana","t":[1,2,3]}}')
insert dbo.Doc values(2,N'Un chien aboie près du chat',N'<r><a id="3">trois</a></r>',N'{"p":{"n":"Bob","t":[4]}}')
create fulltext catalog ft as default
create fulltext index on dbo.Doc(txt language 1036) key index pk_doc
go
select 'contains' t,id from dbo.Doc where contains(txt,N'chat and not chien')
select 'prefix' t,id from dbo.Doc where contains(txt,N'"cana*"')
select 'near' t,id from dbo.Doc where contains(txt,N'chat near noir')
select 'freetext' t,id from dbo.Doc where freetext(txt,N'canapé chien')
select 'xml' t, id, x.value('(/r/a)[1]','varchar(10)') v, x.exist('/r/a[@id="3"]') e, x.query('/r/a[1]') q from dbo.Doc
select 'nodes' t, d.id, n.c.value('@id','int') i, n.c.value('.','varchar(10)') v from dbo.Doc d cross apply d.x.nodes('/r/a') n(c)
select 'json' t, id, json_value(j,'$.p.n') n, json_query(j,'$.p.t') q, isjson(j) i, json_modify(j,'$.p.n','Zed') m from dbo.Doc
select 'openjson' t, d.id, o.[key], o.value from dbo.Doc d cross apply openjson(d.j,'$.p.t') o
select 'for json' t, (select id, json_value(j,'$.p.n') as [p.n] from dbo.Doc for json path, root('r')) j
go
create table dbo.Tmp(id int primary key, v int, d1 datetime2 generated always as row start not null, d2 datetime2 generated always as row end not null, period for system_time(d1,d2)) with(system_versioning=on(history_table=dbo.TmpH))
insert dbo.Tmp(id,v) values(1,10)
waitfor delay '00:00:00.050'
declare @t datetime2=sysutcdatetime()
waitfor delay '00:00:00.050'
update dbo.Tmp set v=11
select 'temporel' t, id, v from dbo.Tmp for system_time as of @t
select 'tout' t, id, v from dbo.Tmp for system_time all order by v
go
declare c cursor local scroll static for select id,nom from dbo.Cli order by id
declare @i int,@n nvarchar(50),@s nvarchar(max)=N''
open c; fetch next from c into @i,@n
while @@fetch_status=0 begin set @s+=@n+N';'; fetch next from c into @i,@n end
fetch first from c into @i,@n
select 'curseur' t,@s s,@n premier, @@cursor_rows r
close c; deallocate c
go
create sequence dbo.sq as int start with 5 increment by 5
select 'sequence' t, next value for dbo.sq a
select 'sequence' t, next value for dbo.sq a
exec sp_rename 'dbo.Fact.c','valeur','COLUMN'
exec sp_rename 'dbo.Fact','Faits'
select 'rename' t, name from sys.columns where object_id=object_id('dbo.Faits')
go
begin tran; insert dbo.Mem values(50,'x'); save tran s1; insert dbo.Mem values(51,'y'); rollback tran s1; commit
select 'savepoint' t, id from dbo.Mem where id>=50
go
select 'fenetres' t, id, solde, sum(solde) over(order by id rows between 1 preceding and current row) a, lag(id,1,0) over(order by id) b, ntile(2) over(order by id) c, percent_rank() over(order by solde) d, string_agg(nom,',') within group(order by id) over() e from dbo.Cli
go
select 'strings' t, string_agg(nom,',') within group(order by nom desc) a, max(concat_ws('-',id,ville)) b, format(1234.5,'N2','fr-FR') c, translate('abc','ab','xy') d, trim('  a ') e, stuff('abcdef',2,3,'X') f from dbo.Cli
select 'dates' t, eomonth('20240215') a, datefromparts(2024,2,29) b, datediff(week,'20240101','20240301') c, dateadd(month,1,'20240131') d, convert(varchar(10),cast('20240229' as date),103) e, try_convert(int,'abc') f, iif(1=1,'o','n') g
select 'dec' t, cast(1 as decimal(10,2))/3 a, 7/2 b, 7%3 c, cast(2.555 as decimal(5,2)) d, round(2.567,2) e, 1.0/3 f
go
exec sp_who
exec sp_helptext 'dbo.f_sc'
exec sp_help 'dbo.Cli'
go
create type dbo.tt as table(a int primary key, b varchar(10))
go
create procedure dbo.ptt @t dbo.tt readonly, @n int out as select @n=count(*) from @t
go
declare @t dbo.tt, @n int; insert @t values(1,'a'),(2,'b'); exec dbo.ptt @t,@n out; select 'tvp' t,@n n
exec sp_executesql N'select ''dyn'' t, @a+1 r', N'@a int', @a=4
merge dbo.Mem as c using (values(1,'A'),(99,'Z')) as s(id,v) on s.id=c.id when matched then update set v=s.v when not matched then insert values(s.id,s.v) when not matched by source and c.id>=50 then delete output $action, inserted.id, deleted.id;
go
