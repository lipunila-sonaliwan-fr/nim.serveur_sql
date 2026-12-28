# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""COLLATE : colonnes, expressions, index, jointures, regroupements, base, erreurs. Serveur sur 127.0.0.1:14330."""
import sys, pymssql
P = int(sys.argv[1]) if len(sys.argv) > 1 else 14330
def ouvrir(b='master'): return pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', database=b, autocommit=True, charset='UTF-8')
cn = ouvrir(); cu = cn.cursor()
ok = ko = 0
def q(sql, c=None):
    c = c or cu; c.execute(sql)
    while c.description is None:
        if not c.nextset(): return []
    return c.fetchall()
def v(nom, sql, attendu):
    global ok, ko
    try: r = q(sql); r = [x[0] if len(x) == 1 else x for x in r]
    except Exception as e: r = 'ERREUR %s' % (e.args,)
    if r == attendu: ok += 1
    else: ko += 1; print('ÉCHEC', nom, '\n   obtenu ', str(r)[:400], '\n   attendu', attendu)
def err(nom, sql, num):
    global ok, ko
    try: r = q(sql); r = 'aucune erreur ' + str(r)[:100]
    except Exception as e: r = e.args[0]
    if r == num: ok += 1
    else: ko += 1; print('ÉCHEC', nom, r, 'attendu', num)
for d in ('colcs',):
    try: q('drop database ' + d)
    except Exception: pass
q("if object_id('dbo.col1') is not null drop table dbo.col1; if object_id('dbo.col2') is not null drop table dbo.col2")
# ---- expressions
v('défaut', "select case when 'a'='A' then 1 else 0 end", [1])
v('CS', "select case when 'a'='A' collate French_CS_AS then 1 else 0 end", [0])
v('CS gauche', "select case when 'a' collate Latin1_General_CS_AS ='A' then 1 else 0 end", [0])
v('AI', "select case when N'été'=N'ETE' collate French_CI_AI then 1 else 0 end", [1])
v('AS', "select case when N'été'=N'ETE' then 1 else 0 end", [0])
v('CS_AI', "select case when N'été'=N'ete' collate French_CS_AI then 1 else 0 end + case when N'été'=N'ETE' collate French_CS_AI then 10 else 0 end", [1])
v('BIN', "select case when 'a'<'B' collate Latin1_General_BIN2 then 1 else 0 end", [0])
v('LIKE', "select case when 'Abc' like 'a%' collate French_CS_AS then 1 else 0 end", [0])
v('LIKE AI', "select case when N'Élan' like N'e%' collate French_CI_AI then 1 else 0 end", [1])
v('LIKE binaire', "select case when 'b' like '[A-Z]' collate Latin1_General_BIN then 1 else 0 end", [0])
v('CHARINDEX', "select charindex('B', 'abB' collate French_CS_AS)", [3])
v('CHARINDEX AI', "select charindex('e', N'pré' collate French_CI_AI)", [3])
v('REPLACE', "select replace('aAa' collate French_CS_AS, 'A', 'x')", ['axa'])
v('REPLACE AI', "select replace(N'Été, été' collate French_CI_AI, 'e', '-')", ['-t-, -t-'])
v('PATINDEX', "select patindex('%B%' , 'abB' collate French_CS_AS)", [3])
v('hérité par fonction', "select case when upper('a' collate French_CS_AS)+'b' = 'ab' then 1 else 0 end", [0])
v('IN', "select case when 'a' collate French_CS_AS in ('A','B','C','D','E') then 1 else 0 end", [0])
v('IN 2', "select case when 'A' collate French_CS_AS in ('a','A','C','D','E') then 1 else 0 end", [1])
v('BETWEEN', "select case when 'a' collate Latin1_General_BIN2 between 'A' and 'Z' then 1 else 0 end", [0])
v('NULLIF', "select nullif('a' collate French_CS_AS,'A')", ['a'])
v('CASE simple', "select case 'a' collate French_CS_AS when 'A' then 1 when 'a' then 2 end", [2])
v('DATABASE_DEFAULT', "select case when 'a'='A' collate database_default then 1 else 0 end", [1])
err('nom inconnu', "select 'a' collate Truc", 448)
err('nombre', "select 1 collate French_CS_AS", 447)
err('deux clauses', "select case when 'a' collate French_CS_AS = 'a' collate French_CI_AI then 1 end", 468)
# ---- colonnes
q("""create table dbo.col1(id int identity primary key, cs varchar(30) collate French_CS_AS, ci nvarchar(30), ai nvarchar(30) collate French_CI_AI, bn varchar(30) collate Latin1_General_BIN2)
insert dbo.col1(cs,ci,ai,bn) values('a','a',N'été','a'),('A','A',N'ETE','A'),('b','b',N'Été','b'),('B','B',N'autre','B')""")
def lot(suite):
    v('cs= '+suite, "select id from dbo.col1 where cs='a' order by id", [1])
    v('ci= '+suite, "select id from dbo.col1 where ci='a' order by id", [1, 2])
    v('ai= '+suite, "select id from dbo.col1 where ai=N'ete' order by id", [1, 2, 3])
    v('bn= '+suite, "select id from dbo.col1 where bn='A'", [2])
    v('ci forcé '+suite, "select id from dbo.col1 where ci='a' collate French_CS_AS", [1])
    v('cs forcé '+suite, "select id from dbo.col1 where cs='a' collate French_CI_AS order by id", [1, 2])
    v('cs forcé colonne '+suite, "select id from dbo.col1 where cs collate French_CI_AS='A' order by id", [1, 2])
    v('plage bn '+suite, "select id from dbo.col1 where bn>='a' order by id", [1, 3])
    v('plage cs '+suite, "select id from dbo.col1 where cs>'a' and cs<'B' order by id", [2, 3])
    v('like cs '+suite, "select id from dbo.col1 where cs like 'b%'", [3])
    v('like ai '+suite, "select id from dbo.col1 where ai like N'et%' order by id", [1, 2, 3])
    v('like bn '+suite, "select id from dbo.col1 where bn like 'B%'", [4])
    v('tri cs '+suite, "select id from dbo.col1 where id<=4 order by cs", [1, 2, 3, 4])
    v('tri bn '+suite, "select id from dbo.col1 where id<=4 order by bn", [2, 4, 1, 3])
    v('tri bn desc '+suite, "select top 2 id from dbo.col1 where id<=4 order by bn desc", [3, 1])
    v('variable '+suite, "declare @v varchar(9)='a'; select id from dbo.col1 where cs=@v", [1])
    v('variable issue de cs '+suite, "declare @v varchar(9); select @v=cs from dbo.col1 where id=1; select id from dbo.col1 where ci=@v order by id", [1, 2])
