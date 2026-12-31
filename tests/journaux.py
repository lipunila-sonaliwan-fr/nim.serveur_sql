# Suites de sauvegardes : différentielles, journal, retour à un instant : python3 tests/journaux.py SERVEUR [graine]
import sys, time, random, subprocess, tempfile, os, signal, threading, shutil, pymssql
EXE = sys.argv[1] if len(sys.argv) > 1 else "bin/serveur"; random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 1); PORT = 14377; D = tempfile.mkdtemp(); S = tempfile.mkdtemp()
p = None
def lance():
    global p
    p = subprocess.Popen([EXE, "--dossier=" + D, "--mot_de_passe=Test-1234", "--port=%d" % PORT, "--dossier_sauvegardes=" + S], stdout=subprocess.DEVNULL, stderr=open("/tmp/journaux.err", "a"))
    for _ in range(100):
        time.sleep(.1)
        try: pymssql.connect("127.0.0.1", "sa", "Test-1234", port=PORT).close(); return
        except pymssql.Error: pass
def arrete(fort=False): p.send_signal(signal.SIGKILL if fort else signal.SIGTERM); p.wait()
def con(db="master"): return pymssql.connect("127.0.0.1", "sa", "Test-1234", db, port=PORT, autocommit=True).cursor()
ok = ko = 0
def dit(n, b, x=""):
    global ok, ko
    if b: ok += 1
    else: ko += 1; print("ECHEC", n, str(x)[:600])
def q(k, s):
    for i in range(50):                          # une connexion fermée met parfois un instant à libérer sa base
        try: k.execute(s); break
        except pymssql.Error as e:
            if e.args[0] != 3101 or i == 49: raise
            time.sleep(.1)
    return k.fetchall() if k.description else None
def erreur(n, k, s, num):
    try: q(k, s); dit(n, False, "aucune erreur")
    except pymssql.Error as e: dit(n, e.args[0] == num, e.args)
def image(db):
    k = con(db); r = {}
    for (n,) in q(k, "select schema_name(schema_id) + '.' + name from sys.tables order by 1"): r[n] = sorted(map(repr, q(k, "select * from " + n)))
    r["objets"] = q(k, "select name, type from sys.objects where type in ('U','V','P','TR','SO','PK','UQ','F') order by 1, 2")
    r["index"] = q(k, "select object_name(object_id), name, is_unique from sys.indexes where object_id > 100 and name is not null and object_schema_name(object_id) <> 'sys' order by 1, 2")
    r["droits"] = q(k, "select permission_name, object_name(major_id), user_name(grantee_principal_id) from sys.database_permissions where class = 1 and major_id > 0 order by 1, 2, 3")
    return r
def pareil(n, a, b):
    d = [x for x in a if a[x] != b.get(x)] + [x for x in b if x not in a]
    dit(n, not d, [(x, [y for y in a.get(x, []) if y not in b.get(x, [])][:2], [y for y in b.get(x, []) if y not in a.get(x, [])][:2], len(a.get(x, [])), len(b.get(x, []))) for x in d])
import atexit; atexit.register(lambda: p.poll() is None and p.kill())
lance(); m = con()
q(m, "create database src"); k = con("src")
q(k, "create table t(id int identity primary key, a int, s varchar(50), index ia(a)); create table u(x int, y decimal(9,2)); create user lui without login; create sequence sq start with 5")
erreur("journal en récupération simple", m, "backup log src to disk = 'l0'", 4208)
q(m, "alter database src set recovery full"); dit("modèle", q(m, "select recovery_model_desc from sys.databases where name = 'src'") == [("FULL",)])
erreur("journal sans complète", m, "backup log src to disk = 'l0'", 4214); erreur("différentielle sans complète", m, "backup database src to disk = 'd0' with differential", 3035)
def hasard(n):
    for _ in range(n):
        try: q(k, random.choice(["insert t(a, s) select value %% 97, replicate('s', value %% 40) from generate_series(1, %d)" % random.choice([5, 300, 9000]), "update t set a = a + 1 where id %% %d = 1" % random.randint(3, 900), "delete t where id %% %d = 2" % random.randint(3, 700),
            "insert u(x, y) select value, value / 7.0 from generate_series(1, 2000)", "delete u where x %% %d = 0" % random.randint(2, 9), "begin tran insert t(a, s) select value, 'annulé' from generate_series(1, 700) rollback", "begin tran update t set s = 'x' where a = 5 save tran p delete t where a = 6 rollback tran p insert u(x, y) values(-1, 2) commit",
            "truncate table u", "select next value for sq", "checkpoint", "drop table if exists v; create table v(i int primary key, z nvarchar(20)); insert v select value, N'é' from generate_series(1, 500)", "drop table if exists v; select id, a into v from t where a < 9",
            "create or alter proc pr as select %d n" % random.randint(1, 999), "alter table u add c%d int null" % random.randint(1, 10**6), "drop view if exists vu; exec('create view vu as select count(*) n from t')", "grant select on t to lui", "revoke select on t to lui", "create index iu%d on u(x)" % random.randint(1, 10**6), "insert src.dbo.t(a) values(1); insert autre.dbo.z values(1)", "alter index ia on t rebuild"]))
        except pymssql.Error as e: dit("écriture", False, e.args)
