# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Une requête répétée ne doit pas faire grossir le serveur (Linux, ou Windows sous Wine). Lance son propre serveur, port 14423.
   python3 tests/memoire.py [exécutable]"""
import atexit, os, subprocess, sys, tempfile, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; P = 14423; D = tempfile.mkdtemp(prefix='memoire')
w = subprocess.Popen([X, f'--dossier={D}/d', '--mot_de_passe=Test-1234', f'--port={P}', '--memoire_max_mo=200', '--historique_requetes=100'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); atexit.register(w.kill)
def cx(): return pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True)
for _ in range(100):
    try: c = cx().cursor(); break
    except Exception: time.sleep(.1)
def q(s, k=None):
    k = k or c
    try:
        k.execute(s)
        while True:
            if k.description: k.fetchall()
            if not k.nextset(): return
    except pymssql.Error as e:
        if 'dead' in str(e): raise SystemExit('ÉCHEC : le serveur est mort')
rss = lambda: int([l for l in open(f'/proc/{w.pid}/status') if 'VmRSS' in l][0].split()[1])
q("""create table a(id int primary key, g int, m decimal(12,2), t nvarchar(40), v varchar(20) null);
insert a select value, value % 5000, value % 997, concat(N'texte ', value % 3000), case when value % 7 > 0 then concat('v', value % 50) end from generate_series(1, 60000);
create table b(id int primary key, a int, x float); insert b select value, value * 7 % 60000, value % 100 from generate_series(1, 90000);
create table j(id int primary key, d json, p geometry, e vector(8)); insert j select value, concat('{"k":', value % 100, ',"s":"', value % 9, '"}'), geometry::Point(value % 50, value / 50, 0), concat('[', value % 3, ',1,2,3,4,5,6,', value % 11, ']') from generate_series(1, 3000)""")
q("create json index jx on j(d); "); q("create spatial index sx on j(p) with (bounding_box = (0,0,60,60))"); q("create vector index vx on j(e) with (metric='cosine')")
q("create fulltext index on a(t language 1036) key index pk_a")
q("create function f1(@x int) returns int as begin declare @y int = @x; return @y + 1 end"); q("create function f2(@x int) returns table as return select top 3 * from b where a > @x order by a")
q("create view va as select g, sum(m) s, count(*) n from a group by g")
q("create proc p1 @n int as begin declare @t table(x int); insert @t select top (@n) id from a; select count(*) from @t t join a on a.id = t.x; begin try select 1/0 end try begin catch select error_message() end catch end")
CAS = {
 'groupes et jointure': "select a.g, count(*), sum(b.x), min(a.t) from a join b on b.a = a.id group by a.g having count(*) > 1 order by 2 desc",
 'jointure externe puis groupes de groupes': "select n, count(*) from (select a.id, count(b.id) n from a left join b on b.a = a.id and b.x > 3 group by a.id) z group by n",
 'semi-jointures': "select count(*) from a where exists(select * from b where b.a = a.id) and id not in (select a from b where x = 3)",
 'projection par colonnes': "select top 10 a.t, b.x, a.m * 2 from a join b on b.a = a.id order by b.x desc, a.id",
 'distinct, union': "select distinct g, v from a union select a, 'z' from b",
 'fenêtres': "select max(r) from (select row_number() over(partition by g order by m) r, sum(m) over(partition by g) s from a) z",
 'rollup, pivot': "select g % 10, v, sum(m) from a group by rollup(g % 10, v)",
 'cte récursive': "with r as (select 1 n union all select n + 1 from r where n < 2000) select sum(n) from r option (maxrecursion 0)",
 'cte récursive, écriture': "with r as (select 1 n union all select n + 1 from r where n < 2000) update a set g = g from a join r on r.n = a.id where a.id < 9 option (maxrecursion 0)",
 'vue, sous-requête liée': "select count(*) from va where s > (select avg(m) from a where a.g = va.g)",
 'fonctions, apply': "select sum(dbo.f1(id)) from a where id < 2000; select count(*) from (select top 20 * from a) a cross apply f2(a.id)",
 'procédure, erreurs': "exec p1 3000; select * from absente; exec('select 1 +')",
 'tables temporaires': "create table #t(i int primary key, x nvarchar(30)); insert #t select id, t from a where id < 5000; update #t set x = x + 'a'; delete #t where i % 2 = 0; drop table #t",
 'écritures annulées': "begin tran; update a set m = m + 1 where id < 5000; rollback",
 'curseur': "declare k cursor for select top 500 id from a; declare @i int; open k; fetch k into @i; while @@fetch_status = 0 fetch k into @i; close k; deallocate k",
 'json': "select count(*) from j where json_value(d, '$.k') = '7'; select count(*) from j cross apply openjson(d); select top 50 * from j for json path",
 'formes': "select count(*) from j where p.STIntersects(geometry::Point(3, 3, 0).STBuffer(4)) = 1",
 'vecteurs': "declare @v vector(8) = '[1,1,2,3,4,5,6,3]'; select top 5 with approximate id from j order by vector_distance('cosine', e, @v); select top 5 id from j order by vector_distance('cosine', e, @v)",
 'racines': "select count(*) from a where freetext(t, N'des textes'); select count(*) from containstable(a, t, 'formsof(inflectional, textes)')",
 'plans': "set statistics xml on; select a.g, count(*) from a join b on b.a = a.id group by a.g; set statistics xml off; set statistics tree on; select count(*) from a where v = 'v3'; set statistics tree off",
 'xml': "declare @x xml = (select top 300 id, t from a for xml path('l'), root('r')); select count(*) from @x.nodes('/r/l') n(y); select @x.value('(/r/l/id)[5]', 'int')"}
ko = 0
for nom, s in CAS.items():
    for _ in range(12): q(s)
    a = rss(); t = time.time(); n = 0
    while n < 60 and (n < 24 or time.time() - t < 4): q(s); n += 1
    g = (rss() - a) / n
    if g > 40:      # un doute : la mémoire peut n'être que fragmentée, elle se stabilise alors
        a = rss()
        for _ in range(60): q(s)
        g = (rss() - a) / 60
    ko += g > 40; print(('OK    ' if g <= 40 else 'ÉCHEC ') + f'{nom} : {g:.1f} Ko par exécution', flush=True)
a = rss()
for i in range(300): z = cx(); q("select 1; create table #u(i int); insert #u values (1)", z.cursor()); z.close()
time.sleep(1); a1 = rss()
for i in range(300): z = cx(); q("select 1; create table #u(i int); insert #u values (1)", z.cursor()); z.close()
time.sleep(1); g = (rss() - a1) / 300; ko += g > 40; print(('OK    ' if g <= 40 else 'ÉCHEC ') + f'connexions : {g:.1f} Ko chacune')
print(len(CAS) + 1 - ko, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
