# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""BULK INSERT et OPENROWSET(BULK) : texte, CSV, Parquet, comparés à DuckDB et pyarrow s'ils sont installés."""
import sys, os, tempfile, random, pymssql, datetime as dt, decimal
P = int(sys.argv[1]) if len(sys.argv) > 1 else 14330
cn = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', database='master', autocommit=True, charset='UTF-8'); cu = cn.cursor()
ok = ko = 0
D = tempfile.mkdtemp(prefix='masse')
def f(nom, contenu, code='utf-8'):
    c = os.path.join(D, nom); open(c, 'wb').write(contenu if isinstance(contenu, bytes) else contenu.encode(code)); return c
def q(sql):
    cu.execute(sql)
    while cu.description is None:
        if not cu.nextset(): return []
    return cu.fetchall()
def v(nom, sql, attendu):
    global ok, ko
    try: r = [x[0] if len(x) == 1 else x for x in q(sql)]
    except Exception as e: r = 'ERREUR %s' % (e.args,)
    if r == attendu: ok += 1
    else: ko += 1; print('ÉCHEC', nom, '\n   obtenu ', str(r)[:500], '\n   attendu', str(attendu)[:500])
def err(nom, sql, num):
    global ok, ko
    try: r = 'aucune erreur ' + str(q(sql))[:80]
    except Exception as e: r = e.args[0]
    if r == num: ok += 1
    else: ko += 1; print('ÉCHEC', nom, r, 'attendu', num)
def neuf(): q("if object_id('dbo.m1') is not null drop table dbo.m1; create table dbo.m1(id int not null, nom nvarchar(20), prix decimal(9,2) default 7, le date)")
neuf()
v('tabulations', "bulk insert dbo.m1 from '%s'; select id,nom,prix,cast(le as varchar(10)) from dbo.m1 order by id" % f('a.txt', '1\tÉté\t1.50\t2026-01-02\r\n2\t\t\t\r\n3\tz\t2\t2026-12-31'),
  [(1, 'Été', decimal.Decimal('1.50'), '2026-01-02'), (2, None, decimal.Decimal('7.00'), None), (3, 'z', decimal.Decimal('2.00'), '2026-12-31')])
neuf()
v('CSV', """bulk insert dbo.m1 from '%s' with (format='CSV', firstrow=2, keepnulls); select id,nom,prix from dbo.m1 order by id""" % f('b.csv', 'id,nom,prix,le\n1,"a,b",1,2026-01-01\n2,"il dit ""oui""",,\n3,"deux\nlignes",3,\n4,"",4,\n'),
  [(1, 'a,b', decimal.Decimal(1)), (2, 'il dit "oui"', None), (3, 'deux\nlignes', decimal.Decimal(3)), (4, '', decimal.Decimal(4))])
