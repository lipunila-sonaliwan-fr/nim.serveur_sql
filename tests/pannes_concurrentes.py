# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Virements simultanés, arrêt brutal (kill -9), redémarrage : la somme, le nombre de lignes et les index restent exacts,
et tout virement dont le client a reçu la confirmation est présent. Usage : pannes_concurrentes.py TOURS [exécutable]"""
import pytds,threading,time,sys,random,subprocess,os,signal,shutil
N=int(sys.argv[1]);EXE=sys.argv[2] if len(sys.argv)>2 else 'bin/serveur';D='/tmp/dpc';P=14377;shutil.rmtree(D,ignore_errors=True)
def lance():
    p=subprocess.Popen([EXE,'--dossier='+D,'--mot_de_passe=Test-1234',*os.environ.get('OPT','').split(),f'--port={P}','--point_de_controle_mo=1','--memoire_max_mo=8'],stdout=subprocess.DEVNULL)
    for _ in range(100):
        try:pytds.connect('127.0.0.1','master','sa','Test-1234',port=P).close();return p
        except Exception:time.sleep(.05)
    raise SystemExit('ne démarre pas')
def con(db='master'):return pytds.connect('127.0.0.1',db,'sa','Test-1234',port=P,autocommit=True,timeout=20).cursor()
def q(k,s):
    k.execute(s);r=None
    while True:
        if k.description:r=k.fetchall()
        if not k.nextset():return r
p=lance();k=con();q(k,"create database PC");q(k,"alter database PC set allow_snapshot_isolation on");k=con('PC')
q(k,"create table K(id int primary key,v int,b int);create index ib on K(b,v);insert K select top 3000 row_number() over(order by (select 1)),100,1 from sys.all_objects a cross join sys.all_objects b;create table J(g int,n int,primary key(g,n))".replace('sys.all_objects a cross join sys.all_objects b','(select top 60 1 x from sys.all_objects) a cross join (select top 60 1 x from sys.all_objects) b'))
recu={};tot=0;mau=0
for tour in range(N):
    fin=[0]
    def w(g):
        rnd=random.Random(tour*100+g)
        try:
            k=con('PC');q(k,"set transaction isolation level "+['read committed','snapshot','serializable','repeatable read'][g%4])
            while not fin[0]:
                a,b=rnd.sample(range(1,3001),2);n=recu.get(g,0)+1
                try:
                    c=rnd.random()>=.1;q(k,f"begin tran;update K set v=v-5,b=b+1 where id={a};update K set v=v+5 where id={b};insert J values({g},{n});"+("commit" if c else "rollback"))
                    if c:recu[g]=n
                except Exception as e:
                    if not any(z in str(e) for z in('deadlock','update conflict')):return
                    q(k,"if @@trancount>0 rollback")
        except Exception:return
    ts=[threading.Thread(target=w,args=(g,)) for g in range(6)]
    for t in ts:t.start()
    time.sleep(random.uniform(.3,1.2));p.send_signal(signal.SIGKILL);p.wait();fin[0]=1
    for t in ts:t.join()
    p=lance();k=con('PC')
    s=q(k,"select sum(v),count(*),(select count(*) from K with(index(ib)) where b>0) from K")[0];j=dict(q(k,"select g,max(n) from J group by g"));tot=sum(j.values())
    # une validation confirmée au client ne peut pas manquer
    for g,n in recu.items():
        if j.get(g,0)<n:mau+=1;print('ÉCHEC validation perdue',g,n,j.get(g))
    if tuple(s)!=(300000,3000,3000):mau+=1;print('ÉCHEC tour',tour,s)
    for g,n in j.items():
        if n>recu.get(g,0)+1:mau+=1;print('ÉCHEC numéro',g,n,recu)
    for g in recu:recu[g]=max(recu[g],j.get(g,0))
    try:q(k,"dbcc checkdb")
    except Exception as e:mau+=1;print('ÉCHEC checkdb',e)
p.kill();print(N,'arrêts brutaux,',tot,'virements,',mau,'échecs')
