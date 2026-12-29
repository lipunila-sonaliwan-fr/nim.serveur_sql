# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Plusieurs sessions écrivent en même temps, dans des tables différentes ou dans la même : clés étrangères, index, cache étroit, versions de
lignes ou verrous, annulations, KILL, arrêts brutaux. Rien ne doit se perdre ni se mélanger. Puis : qui attend qui ?
Lance son propre serveur, port 14427.   python3 tests/ecritures_simultanees.py [exécutable] [graine] [secondes par manche]"""
import atexit, os, random, subprocess, sys, tempfile, threading, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; G = int(sys.argv[2]) if len(sys.argv) > 2 else 1; DUREE = float(sys.argv[3]) if len(sys.argv) > 3 else 8
P = 14427; D = tempfile.mkdtemp(prefix='sim'); ok = ko = 0; w = None; atexit.register(lambda: w.kill())
def lance(*o):
    global w
    w = subprocess.Popen([X, '--dossier=' + D + '/d', '--mot_de_passe=Test-1234', f'--port={P}', '--coeurs=4', '--point_de_controle_mo=1', *o], stdout=subprocess.DEVNULL, stderr=(None if os.environ.get('VOIR') else subprocess.DEVNULL))
    for _ in range(600):
        try: cx('master').close(); return
        except Exception: time.sleep(.1)
    raise SystemExit('ÉCHEC : le serveur ne répond pas')
def cx(b='E'): return pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', database=b, autocommit=True)
def q(k, s):
    c = k.cursor(); c.execute(s); r = []
    while True:
        if c.description: r += c.fetchall()
        if not c.nextset(): return r
def vu(t, b, d=''):
    global ok, ko
    if b: ok += 1; print('OK    ' + t, flush=True)
    else: ko += 1; print('ÉCHEC', t, str(d)[:400], flush=True)
lance(); c = cx('master'); q(c, 'create database E'); c = cx(); NT = 5; N = 400
for t in range(NT): q(c, f"create table C{t}(id int primary key, solde int not null, lot int, note varchar(60)); insert C{t} select value, 1000, value % 20, 'x' from generate_series(1, {N}); create index i{t} on C{t}(lot) include(solde)")
q(c, "create table Pays(id int primary key, nom varchar(20)); insert Pays select value, concat('p', value) from generate_series(1, 50)")
for t in range(3): q(c, f"create table L{t}(id int identity primary key, qui int, pays int references Pays(id), v varchar(200), d decimal(12,2) default 1.5, constraint k{t} check(len(v) < 190)); create index j{t} on L{t}(qui, pays)")
q(c, "create table Commun(id int identity primary key, qui int, no int, txt varchar(100)); create unique index ju on Commun(qui, no)")
q(c, "create table Doc(id int identity primary key, qui int, j json, g geography, v vector(3), t varchar(200), d as (qui * 2) persisted, constraint kd check(dbo.f(qui) >= 0))" .replace(', constraint kd check(dbo.f(qui) >= 0)', ''))
q(c, "create json index jx on Doc(j)"); q(c, "create spatial index gx on Doc(g)"); q(c, "create fulltext catalog k as default"); q(c, "create fulltext index on Doc(t) key index " + q(c, "select name from sys.indexes where object_id = object_id('Doc') and is_primary_key = 1")[0][0])
q(c, "create view dbo.VI with schemabinding as select lot, count_big(*) n, sum(solde) s from dbo.C1 group by lot"); q(c, "create unique clustered index vx on dbo.VI(lot)")
q(c, "create function dbo.total(@t int) returns int as begin declare @r int = 0, @i int = 0; while @i < 3 begin set @r = (select sum(solde) from C2) + (select sum(solde) from C3); set @i += 1 end; return @r end")
q(c, "create procedure dbo.ajoute @qui int as begin declare @i int = 0; while (select count(*) from Doc where qui = @qui) < 5 and @i < 10 begin insert Doc(qui, j, g, v, t) values (@qui, concat('{\"n\":', @i, '}'), geography::Point(@i, @qui, 4326), '[1,2,3]', 'le chat dort'); set @i += 1 end; begin try delete Doc where qui = @qui and json_value(j, '$.n') = '3'; end try begin catch throw end catch end")
q(c, "create table C0A(solde int); insert C0A values (0)")
FAUTES = []; faits = {}
def boucle(f, k0, fin):
    k = cx(); R = random.Random(G * 1000 + k0); n = 0
    while time.time() < fin:
        try: f(k, R, k0); n += 1
        except pymssql.Error as e:
            if e.args[0] in (1205, 3960, 1222): 
                try: q(k, 'if @@trancount > 0 rollback')
                except pymssql.Error: k = cx()
            elif 'dead' in str(e) or brutal_ici or e.args[0] in (0, 20017, 20047, 20003, 20009): return
            else: FAUTES.append((f.__name__, str(e)[:300])); return
        except Exception as e: FAUTES.append((f.__name__, repr(e)[:300])); return
    faits[f.__name__] = faits.get(f.__name__, 0) + n
def virement(k, R, i):
    a, b = R.sample(range(NT), 2) if R.random() < .7 else [R.randrange(NT)] * 2; x, y = R.randrange(1, N + 1), R.randrange(1, N + 1); m = R.randrange(100)
    q(k, f"begin tran; update C{a} set solde = solde - {m} where id = {x}; update C{b} set solde = solde + {m}, note = replicate('z', {R.randrange(60)}) where id = {y}; " + ('commit' if R.random() < .85 else 'rollback'))
def interne(k, R, i):
    t = R.randrange(NT); l = R.randrange(20); q(k, f"update C{t} set solde = solde + case when id % 40 = {l} then 1 else -1 end where lot = {l} and id <= 400")
def journal(k, R, i):
    t = R.randrange(3)
    if R.random() < .8: q(k, f"insert L{t}(qui, pays, v) select {i}, value % 50 + 1, replicate('a', value % 150) from generate_series(1, {R.choice([1, 3, 40])})")
    elif R.random() < .5: q(k, f"delete L{t} where qui = {i} and id % 7 = {R.randrange(7)}")
    else:
        try: q(k, f"insert L{t}(qui, pays, v) values ({i}, 1, 'b'), ({i}, 77, 'c')"); FAUTES.append(('clé étrangère', 'acceptée'))
        except pymssql.Error as e:
            if e.args[0] != 547: raise
nApp = 0; compte = {}; brutal_ici = False
def commun(k, R, i):
    n = compte.get(i, 0) + 1; q(k, f"insert Commun(qui, no, txt) values ({i}, {n}, 'texte {n}')"); compte[i] = n
def lecteur(k, R, i):
    r = q(k, 'select ' + '+'.join(f'(select sum(solde) from C{t})' for t in range(NT)))[0][0]
    if r != NT * N * 1000: FAUTES.append(('somme lue', r))
def jointure(k, R, i): q(k, f"select p.nom, count(*), sum(l.d) from L{R.randrange(3)} l join Pays p on p.id = l.pays group by p.nom; select count(*) from C1 where note like '%zz%'")
def instantane(k, R, i):
    q(k, 'set transaction isolation level snapshot; begin tran'); s = [q(k, f'select sum(solde) from C{t}')[0][0] for t in range(NT)]; q(k, 'commit')
    if sum(s) != NT * N * 1000: FAUTES.append(('somme en snapshot', s))
def divers(k, R, i):
    r = R.random()
    if r < .4: q(k, 'select * from sys.dm_exec_requests; select object_name(object_id), sum(row_count) from sys.dm_db_partition_stats group by object_id; select count(*) from sys.dm_tran_locks')
    elif r < .6: q(k, 'create table #t(i int primary key, v varchar(20)); insert #t select value, value from generate_series(1, 300); update #t set v = v + v; drop table #t')
    elif r < .7: q(k, f'create table T{i}(a int); insert T{i} values (1); drop table T{i}')
    elif r < .8: q(k, 'exec sp_atlas_stockage; exec sp_atlas_verrous')
    elif r < .81: q(k, f"backup database E to disk = '{D}/sv{i}' with init"); q(k, f"restore verifyonly from disk = '{D}/sv{i}'")
    else: z = cx(); q(z, 'select 1'); z.close()
def documents(k, R, i):
    if R.random() < .4: q(k, f'exec ajoute {i}')
    elif R.random() < .5: q(k, f"update Doc set j = '{{\"n\":{R.randrange(9)}}}', g = geography::Point({R.randrange(80)}, 2, 4326), t = 'chien {R.randrange(50)}' where qui = {i} and id % 3 = 0")
    else: q(k, f"select count(*) from Doc where json_value(j, '$.n') = '{R.randrange(9)}'; select top 3 id from Doc where g is not null order by g.STDistance(geography::Point(3, 3, 4326)); select count(*) from Doc where contains(t, 'chat'); delete Doc where id % 50 = {R.randrange(50)} and qui = {i}")
def vues(k, R, i):
    q(k, "select sum(n), sum(s) from dbo.VI; select dbo.total(1)"); c = q(k, "select sum(n) from dbo.VI")[0][0]
    if c != N: FAUTES.append(('vue indexée', c))
    q(k, "declare z cursor static for select id from C4; open z; fetch next from z; fetch next from z; close z; deallocate z; declare y cursor for select id from C4 where lot = 3; open y; fetch next from y; update C4 set note = 'curseur' where current of y; close y; deallocate y")
def verrouApp(k, R, i):
    # une section protégée par sp_getapplock : le compteur lu puis écrit ne perd rien
    q(k, "begin tran; exec sp_getapplock 'cpt', 'Exclusive', 'Transaction', 20000; declare @n int = (select solde from C0A); update C0A set solde = @n + 1; commit"); global nApp; nApp += 1
def controle(t):
    k = subprocess.run(['bin/console', '-S', f'127.0.0.1,{P}', '-d', 'E', '-Q', 'dbcc checkdb'], env={**os.environ, 'SQLNIM_MDP': 'Test-1234'}, capture_output=True, text=True).stdout
    vu(t + ' : DBCC CHECKDB', ' 0 consistency errors' in k, k[-500:]); c = cx()
    s = [q(c, f'select sum(solde), (select sum(solde) from C{t} with(index(i{t})) where lot between 0 and 19) from C{t}')[0] for t in range(NT)]
    vu(t + ' : aucune somme perdue', sum(x[0] for x in s) == NT * N * 1000 and all(x[0] == x[1] for x in s), s)
    r = dict(q(c, 'select qui, count(*) from Commun group by qui')); vu(t + ' : toutes les lignes validées sont là', all(r.get(i, 0) in (n, n + 1) for i, n in compte.items()), (r, compte)); compte.update(r)
    n = q(c, 'select solde from C0A')[0][0]; global nApp; vu(t + ' : sp_getapplock', n in (nApp, nApp + 1), (n, nApp)); nApp = n
    vu(t + ' : clés étrangères', q(c, 'select ' + '+'.join(f'(select count(*) from L{t} where pays not in (select id from Pays))' for t in range(3)))[0][0] == 0)
def manche(nom, prepa, opts=(), brutal=False, avec=()):
    global w, brutal_ici
    brutal_ici = brutal; w.terminate(); w.wait(); lance(*opts); q(cx('master'), prepa); FAUTES.clear(); faits.clear(); fin = time.time() + DUREE
    fs = [virement] * 4 + [interne, journal, journal, commun, commun, commun, jointure, divers, divers, documents, documents, vues, vues, verrouApp] + list(avec); th = [threading.Thread(target=boucle, args=(f, i, fin)) for i, f in enumerate(fs)]
    [t.start() for t in th]
    if brutal: time.sleep(DUREE * .6); w.kill(); w.wait()
    for t in th: t.join(DUREE + 60)
    fige = any(t.is_alive() for t in th); vu(nom, not FAUTES and not fige, 'bloqué' if fige else FAUTES[:4]); print('      ', faits, flush=True)
    if fige: raise SystemExit(1)
    if brutal: lance(*opts)
    controle(nom)
RC, NON = 'alter database E set read_committed_snapshot on; alter database E set allow_snapshot_isolation on', 'alter database E set read_committed_snapshot off'
manche('versions de lignes', RC, avec=(lecteur, instantane)); manche('versions, cache de 6 Mo', 'select 1', ('--memoire_max_mo=6',), avec=(lecteur, instantane)); manche('verrous, cache de 6 Mo', NON, ('--memoire_max_mo=6',))
for i in range(3): manche(f'arrêt brutal {i + 1}', RC if i % 2 else NON, ('--memoire_max_mo=8',), True)
# ---- qui attend qui ?
w.terminate(); w.wait(); lance('--memoire_max_mo=200'); c = cx(); q(c, 'create table Gros(id int primary key, g int, v varchar(20)); insert Gros select value, value % 5000, value from generate_series(1, 300000)'); q(c, 'checkpoint')
def pendant(long, court, n=20):
    k = cx(); r = []; f = threading.Thread(target=lambda: r.append(q(k, long))); t0 = time.time(); f.start(); time.sleep(.3); m = 0; c = cx()
    for _ in range(n): t = time.time(); q(c, court); m = max(m, time.time() - t)
    vivant = f.is_alive(); f.join(); return m, vivant, time.time() - t0
LENT = "select count(*) from Gros a join Gros b on a.g = b.g where cast(a.v as int) + cast(b.v as int) < 0 option (maxdop 1)"
m, v, t = pendant(LENT, 'update C1 set solde = solde where id = 5; insert Commun(qui, no) select 99, isnull(max(no), 0) + 1 from Commun where qui = 99'); vu(f'une longue lecture ne retient pas les écritures ailleurs ({m * 1000:.0f} ms sur {t:.1f} s)', v and m < .5, (m, v, t))
m, v, t = pendant("update Gros set v = replicate('9', 1 + (select count(*) from generate_series(1, 40) s where s.value < id % 10)) where id < 150000", 'select sum(solde) from C2; update C3 set solde = solde where id = 7'); vu(f'une longue écriture ne retient pas les autres tables ({m * 1000:.0f} ms sur {t:.1f} s)', v and m < .5, (m, v, t))
k = cx(); q(k, 'begin tran; update C0 set solde = solde where id = 1'); a = cx(); b = cx(); f = threading.Thread(target=lambda: q(a, 'update C0 set solde = solde where id = 1')); f.start(); time.sleep(.3); t = time.time(); q(b, 'update C0 set solde = solde where id = 2; select count(*) from Gros'); e = time.time() - t; q(k, 'rollback'); f.join(20); vu('une ligne verrouillée ne retient que ceux qui la veulent', e < .5 and not f.is_alive(), e)
# ---- sauvegardes en boucle contre des transactions sur trois tables, prises dans un ordre constant : personne ne doit être victime d'un interblocage
c = cx()
for x in 'ZXY': q(c, f'create table V{x}(id int primary key, v int); insert V{x} select value, 0 from generate_series(1, 50)')
er = []; nb = [0, 0]; fin = time.time() + DUREE
def trois(i):
    k = cx(); r = random.Random(i)
    while time.time() < fin:
        try: q(k, 'begin tran;' + ''.join(f'update V{x} set v = v + 1 where id = {r.randrange(1, 51)};' for x in 'XYZ') + 'commit'); nb[0] += 1
        except pymssql.Error as e: er.append(str(e)[:200])
def sauve(j):
    k = cx()
    while time.time() < fin:
        try: q(k, f"backup database E to disk = '{D}/boucle{j}' with init"); nb[1] += 1; time.sleep(.1 * j)
        except pymssql.Error as e: er.append('sauvegarde ' + str(e)[:200])
th = [threading.Thread(target=trois, args=(i,)) for i in range(8)] + [threading.Thread(target=sauve, args=(j,)) for j in (1, 2)]; [t.start() for t in th]; [t.join() for t in th]
vu(f'{nb[1]} sauvegardes pendant {nb[0]} transactions sur trois tables : aucun interblocage', not er and nb[0] > 20 and nb[1] > 1, (nb, len(er), er[:2]))
vu('... et rien de perdu', q(c, 'select ' + '+'.join(f'(select sum(v) from V{x})' for x in 'XYZ'))[0][0] == 3 * nb[0], nb)
print(ok, 'réussis,', ko, 'échecs'); w.kill(); sys.exit(ko > 0)
