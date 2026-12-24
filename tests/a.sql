select 1+1 as a, 'x'+'é' as b, 10/4.0 as c, cast(1.005 as decimal(10,2)) d, getdate() e
go
create table t(id int identity primary key, nom varchar(20) not null, prix decimal(10,2) default 5, cat int)
insert into t(nom,prix,cat) values ('pomme',1.5,1),('poire',2.25,1),('Élan',9,2),('chou',default,2)
select * from t order by nom
select cat, count(*) n, sum(prix) s, avg(prix) m, string_agg(nom,',') within group(order by nom desc) l from t group by cat
select id, nom, row_number() over(partition by cat order by prix desc) r, sum(prix) over(order by id) c, lag(nom) over(order by id) p from t
go
create procedure p @x int, @y int output as begin set nocount on; select @y = count(*) from t where cat=@x; if @y=0 throw 50001,'rien',1; return 7 end
go
declare @z int, @r int; exec @r = p 1, @z output; select @z z, @r r
begin try exec p 99, @z output end try begin catch select error_number() n, error_message() m, error_procedure() p, xact_state() x end catch
insert into t(nom) values(null)
print 'suite'
begin tran; delete t where id=1; select count(*) from t; rollback; select count(*) from t
;with r as (select 1 n union all select n+1 from r where n<5) select sum(n) from r
select nom from t where nom like '[p]%' and exists(select 1 from t u where u.cat=t.cat and u.id<>t.id)
select * from openjson('[{"a":1,"b":"x"},{"a":2}]') with (a int, b varchar(5))
select id, nom from t for json path
select id as '@id', nom from t for xml path('l'), root('r')
merge t as c using (values(1,'kiwi'),(50,'neuf')) s(id,nom) on s.id=c.id when matched then update set nom=s.nom when not matched then insert(nom) values(s.nom) output $action, inserted.id, inserted.nom, deleted.nom;
go