q(m, "create database autre; create table autre.dbo.z(i int)")
hasard(12); q(m, "backup database src to disk = 'pleine'"); im = [image("src")]; etapes = ["pleine"]
for i in range(1, 7):
    hasard(14)
    if i == 3: arrete(True); lance(); m = con(); k = con("src")
    if i == 5: arrete(); lance(); m = con(); k = con("src")
    if i == 4: q(m, "backup database src to disk = 'diff4' with differential"); q(m, "backup database src to disk = 'copie4' with copy_only"); im4 = image("src")
    q(m, "backup log src to disk = 'journal%d'" % i); im.append(image("src"))
hasard(3); q(m, "backup database src to disk = 'diff6' with differential"); im6 = image("src"); q(m, "backup log src to disk = 'journal7'")
taille = lambda x: sum(os.path.getsize(os.path.join(S, x, f)) for f in os.listdir(os.path.join(S, x)))
dit("historique", q(m, "select type, count(*) from msdb.dbo.backupset group by type order by 1") == [("D", 2), ("I", 2), ("L", 7)], q(m, "select type, count(*) from msdb.dbo.backupset group by type order by 1"))
h = q(m, "restore headeronly from disk = 'journal2'")[0]; dit("en-tête", h[2] == 2, h)
q(m, "restore verifyonly from disk = 'journal2'; restore verifyonly from disk = 'diff6'")
# chaque point de la suite
for n in range(0, 7):
    q(m, "restore database cop from disk = 'pleine' with %s, replace" % ("norecovery" if n else "recovery"))
    if n:
        erreur("base fermée", m, "use cop", 927); erreur("base fermée 2", m, "select * from cop.dbo.t", 927)
        dit("état", q(m, "select state_desc from sys.databases where name = 'cop'") == [("RESTORING",)])
    for j in range(1, n + 1):
        if n == 6 and j == 4: arrete(); lance(); m = con(); k = con("src")
        q(m, "restore log cop from disk = 'journal%d' with %s" % (j, "norecovery" if j < n or n % 2 else "recovery"))
    if n % 2: q(m, "restore database cop with recovery")
    pareil("suite jusqu'à %d" % n, im[n], image("cop"))
q(m, "restore database cop from disk = 'pleine' with norecovery, replace"); erreur("journal trop récent", m, "restore log cop from disk = 'journal2' with norecovery", 4305)
q(m, "restore log cop from disk = 'journal1' with norecovery"); erreur("différentielle après journal", m, "restore database cop from disk = 'diff4'", 3136)
q(m, "restore database cop from disk = 'pleine' with norecovery"); q(m, "restore database cop from disk = 'diff4' with norecovery"); erreur("journal trop ancien", m, "restore log cop from disk = 'journal2' with norecovery", 4326)
q(m, "restore log cop from disk = 'journal4' with norecovery; restore log cop from disk = 'journal5'"); pareil("différentielle puis journaux", im[5], image("cop"))
q(m, "restore database cop from disk = 'pleine' with norecovery, replace; restore database cop from disk = 'diff6'"); pareil("différentielle 6", im6, image("cop"))
q(m, "restore database cop from disk = 'copie4' with norecovery, replace; restore log cop from disk = 'journal4'"); pareil("copie puis journal", im[4], image("cop"))
kc = con("cop"); q(kc, "insert t(a, s) values(1, 'neuf'); update t set a = 3 where id = (select max(id) from t)"); dit("base ouverte utilisable", q(kc, "select a from t where s = 'neuf'") == [(3,)]); del kc
arrete(True); lance(); m = con(); k = con("src"); dit("base ouverte après arrêt", q(con("cop"), "select a from t where s = 'neuf'") == [(3,)])
# retour à un instant, à une marque
q(m, "backup database src to disk = 'b2' with init"); q(k, "create table h(i int)"); inst = []
for i in range(6): q(k, "insert h values(%d)" % i); time.sleep(.06); inst.append(q(k, "select convert(varchar(30), sysdatetime(), 121)")[0][0]); time.sleep(.06)
q(k, "begin tran avant with mark 'essai'; insert h values(100); commit; insert h values(101)"); q(m, "backup log src to disk = 'b2l1'"); q(k, "insert h values(102)"); q(m, "backup log src to disk = 'b2l2'")
for i in (0, 3, 5):
    q(m, "restore database cop from disk = 'b2' with norecovery, replace; restore log cop from disk = 'b2l1' with recovery, stopat = '%s'" % inst[i]); dit("instant %d" % i, q(m, "select max(i), count(*) from cop.dbo.h") == [(i, i + 1)], q(m, "select max(i), count(*) from cop.dbo.h"))