lot('parcours')
v('group by cs', "select count(*) from (select cs from dbo.col1 group by cs) x", [4])
v('group by ci', "select count(*) from (select ci from dbo.col1 group by ci) x", [2])
v('group by forcé', "select count(*) from (select ci collate French_CS_AS x from dbo.col1 group by ci collate French_CS_AS) x", [4])
v('distinct ai', "select count(distinct ai) from dbo.col1", [2])
v('min bn', "select min(bn)+max(bn) from dbo.col1", ['Ab'])
v('partition', "select count(*) from (select row_number() over(partition by cs order by id) r from dbo.col1) x where r=1", [4])
v('jointure cs-cs', "select count(*) from dbo.col1 a join dbo.col1 b on a.cs=b.cs", [4])
v('jointure ci-ci', "select count(*) from dbo.col1 a join dbo.col1 b on a.ci=b.ci", [8])
v('jointure forcée', "select count(*) from dbo.col1 a join dbo.col1 b on a.cs=b.ci collate French_CS_AS", [4])
v('jointure forcée ci', "select count(*) from dbo.col1 a join dbo.col1 b on a.cs=b.ci collate French_CI_AS", [8])
v('jointure externe', "select count(*) from dbo.col1 a left join dbo.col1 b on a.cs=b.ci collate French_CS_AS and b.id>2 where b.id is null", [2])
err('conflit', "select count(*) from dbo.col1 where cs=ci", 468)
err('conflit jointure', "select count(*) from dbo.col1 a join dbo.col1 b on a.cs=b.ci", 468)
v('IN sous-requête', "select id from dbo.col1 where cs in (select cs from dbo.col1 where id in (2,3)) order by id", [2, 3])
v('IN sous-requête forcée', "select id from dbo.col1 where ci collate French_CS_AS in (select ci from dbo.col1 where id in (1,2)) order by id", [1, 2])
v('EXISTS', "select id from dbo.col1 a where exists(select 1 from dbo.col1 b where b.cs=a.cs and b.id=2)", [2])
v('UNION', "select count(*) from (select cs from dbo.col1 union select cs from dbo.col1) x", [4])
q("create index i1 on dbo.col1(cs); create index i2 on dbo.col1(ai); create index i3 on dbo.col1(bn); create index i4 on dbo.col1(ci)")
lot('petit index')
q(";with n as (select 1 i union all select i+1 from n where i<600) insert dbo.col1(cs,ci,ai,bn) select 'zz'+cast(i as varchar),'zz'+cast(i as varchar),'zz'+cast(i as varchar),'zz'+cast(i as varchar) from n option(maxrecursion 1000)")
v('index employé', "select count(*) from dbo.col1 where cs='ZZ5'", [0])
q("delete dbo.col1 where bn like 'zz%' and id>500")
lot_ = [x for x in range(1)]
def lot2():
    v('grand cs', "select id from dbo.col1 where cs='a'", [1])
    v('grand ai', "select id from dbo.col1 where ai=N'ÉTÉ' order by id", [1, 2, 3])
    v('grand bn like', "select id from dbo.col1 where bn like 'B%'", [4])
    v('grand bn plage', "select id from dbo.col1 where bn>='a' and bn<'c' order by id", [1, 3])
    v('grand cs plage', "select id from dbo.col1 where cs>'a' and cs<'B' order by id", [2, 3])
    v('grand tri bn', "select top 4 id from dbo.col1 order by bn", [2, 4, 1, 3])
    v('grand jointure index', "select count(*) from (values('a'),('B'),('zz7')) x(k) join dbo.col1 on cs=k", [3])
    v('grand jointure index forcée', "select count(*) from (values('a'),('B'),('ZZ7')) x(k) join dbo.col1 on cs=k collate French_CI_AS", [5])
