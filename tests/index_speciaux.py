# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Index de JSON, de formes et de vecteurs : deux tables jumelles, l'une indexée, l'autre non, doivent répondre la même chose,
y compris après des modifications, une annulation et un redémarrage. L'index de vecteurs est approché : on mesure sa justesse.
python3 tests/index_speciaux.py [bin/serveur] [graine]"""
import atexit, json, os, random, struct, subprocess, sys, tempfile, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; R = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1); P = 14418; D = tempfile.mkdtemp()
def lance():
    w = subprocess.Popen([X, '--dossier=' + D, '--mot_de_passe=Test-1234', f'--port={P}'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(200):
        try: return w, pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True).cursor()
        except Exception: time.sleep(.1)
w, c = lance(); atexit.register(lambda: w.kill()); ok = ko = 0; T0 = time.time()
def vu(t, b, d=''):
    global ok, ko
    if b: ok += 1
    else: ko += 1; print('ÉCHEC', t, d)
def q(s, *a): c.execute(s, *a); return c.fetchall() if c.description else None
def plan(s):
    c.execute('set statistics tree on; ' + s); t = ''
    while True:
        try: k = [d[0] for d in c.description]; r = c.fetchall()
        except Exception: k, r = [], []
        if 'Operateur' in k: t += ' '.join(str(x[k.index('Arbre')]) + str(x[k.index('Acces')]) for x in r)
        if not c.nextset(): break
    c.execute('set statistics tree off'); return t
# ---- JSON
def doc():
    o = {'ville': R.choice(['Paris', 'paris', 'Lyon', 'Évreux', 'Evreux', 'Nice ']), 'age': R.choice([R.randrange(60), str(R.randrange(60)), None]), 'actif': R.random() < .5}
    if R.random() < .7: o['tags'] = R.sample(['a', 'b', 'c', 'd', 5, 7], R.randrange(4))
    if R.random() < .6: o['adresse'] = {'rue': {'no': R.randrange(30)}, 'cp': str(R.randrange(20))}
    if R.random() < .4: o['lignes'] = [{'ref': R.choice('xyz'), 'qte': R.randrange(5)} for _ in range(R.randrange(3))]
    return json.dumps(o, ensure_ascii=False)
for t in 'JI', 'JN': q(f'create table {t}(id int primary key, d json, n int)')
def remplir(a, b):
    l = [(i, 'null' if R.random() < .05 else "N'" + doc().replace("'", "''") + "'", R.randrange(9)) for i in range(a, b)]
    for t in 'JI', 'JN':
        for k in range(0, len(l), 400): q(f'insert {t} values ' + ','.join(f'({i},{d},{n})' for i, d, n in l[k:k + 400]))
remplir(0, 3000); q('create json index jx on JI(d)')
def condJ():
    return R.choice([lambda: f"json_value(d,'$.ville')='{R.choice(['paris', 'PARIS', 'nice', 'Évreux', 'lille'])}'", lambda: f"json_value(d,'$.age')={R.randrange(60)}", lambda: f"json_value(d,'$.age')='{R.randrange(60)}'", lambda: f"json_value(d,'$.age')={R.randrange(60)}.5",
        lambda: f"json_value(d,'$.adresse.rue.no') in ({R.randrange(30)},{R.randrange(30)})", lambda: f"'{R.randrange(20)}'=json_value(d,'$.adresse.cp')", lambda: "json_path_exists(d,'$.%s')=1" % R.choice(['lignes[1]', 'tags', 'adresse.cp', 'rien', 'age']), lambda: f"json_contains(d,'{R.choice('abc')}','$.tags')=1",
        lambda: f"json_contains(d,{R.choice([5, 7])},'$.tags')=1", lambda: f"json_contains(d,'{R.choice('xyz')}','$.lignes[*].ref')=1", lambda: f"json_value(d,'$.lignes[0].qte')={R.randrange(5)}", lambda: "json_value(d,'$.actif')='true'", lambda: f"json_value(d,'$.adresse.rue.no')>{R.randrange(30)}"])()
def modifier(tt, gen, col):
    for _ in range(3):
        r = R.random(); i = R.randrange(3000)
        s = (f'delete %s where id between {i} and {i + 9}' if r < .3 else f"update %s set {col}={gen()} where id between {i} and {i + 15}")
        for t in tt: q(s % t)
def compare(tt, cond, n, tr=lambda r: r):
    for _ in range(n):
        s = ' and '.join([cond()] + ([cond()] if R.random() < .3 else []) + (['n<6'] if R.random() < .3 else []))
        try: b = sorted(tr(q(f'select id from {tt[1]} where {s}')))
        except pymssql.Error: continue            # une conversion impossible : l'index peut l'éviter
        a = [sorted(tr(q(f'select id from {tt[0]} where {s}'))), b]
        vu(s, a[0] == a[1], str([a[0], a[1]])[:200])
compare(('JI', 'JN'), condJ, 150)
vu('plan JSON', 'JSON Index Seek [jx]' in plan("select id from JI where json_value(d,'$.ville')='lyon'"))
gj = lambda: "N'" + doc().replace("'", "''") + "'"
for _ in range(8): modifier(('JI', 'JN'), gj, 'd'); compare(('JI', 'JN'), condJ, 12)
q('begin tran'); modifier(('JI', 'JN'), gj, 'd'); compare(('JI', 'JN'), condJ, 10); q('rollback'); compare(('JI', 'JN'), condJ, 20)
q("create table JP(id int primary key, d json, n int); insert JP select id,d,n from JN; create json index jp on JP(d) for ('$.adresse')")
vu('chemin indexé', 'JSON Index Seek' in plan("select id from JP where json_value(d,'$.adresse.cp')='3'")); vu('chemin non indexé', 'JSON Index' not in plan("select id from JP where json_value(d,'$.ville')='lyon'"))
compare(('JP', 'JN'), lambda: condJ(), 40)

# ---- formes
def forme(geog, g=5):
    x, y = R.uniform(-g, g), R.uniform(-g, g); x, y = (x + R.choice([2, 179, -100]), y + R.choice([48, 0, -60])) if geog else (x, y); f = lambda a, b: f'{((a + 180) % 360 - 180) if geog else a:.4f} {b:.4f}'
    r = R.random(); e = R.uniform(.01, .8)
    if r < .5: t = f'POINT({f(x, y)})'
    elif r < .75: t = f'LINESTRING({f(x, y)}, {f(x + e, y + R.uniform(-e, e))}, {f(x + 2 * e, y)})'
    else: t = f'POLYGON(({f(x, y)}, {f(x + e, y)}, {f(x + e, y + e)}, {f(x, y + e)}, {f(x, y)}))'
    return t
for ty, geog in ('geometry', False), ('geography', True):
    a, b = ty[:4] + 'I', ty[:4] + 'N'; mk = lambda: f"{ty}::STGeomFromText('{forme(geog)}',{4326 if geog else 0})"
    for t in a, b: q(f'create table {t}(id int primary key, g {ty}, n int)')
    l = [(i, 'null' if R.random() < .04 else mk(), R.randrange(9)) for i in range(3000)]
    for t in a, b:
        for k in range(0, 3000, 300): q(f'insert {t} values ' + ','.join(f'({i},{g},{n})' for i, g, n in l[k:k + 300]))
    q(f'create spatial index gx on {a}(g)')
    ms = ['STIntersects', 'STContains', 'STWithin', 'STOverlaps', 'STEquals', 'STDisjoint'] + ([] if geog else ['STTouches', 'STCrosses'])
    def condG():
        r = R.random()
        if r < .35: return f"g.STDistance({mk()}) {R.choice(['<', '<='])} {R.choice([0, 30000, 200000]) if geog else round(R.uniform(0, 1), 2)}"
        if r < .45: return f"{R.choice([90000, 250000]) if geog else .5} > g.STDistance({mk()})"
        if r < .6: return f"{mk()}.{R.choice(ms)}(g)=1"
        return f"g.{R.choice(ms)}({mk()})=1"
    compare((a, b), condG, 120)
    vu('plan ' + ty, 'Spatial Index Seek [gx]' in plan(f'select id from {a} where g.STIntersects({mk()})=1'))
    for _ in range(6): modifier((a, b), mk, 'g'); compare((a, b), condG, 10)
    q('begin tran'); modifier((a, b), mk, 'g'); compare((a, b), condG, 6); q('rollback'); compare((a, b), condG, 12)

# ---- vecteurs
Dm = 24; C = [[R.gauss(0, 1) for _ in range(Dm)] for _ in range(40)]
def vec(): z = R.choice(C); return '[' + ','.join(f'{x + R.gauss(0, .35):.4f}' for x in z) + ']'
q(f'create table V(id int primary key, v vector({Dm}), n int)')
for k in range(0, 6000, 300): q('insert V values ' + ','.join(f"({i},{'null' if R.random() < .02 else repr(vec())},{R.randrange(4)})" for i in range(k, k + 300)))
for mes in 'cosine', 'euclidean', 'dot':
    q(f"create vector index vx on V(v) with (metric='{mes}', type='DiskANN')")
    def juste(n=25, w=''):
        b = 0
        for _ in range(n):
            z = vec(); s = f"declare @q vector({Dm})='{z}'; select top (10) %s id from V {w or 'where v is not null'} order by vector_distance('{mes}',v,@q)"
            if not w: a = q(f"declare @q vector({Dm})='{z}'; select x.id from vector_search(table=V as x, column=v, similar_to=@q, metric='{mes}', top_n=10) as r order by r.distance")
            else: a = q(s % 'with approximate')
            e = q(s % ''); e = [r for r in e]; b += len({r[0] for r in a} & {r[0] for r in e}); vu('nombre', len(a) == len(e), (len(a), len(e)))
        return b / n / 10
    j = juste(); vu(f'justesse {mes}', j > .95, j)
    j = juste(10, 'where n=2 and v is not null'); vu(f'justesse filtrée {mes}', j > .9, j)
    vu('filtre très sélectif', len(q(f"declare @q vector({Dm})='{vec()}'; select top (5) with approximate id from V where id between 100 and 104 and v is not null order by vector_distance('{mes}',v,@q)")) >= 4)
    vu('plan ' + mes, 'Vector Index Seek [vx]' in plan(f"declare @q vector({Dm})='{vec()}'; select top (10) with approximate id from V order by vector_distance('{mes}',v,@q)"))
    q(f'delete V where id % 50={R.randrange(50)}'); q(f"update V set v='{vec()}' where id%60=1"); q('insert V values ' + ','.join(f"({i},'{vec()}',1)" for i in range(R.randrange(10**4, 10**6), 10**6 + 1)[:100]))
    j = juste(); vu(f'justesse après modification {mes}', j > .95, j); q('drop index vx on V')
q("create vector index vx on V(v) with (metric='cosine', type='DiskANN')")
# ---- catalogue, redémarrage, sauvegarde, erreurs
vu('catalogue', sorted(q("select type_desc,count(*) from sys.indexes where type in (4,8,9) group by type_desc")) == [('JSON', 2), ('SPATIAL', 2), ('VECTOR', 1)]); vu('sys.vector_indexes', q('select name,distance_metric from sys.vector_indexes') == [('vx', 'COSINE')])
vu('sys.json_index_paths', q("select path from sys.json_index_paths where name='jp'") == [('$.adresse',)])
w.terminate(); w.wait(); w, c = lance()
compare(('JI', 'JN'), condJ, 20); vu('plan après redémarrage', 'JSON Index Seek [jx]' in plan("select id from JI where json_value(d,'$.ville')='lyon'"))
for s, n in ("create vector index e1 on V(n) with (metric='cosine')", 1978), ('create json index e2 on JI(d)', 1913), ('create table S(id int, g geometry); create spatial index e3 on S(g)', 12008), ('drop index zz on V', 3701):
    try: q(s); vu(s, False, 'aucune erreur')
    except pymssql.Error as e: vu(s, e.args[0] == n, e.args)
q('drop index jx on JI'); vu('retiré', 'JSON Index' not in plan("select id from JI where json_value(d,'$.ville')='lyon'"))
w.kill(); print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
