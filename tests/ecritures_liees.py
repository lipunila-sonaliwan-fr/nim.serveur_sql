# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Écritures qui en entraînent d'autres : déclencheurs, cascades, tables temporelles, séquences, INSERT … EXEC, files d'attente avec UPDLOCK,
isolations strictes, et plusieurs sessions dans la même table. Tout doit rester exact, et ne retenir que ce qui se croise.
Lance son propre serveur, port 14429.   python3 tests/ecritures_liees.py [exécutable] [graine] [secondes par manche]"""
import atexit, os, random, subprocess, sys, tempfile, threading, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; G = int(sys.argv[2]) if len(sys.argv) > 2 else 1; DUREE = float(sys.argv[3]) if len(sys.argv) > 3 else 8
P = 14429; D = tempfile.mkdtemp(prefix='lie'); ok = ko = 0; w = None; atexit.register(lambda: w.kill())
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
    else: ko += 1; print('ÉCHEC', t, str(d)[:500], flush=True)
lance(); c = cx('master'); q(c, 'create database E'); c = cx()
# ---- les déclencheurs des tables atteintes par cascade
q(c, "create table G1(id int primary key); create table G2(id int primary key, p int references G1(id) on delete cascade on update cascade); create table G3(id int primary key, p int null references G2(id) on delete set null); create table J(n int identity, qui varchar(20), quoi varchar(200))")
for t in ('G1', 'G2', 'G3'):
    q(c, f"create trigger {t}s on {t} after delete as insert J(qui, quoi) select '{t} del', string_agg(cast(id as varchar(9)), ',') within group (order by id) from deleted")
    q(c, f"create trigger {t}m on {t} after update as insert J(qui, quoi) select '{t} maj', (select string_agg(concat(id, ''), ',') within group (order by id) from inserted) + case when update(id) then ' id' else '' end")
q(c, "insert G1 values (1), (2); insert G2 values (10, 1), (11, 1), (20, 2); insert G3 values (100, 10), (101, 11), (200, 20)")
q(c, 'delete G1 where id = 1'); r = q(c, 'select qui, quoi from J order by n'); vu('cascade : déclencheurs du plus lointain à la cible', r == [('G3 maj', '100,101'), ('G2 del', '10,11'), ('G1 del', '1')] or r == [('G3 maj', '100'), ('G3 maj', '101'), ('G2 del', '10,11'), ('G1 del', '1')], r)
q(c, 'delete J; update G1 set id = 3 where id = 2'); r = q(c, 'select qui, quoi from J order by n'); vu('cascade de mise à jour', r == [('G2 maj', '20'), ('G1 maj', '3 id')], r); vu('... la clé a suivi', q(c, 'select p from G2') == [(3,)])
q(c, "delete J; create trigger non on G3 after update as if exists (select 1 from inserted where p is null) begin raiserror('interdit', 16, 1); rollback end")
try: q(c, 'delete G1'); r = 'aucune erreur'
except pymssql.Error as e: r = str(e)
vu('un déclencheur atteint par cascade peut tout annuler', 'interdit' in r and q(c, 'select (select count(*) from G1), (select count(*) from G2), (select count(*) from J)') == [(1, 1, 0)], r); q(c, 'drop trigger non')
# ---- le décor des manches
q(c, "create table Art(id int primary key, stock int not null, maj int not null default 0, constraint ks check(stock > -100000)); insert Art(id, stock) select value, 0 from generate_series(1, 60)")
q(c, "create table Mvt(id int identity primary key, art int not null references Art(id), qte int not null, qui int); create index im on Mvt(art)")
q(c, "create table Trace(id bigint primary key, art int, qte int, q int)"); q(c, "create sequence dbo.Num as bigint start with 1")
q(c, "create procedure dbo.tracer @a int, @x int, @i int as insert Trace(id, art, qte, q) values (next value for dbo.Num, @a, @x, @i)")
q(c, """create trigger tm on Mvt after insert, delete as begin set nocount on;
 update a set stock += d.s, maj += 1 from Art a join (select art, sum(s) s from (select art, qte s from inserted union all select art, -qte from deleted) z group by art) d on d.art = a.id;
 if exists (select 1 from inserted where qte = 13) begin declare @a int, @x int, @i int; declare z cursor local fast_forward for select art, qte, qui from inserted where qte = 13; open z; fetch next from z into @a, @x, @i; while @@fetch_status = 0 begin exec dbo.tracer @a, @x, @i; fetch next from z into @a, @x, @i end; close z; deallocate z end end""")
q(c, "create table Cmd(id int primary key, qui int, etat int default 0); create table Lig(id int identity primary key, cmd int references Cmd(id) on delete cascade, q int); create index il on Lig(cmd); create table Eff(cmd int, n int); create trigger tl on Lig after delete as insert Eff select cmd, count(*) from deleted group by cmd")
q(c, "create table Tarif(id int primary key, prix int, d1 datetime2 generated always as row start, d2 datetime2 generated always as row end, period for system_time(d1, d2)) with (system_versioning = on (history_table = dbo.TarifH)); insert Tarif(id, prix) select value, 0 from generate_series(1, 30)")
q(c, "create table Fil(id int identity primary key, etat int not null default 0, qui int); create table Pris(id int primary key, qui int)")
q(c, "create table Gros(id int primary key, cat int not null, v int not null default 0, txt varchar(40)); insert Gros(id, cat, txt) select value, value % 50, concat('ligne ', value) from generate_series(1, 30000)")
q(c, "create procedure dbo.liste @i int as select art, qte + 1, @i from Mvt where qui = @i and qte between 1 and 3")
q(c, "create table Solde(id int primary key, v int); insert Solde values (1, 100), (2, 100)")
FAUTES = []; faits = {}; compte = {'gros': 0, 'tarif': 0, 'fil': 0}; verrou = threading.Lock(); brutal_ici = False
PERMIS = (1205, 3960, 1222)
def boucle(f, k0, fin):
    k = cx(); R = random.Random(G * 1000 + k0); n = 0
    while time.time() < fin:
        try: f(k, R, k0); n += 1
        except pymssql.Error as e:
            if e.args[0] in PERMIS:
                try: q(k, 'if @@trancount > 0 rollback; set transaction isolation level read committed')
                except pymssql.Error: k = cx()
            elif brutal_ici or e.args[0] in (0, 20017, 20047, 20003, 20009): return
            else: FAUTES.append((f.__name__, str(e)[:400])); return
        except Exception as e: FAUTES.append((f.__name__, repr(e)[:300])); return
    with verrou: faits[f.__name__] = faits.get(f.__name__, 0) + n
def plus(quoi, n):
    with verrou: compte[quoi] += n
def mouvement(k, R, i):
    r = R.random()
    if r < .6: q(k, f"insert Mvt(art, qte, qui) values ({R.randrange(1, 61)}, {R.choice([1, 2, 3, 13, -4])}, {i})")
    elif r < .7: q(k, f"insert Mvt(art, qte, qui) select value, 13, {i} from generate_series({R.randrange(1, 20)}, {R.randrange(20, 40)})")
    elif r < .85: q(k, f"delete Mvt where id in (select top 3 id from Mvt where qui = {i} order by id)")
    elif r < .92: q(k, f"begin tran; insert Mvt(art, qte, qui) values (7, 5, {i}); insert Mvt(art, qte, qui) values (8, 13, {i}); rollback")
    else: q(k, f"insert Mvt(art, qte, qui) exec dbo.liste {i}")
def commande(k, R, i):
    n = i * 100000 + R.randrange(400)
    if R.random() < .6: q(k, f"if not exists (select 1 from Cmd where id = {n}) begin insert Cmd(id, qui) values ({n}, {i}); insert Lig(cmd, q) select {n}, value from generate_series(1, 4) end")
    else: q(k, f"delete Cmd where qui = {i} and id % 7 = {R.randrange(7)}")
def tarif(k, R, i):
    c = k.cursor(); c.execute(f"update Tarif set prix = prix + 1 where id % {R.randrange(2, 9)} = 0"); plus('tarif', c.rowcount)
def depot(k, R, i): q(k, f"insert Fil(qui) select {i} from generate_series(1, {R.randrange(1, 5)})")
def retrait(k, R, i):
    # deux sessions ne doivent jamais prendre la même ligne : la clé primaire de Pris le dirait
    r = q(k, f"set nocount on; begin tran; declare @i int = (select top 1 id from Fil with (updlock, readpast, rowlock) where etat = 0 order by id); if @i is not null begin update Fil set etat = 1 where id = @i; insert Pris values (@i, {i}) end; commit; select @i")
def balaye(k, R, i):
    # sans index : les lignes se repèrent en partageant la table, puis se vérifient ; chaque ligne comptée une fois et une seule
    c = k.cursor(); r = R.random()
    if r < .4: c.execute(f"update Gros set v = v + 1 where cat = {R.randrange(50)} and id % 5 = {R.randrange(5)}"); plus('gros', c.rowcount)
    elif r < .7: a = R.randrange(50); c.execute(f"update Gros set v = v + 1, cat = {R.randrange(50)} where cat = {a} and txt like '%{R.randrange(10)}'"); plus('gros', c.rowcount)
    elif r < .9: c.execute(f"update Gros set v = v + 1 where id = {R.randrange(1, 30001)}"); plus('gros', c.rowcount)
    else: q(k, f"begin tran; update Gros set v = v + 1000 where cat = {R.randrange(50)}; rollback")
def strict(k, R, i):
    # SERIALIZABLE : v1 + v2 >= 0 tient toujours, même si chaque session ne regarde que la somme
    a = R.choice([1, 2]); q(k, f"set transaction isolation level serializable; begin tran; if (select sum(v) from Solde) >= 50 update Solde set v = v - 50 where id = {a} else update Solde set v = v + 50 where id = {a}; commit; set transaction isolation level read committed")
    s = q(k, 'select sum(v) from Solde with (readcommittedlock)')[0][0]
    if s < 0: FAUTES.append(('sérialisable', s))
def numeros(k, R, i): q(k, "select next value for dbo.Num; begin tran; insert Trace(id, q) values (next value for dbo.Num, -1); " + R.choice(['commit', 'rollback']))
def lecteur(k, R, i): q(k, "select count(*) from Mvt m join Art a on a.id = m.art; select count(*) from Tarif for system_time all; select cat, sum(v) from Gros group by cat; select count(*) from Lig l left join Cmd c on c.id = l.cmd")
def controle(t):
    k = subprocess.run(['bin/console', '-S', f'127.0.0.1,{P}', '-d', 'E', '-Q', 'dbcc checkdb'], env={**os.environ, 'SQLNIM_MDP': 'Test-1234'}, capture_output=True, text=True).stdout
    vu(t + ' : DBCC CHECKDB', ' 0 consistency errors' in k, k[-500:]); c = cx()
    vu(t + ' : le stock suit les mouvements', q(c, 'select count(*) from Art a where stock <> isnull((select sum(qte) from Mvt m where m.art = a.id), 0)') == [(0,)], q(c, 'select top 3 id, stock, (select sum(qte) from Mvt m where m.art = a.id) from Art a where stock <> isnull((select sum(qte) from Mvt m where m.art = a.id), 0)'))
    vu(t + ' : aucune ligne orpheline', q(c, 'select (select count(*) from Lig where cmd not in (select id from Cmd)), (select count(*) from Eff where n not between 1 and 4)') == [(0, 0)])
    vu(t + ' : file, chaque ligne prise une fois', q(c, 'select (select count(*) from Fil where etat = 1), (select count(*) from Pris), (select count(*) from Fil f join Pris p on p.id = f.id where etat = 1)')[0][0:3] == (lambda n: (n, n, n))(q(c, 'select count(*) from Pris')[0][0]))
    vu(t + ' : la séquence ne recule pas', q(c, 'select case when next value for dbo.Num > (select isnull(max(id), 0) from Trace) then 1 else 0 end') == [(1,)])
    s, h, v = q(c, 'select (select sum(prix) from Tarif), (select count(*) from TarifH), (select sum(v) from Gros)')[0]
    if brutal_ici: vu(t + ' : au moins tout ce qui a été confirmé', s >= compte['tarif'] and v >= compte['gros'], (s, v, compte)); compte.update(tarif=s, gros=v)
    else: vu(t + ' : aucune mise à jour perdue ni comptée deux fois', s == compte['tarif'] and v == compte['gros'], (s, v, compte))
    vu(t + ' : l\'historique est complet', h == s, (h, s))
def manche(nom, prepa, opts=(), brutal=False):
    global w, brutal_ici
    brutal_ici = brutal; w.terminate(); w.wait(); lance(*opts); q(cx('master'), prepa); FAUTES.clear(); faits.clear(); fin = time.time() + DUREE
    fs = [mouvement] * 3 + [commande, commande, tarif, tarif, depot, retrait, retrait, balaye, balaye, balaye, strict, strict, numeros, lecteur]; th = [threading.Thread(target=boucle, args=(f, i, fin)) for i, f in enumerate(fs)]
    [t.start() for t in th]
    if brutal: time.sleep(DUREE * .6); w.kill(); w.wait()
    for t in th: t.join(DUREE + 60)
    fige = any(t.is_alive() for t in th); vu(nom, not FAUTES and not fige, 'bloqué' if fige else FAUTES[:4]); print('      ', faits, flush=True)
    if fige: raise SystemExit(1)
    if brutal: lance(*opts)
    controle(nom)
RC, NON = 'alter database E set read_committed_snapshot on; alter database E set allow_snapshot_isolation on', 'alter database E set read_committed_snapshot off'
manche('versions de lignes', RC); manche('verrous', NON); manche('versions, cache de 6 Mo', RC, ('--memoire_max_mo=6',))
for i in range(2): manche(f'arrêt brutal {i + 1}', RC if i % 2 else NON, ('--memoire_max_mo=8',), True)
# ---- qui attend qui ?
brutal_ici = False; w.terminate(); w.wait(); lance('--memoire_max_mo=300'); c = cx()
q(c, 'create table Loin(id int primary key, g int, v varchar(20)); insert Loin select value, value % 1000, value from generate_series(1, 200000); create table Cible(id int identity primary key, a int); checkpoint')
LENT = "Loin a join Loin b on a.g = b.g where cast(a.v as int) + cast(b.v as int) < {} option (maxdop 1)"
def pendant(long, court, n=15):
    k = cx(); r = []; f = threading.Thread(target=lambda: r.append(q(k, long))); t0 = time.time(); f.start(); time.sleep(.25); m = 0; c = cx()
    for _ in range(n): t = time.time(); q(c, court); m = max(m, time.time() - t)
    vivant = f.is_alive(); f.join(); return m, vivant, time.time() - t0
def libre(t, long, court):
    m, v, d = pendant(long, court); vu(f'{t} ({m * 1000:.0f} ms sur {d:.1f} s)', v and m < .5, (m, v, d))
libre('un déclencheur ne retient pas les autres tables', 'select count(*) from ' + LENT.format(0), 'insert Mvt(art, qte, qui) values (1, 13, 99)')
libre('ni une cascade', 'select count(*) from ' + LENT.format(0), 'insert Cmd(id, qui) values (1, 1); insert Lig(cmd, q) values (1, 1); delete Cmd where id = 1')
libre('la source d\'un INSERT se calcule sans tenir la cible', 'insert Cible(a) select a.id from ' + LENT.format(9), 'insert Cible(a) values (1); select count(*) from Cible')
libre('chercher des lignes à modifier laisse lire et modifier la même table', "update Loin set g = 1 where " + ' and '.join(f"reverse(upper(v)) + v not like '%{i}%{j}%{i}%{j}%{i}%'" for i in range(10) for j in range(10) if i != j) + " and upper(reverse(v)) + v like '%88888888%'", 'update Loin set g = g where id = 5; select count(*) from Loin where id = 7')
print(ok, 'réussis,', ko, 'échecs'); w.kill(); sys.exit(ko > 0)
