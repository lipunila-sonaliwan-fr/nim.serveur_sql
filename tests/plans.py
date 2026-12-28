# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Plans au format de SQL Server : SHOWPLAN_XML, _TEXT, _ALL, STATISTICS XML et PROFILE, sys.dm_exec_query_plan. Rien ne doit s'exécuter
sous SHOWPLAN, et chaque élément doit avoir la forme que donne SQL Server. python3 tests/plans.py [bin/serveur] [dossier où garder les plans]"""
import atexit, os, re, subprocess, sys, tempfile, time, xml.etree.ElementTree as ET, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; OU = sys.argv[2] if len(sys.argv) > 2 else ''; P = 14421; w = subprocess.Popen([X, '--dossier=' + tempfile.mkdtemp(), '--mot_de_passe=Test-1234', f'--port={P}'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); atexit.register(w.kill)
for _ in range(200):
    try: c = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True).cursor(); break
    except Exception: time.sleep(.1)
ok = ko = 0; N = '{http://schemas.microsoft.com/sqlserver/2004/07/showplan}'
def vu(t, b, d=''):
    global ok, ko
    if b: ok += 1
    else: ko += 1; print('ÉCHEC', t, str(d)[:600])
def lot(s):
    """tous les résultats : (colonnes, lignes)"""
    c.execute(s); r = []
    while True:
        if c.description: r.append(([d[0] for d in c.description], c.fetchall()))
        if not c.nextset(): return r
q = lambda s: (lambda r: r[0][1] if r else None)(lot(s))
lot('''create table C(id int primary key, nom varchar(30), v int); create table O(id int primary key, c int, m decimal(10,2), d date); create index ixc on O(c) include(m);
create table G(id bigint primary key, k int, x int); create table H(a int, b int); create table CS(a int, b int); create clustered columnstore index cc on CS''')
lot("insert C select value,concat('n',value),value%7 from generate_series(1,2000); insert O select value,value%2000+1,value%100,dateadd(day,value%300,'2024-01-01') from generate_series(1,20000); insert G select value,value%50,value from generate_series(1,60000); insert H select value,value%3 from generate_series(1,100); insert CS select value,1 from generate_series(1,500)")
c.execute('create view VC as select c.id,c.nom,sum(o.m) t from C join O on o.c=c.id group by c.id,c.nom')
lot('create procedure P1 @a int as begin select count(*) n from O where c=@a; update H set b=b+0 where a=@a end')
# nombre de RelOp attendu dans chaque élément
ENF = dict(IndexScan=0, TableScan=0, ConstantScan=0, RemoteQuery=0, TableValuedFunction=0, NestedLoops=2, ComputeScalar=1, Filter=1, Sort=1, TopSort=1, Top=1, StreamAggregate=1, WindowAggregate=1)
def controle(x, reel=False):
    r = ET.fromstring(x); e = []
    if r.tag != N + 'ShowPlanXML' or 'Version' not in r.attrib: e.append('racine')
    ids = set()
    for o in r.iter(N + 'RelOp'):
        for a in 'NodeId PhysicalOp LogicalOp EstimateRows EstimateIO EstimateCPU AvgRowSize EstimatedTotalSubtreeCost Parallel EstimateRebinds EstimateRewinds'.split():
            if a not in o.attrib: e.append('attribut ' + a)
        l = [y.tag[len(N):] for y in o]
        if l[0] != 'OutputList' or ('RunTimeInformation' in l) != reel or len(l) != 2 + reel: e.append(('forme', l))
        el = o[-1]; n = len(el.findall(N + 'RelOp')); t = l[-1]
        if t in ENF and n != ENF[t] or t == 'Hash' and n not in (1, 2) or t == 'Concat' and n < 2: e.append((t, n))
        if o.attrib['LogicalOp'].endswith('Join') and n != 2: e.append(('jointure', n))
        if t in ('IndexScan', 'TableScan') and el.find(N + 'Object') is None: e.append('objet')
        f = [float(o.attrib['EstimatedTotalSubtreeCost'])] + [float(y.attrib['EstimatedTotalSubtreeCost']) for y in el.findall(N + 'RelOp')]
        if f[0] + 1e-4 < sum(f[1:]): e.append(('coût', f))
        ids.add(o.attrib['NodeId'])
    if len(ids) != len(list(r.iter(N + 'RelOp'))): e.append('NodeId en double')
    return r, e
ops = lambda r: [o.attrib['PhysicalOp'] for o in r.iter(N + 'RelOp')]
R = [('select * from C where id=5', ['Clustered Index Seek']), ('select nom from C where v=3', ['Clustered Index Scan']), ('select c,m from O where c=17', ['Index Seek']), ('select * from H', ['Table Scan']), ('select a from CS', ['Columnstore Index Scan']),
     ('select count(*) from C', ['Compute Scalar', 'Stream Aggregate', 'Clustered Index Scan']), ('select v,count(*) n from C group by v having count(*)>3 order by n desc', ['Sort', 'Filter', 'Hash Match']), ('select top 5 * from O order by m desc', ['Sort']), ('select top 5 * from C', ['Top', 'Clustered Index Scan']),
     ('select c.nom,o.m from C c join O o on o.c=c.id', ['Hash Match', 'Clustered Index Scan']), ('select c.nom,o.m from C c join O o on o.c=c.id where c.id=9', ['Nested Loops', 'Index Seek']), ('select c.nom from C c left join O o on o.c=c.id and o.m>50', ['Hash Match']), ('select * from H a cross join H b', ['Nested Loops', 'Table Scan']),
     ('select id from C union all select id from O', ['Concatenation']), ('select v from C union select k from G', ['Hash Match']), ('select distinct v from C', ['Hash Match']), ('select id,row_number() over(partition by v order by id) r from C', ['Window Aggregate']), ('select * from VC where t>100', ['Filter', 'Hash Match']),
     ('select * from C where id in (select c from O where m>98)', None), ('select * from C c where exists(select * from O o where o.c=c.id and o.m>97)', None), ('select nom,(select max(m) from O o where o.c=c.id) x from C c where id<5', None), ('with r as (select 1 n union all select n+1 from r where n<5) select * from r', None),
     ('select 1 x', None), ('select k,sum(x) s from G group by k order by s', ['Sort', 'Hash Match']), ('select * from generate_series(1,5)', ['Table-valued function']), ('select c.id,z.m from C c cross apply (select top 2 m from O where O.c=c.id order by m) z where c.id<4', ['Nested Loops']), ("select nom from C where nom like 'n1%' and v<>2", ['Clustered Index Scan'])]
E = [("insert H values(1,2)", 'Table Insert'), ('insert H select id,v from C where id<10', 'Table Insert'), ("update C set v=v+0 where id<50", 'Clustered Index Update'), ('delete O where id>19990', 'Clustered Index Delete'), ("merge H t using (select 1 a) s on t.a=s.a when matched then update set b=9;", 'Table Update'), ('select id into Z from C', None)]
avant = q("select (select sum(b) from H),(select count(*) from O),(select sum(v) from C)")
lot('set showplan_xml on'); k = 0
for s, att in R + [(a, [b] if b else None) for a, b in E]:
    r = lot(s); vu('un résultat ' + s, len(r) == 1 and r[0][0] == ['Microsoft SQL Server 2005 XML Showplan'], [x[0] for x in r])
    x, e = controle(r[0][1][0][0]); vu('forme ' + s, not e, e); vu('texte ' + s, x.find('.//' + N + 'StmtSimple').attrib['StatementText'].startswith(s[:30].rstrip(';')))
    if att: vu('opérateurs ' + s, all(a in ops(x) for a in att), ops(x))
    k += 1
    if OU: open(f'{OU}/estime{k:02}.sqlplan', 'w').write(r[0][1][0][0])
r = lot("declare @a int=5; if @a>3 begin select * from C where id=@a; delete H end else select 1; exec P1 3")
vu('lot entier', [x.attrib['StatementType'] for x in ET.fromstring(r[0][1][0][0]).iter(N + 'StmtSimple')][:3] == ['COND', 'SELECT', 'DELETE'], r)
try: lot('select * from inconnue'); vu('nom inconnu', False)
except pymssql.Error as e: vu('nom inconnu', e.args[0] == 208, e.args)
lot('set showplan_xml off'); vu('rien exécuté', q("select (select sum(b) from H),(select count(*) from O),(select sum(v) from C)") == avant and q("select object_id('Z')") == [(None,)])
est = lambda s: (lot('set showplan_xml on'), float(ET.fromstring(lot(s)[0][1][0][0]).find('.//' + N + 'StmtSimple').attrib['StatementEstRows']), lot('set showplan_xml off'))[1]
for s, n in ('select * from C where v=3', 285), ('select * from O where m<50', 10000), ('select * from C where id=5', 1), ('select c.nom,o.m from C c join O o on o.c=c.id', 20000), ('select * from C where v in (1,2)', 571): vu('estimation ' + s, n * .6 <= est(s) <= n * 1.6, est(s))
lot('set showplan_text on'); r = lot('select c.nom,o.m from C c join O o on o.c=c.id where c.id=9'); lot('set showplan_text off'); vu('texte', len(r) == 2 and r[0][0] == ['StmtText'] and r[1][1][0][0].strip().startswith('|--') and any('Index Seek(OBJECT:([master].[dbo].[O].[ixc]' in x[0] for x in r[1][1]), r)
lot('set showplan_all on'); r = lot('select v,count(*) from C group by v'); lot('set showplan_all off'); vu('all', len(r) == 1 and r[0][0][:7] == ['StmtText', 'StmtId', 'NodeId', 'Parent', 'PhysicalOp', 'LogicalOp', 'Argument'] and r[0][1][0][r[0][0].index('Type')] == 'SELECT' and all(x[r[0][0].index('Type')] == 'PLAN_ROW' for x in r[0][1][1:]), r)
lot('set statistics xml on'); k = 0
for s, att in R:
    r = lot(s); vu('résultat puis plan ' + s, len(r) == 2 and r[1][0] == ['Microsoft SQL Server 2005 XML Showplan'], [x[0] for x in r])
    if len(r) != 2: continue
    x, e = controle(r[1][1][0][0], True); vu('forme réelle ' + s, not e, e); k += 1
    if att: vu('opérateurs réels ' + s, all(a in ops(x) for a in att), ops(x))
    h = x.find('.//' + N + 'RelOp'); n = int(h.find(f'{N}RunTimeInformation/{N}RunTimeCountersPerThread').attrib['ActualRows']); vu('lignes ' + s, n == len(r[0][1]), (n, len(r[0][1])))
    if OU: open(f'{OU}/reel{k:02}.sqlplan', 'w').write(r[1][1][0][0])
for s, op in E[:5]:
    r = lot(s); vu('écriture ' + s, len(r) == 1, len(r))
    if r: x, e = controle(r[0][1][0][0], True); vu('forme écriture ' + s, not e and ops(x)[0] == op, (e, ops(x)))
vu('procédure', len([x for x in lot('exec P1 3') if x[0] == ['Microsoft SQL Server 2005 XML Showplan']]) == 2)
vu('boucle', len(lot('declare @i int=0; while @i<3 begin select @i+count(*) from H; set @i+=1 end')) == 6)
lot('create table #t(a int, b varchar(9)); insert #t values(1,2)'); r = lot('select t.a from #t t join H on H.a=t.a'); vu('table temporaire', len(r) == 2 and '[#t]' in r[1][1][0][0] and not controle(r[1][1][0][0], True)[1], r)
lot('set statistics xml off'); lot('set statistics profile on'); r = lot('select c.nom,o.m from C c join O o on o.c=c.id where c.v=2'); lot('set statistics profile off')
vu('profile', len(r) == 2 and r[1][0][:3] == ['Rows', 'Executes', 'StmtText'] and r[1][1][1][0] == len(r[0][1]), r[1])
lot('select nom from C where v=6 and id>3'); r = q("select top 1 p.query_plan from sys.dm_exec_query_stats s cross apply sys.dm_exec_sql_text(s.sql_handle) t cross apply sys.dm_exec_query_plan(s.plan_handle) p where t.text like 'select nom from C where v=6%'")
vu('dm_exec_query_plan', len(r) == 1 and not controle(r[0][0])[1], r)
lot('set statistics time on'); vu('cpu_time', q('select cpu_time,total_elapsed_time from sys.dm_exec_sessions where session_id=@@spid')[0][1] > 0); r = q("select sum(total_worker_time),sum(total_elapsed_time) from sys.dm_exec_query_stats"); vu('temps de processeur', 0 < r[0][0] < r[0][1] * 20, r)
w.kill(); print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
