# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Index inversés : arrêt brutal au milieu d'une écriture de page. Demande un serveur compilé avec -d:panne dans /tmp/spanne."""
import subprocess,time,tempfile,random,pymssql,os,shutil
D=tempfile.mkdtemp();P=14394;R=random.Random(7);V=[a+b for a in 'bcdfgl' for b in('a','e','i','ou','un','or')];MES=[]
def lance(n=0):
    p=subprocess.Popen(['/tmp/spanne','--dossier='+D+'/d','--mot_de_passe=Test-1234',f'--port={P}','--ecriture_sure=non'],env=dict(os.environ,PANNE=str(n)),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    for _ in range(100):
        if p.poll() is not None: return p,None
        try:
            k=pymssql.connect(server='127.0.0.1',port=P,user='sa',password='Test-1234',autocommit=True); k._conn.set_msghandler(lambda st,sev,srv,proc,line,m: MES.append(m.decode())); return p,k.cursor()
        except Exception: time.sleep(.05)
def q(c,s):
    c.execute(s);r=[]
    while 1:
        if c.description:r=c.fetchall()
        if not c.nextset():return r
p,c=lance(); q(c,"create table d(id int identity primary key,t nvarchar(300),n int)")
vals=lambda k:','.join(f"(N'{' '.join(R.choice(V) for _ in range(R.randint(1,20)))}',{R.randint(0,99)})" for _ in range(k))
for _ in range(6): q(c,'insert d values '+vals(900))
q(c,'create view v as select id,t from d where n<30');q(c,'create lucene index l on d(id,t)');q(c,'create lucene index lv on v(id,t)');q(c,'checkpoint');p.kill();p.wait()
morts=0
for tour in range(60):
    p,c=lance(R.randint(1,60))
    try:
        for _ in range(12):
            o=R.random()
            if o<.4:q(c,'insert d values '+vals(R.choice([5,300,900])))
            elif o<.6:q(c,f"update d set t=t+N' {R.choice(V)}' where id%{R.randint(2,40)}=0")
            elif o<.75:q(c,f"delete d where n={R.randint(0,99)}")
            elif o<.8:q(c,'dbcc shrinkdatabase(master)')
            q(c,f"select count(*) from lucene(l,'{R.choice(V)}')");q(c,f"select count(*) from lucene(lv,'{R.choice(V)}')");q(c,'checkpoint')
    except Exception as e:
        if p.poll() is None: time.sleep(.3)
        assert p.poll() is not None,e
        morts+=1
    if p.poll() is None:p.kill()
    p.wait();p,c=lance();assert c,'ne redémarre pas'
    MES.clear();q(c,"select count(*) from lucene(l,'ba')");q(c,'dbcc checkdb');assert ' 0 consistency errors' in ' '.join(MES),(tour,MES)
    for _ in range(4):
        w=R.choice(V)
        a=q(c,f"select count(*),isnull(sum(id),0) from lucene(l,'{w}')");b=q(c,f"select count(*),isnull(sum(id),0) from d where ' '+t+' ' like '% {w} %'");assert a==b,(tour,w,a,b)
        a=q(c,f"select count(*),isnull(sum(id),0) from lucene(lv,'{w}')");b=q(c,f"select count(*),isnull(sum(id),0) from v where ' '+t+' ' like '% {w} %'");assert a==b,(tour,w,a,b,'vue')
    n=q(c,"select count(*) from d")[0][0]
    if n>30000: q(c,"delete d where id%3>0")
    p.kill();p.wait()
print('60 tours,',morts,'arrêts au milieu d\'une écriture, index toujours juste')
