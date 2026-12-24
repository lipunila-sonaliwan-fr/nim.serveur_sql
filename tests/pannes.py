# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Arrêt brutal à la n-ième écriture de page (moitié écrite), pendant évictions et points de contrôle.
Compiler d'abord : nim c -d:panne -d:release -d:useMalloc -d:nimThreadStackSize=33554432 -o:/tmp/spanne src/serveur.nim"""
import sys,pytds,random,subprocess,os,shutil,time,threading
D='/tmp/dp';P=14333
def start(n):
    p=subprocess.Popen(['/tmp/spanne',f'--dossier={D}','--mot_de_passe=T',*os.environ.get('OPT','').split(),f'--port={P}','--memoire_max_mo=1','--ecriture_sure=non'],env={**os.environ,'PANNE':str(n)},stdout=subprocess.DEVNULL,stderr=open('/tmp/pannes.err','a'))
    for _ in range(60):
        time.sleep(.05)
        if p.poll() is not None: return p,None
        try: return p,pytds.connect('127.0.0.1','master','sa','T',port=P,autocommit=True,timeout=60).cursor()
        except Exception: pass
    raise SystemExit('ne démarre pas')
random.seed(int(sys.argv[2]) if len(sys.argv)>2 else 1);N=int(sys.argv[1]) if len(sys.argv)>1 else 60
shutil.rmtree(D,ignore_errors=True);p,k=start(0)
k.execute("create database E");k.execute("create table E.dbo.t(id int primary key,a int,s varchar(200),index ia(a,s))")
ref={};nid=0;pannes=0;cp=0
def lire(k):
    k.execute("select id,a,s from E.dbo.t");return {r[0]:(r[1],r[2]) for r in k.fetchall()}
for tour in range(N):
    p.kill();p.wait();p,k=start(random.choice([1,2,3,5,8,13,20,40,80,150]))
    en_cours=None
    if k is None: pannes+=1
    else:
        try:
            for _ in range(random.randint(3,25)):
                new=dict(ref);z=random.random();q=[]
                if z<.5:
                    v=[(nid+i,random.randint(0,50),random.choice('abcdef')*random.randint(1,150)) for i in range(random.choice([5,400]))];nid+=len(v)
                    q="insert E.dbo.t values "+','.join(f"({a},{b},'{c}')" for a,b,c in v);new.update({a:(b,c) for a,b,c in v})
                elif z<.7:
                    x=random.randint(0,50);q=f"update E.dbo.t set a=a+1,s=s+'x' where a={x} and len(s)<180";new={i:((a+1,s+'x') if a==x and len(s)<180 else (a,s)) for i,(a,s) in ref.items()}
                elif z<.85:
                    x=random.randint(0,6);q=f"delete E.dbo.t where id%7={x}";new={i:v for i,v in ref.items() if i%7!=x}
                else: q="checkpoint";cp+=1
                en_cours=new;k.execute(q)
                while k.nextset(): pass
                ref=new;en_cours=None
        except Exception as e:
            if p.poll() is None: time.sleep(.5)
            if p.poll() is None: print("ERREUR SERVEUR",tour,str(e)[:300],q[:80]);raise SystemExit(1)
            pannes+=1
    p.kill();p.wait();p,k=start(0);v=lire(k)
    if v!=ref and en_cours is not None and v==en_cours: ref=en_cours
    if v!=ref: print('ÉCART au tour',tour,len(v),len(ref));raise SystemExit(1)
    k.execute("use E dbcc checkdb");m=str(k.messages)
    if '0 consistency errors' not in m: print(m);raise SystemExit(1)
p.kill();print(f'{N} tours, {pannes} arrêts pendant une écriture, {cp} points de contrôle demandés : état toujours exact,',len(ref),'lignes')
