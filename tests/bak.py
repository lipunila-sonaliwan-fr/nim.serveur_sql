#!/usr/bin/env python3
"""Lecture des sauvegardes .bak de SQL Server.

    python3 tests/bak.py SERVEUR [graine] [FICHIER.bak ...]

Sans fichier, seuls les refus sont essayés : aucun .bak n'est joint au projet.
Avec des fichiers : en-tête, vérification, restauration, comptes de lignes,
puis des copies abîmées au hasard, que le serveur doit refuser sans tomber."""
import os, random, shutil, struct, subprocess, sys, tempfile, time
import pymssql

srv = sys.argv[1]; reste = sys.argv[2:]
graine = int(reste.pop(0)) if reste and reste[0].isdigit() else 1
alea = random.Random(graine)
port = 14371
D = tempfile.mkdtemp(prefix="bak-")
ok = ko = 0

def dit(q, bien, detail=""):
    global ok, ko
    if bien: ok += 1
    else: ko += 1; print("ÉCHEC", q, str(detail)[:300])

p = subprocess.Popen([srv, "--dossier=" + D + "/d", "--mot_de_passe=Test-1234", "--port=%d" % port],
                     stdout=open(D + "/journal", "w"), stderr=subprocess.STDOUT)
for _ in range(100):
    try: c = pymssql.connect("127.0.0.1", "sa", "Test-1234", port=port, autocommit=True, timeout=300); break
    except Exception: time.sleep(.1)

def fait(q, lignes=False):
    """(numéro d'erreur ou 0, lignes ou texte)"""
    k = c.cursor()
    try:
        k.execute(q)
        return 0, (k.fetchall() if lignes and k.description else [])
    except pymssql.Error as e:
        a = e.args[0]
        return (a[0], a[1]) if isinstance(a, tuple) else (a, e.args[-1])

def ecrit(nom, b):
    f = os.path.join(D, nom); open(f, "wb").write(b); return f

# ce qui n'est pas une sauvegarde
for nom, b in (("vide.bak", b""), ("court.bak", b"TAPE" + b"\0" * 60), ("texte.bak", b"bonjour " * 2000),
               ("zeros.bak", b"TAPE" + b"\0" * 100000), ("hasard.bak", b"TAPE" + alea.randbytes(200000)),
               ("compresse.bak", b"MSSQLBAK" + alea.randbytes(200000))):
    f = ecrit(nom, b)
    for q in ("restore headeronly from disk='%s'", "restore verifyonly from disk='%s'", "restore database refus from disk='%s'"):
        e, m = fait(q % f, True)
        dit(nom + " " + q[:18], e != 0, m)
dit("aucune base créée", fait("select count(*) from sys.databases where name='refus'", True)[1][0][0] == 0)
dit("fichier absent", fait("restore database refus from disk='%s/rien.bak'" % D)[0] != 0)

for f in reste:
    n = os.path.basename(f)
    e, l = fait("restore headeronly from disk='%s'" % f, True); dit(n + " en-tête", e == 0 and len(l) >= 1, l)
    e, l = fait("restore filelistonly from disk='%s'" % f, True); dit(n + " fichiers", e == 0 and len(l) >= 1, l)
    e, l = fait("restore verifyonly from disk='%s'" % f); dit(n + " vérification", e == 0, l)
    e, l = fait("restore database [e1] from disk='%s'" % f); dit(n + " restauration", e == 0, l)
    if e: continue
    T = fait("select '['+s.name+'].['+t.name+']' from e1.sys.tables t join e1.sys.schemas s on s.schema_id=t.schema_id", True)[1]
    somme = 0
    for (t,) in T:
        e, l = fait("select count_big(*), checksum_agg(checksum(*)) from e1." + t, True)
        if e: e, l = fait("select count_big(*) from e1." + t, True)
        dit(n + " lecture " + t, e == 0, l); somme += l[0][0] if e == 0 else 0
    e, l = fait("restore database [e1] from disk='%s'" % f); dit(n + " refus sans REPLACE", e == 3159 or e != 0, l)
    e, l = fait("restore database [e1] from disk='%s' with replace" % f); dit(n + " REPLACE", e == 0, l)
    e, l = fait("dbcc checkdb('e1')"); dit(n + " CHECKDB", e == 0, l)
    print("%s : %d tables, %d lignes" % (n, len(T), somme))
    fait("drop database e1")
    b = open(f, "rb").read()
    if len(b) > 40_000_000: continue
    refus = passe = 0
    for i in range(40):
        x = bytearray(b); genre = i % 4
        if genre == 0: x = x[:alea.randrange(4096, len(x))]
        elif genre == 1:
            for _ in range(alea.choice((1, 20, 400))): x[alea.randrange(len(x))] = alea.randrange(256)
        elif genre == 2:
            a = alea.randrange(len(x) - 9000); x[a:a + 8192] = bytes(8192)
        else:
            a = alea.randrange(len(x) - 9000); x[a:a + 600] = alea.randbytes(600)
        g = ecrit("abime.bak", bytes(x))
        for o in ("", " with no_checksum", " with continue_after_error"):
            e, l = fait("restore database [e2] from disk='%s'%s" % (g, o))
            if p.poll() is not None: break
            refus += e != 0; passe += e == 0
            if e == 0: fait("drop database e2")
            elif fait("select db_id('e2')", True)[1] != [(None,)]: dit(n + " base laissée après un refus", False, l)
        if p.poll() is not None:
            dit("%s : le serveur est tombé (copie %d)" % (n, i), False); shutil.copy(g, "/tmp/tombe.bak"); break
    print("%s abîmé : %d refus, %d restaurations" % (n, refus, passe))
    if p.poll() is not None: break
dit("le serveur répond encore", p.poll() is None and fait("select 1", True)[1] == [(1,)])
p.terminate(); p.wait()
print("%d vérifications, %d échecs" % (ok, ko))
shutil.rmtree(D, ignore_errors=True)
sys.exit(ko != 0)
