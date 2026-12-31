# Lignes envoyées au fil du calcul : python3 tests/flot.py SERVEUR [graine]
import socket, struct, sys, time, threading, random, subprocess, tempfile, pymssql
EXE = sys.argv[1] if len(sys.argv) > 1 else "bin/serveur"; random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 1); PORT = 14330
p = subprocess.Popen([EXE, "--dossier=" + tempfile.mkdtemp(), "--mot_de_passe=Test-1234", "--port=%d" % PORT], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1.5)
def con(auto=True): return pymssql.connect("127.0.0.1", "sa", "Test-1234", port=PORT, autocommit=auto)
def u(s): return s.encode("utf-16le")
class Brut:
    "client TDS minimal : rend les octets reçus, et s'ils sont complets"
    def __init__(s):
        s.s = socket.create_connection(("127.0.0.1", PORT))
        s.env(0x12, bytes([0,0,11,0,6,1,0,17,0,1,255]) + b"\x0f\0\0\0\0\0\2"); s.lire()
        ch = ["poste", "sa", "Test-1234", "brut", "", "", "brut", "", "master"]; pwd = bytes(((b<<4|b>>4)&255)^0xA5 for b in u(ch[2])); tab = b""; corps = b""
        for k, x in enumerate(ch):
            b = pwd if k == 2 else u(x); tab += struct.pack("<HH", 94+len(corps), len(b)//2); corps += b
        tab += b"\0"*6 + struct.pack("<HH", 94+len(corps), 0)*3 + b"\0"*4
        t = struct.pack("<IIIIIBBBBiI", 0x74000004, 4096, 7, 1, 0, 0, 0, 0, 0, 0, 0) + tab + corps; s.env(0x10, struct.pack("<I", len(t)+4) + t); s.lire()
    def env(s, t, b): s.s.sendall(struct.pack(">BBHHBB", t, 1, len(b)+8, 0, 1, 0) + b)
    def lire(s, attente=2):
        s.s.settimeout(attente); d = []
        def exact(n):
            m = b""
            while len(m) < n:
                x = s.s.recv(n - len(m))
                if not x: raise EOFError
                m += x
            return m
        try:
            while True:
                h = exact(8); d.append(exact(struct.unpack(">H", h[2:4])[0] - 8))
                if h[1] & 1: return b"".join(d), True
        except socket.timeout: return b"".join(d), False
        except EOFError: return b"".join(d), None
    def lot(s, q, attente=2): s.env(1, struct.pack("<IIHQI", 22, 18, 2, 0, 1) + u(q)); return s.lire(attente)
ok = ko = 0
def dit(n, b, x=""):
    global ok, ko
    if b: ok += 1
    else: ko += 1; print("ECHEC", n, x)
q = con().cursor()
def tout(s, k=None): k = k or q; k.execute(s); return k.fetchall() if k.description else None
def marques(d): return [i for i in range(1, 1001) if any(x + struct.pack("<i", 7000000 + i) in d for x in (b"\xd1\x04", b"\xd1"))]
tout("create table f(id int, v varchar(20)); insert f select 7000000 + value, cast(value as varchar(20)) from generate_series(1, 1000); create table g(id int primary key, v varchar(20)); insert g select 7000000 + value, iif(value = 700, 'x', '1') from generate_series(1, 1000)")
# ce qui précède une ligne verrouillée est reçu, le reste arrive ensuite
w = con(False); wc = w.cursor(); wc.execute("update f set v = 'neuf' where id = 7000900")
b = Brut(); d, fini = b.lot("select id, v from f"); dit("lignes avant le verrou", fini is False and marques(d) == list(range(1, 900)), (fini, len(marques(d)))); w.rollback()
d, fini = b.lire(); dit("lignes après le verrou", fini and marques(d) == list(range(900, 1001)), (fini, len(marques(d))))
wc.execute("update f set v = 'neuf' where id = 7000900"); d, fini = b.lot("select id from f where id < 7000500"); dit("verrou hors de la recherche", fini and len(marques(d)) == 499); d, fini = b.lot("set lock_timeout 100 select id from f"); dit("délai dépassé", fini and len(marques(d)) == 899 and b"\xaa" in d[-200:], len(marques(d))); w.rollback()
# ce qui précède un calcul impossible aussi
for s, n in [("select id, cast(v as int) from g", 699), ("select id, cast(v as int) from g order by id", 699), ("select id from g where cast(v as int) = 1", 699), ("select id, cast(v as int) from g order by id desc", 0), ("select id, 1 / (id - 7000001) from f", 0)]:
    d, fini = b.lot(s); dit(s, fini and marques(d) == list(range(1, n + 1)) and d[0] == 0x81 and b"\xaa" in d[-300:], (fini, len(marques(d)), d[:20]))
dit("TRY", b.lot("begin try select id, cast(v as int) from g end try begin catch select error_number() end catch")[0].count(b"\x81\x01\0") == 1)
# mêmes lignes et même ordre qu'en une fois
tout("create table h(id int identity primary key, a int, b int, s varchar(30), index ia(a))")
for _ in range(6): tout("insert h(a, b, s) select (value * 7919) % 50, iif(value % 7 = 0, null, value % 13), replicate('z', value % 29) from generate_series(1, " + str(random.choice([300, 5000, 20000])) + ")")
tout("delete h where id % 11 = 3; update h set s = 'maj' where id % 17 = 5")
for _ in range(60):
    cs = random.sample(["id", "a", "b", "s", "a + isnull(b, 0) x", "upper(s) y", "cast(b as varchar(5)) z", "case when b > 5 then s else 'n' end k"], random.randint(1, 4)); m = random.choice(["", "", "a = 7", "b is null", "s like 'zz%' and a > 20", "id between 100 and 4000", "a in (1, 2, 3)", "b = 5", "len(s) = 4"]); o = random.choice(["", " order by id"])
    r = tout("select %s from h%s%s" % (", ".join(cs), " where " + m if m else "", o)); t = tout("select top (100000000) %s from h%s%s" % (", ".join(cs), " where " + m if m else "", o))
    dit("%s | %s | %s" % (cs, m, o), (r == t) if o else sorted(map(repr, r)) == sorted(map(repr, t)), (len(r), len(t)))
# on écrit pendant que le client lit lentement ; mémoire bornée
tout("create table l(id int primary key, a int, s varchar(200)); insert l select value, 0, replicate('s', 180) from generate_series(1, 400000)")
b = Brut(); b.env(1, struct.pack("<IIHQI", 22, 18, 2, 0, 1) + u("select * from l")); time.sleep(.8)
t0 = time.time(); tout("update l set a = 1 where id = 399999; insert l values(400001, 5, 'n'); delete l where id = 399998; begin tran update l set a = 2 where id = 5 commit"); dt = time.time() - t0
d, fini = b.lire(20); dit("écritures pendant une lecture", dt < 1 and fini and d.count(b"s" * 180) == 399999, (dt, fini, d.count(b"s" * 180), d[-150:]))
arret = False; fautes = []
def ecrire(g):
    k = con().cursor(); r = random.Random(g)
    while not arret:
        try: tout(r.choice(["update l set a = a + 1 where id = %d", "delete l where id = %d", "insert l select 500000 + abs(checksum(newid())) % 100000000, %d, 'n'", "begin tran update l set a = 3 where id = %d rollback", "update l set s = replicate('s', 180) where id between %d and 9000"]).replace("%d", str(r.randint(1, 390000))), k)
        except pymssql.Error as e:
            if e.args[0] not in (2627, 1205): fautes.append(e.args)
fs = [threading.Thread(target=ecrire, args=(i,)) for i in range(3)]; [f.start() for f in fs]
for i in range(12):
    r = tout("select id, a, s from l where a >= 0"); ids = [x[0] for x in r]; dit("lecture pendant des écritures %d" % i, len(ids) == len(set(ids)) and all(x[2] in ("s" * 180, "n") for x in r), len(ids))
arret = True; [f.join() for f in fs]; dit("écritures sans faute", not fautes, fautes[:3])
# la table change de forme, est vidée ou supprimée pendant une lecture : une erreur ou une fin propre, jamais un arrêt
for s in ["alter table l add z int", "truncate table l", "drop table l"]:
    b = Brut(); b.env(1, struct.pack("<IIHQI", 22, 18, 2, 0, 1) + u("select * from l")); time.sleep(.5); tout(s); d, fini = b.lire(20); dit(s, fini and p.poll() is None, fini)
    if s[0] == "t": tout("insert l(id, a, s) select value, 0, replicate('s', 180) from generate_series(1, 300000)")
dit("serveur vivant", tout("select count(*) from f") == [(1000,)]); p.terminate(); print(ok, "réussis,", ko, "échecs"); sys.exit(ko > 0)
