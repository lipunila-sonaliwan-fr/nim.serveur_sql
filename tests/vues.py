# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Modifier à travers une vue ou une CTE, comparé à la même modification faite sur la table, au hasard ; puis les cas particuliers.
    python3 tests/vues.py [port] [graine]        (serveur déjà lancé, sa / Test-1234)"""
import random, sys, pymssql
P = int(sys.argv[1]) if len(sys.argv) > 1 else 14330
random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 5)
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
k = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True, charset='UTF-8').cursor()
def q(s):
    k.execute(s); return k.fetchall() if k.description else k.rowcount
def egal(s, x): r = q(s); bien(s[:160], r == x, (r, x))
def refus(s, n):
    try: r = q(s); bien('refus ' + s[:120], False, r)
    except pymssql.Error as e: bien('refus ' + s[:120], e.args[0] == n, (e.args[0], n))
q('drop database if exists vues'); q('create database vues'); q('use vues')
for t in 'tu': q(f'create table {t}(a int identity primary key, b varchar(9), c int, d int)')
q('create table j(x int, y int)'); q('insert j values(1,10),(2,20),(3,30),(4,40),(7,70)')
q('create view v(p, q, z) as select s.c, s.b, s.d from t s where s.c > 1'); q('create view f as select a, b, c, d from t where c > 1')
def meme(n): a, b = (q(f'select * from {t} order by a') for t in 'tu'); bien(n, a == b, (a[:9], b[:9]))
for n in range(250):
    if n % 25 == 0:
        l = ','.join(f"('{random.choice('abcd')}',{random.randrange(9)},{random.randrange(9)})" for _ in range(60))
        for t in 'tu': q(f'truncate table {t}'); q(f'insert {t}(b,c,d) values {l}')
    x, y = random.randrange(9), random.randrange(9); l = random.choice('abcd')
    a, b = random.choice([
        (f"update v set p = p + {x}, z = {y} where q = '{l}' and v.z < {y}", f"update u set c = c + {x}, d = {y} where b = '{l}' and d < {y} and c > 1"),
        (f"update f set c += {x} where f.b = '{l}'", f"update u set c += {x} where b = '{l}' and c > 1"),
        (f"update w set z = j.y from v w join j on j.x = w.p where w.q <> '{l}'", f"update w set d = j.y from u w join j on j.x = w.c where w.b <> '{l}' and w.c > 1"),
        (f"with c(m, n) as (select b, d from t) update c set n = n - {x} where m = '{l}'", f"update u set d = d - {x} where b = '{l}'"),
        (f"with c as (select b m, c n, d from t) update r set m = '{l}' from j join c r on j.x = r.n and j.y > {x * 5}", f"update r set b = '{l}' from j join u r on j.x = r.c and j.y > {x * 5}"),
        (f"with c as (select *, row_number() over(partition by b order by a) r from t) update c set d = r where b = '{l}'", f"update u set d = z.r from u join (select a, row_number() over(partition by b order by a) r from u) z on z.a = u.a where b = '{l}'"),
        (f"insert v(q, p) select '{l}', {x} union all select 'z', {y}", f"insert u(b, c) select '{l}', {x} union all select 'z', {y}"),
        (f"insert f values('{l}', {x}, {y})", f"insert u values('{l}', {x}, {y})"),
        (f"delete v where p = {x} and z = {y}", f"delete u where c = {x} and d = {y} and c > 1"),
        (f"with c(m) as (select c from t) delete c where m = {x} and {y} > 6", f"delete u where c = {x} and {y} > 6"),
        (f"delete w from v w join j on j.x = w.p where j.y = {x}0 and w.q = '{l}'", f"delete w from u w join j on j.x = w.c where j.y = {x}0 and w.b = '{l}' and w.c > 1")])
    r = q(a), q(b); bien(a + ' : lignes', r[0] == r[1], r); meme(a)
# MERGE vers la vue ou une CTE, comparé à MERGE sur la table
for n in range(60):
    x, y = random.randrange(9), random.randrange(9); l = random.choice('abcd')
    src = f"(values(2,'a',{x}),(3,'b',{y}),(5,'{l}',7),(11,'n',{x})) s(x, l, w)"
    if n % 10 == 0:
        z = ','.join(f"('{'abcd'[i % 4]}',{i % 9},{random.randrange(9)})" for i in range(12))
        for t in 'tu': q(f'truncate table {t}'); q(f'insert {t}(b,c,d) values {z}')
        for t in 'tu': q(f'delete {t} where a in (select max(a) from {t} group by b, c having count(*) > 1)')
    f = random.choice(['when matched then update set {z} = s.w when not matched then insert({p}, {q}) values(s.x, s.l)', 'when matched and v.{z} > 3 then delete when matched then update set {z} += 1, {q} = s.l', "when not matched by source and v.{q} = '" + l + "' then update set {z} = 0 when not matched then insert values({ins})"])
    a, b = random.choice([('v as v', 'u as v'), ("c as v", 'u as v')]); cte = a.startswith('c ')
    va = ('with c(p, q, z) as (select c, b, d from t where c > 1) ' if cte else '') + f'merge {a} using {src} on v.p = s.x and v.q = s.l ' + f.format(p='p', q='q', z='z', ins='s.x, s.l, s.w') + ' output $action, inserted.p, deleted.z, s.w;'
    vb = f'merge {b} using {src} on v.c = s.x and v.b = s.l and v.c > 1 ' + f.format(p='c', q='b', z='d', ins='s.l, s.x, s.w').replace('when not matched by source and', 'when not matched by source and v.c > 1 and') + ' output $action, inserted.c, deleted.d, s.w;'
    try: r = sorted(map(str, q(va)))
    except pymssql.Error as e: r = e.args[0]
    try: x = sorted(map(str, q(vb)))
    except pymssql.Error as e: x = e.args[0]
    bien(va, r == x, (r, x)); meme(va)
# MERGE de milliers de lignes (la jointure rend alors des colonnes)
for n in (900, 5000):
    q('drop table if exists g1, g2; create table g1(a int, b varchar(9), c int); create table g2(a int, c int)'); q(f"insert g1 select value, 'x', value from generate_series(1, {n}); insert g2 select value, value * 2 from generate_series(101, {n + 100})")
    egal("merge g1 using g2 on g1.a = g2.a when matched then update set c = g2.c when not matched then insert values(g2.a, 'n', g2.c) when not matched by source then delete;", n + 100)
    egal("select count(*), sum(cast(c as bigint)), count(nullif(b, 'x')) from g1", [(n, sum(range(101, n + 101)) * 2, 100)])
q('truncate table t'); q("insert t values('u',1,1),('w',2,3),('z',3,1)"); q('create view s as select c + 1 as x, b from t'); q("create view o(m, n) as select c, b from t where c > 1 with check option")
egal("insert v output inserted.* values(4, 'k', 5)", [(4, 'k', 5)]); egal("update v set p = 9 output deleted.p, inserted.p as n, inserted.q where q = 'k'", [(4, 9, 'k')]); egal("delete v output deleted.p where q = 'k'", [(9,)])
refus('update f set e = 1', 207); refus('update v set c = 1', 207); refus('insert v(c) values(1)', 207); refus('update s set x = 1', 4406); refus("insert s values(1, 'r')", 4406)
q("insert s(b) values('r')"); egal('delete s where x is null', 1); egal("update s set b = 'k' where x = 2", 1)
refus("update o set m = 0 where n = 'w'", 550); refus("insert o values(1, 'r')", 550); refus("merge o using (values('w')) x(n) on o.n = x.n when matched then update set m = 0;", 550); refus('merge s using (values(3)) y(x) on s.x = y.x when matched then update set x = 1;', 4406); egal("update o set m = 8 where o.n = 'w'", 1); egal('select b, c from t order by a', [('k', 1), ('w', 8), ('z', 3)])
# une procédure garde ses instructions : la seconde exécution doit faire comme la première
q("create proc pw as begin try update o set m = 0 end try begin catch select error_number() end catch"); egal('exec pw', [(550,)]); egal('exec pw', [(550,)])
q("create proc pa as update o set m = m + 1 where n = 'w'")
for _ in range(3): q('exec pa')
egal("select c from t where b = 'w'", [(11,)]); q("insert t values('i',1,1),('j',1,1),('l',1,1)")
egal("with c(n1) as (select c from t) delete top(2) c where n1 = 1", 2)
# droits : ceux de la vue suffisent
q("create user vu without login"); q('grant select, update, delete, insert on v to vu'); q("execute as user = 'vu'")
egal("update v set z = 5 where p = 3", 1); egal('delete w from v w where w.p = 3', 1); q("insert v values(3, 'n', 1)"); refus('update t set c = 1', 229); q("merge v using (values(3, 'n')) s(p, q) on v.p = s.p when matched then update set z = 2;"); q('revert')
q('use master'); q('drop database vues')
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
