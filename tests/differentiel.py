# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Requêtes aléatoires exécutées ici et dans DuckDB : les résultats doivent être identiques."""
import pytds,duckdb,random,sys
from decimal import Decimal
random.seed(int(sys.argv[2]) if len(sys.argv)>2 else 1); N=int(sys.argv[1]) if len(sys.argv)>1 else 600
c=pytds.connect('127.0.0.1','master','sa','Test-1234',port=int(__import__('os').environ.get('PORT','14330')),autocommit=True,timeout=60); k=c.cursor(); d=duckdb.connect()
k.execute("drop database if exists DF; create database DF"); k.execute("use DF")
R=random.choice; r=random.random
K=int(sys.argv[3]) if len(sys.argv)>3 else 1       # facteur de taille des tables
for t,n in(('t1',400*K),('t2',150*K),('t3',40)):
    for e in(k,d): e.execute(f"create table {t}(id int primary key,a int,b int,s varchar(20),m decimal(10,2),f float)")
    rows=[(i,None if r()<.1 else random.randint(-5,12),random.randint(0,30*K),None if r()<.1 else R(['ab','abc','b','zed','x y','','q1']),None if r()<.05 else round(random.uniform(-50,50),2),None if r()<.1 else random.randint(-8,8)/4) for i in range(n)]
    v=','.join('('+','.join('NULL' if x is None else "'%s'"%x if isinstance(x,str) else str(x) for x in w)+')' for w in rows)
    k.execute(f"insert into {t} values {v}");d.execute(f"insert into {t} values {v}")
k.execute("create index ix on t1(a) include(b); create index i2 on t2(b,a)")
def col(t): return t+'.'+R(['id','a','b'])
def pred(ts):
    x=R(ts); z=random.randint(0,11)
    if z<3: return f"{col(x)} {R(['=','<','>','<=','>=','<>'])} {random.randint(-3,20)}"
    if z==3: return f"{x}.a is {R(['','not '])}null"
    if z==4: return f"{x}.s like '{R(['a%','%b%','_b','%'])}'"
    if z==5: return f"{col(x)} {R(['','not '])}in ({random.randint(0,9)},{random.randint(0,9)},{random.randint(0,20)})"
    if z==6: return f"{col(x)} between {random.randint(-3,8)} and {random.randint(5,30)}"
    if z==7: return f"{R(['','not '])}exists(select 1 from t3 z where z.a={x}.a and z.b>{random.randint(0,25)})"
    if z==8: return f"{x}.b {R(['','not '])}in (select b from t3 where id<{random.randint(1,40)})"
    if z==9: return f"({pred(ts)} or {pred(ts)})"
    if z==10: return f"not ({pred(ts)})"
    return f"{col(R(ts))} {R(['=','<','>'])} {col(R(ts))}"
def frm():
    n=random.randint(1,3); al=['x','y','w'][:n]; q=f"{R(['t1','t2','t3'])} x"
    for i in range(1,n):
        on=f"{al[i]}.{R(['a','b','id'])}={al[R(range(i))]}.{R(['a','b','id'])}"
        if r()<.4: on+=' and '+pred(al[:i+1])
        q+=f" {R(['inner','left','right','full'])} join {R(['t2','t3'])} {al[i]} on {on}"
        if 'exists' in on or 'select' in on: return frm()
    return q,al
def agg(al):
    x=R(al); return R([f"count(*)",f"sum({x}.a)",f"min({x}.m)",f"max({x}.s)",f"count(distinct {x}.b)",f"count({x}.s)",f"sum({x}.m)",f"sum(case when {pred([x])} then 1 else 0 end)" if r()<.0 else f"max({x}.f)"])
def expr(al):
    x=R(al); return R([col(x),f"{x}.a+{x}.b",f"{x}.a*2-{R(al)}.b",f"coalesce({x}.a,{R(al)}.b,-1)",f"case when {x}.a>3 then 'g' when {x}.a is null then 'n' else 'p' end",f"{x}.m",f"{x}.m*{x}.a",f"upper({x}.s)",f"nullif({x}.b,{x}.a)",f"{x}.f*{x}.b",f"abs({x}.a)"])
def query():
    q,al=frm(); w=(' where '+' and '.join(pred(al) for _ in range(random.randint(1,3)))) if r()<.6 else ''; z=random.randint(0,6)
    if z<=1: return f"select {', '.join(expr(al)+f' c{i}' for i in range(3))} from {q}{w}"
    if z==2: return f"select distinct {', '.join(expr(al)+f' c{i}' for i in range(2))} from {q}{w}"
    if z<=4:
        g=[col(R(al)) for _ in range(random.randint(1,2))]; h=f" having count(*)>{random.randint(1,3)}" if r()<.3 else ''
        rg=R(['%s','%s','rollup(%s)','cube(%s)'])%','.join(dict.fromkeys(g))
        return f"select {','.join(f'{x} g{i}' for i,x in enumerate(dict.fromkeys(g)))}, {agg(al)} p, {agg(al)} q from {q}{w} group by {rg}{h}"
    if z==5:
        x=al[0]; o=','.join(f'coalesce({y}.id,-1)' for y in al)
        return f"select {o.split(',-1),')[0] if len(al)==1 else x+'.id'} i, row_number() over(partition by coalesce({x}.b,-1) order by {o}) r, sum({x}.a) over(partition by coalesce({x}.b,-1) order by {o} rows between 2 preceding and current row) s, rank() over(order by coalesce({x}.b,-1)) k, lag({x}.b) over(order by {o}) l from {q}{w}"
    a=f"select {col(R(al))} c from {q}{w}"; q2,a2=frm(); return f"{a} {R(['union','union all','except','intersect'])} select {col(R(a2))} from {q2}"
def nz(v):
    if v is None: return (0,'')
    if isinstance(v,(int,float,Decimal)): return (1,round(float(v),6)+0.0)
    return (2,str(v).lower())
ko=0; ig=0; nb=0
for i in range(N):
    q=query()
    try: b=d.execute(q).fetchall()
    except Exception as e: ig+=1; continue
    if len(b)>60000: ig+=1; continue
    try: k.execute(q); a=k.fetchall()
    except Exception as e: ko+=1; print('ERREUR',str(e)[:150],'\n  ',q); continue
    nb+=len(b)
    if q.startswith('select distinct') or ' g0' in q or 'union ' in q or 'except' in q or 'intersect' in q:
        pass
    A=sorted([tuple(nz(v) for v in x) for x in a]); B=sorted([tuple(nz(v) for v in x) for x in b])
    if A!=B: ko+=1; print('DIFF',len(A),len(B),q); print('   ',[x for x in A if x not in B][:2],[x for x in B if x not in A][:2])
    if ko>6: break
print(f"{N} requêtes, {ig} ignorées, {nb} lignes comparées, {ko} écarts")
