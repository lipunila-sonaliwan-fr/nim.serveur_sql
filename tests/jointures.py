# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Jointures de deux à cinq tables, conditions en OU de ET, sous-requêtes corrélées, clés nulles : mille requêtes comparées à DuckDB.
L'ordre estimé des jointures et la lecture filtrée par les clés ne servent qu'aux grandes tables : compiler avec -d:petits les force partout.
python3 tests/jointures.py [bin/serveur] [nombre] [graine]"""
import atexit, collections, os, random, subprocess, sys, tempfile, time, pymssql, duckdb
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); N = int(sys.argv[2]) if len(sys.argv) > 2 else 1000; R = random.Random(int(sys.argv[3]) if len(sys.argv) > 3 else 1)
P = 14390; D = tempfile.mkdtemp(prefix='joi'); W = subprocess.Popen([X, '--dossier=' + D, '--mot_de_passe=Test-1234', f'--port={P}'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); atexit.register(W.kill)
for _ in range(100):
    try: c = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True).cursor(); break
    except Exception: time.sleep(.1)
k = duckdb.connect(); T = {'ta': 60, 'tb': 300, 'tc': 25, 'td': 900, 'te': 8}
for t, n in T.items():
    s = f'create table {t}(id int not null primary key, x int, y bigint, z smallint, s varchar(5))'; c.execute(s); k.execute(s)
    v = ','.join('(' + ','.join([str(i * R.choice([1, 1, 3]) if False else i)] + ['null' if R.random() < .1 else str(R.randint(0, 40)), 'null' if R.random() < .1 else str(R.choice([R.randint(0, 40), R.randint(-9, 9), 10**12])), 'null' if R.random() < .1 else str(R.randint(0, 9)), "'" + R.choice('abcd') + "'"]) + ')' for i in range(n))
    c.execute(f'insert {t} values {v}'); k.execute(f'insert into {t} values {v}')
c.execute('create index ix_td on td(x); create index ix_tb on tb(y, z)')
E = ['id', 'x', 'y', 'z']
def seul(a): return R.choice([f'{a}.{R.choice(E)} {R.choice(["<", ">", "=", "<>", ">="])} {R.randint(0, 20)}', f"{a}.s in ('a','{R.choice('bcd')}')", f'{a}.{R.choice(E)} between {R.randint(0, 9)} and {R.randint(9, 40)}', f'{a}.{R.choice(E)} is not null'])
def lien(a, b): return f'{a}.{R.choice(E)} = {b}.{R.choice(E)}'
def ou(al):
    a, b = R.sample(al, 2) if len(al) > 1 else (al[0], al[0]); com = [lien(a, b)] if R.random() < .7 else []
    br = [' and '.join(R.sample(com + [seul(R.choice([a, b])) for _ in range(R.randint(1, 3))], k=len(com) + 1) if False else com + [seul(R.choice([a, b])) for _ in range(R.randint(1, 3))]) for _ in range(R.randint(2, 3))]
    return '(' + ' or '.join('(' + x + ')' for x in br) + ')'
def corr(a):
    t = R.choice(list(T)); f = f'select * from {t} q where q.{R.choice(E)} = {a}.{R.choice(E)}' + (f' and q.{R.choice(E)} <> {a}.{R.choice(E)}' if R.random() < .5 else '') + (f' and {seul("q")}' if R.random() < .5 else '')
    return R.choice(['exists', 'not exists']) + f'({f})' if R.random() < .8 else f'{a}.x > (select avg(q.x) from {t} q where q.z = {a}.z)'
faux = vides = 0; t0 = time.time()
for i in range(N):
    n = R.randint(2, 5); al = [f't{j}' for j in range(n)]; ts = [R.choice(list(T)) for _ in al]
    p = [lien(al[j], al[R.randrange(j)]) for j in range(1, n)] + [seul(R.choice(al)) for _ in range(R.randint(0, 3))]
    if R.random() < .5: p.append(ou(al))
    if R.random() < .4: p.append(corr(R.choice(al)))
    if R.random() < .15: p.append(lien(*R.sample(al, 2)))
    R.shuffle(p); q = f"select {', '.join(f'{a}.id' for a in al)} from {', '.join(f'{t} {a}' for t, a in zip(ts, al))} where {' and '.join(p)}"
    if k.execute(f'select count(*) from ({q}) v(' + ','.join(f'c{j}' for j in range(n)) + ')').fetchone()[0] > 60000: continue
    att = collections.Counter(k.execute(q).fetchall())
    try: c.execute(q); r = collections.Counter(c.fetchall())
    except pymssql.Error as e: r = str(e)
    vides += not att
    if r != att: faux += 1; (faux < 6) and print('ÉCART', q, '\n   ', str(r)[:150] if isinstance(r, str) else (sum(r.values()), sum(att.values())))
print(f'{N} requêtes ({vides} vides), {faux} écarts, {time.time() - t0:.0f} s'); sys.exit(faux > 0)
