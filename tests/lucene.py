# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Index Lucene et index inversé de CONTAINS : langage de recherche, mises à jour, transactions, versions, vues, droits, reprise, restauration ;
puis des requêtes tirées au hasard, comparées à une évaluation naïve."""
import atexit, os, random, signal, subprocess, sys, tempfile, time, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14401; D = tempfile.mkdtemp(prefix='luc'); W = {}
atexit.register(lambda: [w.kill() for w in W.values()])
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:700])
def lance(): W[P] = subprocess.Popen([X, f'--dossier={D}/d', '--mot_de_passe=Test-1234', f'--port={P}', f'--dossier_sauvegardes={D}/s'], stdout=open(f'{D}/log', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def cx(b='master'): return pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', database=b, autocommit=True, charset='UTF-8').cursor()
def q(k, s):
    k.execute(s); r = []
    while True:
        if k.description: r = k.fetchall()
        if not k.nextset(): return r
def err(k, s):
    try: q(k, s); return 0
    except pymssql.Error as e: return e.args[0]
def egal(k, s, x): r = q(k, s); bien(s[:160], r == x, (r, x))
def refus(k, s, n): r = err(k, s); bien('refus ' + s[-160:], r == n, (r, n))
def lit(s): return "N'" + s.replace("'", "''") + "'"
lance(); k = cx(); q(k, 'create database lu'); k = cx('lu')
q(k, "create table art(id int primary key, titre nvarchar(200), corps nvarchar(max), prix decimal(9,2), jour date, x xml)")
q(k, """insert art values(1,N'Le chat noir',N'Un chat noir dort sur le vieux canapé rouge',12.5,'2026-01-05','<a>pomme</a>'),(2,N'Chiens et chats',N'Les chiens courent, les chats dorment',20,'2026-02-10',null),
(3,N'Voiture rouge',N'La voiture rouge roule vite ; une voiture noire la suit',15000,'2026-03-15',null),(4,N'Recette',N'Tarte aux pommes, café noir et sucre roux',8,'2025-12-31',null),(5,null,N'chat',null,null,null),(6,N'Jean-Marc',N'le chat de Jean-Marc est noir et blanc',1,'2026-01-06',null)""")
refus(k, 'create lucene index lx on art(id)', 102); refus(k, 'create lucene index lx on art(id, nulle)', 1911); refus(k, 'create lucene index lx on nulle(id, a)', 1088); refus(k, "select * from lucene(lx,'a')", 7601)
q(k, 'create lucene index lx on art (id, titre, corps, prix, jour, x)'); refus(k, 'create lucene index LX on art(id, titre)', 1913)
def ids(e, ix='lx'): r = q(k, f"select id from lucene({ix}, {lit(e)})"); return [x[0] for x in r]
def lu(e, *x): r = ids(e); bien('lucene ' + e, sorted(r) == sorted(x), (r, x))
k.execute("select * from lucene(lx, N'titre:voiture')"); bien('colonnes : la clé puis les champs', [d[0] for d in k.description] == ['id', 'titre', 'corps', 'prix', 'jour', 'x'], k.description); bien('valeurs des champs', [str(v) for v in k.fetchall()[0]] == ['3', 'Voiture rouge', 'La voiture rouge roule vite ; une voiture noire la suit', '15000.00', '2026-03-15', 'None'])
for e, *x in (('chat', 1, 5, 6), ('CHAT', 1, 5, 6), ('chat*', 1, 2, 5, 6), ('c?at', 1, 5, 6), ('*at', 1, 5, 6), ('titre:chat', 1), ('corps:chat AND noir', 1, 6), ('chat AND NOT noir', 5), ('chat -noir', 5), ('+chat +noir', 1, 6), ('chat OR voiture', 1, 3, 5, 6), ('chat voiture', 1, 3, 5, 6), ('chat && noir', 1, 6), ('chat || voiture', 1, 3, 5, 6), ('!chat',), ('*:* -chat', 2, 3, 4),
    ('"chat noir"', 1), ('"noir chat"',), ('"noir chat"~2', 1), ('"chat noir"~2', 1), ('"chat noir"~4', 1, 6), ('corps:"voiture rouge"', 3), ('chien~', 2), ('voitures~1', 3), ('chta~1', 1, 5, 6), ('chta~2', 1, 2, 5, 6), ('café', 4), ('cafe',), ('/cha[ts]+/', 1, 2, 5, 6), ('corps:/r.*ge/', 1, 3),
    ('id:3', 3), ('id:[2 TO 4]', 2, 3, 4), ('id:{2 TO 4}', 3), ('id:{2 TO *]', 3, 4, 5, 6), ('prix:[10 TO 20]', 1, 2), ('prix:[10 TO 20}', 1), ('prix:12.50', 1), ('jour:[2026-01-01 TO 2026-01-31]', 1, 6), ('jour:2026-02-10', 2), ('prix:*', 1, 2, 3, 4, 6), ('*:* AND NOT prix:*', 5), ('titre:[ch TO chiens]', 1, 2), ('x:pomme', 1),
    ('(chat OR voiture) AND rouge', 1, 3), ('titre:(chat noir)', 1), ('titre:(+chat +noir)', 1), ('chat^4 voiture', 1, 3, 5, 6), ('jean\\-marc', 6), ('"jean marc"', 6), ('titre:jean-marc', 6), ('rien',), ('chat AND id:[1 TO 5]', 1, 5), ('noir AND (chat OR (pommes AND sucre))', 1, 4, 6)): lu(e, *x)
for e in ('titre:', '(chat', '"chat', '[a TO', 'AND', 'chat^', '', ')', '/x'): refus(k, f"select * from lucene(lx,{lit(e)})", 7645 if e == '' else 7630)
refus(k, "select * from lucene(lx,'nulle:x')", 207); refus(k, "declare @q nvarchar(9); select * from lucene(lx,@q)", 7645)
bien('le plus pertinent d’abord', ids('chat')[0] == 1 and ids('titre:chat^10 OR corps:chien*')[0] == 1, (ids('chat'), ids('titre:chat^10 OR corps:chien*')))
r = q(k, "select l.id, l.score, a.titre from lucene('lx', N'chat noir', 1) l join art a on a.id=l.id order by l.score desc"); bien('score et jointure', len(r) == 4 and r[0][1] > r[-1][1] > 0, r); egal(k, "declare @q nvarchar(99)=N'chat'; select count(*) from (values(N'chat'),(N'voiture')) v(m) cross apply lucene([lx], v.m + N' AND rouge')", [(2,)])
# --- toujours à jour
q(k, "update art set corps=N'un hamster' where id=5; delete art where id=1; insert art(id,corps) values(7,N'chat gris')"); lu('chat', 6, 7); lu('hamster', 5); q(k, "begin tran; update art set corps='zzz'; delete art where id=6; insert art(id,corps) values(8,'chat')"); lu('chat', 8); lu('zzz', 2, 3, 4, 5, 7); q(k, 'rollback'); lu('chat', 6, 7); lu('zzz')
a = cx('lu'); q(a, 'set lock_timeout 300'); q(k, "begin tran; update art set corps=N'chat vert' where id=4"); r = err(a, "select * from lucene(lx,'chat')"); bien('lecture validée : attend la modification en cours', r == 1222, r); q(k, 'rollback')
q(k, 'alter database lu set read_committed_snapshot on'); q(k, "begin tran; update art set corps=N'chat vert' where id=4; update art set corps=N'plus rien' where id=6"); r = sorted(x[0] for x in q(a, "select id from lucene(lx,'chat')")); bien('version validée pour les autres', r == [6, 7], r); lu('chat', 4, 7); q(k, 'rollback'); q(k, 'alter database lu set read_committed_snapshot off')
# --- vue
q(k, "create table aut(id int primary key, nom nvarchar(50)); insert aut values(2,N'Hugo'),(3,N'Zola')"); q(k, "create view v as select a.id, a.titre, b.nom from art a join aut b on a.id=b.id"); q(k, 'create lucene index lv on dbo.v(id, titre, nom)')
bien('vue', ids('nom:hugo', 'lv') == [2] and ids('rouge AND nom:z*', 'lv') == [3]); q(k, "update aut set nom=N'Balzac' where id=2; insert aut values(4,N'Hugo')"); bien('vue à jour', ids('hugo', 'lv') == [4] and ids('balzac', 'lv') == [2], ids('hugo', 'lv')); q(k, "begin tran; delete aut where id=4"); bien('vue, transaction en cours', ids('hugo', 'lv') == []); q(k, 'rollback'); bien('vue, après annulation', ids('hugo', 'lv') == [4])
# --- catalogue, droits, renommage, suppression, reprise
egal(k, "select name, object_name, key_name, fields from sys.lucene_indexes order by name", [('lv', 'dbo.v', 'id', 'titre, nom'), ('lx', 'dbo.art', 'id', 'titre, corps, prix, jour, x')]); q(k, "create login lecteur with password='Motdepasse1'; create user lecteur"); c = pymssql.connect(server='127.0.0.1', port=P, user='lecteur', password='Motdepasse1', database='lu', autocommit=True).cursor()
refus(c, "select * from lucene(lx,'chat')", 229); q(k, 'grant select on art to lecteur'); bien('avec le droit de lire', len(q(c, "select * from lucene(lx,'chat')")) == 2); q(k, 'deny select on art(prix) to lecteur'); refus(c, "select * from lucene(lx,'chat')", 230); refus(c, 'create lucene index l2 on art(id,titre)', 1088)
q(k, "exec sp_rename 'art.corps','texte','COLUMN'"); lu('texte:chat', 6, 7); q(k, "exec sp_rename 'art','articles'"); lu('texte:chat', 6, 7); q(k, 'alter table articles add z int'); lu('chat', 6, 7); q(k, "exec sp_rename 'articles','art'")
W[P].send_signal(signal.SIGKILL); W[P].wait(); lance(); k = cx('lu'); lu('chat', 6, 7); bien('vue après reprise', ids('hugo', 'lv') == [4])
q(k, "backup database lu to disk='lu'; restore database lu2 from disk='lu'"); k2 = cx('lu2'); egal(k2, "select id from lucene(lx,'hamster')", [(5,)]); egal(k2, "select id from lucene(lv,'hugo')", [(4,)]); egal(k, "select count(*) from lucene(lu2.dbo.lx, 'chat')", [(2,)])
refus(k, 'drop lucene index lx on v', 3701); q(k, 'drop lucene index if exists nul on v'); q(k, 'drop lucene index lx on art'); refus(k, "select * from lucene(lx,'a')", 7601); q(k, 'drop view v'); refus(k, "select * from lucene(lv,'a')", 7601); egal(k, 'select count(*) from sys.lucene_indexes', [(0,)])
q(k, "create table aa(id int, t nvarchar(20) collate French_CI_AI); insert aa values(1,N'café Été'); create lucene index lai on aa(id,t)"); bien('collation _AI : accents ignorés', ids('cafe AND ete', 'lai') == [1] and ids('t:"CAFÉ été"', 'lai') == [1])
# --- au hasard, contre une évaluation naïve
R = random.Random(5); V = ['ane', 'anes', 'bol', 'bols', 'cor', 'corps', 'dos', 'dosa', 'eau', 'eaux', 'fil', 'file']
def phr(n): return ' '.join(R.choice(V) for _ in range(n))
q(k, 'create table h(id int primary key, a varchar(400), b varchar(400), n int)'); D0 = {}
def pose(i): D0[i] = (phr(R.randint(0, 7)), phr(R.randint(0, 12)), R.randint(0, 50)); return "(%d,'%s','%s',%d)" % (i, *D0[i])
q(k, 'insert h values' + ','.join(pose(i) for i in range(400))); q(k, 'create lucene index lh on h(id,a,b,n)')
import fnmatch
def dist(a, b):
    d = {(i, j): i + j for i in range(len(a) + 1) for j in range(len(b) + 1) if i == 0 or j == 0}
    for i in range(1, len(a) + 1):
        for j in range(1, len(b) + 1):
            d[i, j] = min(d[i-1, j] + 1, d[i, j-1] + 1, d[i-1, j-1] + (a[i-1] != b[j-1]))
            if i > 1 and j > 1 and a[i-1] == b[j-2] and a[i-2] == b[j-1]: d[i, j] = min(d[i, j], d[i-2, j-2] + 1)
    return d[len(a), len(b)]
def atome():
    c = R.choice(['', '', 'a:', 'b:']); ch = [0, 1] if not c else ['ab'.index(c[0])]; t = R.random(); w = R.choice(V)
    def mots(f): return c + f[0], lambda d: any(any(f[1](m) for m in d[x].split()) for x in ch)
    if t < .4: return mots((w, lambda m: m == w))
    if t < .5: return mots((w[:2] + '*', lambda m: m.startswith(w[:2])))
    if t < .58: p = w[0] + '?' + w[2:]; return mots((p, lambda m: fnmatch.fnmatchcase(m, p)))
    if t < .66: n = R.choice([1, 2]); return mots((f'{w}~{n}', lambda m: dist(w, m) <= n))
    if t < .72: x, y = sorted(R.sample(V, 2)); return mots((f'[{x} TO {y}}}', lambda m: x <= m < y))
    if t < .8: lo = R.randint(0, 40); return f'n:[{lo} TO {lo + 8}]', lambda d: lo <= d[2] <= lo + 8
    s = phr(2).split(); n = R.choice([0, 0, 1, 3])
    def ph(d):
        for x in ch:
            m = d[x].split(); p = [i for i, z in enumerate(m) if z == s[0]]; r = [i - 1 for i, z in enumerate(m) if z == s[1]]
            if any(abs(i - j) <= n for i in p for j in r): return True
        return False
    return c + '"' + ' '.join(s) + '"' + (f'~{n}' if n else ''), ph
def requ(p=0):
    if p > 2 or R.random() < .35: return atome()
    t = R.random(); l = [requ(p + 1) for _ in range(R.randint(2, 3))]; par = [f'({x[0]})' for x in l]; f = [x[1] for x in l]
    if t < .35: return ' AND '.join(par), lambda d: all(g(d) for g in f)
    if t < .7: return ' OR '.join(par), lambda d: any(g(d) for g in f)
    if t < .85: return f'{par[0]} AND NOT {par[1]}', lambda d: f[0](d) and not f[1](d)
    return f'+{par[0]} {par[1]} -{par[-1]}', lambda d: f[0](d) and not f[-1](d)
mal = 0; t0 = time.time()
for e in range(600):
    if e % 20 == 10:
        l = R.sample(sorted(D0), 12); q(k, 'delete h where id in (%s)' % ','.join(map(str, l))); [D0.pop(x) for x in l]; q(k, 'insert h values' + ','.join(pose(1000 + e * 20 + z) for z in range(12))); z = R.choice(sorted(D0)); s = pose(z)[1:-1].split(',', 1)[1].split(','); q(k, f'update h set a={s[0]}, b={s[1]}, n={s[2]} where id={z}')
    t, f = requ(); r = sorted(ids(t, 'lh')); a = sorted(i for i, d in D0.items() if f(d))
    if r != a: mal += 1; (mal < 6) and print('  écart', t, r[:9], a[:9])
bien('600 requêtes au hasard, comme l’évaluation naïve', mal == 0, mal); print(f'  600 requêtes Lucene au hasard en {time.time() - t0:.1f} s')
# --- CONTAINS par l'index inversé : mêmes lignes qu'en lisant tout
q(k, 'create unique index uh on h(id); create fulltext index on h(a,b) key index uh'); mal = 0
def ct():
    w = R.choice(V); t = R.random()
    if t < .4: return w
    if t < .55: return '"' + w[:2] + '*"'
    if t < .7: return '"' + phr(2) + '"'
    if t < .8: return f'near(({R.choice(V)},{R.choice(V)}),2)'
    return f'({ct()} {R.choice(["and", "or", "and not"])} {ct()})'
for e in range(300):
    c = ct(); col = R.choice(['*', 'a', '(a,b)']); r = q(k, f"select id from h where contains({col},{lit(c)}) order by id")
    s = q(k, f"select t.[key] from containstable(h,{col},{lit(c)}) t order by 1"); n = q(k, f"select id from h where contains({col},{lit(c)}) or 1=0 order by id")
    if not (r == s == n): mal += 1; (mal < 4) and print('  écart', col, c, len(r), len(s), len(n))
bien('CONTAINS et CONTAINSTABLE : par l’index comme sans', mal == 0, mal); q(k, "begin tran; update h set a='chameau' where id=(select min(id) from h)"); egal(k, "select count(*) from h where contains(a,'chameau')", [(1,)]); q(k, 'rollback'); egal(k, "select count(*) from h where contains(a,'chameau')", [(0,)])
q(k, "create table g(id int primary key, t varchar(300)); insert g select value, concat('mot',value%5000,' commun autre',value%77,' fin',value) from generate_series(1,200000); create fulltext index on g(t) key index pk_g; create lucene index lg on g(id,t)")
def tps(s): t = time.time(); r = q(k, s); return r, time.time() - t
r, t1 = tps("select count(*) from g where contains(t,'mot77')"); r2, t2 = tps("select count(*) from g where contains(t,'mot78')"); r3, t3 = tps("select count(*) from g where contains(t,'mot78') or 1=0"); r4, t4 = tps("select count(*) from lucene(lg,'mot77 AND autre?')"); r5, t5 = tps("select count(*) from lucene(lg,'t:mot77 AND commun')"); print(f'  200 000 lignes : première recherche {t1:.2f} s, suivantes {t2*1000:.0f} ms (sans index {t3*1000:.0f} ms) ; Lucene {t4:.2f} s puis {t5*1000:.0f} ms')
bien('grande table', r == r2 == r3 == r5 == [(40,)] and t2 < t3 / 4, (r, r2, r3, r5, t2, t3))
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
