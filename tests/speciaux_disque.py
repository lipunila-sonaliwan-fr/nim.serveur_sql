# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Index de vecteurs, de formes et de JSON gardés sur disque : écritures au hasard, annulations, arrêts propres ou brutaux, points de contrôle,
recompactage, cache étroit. Deux tables jumelles, l'une indexée, l'autre non, doivent toujours répondre la même chose ; DBCC CHECKDB compare
chaque index à ses lignes. Puis les intervalles sur du JSON et les formes les plus proches. Lance son propre serveur, port 14425.
python3 tests/speciaux_disque.py [bin/serveur] [graine] [tours]"""
import atexit, json, os, random, signal, subprocess, sys, tempfile, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; G = int(sys.argv[2]) if len(sys.argv) > 2 else 1; N = int(sys.argv[3]) if len(sys.argv) > 3 else 14
R = random.Random(G); P = 14425; D = tempfile.mkdtemp(prefix='spe'); ok = ko = 0; w = None; atexit.register(lambda: w.kill())
def lance():
    global w, c
    w = subprocess.Popen([X, '--dossier=' + D + '/d', '--mot_de_passe=Test-1234', f'--port={P}', '--memoire_max_mo=8', '--point_de_controle_mo=2', '--dossier_sauvegardes=' + D], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(300):
        try: c = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True).cursor(); return
        except Exception: time.sleep(.1)
    raise SystemExit('ÉCHEC : le serveur ne répond pas')
def vu(t, b, d=''):
    global ok, ko
    if b: ok += 1
    else: ko += 1; print('ÉCHEC', t, str(d)[:400], flush=True)
def q(s): c.execute(s); return c.fetchall() if c.description else None
def tout(s):
    c.execute(s); r = []
    while True:
        if c.description: r.append(([d[0] for d in c.description], c.fetchall()))
        if not c.nextset(): return r
def arbre(s):
    l = tout('set statistics tree on; ' + s); q('set statistics tree off')
    return ' '.join(str(x[k.index('Acces')]) + str(x[k.index('Arbre')]) for k, r in l if 'Operateur' in k for x in r)
lance(); q('create database S'); q('alter database S set read_committed_snapshot on')
DM = 8
def doc(i): return json.dumps({'n': R.choice([i, R.randrange(500), round(R.uniform(-50, 50), 3), str(R.randrange(100)), 'x%d' % R.randrange(20), None, True]), 't': 't%d' % R.randrange(300), 'l': [R.randrange(40) for _ in range(R.randrange(4))], 'o': {'p': round(R.gauss(0, 1e6), 2)}})
def forme():
    x, y = R.uniform(-60, 60), R.uniform(-60, 60); f = lambda a, b: f'{a:.4f} {b:.4f}'; e = R.uniform(.01, 1)
    return R.choice([f'POINT({f(x, y)})'] * 3 + [f'LINESTRING({f(x, y)}, {f(x + e, y + e)})', f'POLYGON(({f(x, y)}, {f(x + e, y)}, {f(x + e, y + e)}, {f(x, y)}))'])
def vec(): z = R.randrange(12); return '[' + ','.join(f'{(z * 7 + k * z) % 11 - 5 + R.gauss(0, .3):.3f}' for k in range(DM)) + ']'
def val(i): return ','.join(('null' if R.random() < .03 else x) for x in ("'" + doc(i) + "'", f"geometry::STGeomFromText('{forme()}',0)", f"geography::STGeomFromText('{forme()}',4326)", f"'{vec()}'"))
for t in 'AI', 'AN': q(f'create table S.dbo.{t}(id int primary key, d json, g geometry, h geography, v vector({DM}), n int)')
M = 4000
def inserer(l):
    for k in range(0, len(l), 200):
        r = ','.join(f'({i},{val(i)},{R.randrange(5)})' for i in l[k:k + 200])
        for t in 'AI', 'AN': q(f'insert S.dbo.{t} values {r}')
q('use S'); inserer(range(M))
IX = ['create json index jx on AI(d)', 'create spatial index gx on AI(g) with (bounding_box=(-60,-60,60,60))', 'create spatial index hx on AI(h)', "create vector index vx on AI(v) with (metric='euclidean')"]
for s in IX: q(s)
q('checkpoint')
def dates(): return {i[0] for i in q('select id from AI')}
def ecrire():
    r = R.random(); i = R.randrange(M); n = R.choice([1, 5, 30, 200])
    if r < .3:
        for t in 'AI', 'AN': q(f'delete {t} where id between {i} and {i + n}')
    elif r < .5: l = dates(); inserer([k for k in range(i, i + n * 2) if k not in l])
    else:
        k = R.choice(['d', 'g', 'h', 'v']); x = val(i)
        a = {'d': "'" + doc(i) + "'", 'g': f"geometry::STGeomFromText('{forme()}',0)", 'h': f"geography::STGeomFromText('{forme()}',4326)", 'v': f"'{vec()}'"}[k]
        for t in 'AI', 'AN': q(f'update {t} set {k}={a} where id between {i} and {i + n // 3}')
def nb(): return R.choice([str(R.randrange(-60, 500)), f'{R.uniform(-60, 60):.2f}', f'cast({R.uniform(-60, 60):.4f} as float)'])
def condition():
    r = R.random()
    if r < .1: return f"json_value(d,'$.t')='t{R.randrange(300)}'"
    if r < .5:
        x = R.choice(["try_cast(json_value(d,'$.n') as float)", "try_cast(json_value(d,'$.n') as decimal(9,2))", "json_value(d,'$.o.p')", "cast(json_value(d,'$.o.p') as decimal(12,1))", "json_value(d,'$.l[0]')", "cast(json_value(d,'$.o.p') as float)"])
        b = [R.choice([nb(), str(R.randrange(-10**6, 10**6))]) if '.p' in x else nb() for _ in range(2)]
        if '.l[' in x: b = [str(R.randrange(40)), str(R.randrange(40))]
        if '.p' in x and x[0] == 'j': b = [f'{R.gauss(0, 1e6):.2f}', f'{R.gauss(0, 1e6):.2f}']
        return R.choice([f'{x} {R.choice(["<", "<=", ">", ">=", "="])} {b[0]}', f'{x} between {b[0]} and {b[1]}', f'{b[0]} < {x} and {x} <= {b[1]}', f'{x} in ({b[0]},{b[1]})'])
    if r < .6: return f"json_contains(d,{R.randrange(40)},'$.l')=1"
    k, z = R.choice([('g', "geometry::STGeomFromText('%s',0)" % forme()), ('h', "geography::STGeomFromText('%s',4326)" % forme())])
    return R.choice([f'{k}.STIntersects({z})=1', f'{k}.STDistance({z})<{R.uniform(0, 5) if k == "g" else R.uniform(0, 600000):.3f}'])
def comparer(n):
    for _ in range(n):
        s = condition(); a = []
        for t in 'AI', 'AN':
            try: a.append(q(f'select id from {t} where {s} order by id'))
            except pymssql.Error as e: a.append(e.args[0])
        if isinstance(a[1], int): continue
        vu(s, a[0] == a[1], a)
    for _ in range(max(1, n // 4)):
        k, z = R.choice([('g', "geometry::STGeomFromText('%s',0)" % forme()), ('h', "geography::STGeomFromText('%s',4326)" % forme())]); m = R.choice([1, 3, 10, 40])
        s = f'select top ({m}) id, {k}.STDistance({z}) e from %s ' + R.choice(['', f'where {k} is not null', f'where {k}.STDistance({z}) is not null']) + f' order by ' + R.choice([f'{k}.STDistance({z})', 'e'])
        a, b = q(s % 'AI'), q(s % 'AN'); vu(s, [x[1] for x in a] == [x[1] for x in b], (a, b))
    z = vec(); s = f"declare @q vector({DM})='{z}'; select top (10) %s id from AI where v is not null order by vector_distance('euclidean',v,@q)"
    a, b = q(s % 'with approximate'), q(s % ''); vu('vecteurs', len({x[0] for x in a} & {x[0] for x in b}) >= min(8, len(b)) and len(a) == len(b), (a, b))
def controle(t):

    k = subprocess.run(['bin/console', '-S', f'127.0.0.1,{P}', '-d', 'S', '-Q', 'dbcc checkdb'], env={**os.environ, 'SQLNIM_MDP': 'Test-1234'}, capture_output=True, text=True).stdout
    vu('checkdb ' + t, ' 0 consistency errors' in k, k[-600:])
def etat(): return {x[1]: x[2] for x in tout("sp_atlas_stockage 'AI'")[1][1] if x[1] in ('jx', 'gx', 'hx', 'vx')}
comparer(30); controle('au départ')
for t in range(N):
    for _ in range(R.randrange(1, 12)): ecrire()
    if R.random() < .5:
        q('begin tran'); [ecrire() for _ in range(3)]; comparer(4); q(R.choice(['rollback', 'commit']))
    if R.random() < .4: q('checkpoint')
    if R.random() < .15: tout('dbcc shrinkdatabase(S)')
    if R.random() < .1:
        for x in 'AI', 'AN': q(f'delete {x} where id % 3 > 0')
        q('checkpoint'); inserer([k for k in range(M) if k % 3 == 1])
    if R.random() < .6: comparer(8)
    r = R.random()
    if r < .6:
        if r < .3: w.terminate()
        else: w.kill()
        w.wait(); lance(); q('use S')
        e = etat(); vu('rien à refaire au redémarrage', len(e) == 4 and not any('construire' in x for x in e.values()), e)
    comparer(12); controle(f'tour {t}')
s = arbre("select id from AI where json_value(d,'$.o.p') between 1000.0 and 1500.0"); vu('plan : intervalle', 'JSON Index Seek [jx]' in s, s)
s = arbre('select top 5 id from AI order by g.STDistance(geometry::Point(1,1,0))'); vu('plan : plus proches', 'Spatial Index Seek [gx]' in s, s)
s = arbre('select top 5 id, count(*) over() from AI order by g.STDistance(geometry::Point(1,1,0))'); vu('plan : fenêtre, pas d’index', 'Spatial Index Seek' not in s, s)
s = q('with AI as (select id, g from AN where id < 50) select top 3 id from AI order by g.STDistance(geometry::Point(1,1,0))'); vu('CTE du même nom', all(x[0] < 50 for x in s) and len(s) == 3, s)
# tables temporaires, sauvegarde, restauration
q('select * into #t from AN; alter table #t add constraint pkt primary key(id)'); q('create json index a on #t(d)'); q('create spatial index b on #t(g) with (bounding_box=(-60,-60,60,60))'); q("create vector index c on #t(v) with (metric='euclidean')")
q('create table gros(i int, s char(400)); insert gros select value, value from generate_series(1, 40000)'); q('checkpoint'); q('select max(s) from gros')
for _ in range(20):
    s = condition()
    try: b = q(f'select id from AN where {s} order by id')
    except pymssql.Error: continue
    a = q(f'select id from #t where {s} order by id'); vu('#t ' + s, a == b, (a, b))
controle('après #t'); q('drop table #t')
tout("backup database S to disk='s1' with init"); tout("use master; restore database S from disk='s1' with replace"); q('use S'); comparer(10); controle('après restauration')
q('truncate table AI'); q('truncate table AN'); comparer(5); inserer(range(500)); comparer(10); q('drop index jx on AI'); q('drop index vx on AI'); q('checkpoint'); controle('à la fin')
w.terminate(); w.wait(); lance(); q('use S'); vu('retirés', set(etat()) == {'gx', 'hx'}, etat())
w.kill(); print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
