# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Concurrence, verrous, interblocage, annulation, préparation, reprise après kill -9, limite In-Memory."""
import pytds,threading,time,subprocess,os,shutil,signal
D='/tmp/dr'; P=14331; B=os.path.join(os.path.dirname(__file__),'../bin/serveur')
def start(*a):
    p=subprocess.Popen([B,f'--dossier={D}','--mot_de_passe=Test-1234',*os.environ.get('OPT','').split(),f'--port={P}',*a],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); time.sleep(.7); return p
def con(ac=True,db='T',t=60): return pytds.connect('127.0.0.1',db,'sa','Test-1234',port=P,autocommit=ac,timeout=t)
def one(k,q,*a): k.execute(q,*a); return k.fetchall()
ok=0;ko=0
def chk(n,b,info=''):
    global ok,ko; print(('OK    ' if b else 'ÉCHEC '),n,info); ok+=b; ko+=not b
shutil.rmtree(D,ignore_errors=True); p=start()
c=con(db='master'); c.cursor().execute("create database T")
c=con(); k=c.cursor()
k.execute("create table A(id int primary key,v int); create table B(id int primary key,v int); insert A values(1,0),(2,0); insert B values(1,0)")
# 1. lecteur bloqué par une écriture non validée, NOLOCK passe
w=con(); wk=w.cursor(); wk.execute("begin tran; update A set v=5 where id=1")
chk('NOLOCK lit la valeur non validée',one(k,"select v from A with(nolock) where id=1")[0][0]==5)
try: k.execute("set lock_timeout 200; select v from A"); k.fetchall(); chk('LOCK_TIMEOUT',False)
except Exception as e: chk('LOCK_TIMEOUT 1222','Lock request' in str(e))
k.execute("set lock_timeout -1"); r=[]
t=threading.Thread(target=lambda:r.append(one(k,"select v from A where id=1")[0][0])); t.start(); time.sleep(.3); chk('lecteur en attente',not r)
wk.execute("commit"); t.join(5); chk('lecteur libéré après COMMIT',r==[5],r)
# 2. interblocage
e=[]
def dl(x,y):
    q=con().cursor()
    try:
        q.execute(f"begin tran; update {x} set v+=1; waitfor delay '00:00:00.3'; update {y} set v+=1; commit")
        while q.nextset(): pass
        e.append(0)
    except Exception as z: e.append(z.args[0])
ts=[threading.Thread(target=dl,args=a) for a in(('A','B'),('B','A'))]; [t.start() for t in ts]; [t.join(10) for t in ts]
chk('interblocage : une seule victime (1205)',len(e)==2 and sum(x==0 for x in e)==1 and 'deadlock' in str(e),str(e)[:90])
# 3. incréments concurrents
def inc():
    q=con().cursor()
    for _ in range(100): q.execute("update A set v=v+1 where id=2")
v0=one(k,"select v from A where id=2")[0][0]
ts=[threading.Thread(target=inc) for _ in range(8)]; t0=time.time(); [t.start() for t in ts]; [t.join() for t in ts]
chk('8 clients x 100 incréments',one(k,"select v from A where id=2")[0][0]==v0+800,f'{time.time()-t0:.2f} s')
# 4. délai dépassé puis connexion réutilisée
q=con(t=1).cursor(); t0=time.time()
try: q.execute("waitfor delay '00:00:20'"); chk('annulation',False)
except Exception as z: chk('annulation par délai client',time.time()-t0<4,type(z).__name__)
# 5. limite In-Memory
k.execute("create table M(id int primary key nonclustered, x varchar(8000)) with(memory_optimized=on)")
# 6. reprise après arrêt brutal
k.execute("insert B values(10,10)"); wk.execute("begin tran; insert B values(11,11)")
p.send_signal(signal.SIGKILL); p.wait(); p=start('--memoire_oltp_mo=1')
c=con(); k=c.cursor()
chk('reprise après kill -9 : validé conservé, non validé absent',one(k,"select id from B order by id")==[(1,),(10,)] ,one(k,"select id from B order by id"))
try: k.execute("set nocount on; declare @i int=0; while @i<1000 begin insert M values(@i,replicate('x',8000)); set @i+=1 end"); chk('limite In-Memory',False)
except Exception as z: chk('limite In-Memory (41805)','memory' in str(z).lower(),str(z)[:80])
chk('service toujours vivant',one(k,"select count(*) from M")[0][0]>0,one(k,"select count(*) from M"))
# 7. journal tronqué au milieu d'une trame
p.send_signal(signal.SIGKILL); p.wait()
import glob; f=glob.glob(D+"/journal-*.wal")[0]; os.truncate(f,os.path.getsize(f)-7); p=start(); k=con().cursor()
chk('journal tronqué : redémarrage',one(k,"select count(*) from B")[0][0]==2)
k.execute("create table CC(id int primary key,v int)")
def mix(n):
    import random; g=random.Random(n); q=con().cursor()
    for i in range(60):
        q.execute("begin tran"); q.execute(f"insert CC values({n*1000+i},0)"); q.execute(f"update CC set v=v+1 where id={n*1000+g.randint(0,i)}")
        if g.random()<.3: q.execute(f"delete CC where id={n*1000+g.randint(0,i)}")
        q.execute(g.choice(['commit','commit','rollback']))
ts=[threading.Thread(target=mix,args=(n,)) for n in range(6)]; [t.start() for t in ts]; [t.join() for t in ts]
av=one(k,"select id,v from CC order by id"); p.send_signal(signal.SIGKILL); p.wait(); p=start(); k=con().cursor()
chk('6 sessions concurrentes puis kill -9 : état identique',one(k,"select id,v from CC order by id")==av and len(av)>0,len(av))
try: con2=pytds.connect('127.0.0.1','T','sa','faux',port=P); chk('mauvais mot de passe',False)
except Exception as z: chk('mauvais mot de passe refusé',True)
p.terminate(); p.wait(5); print(ok,'réussis,',ko,'échecs')
