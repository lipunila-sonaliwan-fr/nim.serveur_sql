# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Calcul par lots contre calcul ligne par ligne : deux serveurs, les mêmes données, des requêtes tirées au sort.
Les réponses, leurs types et les erreurs doivent être identiques.
python3 tests/lots.py [bin/serveur] [nombre] [graine] [options des deux serveurs...]"""
import datetime, os, random, subprocess, sys, tempfile, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; N = int(sys.argv[2]) if len(sys.argv) > 2 else 1500; G = int(sys.argv[3]) if len(sys.argv) > 3 else 1; NEUF = float(os.environ.get('NEUF', .25))      # part des essais « suite » et « avant »
R = random.Random(G); ps, cs = [], []
for k, o in enumerate((['--lots=oui'], ['--lots=non'])):
    ps.append(subprocess.Popen([X, '--dossier=' + tempfile.mkdtemp(), '--mot_de_passe=Test-1234', f'--port={14410 + k}', '--seuil_parallele=1500', *o, *sys.argv[4:]], stdout=subprocess.DEVNULL, stderr=(None if k == 0 else subprocess.DEVNULL)))
    for _ in range(200):
        try: cs.append(pymssql.connect(server='127.0.0.1', port=14410 + k, user='sa', password='Test-1234', autocommit=True).cursor()); break
        except Exception: time.sleep(.1)
def tous(q):
    for c in cs: c.execute(q)
mots = ['abc', 'ABC', 'Abc ', 'été', 'ÉTÉ', 'ete', 'x', 'promo un', 'PROMO deux', '', 'zz%', 'œuf', 'aB', '12', '7.5']
def nul(p, f): return 'null' if R.random() < p else f()
def ligne(i):
    d = lambda: "'%s'" % (datetime.date(2020, 1, 1) + datetime.timedelta(R.randrange(900)))
    return '(' + ','.join([str(i), nul(.1, lambda: str(R.randrange(-50, 50))), nul(.05, lambda: str(R.choice([R.randrange(-10**6, 10**6), R.randrange(-9 * 10**18, 9 * 10**18) if R.random() < .003 else 3]))),
        str(R.randrange(-300, 300)), nul(.2, lambda: str(R.randrange(256))), nul(.1, lambda: f'{R.randrange(-99999, 99999) / 100:.2f}'), f'{R.randrange(-10**9, 10**9) / 10**4:.4f}',
        nul(.1, lambda: f'{R.randrange(-10**7, 10**7) / 10**4:.4f}'), nul(.1, lambda: repr(R.choice([R.random() * 100, float(R.randrange(20)), 0.0]))), nul(.1, d),
        nul(.1, lambda: d()[:-1] + " %02d:%02d:00'" % (R.randrange(24), R.randrange(60))), nul(.1, lambda: "'" + R.choice(mots) + "'"), nul(.1, lambda: "N'" + R.choice(mots) + "'"), nul(.1, lambda: str(R.randrange(2))),
        str(R.randrange(1, 2500))]) + ')'
D = 'id int not null primary key, i int, b bigint, s smallint not null, t tinyint, d decimal(10,2), e decimal(18,4) not null, m money, f float, j date, h datetime, v varchar(20), n nvarchar(20), o bit, k int not null'
for nom, nb in (('T', 6000), ('U', 3000)):
    tous(f'create table {nom}({D})')
    for a in range(0, nb, 500): tous(f'insert {nom} values ' + ','.join(ligne(i) for i in range(a, a + 500)))
tous('delete T where id % 97 = 5'); tous('update T set d = d + 1, v = null where id % 101 = 7')
# S : rangée par k, en groupes de lignes voisines ; S2 : la même, avec quelques lignes mal placées à la fin
C = 'k, id, i, b, s, t, d, e, m, f, j, h, v, n, o'
for nom in ('S', 'S2'):
    tous(f'create table {nom}({D.replace("not null primary key", "not null")}, primary key(k, id))'); tous(f'insert {nom}({C}) select {C} from (select top 100000 {C.replace("k, id", "k / 3 k, id")} from T order by k / 3, id) z')
tous(f'insert S2({C}) select {C.replace("k, id", "k / 40, id + 10000")} from U where id % 50 = 1')
def ch(*l): return R.choice(l)
def nombre(p, a):
    if p <= 0 or R.random() < .3: return ch(a + ch('i', 'b', 's', 't', 'd', 'e', 'm', 'f', 'k', 'i', 'd'), str(R.randrange(-20, 20)), f'{R.randrange(500) / 100:.2f}', a + 'd', a + 'k')
    r = R.random()
    if r < .55: return f'({nombre(p - 1, a)} {ch("+", "-", "*", "+", "-", "*", "/", "%")} {nombre(p - 1, a)})'
    if r < .7: return f'case when {cond(p - 1, a)} then {nombre(p - 1, a)} else {nombre(p - 1, a)} end'
    if r < .75: return f'case when {cond(p - 1, a)} then {nombre(p - 1, a)} when {cond(p - 1, a)} then null end'
    if r < .8: return f'(-{nombre(p - 1, a)})'
    return ch(f'isnull({a}i,0)', f'year({a}j)', f'month({a}h)', f'len({a}v)', f'abs({nombre(p - 1, a)})', f'coalesce({a}d,{a}e,1)', f'datediff(day,{a}j,{a}h)', f'cast({nombre(p - 1, a)} as float)', f'cast({a}d as int)', f'round({a}e,1)', f'nullif({a}t,3)')
def texte(a): return ch(a + 'v', a + 'n', a + 'v', f'upper({a}v)', f'left({a}n,2)', f"isnull({a}v,'?')", f'{a}v+{a}n', f'substring({a}v,1,1)')
def cond(p, a):
    r = R.random()
    if p > 0 and r < .3: return f'({cond(p - 1, a)} {ch("and", "or")} {cond(p - 1, a)})'
    if p > 0 and r < .36: return f'not ({cond(p - 1, a)})'
    op = ch('=', '<>', '<', '>', '<=', '>=')
    if r < .6: return f'{nombre(p - 1, a)} {op} {nombre(p - 1, a)}'
    if r < .7: return f"{a}{ch('j', 'h')} {op} '{ch('2020-06-01', '2021-01-15', '2022-02-02')}'"
    if r < .78: return f"{texte(a)} {op} '{R.choice(mots)}'"
    return ch(f"{texte(a)} like '{ch('%b%', 'pro%', '%e', '_b_', '%[a-c]%')}'", f'{a}{ch("i", "v", "d", "f", "j")} is {ch("", "not ")}null', f'{nombre(0, a)} {ch("", "not ")}between {nombre(0, a)} and {nombre(0, a)}',
        f'{a}i {ch("", "not ")}in ({",".join(str(R.randrange(-50, 50)) for _ in range(ch(2, 6)))}{ch("", "", ",null")})', f"{a}v {ch('', 'not ')}in ('abc','x','été','promo un')", f'{a}j < {a}h', f'{a}o = 1', f'{a}d in (1.5, 2, {R.randrange(99999) / 100:.2f})')
def agr(a):
    x = nombre(ch(0, 1, 2), a)
    return ch('count(*)', f'count({ch(x, texte(a))})', f'sum({x})', f'avg({x})', f'sum({x})', f'min({x})', f'max({x})', f'min({texte(a)})', f'max({texte(a)})', f'min({a}j)', f'max({a}h)', f'count_big({x})', f'min(cast({a}h as date))', f'count(distinct {ch(x, texte(a), a + ch("i", "v", "k", "j", "h", "d", "f"))})', f'count_big(distinct {a}{ch("i", "t", "n", "s")})', f'max(distinct {a}i)', f'sum({a}d*(1-{a}t))', f'avg({a}e)')
def cle(a): return ch(a + 'i', a + 't', a + 'v', a + 'n', a + 'o', a + 'j', a + 'd', a + 'f', f'year({a}j)', f'{a}i % 5', f'left({a}v,1)', a + 's', a + 'k', f'cast({a}h as date)', a + 'm', f'case when {cond(0, a)} then 1 else 0 end')
def sous(a):
    w = f' and {cond(1, "u.")}' if R.random() < .6 else ''
    return ch(f'{a}k {ch("", "not ")}in (select u.{ch("k", "i", "id", "k")} from U u where {cond(1, "u.")})', f'{ch("", "not ")}exists(select * from U u where u.k={a}k{w})', f'{ch("", "not ")}exists(select 1 from U u where u.{ch("k", "i", "t")}={a}{ch("k", "i")} and u.id<>{a}id{w})',
        f'{ch("", "not ")}exists(select * from U u where {a}v=u.v and u.i={a}i{w})', f'{ch("", "not ")}exists(select * from U where U.k={a}k and s<{a}s)', f'{ch("", "not ")}exists(select * from U where U.v={a}n and U.k={a}k)', f'{a}v in (select u.v from U u where {cond(1, "u.")})')
def scal(a):
    w = f' and {cond(1, "u.")}' if R.random() < .5 else ''
    x = nombre(1, 'u.')
    return f'{nombre(0, a)} {ch("<", ">", "=", "<>", ">=")} (select {ch(f"avg({x})", f"0.5*sum({x})", "count(*)", f"min({x})", f"max({x})+1", f"count({x})")} from {ch("U u", "U u", "U u join T z on u.id=z.id")} where u.k={a}{ch("k", "k", "i")}{w})'
def decoule():
    ## des clés qui dépendent les unes des autres, et des jointures externes dont le ON cite des colonnes que rien d'autre n'emploie
    a = 'x.'; j = ch('T x', 'T x', 'T x join U y on x.k=y.id', 'T x left join U y on x.k=y.id and y.i>0', "T x left join U y on x.k=y.k and y.n not like '%o%u%' and y.d>-500", "U y right join T x on x.i=y.i and y.v like 'pro%'", 'T x join U y on x.id=y.id join U z on z.id=y.k', 'T x full join U y on x.id=y.id and y.s<100')
    w = [cond(1, a)] if R.random() < .5 else []
    if R.random() < .2: j, w = 'T x, U y', w + ['x.k=y.id']
    l = [a + c for c in R.sample(['i', 'b', 's', 't', 'd', 'e', 'f', 'j', 'v', 'n', 'o', 'k'], ch(1, 2, 4))]
    ks = ch([a + 'id'], [a + 'id'], [a + 'k'], []) + l
    if ' y' in j: ks += ch([], ['y.id'], ['y.v', 'y.id'], ['y.id', 'y.k', 'y.d'], ['y.i'])
    if 'z' in j and R.random() < .5: ks += ['z.v', 'z.i']
    R.shuffle(ks); ks = list(dict.fromkeys(ks)); ag = [agr(a) for _ in range(ch(1, 2, 3))]
    h = f' having {ch("count(*)", f"sum({a}s)", f"count(distinct {a}i)")} {ch(">", "<")} {R.randrange(-5, 100)}' if R.random() < .3 else ''
    return f'select {",".join(ks + ag)} from {j}' + (' where ' + ' and '.join(w) if w else '') + f' group by {",".join(ks)}{h}'
def premiers():
    ## TOP ou FETCH après un tri : id en dernière clé, pour que la réponse soit unique
    a = 'x.'; j = ch('T x', 'T x', 'T x join U y on x.k=y.id', 'T x left join U y on x.k=y.id'); w = f' where {cond(1, a)}' if R.random() < .5 else ''; sens = lambda: ch('', ' desc')
    n = R.randrange(0, 60); fin = ch('', f' offset {R.randrange(30)} rows fetch next {n} rows only'); t = '' if fin else f'top {n} '
    if R.random() < .5:
        ks = [ch(nombre(1, a), texte(a), a + ch('j', 'h', 'f', 'd', 'v', 'n', 'i')) for _ in range(ch(1, 2))]
        return f'select {t}{a}id, {ks[0]} c, {nombre(1, a)}, {texte(a)} from {j}{w} order by ' + ', '.join([ch(ks[0], 'c') + sens()] + [k + sens() for k in ks[1:]] + [a + 'id' + sens()]) + fin
    g = a + ch('k', 'i', 's', 'id'); ag = agr(a)
    return f'select {t}{g}, {ag} c, count(*) from {j}{w} group by {g} order by {ch("c", ag, "count(*)", nombre(0, "") if False else g)}{sens()}, {g}{fin}'
def suite():
    ## regroupement par la première clé d'une table rangée, avec HAVING
    a = 'x.'; h = ch('count(*)', 'sum(x.s)', 'max(x.i)', 'avg(x.d)', 'min(x.e)', 'sum(x.k)', 'max(x.j)', 'count(x.i)', 'sum(x.i)+count(*)')
    c = f"'{ch('2020-06-01', '2022-01-15')}'" if h == 'max(x.j)' else str(R.randrange(-20, 60))
    ks = ch(['x.k'], ['x.k'], ['x.k', 'x.id'], ['x.id'], ['x.j']); w = f' where {cond(1, a)}' if R.random() < .5 else ''
    q = f'select {",".join(ks + [agr(a) for _ in range(ch(0, 1, 2))])} from {ch("S", "S2", "T")} x{w} group by {",".join(ks)} having {h} {ch(">", "<", "=", "<>")} {c}' + (f' or {ks[0]} = {ks[0]} and count(*) = 1' if R.random() < .2 else '')
    return f'select id, k from T where k in ({q})' if ks == ['x.k'] and q.startswith('select x.k from') else q
def avant():
    ## la clé primaire d'une table regroupe ce qu'une autre lui apporte : le serveur peut regrouper avant de joindre
    b = 'y.'; ag = [ch('count(*)', f'count({b}i)', f'sum({nombre(1, b)})', f'avg({b}d)', f'min({b}j)', f'max({texte(b)})', f'count(distinct {b}{ch("i", "v")})', f'sum({b}s*{b}i)', f'count({b}v)+max({b}i)', f'sum({nombre(1, b)})-min({b}e)', 'sum(isnull(y.i,1))') for _ in range(ch(1, 2, 3))]
    l = ['x.id'] + [f'x.{c}' for c in R.sample(['v', 'i', 'd', 'j', 'n', 'k'], ch(0, 1, 3))]; c = f' and {cond(1, b)}' if R.random() < .5 else ''
    j = ch(f'U x left join T y on x.id=y.k{c}', f'U x left join T y on y.k=x.id{c}', f'U x join T y on x.id=y.k{c}', f'T y, U x where x.id=y.k{c}', f'T x, U y where y.k=x.id{c}', f'U x, T y, T z where x.id=y.k and z.id=x.k{c}', f'U x join T z on z.id=x.k join T y on y.k=x.id join S w on w.k=y.t', f'U x, T y, U w where x.id=y.k and w.id=y.t{c}', f'T x left join S y on x.id=y.k{c}')
    if ' z' in j: l += ch(['z.v'], ['z.i', 'z.d'], [])
    h = f' having {ch("count(*)", "sum(y.s)", "max(y.i)", "count(y.i)", "x.id")} {ch(">", "<")} {R.randrange(0, 40)}' if R.random() < .3 else ''
    q = f'{",".join(ch(l, l[1:] + l[:1]) + ag)} from {j} group by {",".join(l)}{h}'
    return (f'select top {R.randrange(1, 50)} ' + q + f' order by {ch("x.id", ag[0] + ", x.id", "count(*) desc, x.id")}') if R.random() < .3 else 'select ' + q
def requete():
    if R.random() < NEUF: return ch(suite, avant)()
    r = R.random(); a = 'x.'
    if r < .2: return ch(decoule, premiers)()
    r = R.random()
    src = 'T x'; w = [cond(2, a)] if R.random() < .7 else []
    if r > .6: src = ch('T x join U y on x.k=y.k', 'T x join U y on x.k=y.id', 'T x join U y on x.i=y.i and x.t=y.t', 'T x left join U y on x.k=y.k', '(select * from T where k<1500) x', 'T x join U y on x.v=y.n and x.k=y.k', 'U y right join T x on x.k=y.k and y.i>x.i',
        'T x left join U y on x.k=y.k and x.i<y.i', 'T x join U y on x.d=y.i', 'T x join U y on x.k=y.k join U z on z.id=y.id', 'T x left join U y on x.k=y.k join U z on z.k=x.k and z.s<y.s', 'T x full join U y on x.k=y.id', 'T x join U y on x.f=y.i and x.k=y.k',
        '(select id,k,i,b,s,t,d,e,m,f,j,h,v,n,o from (select id,k+1 k,i,b,s,t,d*2 d,e,m,f,j,h,upper(v) v,n,o from T where i is not null) q where k>3) x join U y on x.k=y.k',
        '(select k,k id,sum(i) i,sum(b) b,count(*) s,min(t) t,sum(d) d,avg(e) e,max(m) m,max(f) f,min(j) j,max(h) h,max(v) v,min(n) n,max(cast(o as int)) o from T group by k) x'); w = w or ['x.id<3000']
    if R.random() < .25: w.append(ch(sous, sous, scal)(a))
    w = ' where ' + ' and '.join(w) if w else ''
    if R.random() < .2: return f'select x.id,{nombre(2, a)},x.v from {src}{w}'
    ks = list(dict.fromkeys(cle(a) for _ in range(ch(0, 1, 1, 2, 3)))); ag = [agr(a) for _ in range(ch(1, 2, 3, 5))]
    g = f' group by {",".join(ks)}' if ks else ''
    if ks and R.random() < .1: g = ch(f' group by rollup({",".join(ks)})', f' group by cube({",".join(ks[:2])})') if len(ks) < 3 else g
    h = f' having {ch(f"sum({nombre(1, a)})", "count(*)", f"max({nombre(1, a)})", f"avg({nombre(0, a)})")} {ch(">", "<", "=")} {R.randrange(-5, 500)}' if R.random() < .2 else ''
    return f'select {",".join(ks + ag)} from {src}{w}{g}{h}'
def rep(c, q):
    try:
        c.execute(q); r = c.fetchall()
        # après une jointure, la ligne qui donne son écriture à un groupe (abc ou ABC) dépend de l'ordre : on ne la compare pas
        if ' join ' in q or ', ' in q.split(' from ')[1].split(' where ')[0]: r = [tuple(x.casefold().rstrip() if isinstance(x, str) else x for x in l) for l in r]
        # l'ordre des additions de réels aussi
        if ' join ' in q or ', ' in q.split(' from ')[1].split(' where ')[0]: r = [tuple(float('%.11g' % x) if isinstance(x, float) else x for x in l) for l in r]
        return [d[1] for d in c.description], sorted(repr(tuple(0.0 if type(x) is float and x == 0 else x for x in l)) for l in r)       # 0.0 et -0.0 sont égaux : lequel est le maximum dépend de l'ordre
    except pymssql.Error as e: return 'erreur', e.args[0], (str(e.args[1])[:150] if e.args[0] in (0, 50000) else '')
def diff(a, b):
    if a[0] == 'erreur' or b[0] == 'erreur' or a[0] != b[0]: return [str(a)[:200]]
    return [len(a[1]), [x for x in a[1] if x not in b[1]][:2]]
t0 = time.time(); ecarts = err = vides = 0
for i in range(N):
    q = requete(); a, b = rep(cs[0], q), rep(cs[1], q)
    if 'Not connected' in str(a): print('arrêt du serveur après :', av); break
    av = q
    err += a[0] == 'erreur'; vides += a[1] == []
    if a != b:
        # une erreur peut dépendre de l'ordre des calculs : une jointure écarte la ligne fautive, ou non
        if 'erreur' in (a[0], b[0]) and (' join ' in q or '(select' in q): continue
        if b[0] == 'erreur' and a[0] != 'erreur' and (q.startswith('select top') or ' fetch next' in q): continue      # une ligne que le TOP écarte n'est plus calculée
        if b[:2] == ('erreur', 8115) and a[0] != 'erreur': continue      # somme de bigint : seul un total intermédiaire dépasse 64 bits, les lots en ont 128
        ecarts += 1
        if ecarts <= 8: print(q, '\n   par lots :', *diff(a, b), '\n   ligne    :', *diff(b, a))
print(f'{N} requêtes ({vides} vides, {err} erreurs), {ecarts} écarts, {time.time() - t0:.0f} s')
for p in ps: p.kill()
sys.exit(ecarts > 0)