neuf()
v('point-virgule, 1252, terminateur double', "bulk insert dbo.m1 from '%s' with (fieldterminator='||', rowterminator='#\\n', codepage='1252'); select nom from dbo.m1 order by id" % f('c.txt', '1||œuf €||1||#\n2||é||2||#\n', 'cp1252'), ['œuf €', 'é'])
neuf()
v('1252 reconnu', "bulk insert dbo.m1 from '%s' with (fieldterminator=';'); select nom from dbo.m1" % f('c2.txt', '1;é;1;\n', 'cp1252'), ['é'])
neuf()
v('UTF-16', "bulk insert dbo.m1 from '%s' with (datafiletype='widechar', fieldterminator=';'); select nom from dbo.m1 order by id" % f('d.txt', '\ufeff1;é😀;1;\r\n2;b;2;\r\n', 'utf-16-le'), ['é😀', 'b'])
neuf()
v('séparateur aussi en fin de ligne', "bulk insert dbo.m1 from '%s' with (fieldterminator='|', rowterminator='|\\n'); select id,nom,cast(le as varchar(10)) from dbo.m1 order by id" % f('d2.txt', '1|a|1|2026-01-02|\n2||2||\n'), [(1, 'a', '2026-01-02'), (2, None, None)])
neuf()
v('0x0a, plage de lignes', "bulk insert dbo.m1 from '%s' with (fieldterminator=',', rowterminator='0x0a', firstrow=2, lastrow=3); select id from dbo.m1 order by id" % f('e.txt', ''.join('%d,x,1,\n' % i for i in range(1, 9))), [2, 3])
neuf()
r = os.path.join(D, 'rejets.txt')
err('rejets signalés', "bulk insert dbo.m1 from '%s' with (fieldterminator=',', errorfile='%s')" % (f('g.txt', '1,a,1,\nx,b,1,\n3,c,abc,\n4,%s,1,\n5,e,1,2026-13-45\n6,f,1,\n7,trop\n' % ('z' * 30)), r), 4864)
v('rejets tolérés : le reste est chargé', "select id from dbo.m1 order by id", [1, 6])
if open(r).read().split('\n')[0] == 'x,b,1,' and open(r).read().count('\n') == 5: ok += 1
else: ko += 1; print('ÉCHEC fichier des rejets', open(r).read())
neuf()
err('trop de rejets', "bulk insert dbo.m1 from '%s' with (fieldterminator=',', maxerrors=1)" % (D + '/g.txt'), 4864)
v('rien n’est gardé', "select count(*) from dbo.m1", [0])
err('fichier absent', "bulk insert dbo.m1 from '%s/rien.txt'" % D, 4860)
err('table absente', "bulk insert dbo.nulle from '%s/a.txt'" % D, 4701)
err('mauvais nombre de champs', "bulk insert dbo.m1 from '%s' with (fieldterminator=',')" % f('h.txt', '1,2\n'), 4832)
err('option inconnue', "bulk insert dbo.m1 from '%s/a.txt' with (truc=1)" % D, 155)
err('format de fichier refusé', "bulk insert dbo.m1 from '%s/a.txt' with (formatfile='x.fmt')" % D, 4860)
err('guillemet ouvert', "bulk insert dbo.m1 from '%s' with (format='CSV')" % f('i.csv', '1,"abc,1,\n'), 4832)
q("if object_id('dbo.m2') is not null drop table dbo.m2; create table dbo.m2(id int identity(100,1) primary key, a varchar(9), b as a+'!', c int check(c<100)); if object_id('dbo.mj') is not null drop table dbo.mj; create table dbo.mj(n int)")
q("create trigger dbo.tm2 on dbo.m2 after insert as insert dbo.mj select count(*) from inserted")
v('sans la colonne identité', "bulk insert dbo.m2 from '%s' with (fieldterminator=','); select id,b from dbo.m2 order by id" % f('j.txt', 'x,1\ny,2\n'), [(100, 'x!'), (101, 'y!')])
v('identité ignorée', "bulk insert dbo.m2 from '%s' with (fieldterminator=','); select id from dbo.m2 where a='k' order by id" % f('k.txt', '5,k,1\n6,k,2\n'), [102, 103])
v('KEEPIDENTITY et déclencheur', "bulk insert dbo.m2 from '%s' with (fieldterminator=',', keepidentity, fire_triggers); select id from dbo.m2 where a='l' order by id" % f('l.txt', '5,l,1\n6,l,2\n'), [5, 6])
v('déclencheur appelé une fois', "select n from dbo.mj", [2])
v('sans CHECK_CONSTRAINTS, comme SQL Server', "bulk insert dbo.m2 from '%s' with (fieldterminator=','); select count(*) from dbo.m2 where c=500; delete dbo.m2 where a='w'" % f('w.txt', 'w,1\nw,500\n'), [1])
err('contrainte', "bulk insert dbo.m2 from '%s' with (fieldterminator=',', check_constraints)" % f('n.txt', 'q,1\nq,500\n'), 547)
v('annulé en entier', "select count(*) from dbo.m2 where a='q'", [0])
v('dans une transaction', "begin tran; bulk insert dbo.m2 from '%s' with (fieldterminator=','); rollback; select count(*) from dbo.m2" % (D + '/j.txt'), [6])
# gros fichier, à cheval sur les blocs de lecture
random.seed(4); N = 120000; som = 0
with open(D + '/gros.csv', 'w', encoding='utf-8') as g:
    for i in range(N):
        t = ''.join(random.choice(['é', 'a', ',', '"', '\n', 'z', '€']) for _ in range(random.randrange(0, 18))); som += len(t)
        g.write('%d,"%s",%d.25,2026-02-%02d\r\n' % (i, t.replace('"', '""'), i % 1000, i % 28 + 1))
