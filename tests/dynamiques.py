# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Curseurs DYNAMIC et KEYSET pendant que d'autres modifient la table, comparés à la requête qui cherche la ligne suivante ; puis les
jointures et les vues envoyées au fil du calcul, comparées au même résultat calculé d'un bloc.
    python3 tests/dynamiques.py [port] [graine]        (serveur déjà lancé, sa / Test-1234)"""
import random, sys, threading, time, pymssql
P = int(sys.argv[1]) if len(sys.argv) > 1 else 14330
random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 5)
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:500])
def cx(b='dynam'): return pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', database=b, autocommit=True, charset='UTF-8').cursor()
m = cx('master'); m.execute('drop database if exists dynam'); m.execute('create database dynam'); k, k2 = cx(), cx()
def q(s, k=k):
    k.execute(s)
    while k.description is None and k.nextset(): pass
    return k.fetchall() if k.description else []
def refus(s, n):
    try: r = q(s); bien('refus ' + s[-120:], False, r)
    except pymssql.Error as e: bien('refus ' + s[-120:], e.args[0] == n, (e.args[0], n))
# --- lignes suivantes et précédentes, au hasard, pendant que l'autre connexion insère, supprime et déplace
FORMES = [('create table {t}(id int primary key, a int, b varchar(9))', '', 'id'), ('create table {t}(id int primary key, a int, b varchar(9)); create index ix on {t}(a, id)', 'order by a desc, id desc', 'a,id'),
          ('create table {t}(id int primary key nonclustered, a int, b varchar(9)); create clustered index ic on {t}(b, a, id)', 'order by b, a, id', 'b,a,id'), ('create table {t}(id int primary key, a int, b varchar(9))', 'order by 1 desc', 'id'),
          ('create table {t}(id int primary key, a int null, b varchar(9)); create unique index ix on {t}(a, id)', 'order by a, id', 'a,id')]
def val(x): return 'null' if x is None else repr(x)
for n in range(20):
    f, o, cles = FORMES[n % len(FORMES)]; t = f't{n}'; q(f.format(t=t)); cles = cles.split(','); desc = 'desc' in o
    L = {}
    def ajoute(i):
        L[i] = (i, random.choice([None] * (n % 5 == 4) + list(range(12))), random.choice('abcdé')); q(f"insert {t} values({i},{val(L[i][1])},'{L[i][2]}')", k2)
    for i in random.sample(range(1, 200), random.choice([0, 1, 40, 90])): ajoute(i)
    rang = {'id': 0, 'a': 1, 'b': 2}
    def cle(l): return tuple(((-1,) if l[rang[c]] is None else (0, l[rang[c]] if c != 'b' else 'abcdeé'.index(l[2]))) for c in cles)
    filtre = random.choice(['', 'where a % 3 <> 1']); garde = lambda l: not filtre or l[1] is not None and l[1] % 3 != 1
    q(f'declare c cursor dynamic scroll for select id, a, b from {t} {filtre} {o}'); q('open c'); pos = None; bord = -1
    bien('@@cursor_rows', q('select @@cursor_rows') == [(-1,)])
    for _ in range(90):
        if random.random() < .5:
            z = random.random()
            if z < .4: ajoute(random.choice([i for i in range(1, 260) if i not in L]))
            elif L and z < .7: i = random.choice(list(L)); del L[i]; q(f'delete {t} where id = {i}', k2)
            elif L: i = random.choice(list(L)); L[i] = (i, random.randrange(12), random.choice('abcdé')); q(f"update {t} set a = {L[i][1]}, b = '{L[i][2]}' where id = {i}", k2)
        ordre = sorted((l for l in L.values() if garde(l)), key=cle, reverse=desc)
        sens = random.choice(['next'] * 6 + ['prior'] * 3 + ['first', 'last'])
        plus = lambda l: (cle(l) > pos) != desc and cle(l) != pos
        if sens == 'first': x = ordre[:1]
        elif sens == 'last': x = ordre[-1:]
        elif sens == 'next': x = [] if bord == 1 else ordre[:1] if bord == -1 else [l for l in ordre if plus(l)][:1]
        else: x = [] if bord == -1 else ordre[-1:] if bord == 1 else [l for l in ordre if not plus(l) and cle(l) != pos][-1:]
        r = q(f'fetch {sens} from c'); bien(f'{t} {o} fetch {sens}', r == x, (r, x, pos, bord))
        if x: pos = cle(x[0]); bord = 0
        else: bord = 1 if sens in ('next', 'last') and sens != 'last' else -1 if sens in ('prior', 'first') and sens != 'first' else (1 if sens == 'first' else -1)
        if x and random.random() < .1:
            q(f"update {t} set b = 'a' where current of c") if n % 5 != 2 else None
            if n % 5 != 2: L[x[0][0]] = (*L[x[0][0]][:2], 'a')
    q('close c'); q('deallocate c')
# --- sans option : dynamique, vers l'avant seulement ; le travail en file se termine
q('create table f(id int identity primary key, v int)'); q('insert f(v) select value from generate_series(1, 300)')
bien('file', q('''declare @i int, @v int, @n int = 0; declare c cursor for select id, v from f where v > 0; open c; fetch next from c into @i, @v
while @@fetch_status = 0 begin set @n += 1; if @v = 7 insert f(v) values(1000); if @v % 2 = 0 delete f where id = @i + 1; else update f set v = 0 where current of c; fetch next from c into @i, @v end
close c; deallocate c; select @n, (select count(*) from f), (select count(*) from f where v > 0)''')[0][0] > 150)
refus('declare c cursor local for select id from f; open c; fetch prior from c', 16911); refus('declare c cursor local dynamic for select id from f; open c; fetch absolute 2 from c', 16925); refus('declare c cursor local forward_only scroll for select id from f', 1048)
# --- KEYSET : valeurs actuelles, ligne supprimée signalée ; STATIC : rien ne bouge
for g, x in (('keyset', [(2, 99, 100, 0), (0, 0, 0, -2)]), ('static', [(2, 2, 3, 0), (3, 3, 4, 0)])):
    q('drop table if exists g; create table g(id int primary key, v int); insert g select value, value from generate_series(1, 5)')
    q(f'declare c cursor {g} for select id, v, v + 1 from g order by id'); q('open c'); q('update g set v = 99 where id = 2; delete g where id = 3', k2)
    bien(g, q('declare @t table(a int, b int, c int, s int); declare @a int = 0, @b int = 0, @c int = 0; fetch absolute 2 from c into @a, @b, @c; insert @t values(@a, @b, @c, @@fetch_status); select @a = 0, @b = 0, @c = 0; fetch next from c into @a, @b, @c; insert @t values(@a, @b, @c, @@fetch_status); select * from @t') == x); q('close c'); q('deallocate c')
# une fonction de fenêtre garde sa valeur d'ouverture
q('drop table if exists g; create table g(id int primary key, v int); insert g select value, value from generate_series(1, 5)')
q('declare c cursor keyset for select id, sum(v) over(order by id) as s from g order by id; open c'); q('fetch absolute 4 from c'); bien('fenêtre', q('fetch relative 0 from c')[0][:2] == (4, 10)); q('close c; deallocate c')
# --- au fil du calcul
q('create table g1(id int identity primary key, k int, c varchar(40), d decimal(9,2))'); q("insert g1(k, c, d) select value % 97, concat('ligne ', value), value / 7.0 from generate_series(1, 60000)")
q('delete g1 where id % 11 = 0'); q('create table p1(k int primary key, n varchar(20), z int)'); q("insert p1 select value, concat('p', value), value % 5 from generate_series(1, 90)"); q('create table p2(z int, t varchar(9)); insert p2 values(0, \'zéro\'),(1,\'un\'),(1,\'uno\'),(2,\'deux\')')
q('create view vj as select g.id, g.c, p.n, p.z from g1 g join p1 p on p.k = g.k'); q('create view vf(i, texte) as select id, upper(c) from g1 where d > 100')
q('create index ik on g1(k)')
COL = ['select g.id, p.n from g1 g join p1 p on p.k = g.k', 'select g.id, p.n, q.t from g1 g left join p1 p on p.k = g.k and p.z < 3 left join p2 q on q.z = p.z', 'select p.n, g.c from p1 p, g1 g where p.k = g.k and g.d > 500 and p.n like \'p1%\'',
       'select * from vj where z = 2', 'select v.texte, p.n from vf v join p1 p on p.k = v.i % 89', 'select g.id, p.n from p1 p right join g1 g on g.k = p.k', 'select x.id, x.e, p.z from (select id, k, d * 2 as e from g1 where k > 3) x cross join p2 p',
       'select g.id, p.k from g1 g join p1 p on p.k = 5 and g.k = 5', 'select p.n, g.id from p1 p left join g1 g on g.k = p.k + 50', 'select a.id, b.id from g1 a join g1 b on b.id = a.id + 1', 'select g.id, p.n from g1 g full join p1 p on p.k = g.k']
for s in COL:
    r = sorted(map(str, q(s))); q('drop table if exists #r'); q(f"select * into #r from ({s.replace('a.id, b.id', 'a.id, b.id as j')}) x"); x = sorted(map(str, q('select * from #r'))); bien(s, r == x, (len(r), len(x)))
r = q('select g.id, p.n from g1 g join p1 p on p.k = g.k order by g.id'); bien('triée', [x[0] for x in r] == sorted(x[0] for x in r) and len(r) == q('select count(*) from g1 g join p1 p on p.k = g.k')[0][0])
# les lignes qui précèdent un calcul impossible arrivent quand même
q('insert p1 values(1000, \'zz\', 0); update g1 set k = 1000 where id = 50001')
try: k.execute('select g.id, 1 / (g.id - 50001) as x from g1 g join p1 p on p.k = g.k'); n = 0; [n := n + 1 for _ in k]; bien('erreur au milieu', False)
except pymssql.Error as e: bien('erreur au milieu', e.args[0] == 8134, e.args)
k = cx()
# un écrivain pendant l'envoi
arret = []
def ecrire():
    c = cx()
    while not arret: q('update p1 set n = n where k = 3; update g1 set d = d where id = 100', c)
h = threading.Thread(target=ecrire); h.start()
for _ in range(6): r = q('select g.id, p.n, g.c from g1 g join p1 p on p.k = g.k', k); bien('avec un écrivain', len(r) == len(set(x[0] for x in r)) == q('select count(*) from g1 g join p1 p on p.k = g.k', k)[0][0])
arret.append(1); h.join()
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
