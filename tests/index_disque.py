# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Index inversés et Lucene gardés dans donnees.sdb : redémarrages, arrêts brutaux, écritures au hasard, compactage, cache étroit.
Chaque réponse est comparée à une évaluation naïve, et DBCC CHECKDB compare tout l'index aux lignes.
python3 tests/index_disque.py [bin/serveur]"""
import atexit, os, random, signal, subprocess, sys, tempfile, time, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14391; D = tempfile.mkdtemp(prefix='idx'); W = {}
atexit.register(lambda: [w.kill() for w in W.values()])
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:700])
def lance(*o):
    W[0] = subprocess.Popen([X, f'--dossier={D}/d', '--mot_de_passe=Test-1234', f'--port={P}', '--ecriture_sure=non', *o], stdout=open(f'{D}/log', 'a'), stderr=subprocess.STDOUT, cwd=D)
    for _ in range(150):
        try: return cx()
        except Exception: time.sleep(.1)
    raise SystemExit('serveur muet : ' + open(f'{D}/log').read()[-500:])
def tue(): W[0].send_signal(signal.SIGKILL); W[0].wait()
MES = []
def cx():
    c = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', database='master', autocommit=True, charset='UTF-8')
    c._conn.set_msghandler(lambda st, sev, srv, proc, line, m: MES.append(m.decode()))
    try: c.cursor().execute('use ix')
    except pymssql.Error: pass
    return c.cursor()
def q(c, s):
    c.execute(s)
    r = []
    while True:
        if c.description: r = c.fetchall()
        if not c.nextset(): return r
def sain(c, n):
    MES.clear(); q(c, 'dbcc checkdb'); m = ' '.join(MES)
    bien('checkdb ' + n, ' 0 consistency errors' in m, m)
def fiche(c, n): return q(c, f"select documents, size_on_disk, pending from sys.lucene_indexes where name='{n}'")[0]
def attend(c, n):
    for _ in range(100):
        f = fiche(c, n)
        if f[1]: return f
        time.sleep(.1)
    return fiche(c, n)
R = random.Random(int(os.environ.get('GRAINE', 11))); V = [a + b + e for a in 'bcdfglmnprst' for b in ('a', 'e', 'i', 'ou', 'è') for e in ('', 'n', 'r', 'cha', 'lune')]
def phr(n): return ' '.join(R.choice(V) for _ in range(n))
c = lance()
q(c, 'create database ix'); q(c, 'use ix')
q(c, "create table d(id int identity primary key, titre nvarchar(200), corps nvarchar(max), n int)")
M = {}
def ajoute(n):
    l = []
    for _ in range(n): l.append((phr(R.randint(1, 4)), phr(R.randint(0, 30)), R.randint(0, 99)))
    i0 = max(M, default=0)
    for k in range(0, n, 500): q(c, "insert d(titre,corps,n) values " + ','.join(f"(N'{a}',N'{b}',{z})" for a, b, z in l[k:k + 500]))
    ids = [r[0] for r in q(c, f'select id from d where id>{i0} order by id')]
    for i, x in zip(ids, l): M[i] = x
def controle(n, fois=6):
    for _ in range(fois):
        a, b = R.choice(V), R.choice(V); ch = R.choice(['titre', 'corps'])
        j = 0 if ch == 'titre' else 1
        at = sorted(i for i, x in M.items() if a in x[j].split() and b not in x[j].split())
        bien(f'{n} : lucene {ch} {a} -{b}', sorted(r[0] for r in q(c, f"select id from lucene(ix1, N'{ch}:{a} -{ch}:{b}')")) == at)
        at = sorted(i for i, x in M.items() if (a in x[0].split() or a in x[1].split()))
        bien(f'{n} : contains {a}', [r[0] for r in q(c, f"select id from d where contains(*, N'{a}') order by id")] == at)
        m = phr(2); at = sorted(i for i, x in M.items() if f' {m} ' in f' {x[1]} ')
        bien(f'{n} : phrase {m}', sorted(r[0] for r in q(c, f"""select id from lucene(ix1, N'corps:"{m}"')""")) == at)
        at = sorted(i for i, x in M.items() if any(w.startswith(a) for w in x[1].split()))
        bien(f'{n} : prefixe {a}', sorted(r[0] for r in q(c, f"select id from lucene(ix1, N'corps:{a}*')")) == at)
def ecrit(n):
    for _ in range(n):
        o = R.random(); i = R.choice(list(M))
        if o < .4: ajoute(R.randint(1, 5))
        elif o < .7:
            t = phr(R.randint(0, 20)); q(c, f"update d set corps=N'{t}' where id={i}"); M[i] = (M[i][0], t, M[i][2])
        elif o < .85: q(c, f'delete d where id={i}'); del M[i]
        else:
            q(c, f"begin tran; delete d where n={R.randint(0, 99)}; insert d(titre,corps,n) values(N'fantôme',N'annulé',1); rollback")
ajoute(6000)
q(c, "create view v as select id, titre, n from d where n < 50"); q(c, "create fulltext index on d(titre,corps) key index pk")
q(c, 'create lucene index ix1 on d(id,titre,corps,n)'); q(c, 'create lucene index iv on v(id,titre)')
f = attend(c, 'ix1'); bien('écrit sans attendre', f[0] == 6000 and f[1] > 100000 and f[2] == 0, f)
bien('vue écrite', (attend(c, 'iv')[1] or 0) > 0)
controle('neuf'); sain(c, 'neuf')
def vue(n):
    for _ in range(4):
        a = R.choice(V); at = sorted(i for i, x in M.items() if a in x[0].split() and x[2] < 50)
        bien(f'{n} : vue {a}', sorted(r[0] for r in q(c, f"select id from lucene(iv, N'titre:{a}')")) == at)
vue('neuf')
for tour in range(8):
    etroit = tour % 2 == 1
    if tour == 5: q(c, 'delete d where n < 60'); [M.pop(i) for i in [i for i, x in M.items() if x[2] < 60]]
    if tour == 6: ajoute(5000)
    ecrit(60)
    if tour % 3 == 0: q(c, 'checkpoint')
    ecrit(20)
    if tour == 2: q(c, 'dbcc shrinkdatabase(ix)')
    if tour == 4: q(c, "alter table d add extra int"); controle('colonne ajoutée', 1); time.sleep(4); q(c, "update d set extra=1 where id%7=0")
    tue(); c = lance(*(['--memoire_max_mo=2'] if etroit else []))
    f = fiche(c, 'ix1'); bien(f'tour {tour} : relu du disque', f[0] is not None and f[1] > 0, f)
    controle(f'tour {tour}', 3); vue(f'tour {tour}'); sain(c, f'tour {tour}')
# suppression : la place est rendue, l'index n'est plus écrit
q(c, 'drop lucene index ix1 on d'); q(c, 'drop lucene index iv on v'); q(c, 'checkpoint'); tue(); c = lance()
bien('plus aucun index', q(c, 'select count(*) from sys.lucene_indexes') == [(0,)]); a = R.choice(V)
at = sorted(i for i, x in M.items() if a in (x[0] + ' ' + x[1]).split()); lu = [r[0] for r in q(c, f"select id from d where contains(*, N'{a}') order by id")]
bien('contains après suppression ' + a, lu == at, (len(lu), len(at), set(lu) ^ set(at))); sain(c, 'fin')
for a in V:
    n = sum(a in (x[0] + ' ' + x[1]).split() for x in M.values()); lu = q(c, f"select count(*) from d where contains(*, N'{a}')")[0][0]
    bien(f'compte {a}', lu == n, (lu, n))
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