for mot, v in (("stopatmark", 100), ("stopbeforemark", 5)):
    q(m, "restore database cop from disk = 'b2' with norecovery, replace; restore log cop from disk = 'b2l1' with recovery, %s = 'avant'" % mot); dit(mot, q(m, "select max(i) from cop.dbo.h") == [(v,)], q(m, "select max(i) from cop.dbo.h"))
q(m, "restore database cop from disk = 'b2' with norecovery, replace; restore log cop from disk = 'b2l1' with recovery, stopat = '2999-01-01'"); erreur("instant pas encore atteint", m, "use cop", 927); q(m, "restore log cop from disk = 'b2l2' with recovery"); dit("suite finie", q(m, "select max(i) from cop.dbo.h") == [(102,)])
q(m, "restore database cop from disk = 'b2' with norecovery, replace; restore log cop from disk = 'b2l1' with norecovery"); erreur("instant trop tôt", m, "restore log cop from disk = 'b2l2' with stopat = '2001-01-01'", 4338)
q(m, "drop database cop")
# autre serveur
arrete(); D0 = D; D = tempfile.mkdtemp(); lance(); m = con(); q(m, "restore database cop from disk = 'pleine' with norecovery")
for j in range(1, 7): q(m, "restore log cop from disk = 'journal%d' with norecovery" % j)
q(m, "restore database cop with recovery"); pareil("autre serveur", im[6], image("cop")); arrete(); D = D0; lance(); m = con(); k = con("src")
# pendant que d'autres écrivent
q(k, "create table cc(i int identity primary key, g int, v int)"); q(m, "backup database src to disk = 'c0' with init"); stop = False; fautes = []
def ecrit(g):
    z = con("src"); r = random.Random(g)
    while not stop:
        try: q(z, "begin tran; insert cc(g, v) values(%d, 1); insert cc(g, v) values(%d, -1); %s" % (g, g, "commit" if r.random() < .8 else "rollback"))
        except pymssql.Error as e: fautes.append(e.args)
fs = [threading.Thread(target=ecrit, args=(g,)) for g in range(4)]; [f.start() for f in fs]
for i in range(1, 6): time.sleep(.4); q(m, "backup log src to disk = 'c%d'" % i); (i == 3 and q(m, "checkpoint"))
stop = True; [f.join() for f in fs]; dit("écritures pendant les sauvegardes", not fautes, fautes[:2]); q(m, "backup log src to disk = 'c6'")
q(m, "restore database cop from disk = 'c0' with norecovery")
for i in range(1, 7): q(m, "restore log cop from disk = 'c%d' with norecovery" % i)
q(m, "restore database cop with recovery"); dit("transactions entières", q(m, "select sum(v), count(*) from cop.dbo.cc") == [(0, q(m, "select count(*) from src.dbo.cc")[0][0])]); pareil("écritures à plusieurs", image("src"), image("cop"))
# le journal n'est gardé que le temps utile
q(m, "backup log src to disk = 'c7'; checkpoint"); n1 = len([f for f in os.listdir(D) if f.endswith(".wal")]); q(m, "alter database src set recovery simple; checkpoint"); n2 = len([f for f in os.listdir(D) if f.endswith(".wal")]); dit("journaux effacés", n2 == 1 and n1 <= 3, (n1, n2)); erreur("suite rompue", m, "backup log src to disk = 'z'", 4208)
q(m, "alter database src set recovery full"); erreur("suite à recommencer", m, "backup log src to disk = 'z'", 4214)
# journal abîmé
f = os.path.join(S, "journal1", "journal.parquet"); b = bytearray(open(f, "rb").read()); b[len(b) // 2] ^= 255; open(f, "wb").write(b); q(m, "restore database cop from disk = 'pleine' with norecovery, replace")
try: q(m, "restore log cop from disk = 'journal1'"); dit("journal abîmé", False)
except pymssql.Error as e: dit("journal abîmé", e.args[0] in (3189, 3241), e.args)
print("complète %d Ko, différentielle %d Ko" % (taille("b2") // 1024, taille("diff4") // 1024)); arrete(); print(ok, "réussis,", ko, "échecs"); [shutil.rmtree(x, True) for x in (D, S)]; sys.exit(ko > 0)
