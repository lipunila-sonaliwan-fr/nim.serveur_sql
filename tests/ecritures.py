# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""INSERT/UPDATE/DELETE aléatoires avec COMMIT/ROLLBACK, comparés à DuckDB, puis relus après kill -9."""
import sys,pytds,duckdb,random,subprocess,os,shutil,signal,time
D='/tmp/de';P=14332;B=os.path.join(os.path.dirname(__file__),'../bin/serveur');random.seed(int(sys.argv[2]) if len(sys.argv)>2 else 3)
def start():
    p=subprocess.Popen([B,f'--dossier={D}','--mot_de_passe=Test-1234',*os.environ.get('OPT','').split(),f'--port={P}'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);time.sleep(.8)
    return p,pytds.connect('127.0.0.1','master','sa','Test-1234',port=P,autocommit=True,timeout=60).cursor()
shutil.rmtree(D,ignore_errors=True);p,k=start();d=duckdb.connect()
k.execute("create database E");k.execute("use E")
k.execute("create table t(id int primary key,a int,s varchar(20),index ia(a,s)); create unique index us on t(s,id)");d.execute("create table t(id int,a int,s varchar)")
def same(n):
    k.execute("select id,a,s from t order by id");a=k.fetchall();b=d.execute("select id,a,s from t order by id").fetchall();assert a==b,(n,len(a),len(b))
    for x in range(-2,12):
        for w in(f"a={x}",f"a={x} and s='v{x}'",f"a>{x} and a<={x+3}",f"s='v{x}'"):
            k.execute(f"select count(*),sum(id) from t where {w}");y=k.fetchone();z=d.execute(f"select count(*),sum(id) from t where {w}").fetchone();assert tuple(y)==tuple(int(v) if v is not None else None for v in z),(n,w,y,z)
nid=0;import sys;RP=int(sys.argv[1]) if len(sys.argv)>1 else 30
for r in range(1,121):
    for e in(k,d):e.execute("begin tran" if e is k else "begin")
    for _ in range(random.randint(1,6)):
        z=random.random();x=random.randint(-2,11)
        if z<.45:
            q="insert into t(id,a,s) values "+','.join(f"({nid+i},{random.randint(-2,11)},'v{random.randint(-2,11)}')" for i in range(20));nid+=20
        elif z<.6:q=f"update t set a=a+1 where a={x}"
        elif z<.75:q=f"update t set s='v{x}',a=case when a>9 then -2 else a end where id%7={abs(x)%7}"
        elif z<.85:q=f"update t set id=id+1000000 where a={x} and id<1000000"
        else:q=f"delete from t where a={x} and id%3=0"
        k.execute(q);d.execute(q)
    if r%8==0:
        k.execute(random.choice([f"alter table t add c{r} int null",f"alter table t add constraint ck{r} check(a>-100)","alter table t alter column s varchar(30)","alter table t rebuild","create index z%d on t(a,id)"%r]))
        q=f"update t set a=5 where id%11={r%11}";k.execute(q);d.execute(q)
    f=random.choice(['commit','rollback','commit']);k.execute(f);d.execute(f)
    if r%5==0:same(r)
    if r%RP==0:
        if r==60:k.execute("checkpoint")
        p.send_signal(signal.SIGKILL);p.wait();p,k=start();k.execute("use E");same(('reprise',r))
k.execute("select count(*) from t");print('écritures, annulations et reprises : identiques,',k.fetchone()[0],'lignes');p.terminate()