neuf()
v('gros CSV', "bulk insert dbo.m1 from '%s/gros.csv' with (format='CSV', batchsize=30000); select count(*), sum(cast(id as bigint)), sum(cast(len(nom+'.')-1 as bigint)), sum(prix) from dbo.m1" % D, [(N, N * (N - 1) // 2, som, sum(decimal.Decimal(i % 1000) + decimal.Decimal('.25') for i in range(N)))])
# OPENROWSET
v('OPENROWSET en-tête', "select nom, prix from openrowset(bulk '%s/b.csv', format='CSV', header_row=true) as x where id>'2' order by id" % D, [('deux\nlignes', '3'), ('', '4')])
v('OPENROWSET C1', "select C1, C2 from openrowset(bulk '%s/j.txt', format='CSV') x" % D, [('x', '1'), ('y', '2')])
v('OPENROWSET WITH', "select sum(n), max(a) from openrowset(bulk '%s/j.txt', format='CSV') with (n int 2, a varchar(5) 1) x" % D, [(3, 'y')])
v('OPENROWSET alias', "select u from openrowset(bulk '%s/j.txt', format='CSV') x(u,w) order by w desc" % D, ['y', 'x'])
v('SINGLE_CLOB', "select len(BulkColumn), BulkColumn from openrowset(bulk '%s', single_clob) x" % f('o.txt', 'été'), [(3, 'été')])
v('SINGLE_NCLOB', "select BulkColumn from openrowset(bulk '%s', single_nclob) x" % f('p.txt', '\ufeffété', 'utf-16-le'), ['été'])
v('SINGLE_BLOB', "select BulkColumn from openrowset(bulk '%s', single_blob) x" % f('q.bin', b'\x00\xff\x01'), [b'\x00\xff\x01'])
v('JSON d’un fichier', "select j.v from openrowset(bulk '%s', single_clob) x cross apply openjson(BulkColumn) with (v int '$.v') j" % f('r.json', '[{"v":1},{"v":5}]'), [1, 5])
v('plusieurs fichiers', "select count(*) from openrowset(bulk '%s/[mn]*', format='CSV') x" % D if False else "select count(*) from openrowset(bulk '%s/l*.txt', format='CSV') x" % D, [2])
v('INSERT SELECT', "insert dbo.m2(a,c) select a,n from openrowset(bulk '%s/j.txt', format='CSV') with (a varchar(5), n int) x; select count(*) from dbo.m2" % D, [8])
err('OPENROWSET serveur lié', "select * from openrowset('SQLNCLI','x','select 1')", 50000)
err('conversion', "select * from openrowset(bulk '%s/j.txt', format='CSV') with (a int, b int) x" % D, 4864)
# Parquet
try:
    import duckdb
    db = duckdb.connect(); db.execute("SET TimeZone='UTC'")
    db.execute("create table t as select i::integer id, case when i%7=0 then null else 'n'||(i%50) end nom, (i/4.0)::decimal(12,2) prix, date '2020-01-01'+(i%3000)::integer le, (i*1.5)::double x, i%2=0 b, timestamp '2024-01-01'+interval (i) second ts, i::bigint*1000000000 g, (i%100)::tinyint pt, gen_random_uuid() u, ('\\x01'||i)::varchar::blob oct, time '10:00:00' h from range(70000) r(i)")
    for nom, o in [('snappy', ''), ('gzip', ', compression gzip'), ('brut', ', compression uncompressed'), ('petits', ', row_group_size 5000')]:
        p = D + '/' + nom + '.parquet'; db.execute("copy t to '%s' (format parquet%s)" % (p, o))
        a = db.execute("select count(*), sum(id)::bigint, count(nom), max(nom), sum(prix)::decimal(18,2), min(le), max(le), sum(x), sum(b::int)::bigint, max(ts), sum(g)::bigint, sum(pt)::bigint from t").fetchone()
        v('Parquet DuckDB ' + nom, "select count(*), sum(cast(id as bigint)), count(nom), max(nom), cast(sum(prix) as decimal(18,2)), min(le), max(le), sum(x), sum(cast(b as bigint)), max(ts), sum(g), sum(cast(pt as bigint)) from openrowset(bulk '%s', format='PARQUET') x" % p, [a])
    v('uniqueidentifier', "select upper(cast(u as varchar(36))) from openrowset(bulk '%s/snappy.parquet', format='PARQUET') x where id=5" % D, [str(db.execute("select u from t where id=5").fetchone()[0]).upper()])
    neuf()
    v('BULK INSERT Parquet par nom', "bulk insert dbo.m1 from '%s/petits.parquet' with (format='PARQUET'); select count(*), sum(prix), max(nom) from dbo.m1" % D, [tuple(db.execute("select count(*), sum(prix), max(nom) from t").fetchone())])
    db.execute("copy t to '%s/z.parquet' (format parquet, compression zstd)" % D)
    v('Zstandard', "select count(*), sum(prix), max(nom) from openrowset(bulk '%s/z.parquet', format='PARQUET') x" % D, [tuple(db.execute("select count(*), sum(prix), max(nom) from t").fetchone())])
    for cod in ('lz4_raw', 'zstd, compression_level 19', 'zstd, parquet_version v2'):
        db.execute("copy t to '%s/z.parquet' (format parquet, compression %s)" % (D, cod))
        v('DuckDB ' + cod, "select count(*), sum(prix), max(nom), max(ts), sum(x) from openrowset(bulk '%s/z.parquet', format='PARQUET') x" % D, [tuple(db.execute("select count(*), sum(prix), max(nom), max(ts), sum(x) from t").fetchone())])
    err('pas un Parquet', "select * from openrowset(bulk '%s/a.txt', format='PARQUET') x" % D, 4870)
    v('WITH Parquet', "select top 1 z, y from openrowset(bulk '%s/snappy.parquet', format='PARQUET') with (z varchar(20) 'le', y int 'pt') x where y=3 order by z" % D, [('2020-01-04', 3)])
    v('SELECT INTO', "select * into #p from openrowset(bulk '%s/snappy.parquet', format='PARQUET') x; select count(*) from tempdb.sys.columns where object_id=object_id('tempdb..#p')" % D, [12])
except ImportError: print('duckdb absent')
try:
    import pyarrow as pa, pyarrow.parquet as pq
    d = [dt.datetime(1, 1, 1), dt.datetime(2024, 5, 6, 7, 8, 9, 123456), None, dt.datetime(2200, 12, 31, 23, 59, 59)]
    pq.write_table(pa.table({'d': pa.array(d[1:], pa.timestamp('us')), 's': ['a', None, 'c']}), D + '/i96.parquet', use_deprecated_int96_timestamps=True)
    v('INT96', "select d from openrowset(bulk '%s/i96.parquet', format='PARQUET') x" % D, d[1:])
    pq.write_table(pa.table({'d': pa.array(d, pa.timestamp('us')), 'n': pa.array([1, 2, 3, 4], pa.uint8()), 'm': pa.array([decimal.Decimal('-1.5'), None, decimal.Decimal('99999999999999999999.5'), decimal.Decimal(0)], pa.decimal128(38, 1))}), D + '/v2.parquet', data_page_version='2.0', compression='gzip')
    v('pages v2 gzip', "select d, n, m from openrowset(bulk '%s/v2.parquet', format='PARQUET') x" % D, list(zip(d, [1, 2, 3, 4], [decimal.Decimal('-1.5'), None, decimal.Decimal('99999999999999999999.5'), decimal.Decimal(0)])))
except ImportError: print('pyarrow absent')
# instructions sans effet
err('politique refusée', "create security policy dbo.p add filter predicate dbo.f(a) on dbo.m2", 40517)
err('certificat refusé', "create certificate c with subject='x'", 40517)
err('clé maître refusée', "create master key encryption by password='x'", 40517)
v('statistiques tolérées', "update statistics dbo.m2; select 1", [1])
q("drop table dbo.m1, dbo.m2, dbo.mj")
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