lot2()
# ---- unicité
q("create table dbo.col2(k varchar(20) collate French_CS_AS primary key, u varchar(20) collate French_CI_AI unique); insert dbo.col2 values('a','x'),('A','y')")
err('unicité cs', "insert dbo.col2 values('a','z')", 2627)
err('unicité ai', "insert dbo.col2 values('b',N'X')", 2627)
v('merge', "merge dbo.col2 t using (values('A','m'),('c','n')) s(k,u) on t.k=s.k when matched then update set u=s.u when not matched then insert values(s.k,s.u); select k+u from dbo.col2 order by k", ['ax', 'Am', 'cn'])
q("alter table dbo.col2 alter column k varchar(20) collate French_CS_AS not null")
v('catalogue', "select collation_name from sys.columns where object_id=object_id('dbo.col1') order by column_id", [None, 'French_CS_AS', 'French_CI_AS', 'French_CI_AI', 'Latin1_General_BIN2'])
v('schéma', "select collation_name from information_schema.columns where table_name='col2' and column_name='u'", ['French_CI_AI'])
v('select into', "select cs, ci collate Latin1_General_BIN2 x, cs+'z' y into #t from dbo.col1; select count(*) from #t where cs='A' or x='B' or y='bz'", [3])
v('temporaire', "create table #u(a varchar(9) collate French_CS_AS, b varchar(9)); insert #u values('x','x'),('X','X'); select (select count(*) from #u where a='X')*10+(select count(*) from #u where b='X')", [12])
v('variable table', "declare @t table(a varchar(9) collate French_CS_AS primary key); insert @t values('x'),('X'); select count(*) from @t where a='x'", [1])
q("begin tran; update dbo.col1 set cs='Q' where cs='a'; rollback")
v('après annulation', "select id from dbo.col1 where cs='a'", [1])
# ---- base
q("create database colcs collate French_CS_AS")
c2 = ouvrir('colcs'); k2 = c2.cursor()
anc, cu = cu, k2
v('base', "select collation_name from sys.databases where name='colcs'", ['French_CS_AS'])
v('propriété', "select cast(databasepropertyex('colcs','Collation') as varchar(40))", ['French_CS_AS'])
v('littéraux de la base', "select case when 'a'='A' then 1 else 0 end", [0])
q("create table T1(A varchar(9), b varchar(9) collate database_default, c varchar(9) collate French_CI_AS); insert t1 values('x','x','x'),('X','X','X')")
v('colonne de la base', "select count(*) from t1 where a='x'", [1])
v('colonne ci dans base cs', "select count(*) from t1 where c='x'", [2])
v('noms insensibles', "select count(A) from T1", [2])
cu = anc
err('base inconnue', "create database colx collate Truc", 448)
q("checkpoint")
print(ok, 'réussis,', ko, 'échecs')
q("drop database colcs") if '--garder' not in sys.argv else None
sys.exit(ko > 0)
