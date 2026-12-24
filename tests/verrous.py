# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Niveaux d'isolation, verrous de lignes, de tables et d'intervalles, versions, interblocages, escalade."""
import pytds,threading,time,sys,random
P=int(sys.argv[1]) if len(sys.argv)>1 else 14330
def con(db='VER',t=30): return pytds.connect('127.0.0.1',db,'sa','Test-1234',port=P,autocommit=True,timeout=t).cursor()
ok=ko=0
def chk(n,b,i=''):
    global ok,ko;print('OK    ' if b else 'ÉCHEC ',n,'' if b else i);ok+=bool(b);ko+=not b
def q(k,s):
    k.execute(s);r=None
    while True:
        if k.description:r=k.fetchall()
        if not k.nextset():return r
class Bg:
    """instruction lancée en parallèle"""
    def __init__(s,k,sql):
        s.r=None;s.e=None
        def f():
            try:s.r=q(k,sql)
            except Exception as e:s.e=e
        s.t=threading.Thread(target=f);s.t.start();time.sleep(.12)
    def bloque(s):return s.t.is_alive()
    def fin(s,t=5):s.t.join(t);return not s.t.is_alive()
m=con('master');q(m,"drop database if exists VER;create database VER")
A,B,C=con(),con(),con()
def init():
    for k in(A,B,C):q(k,"while @@trancount>0 rollback;set transaction isolation level read committed;set lock_timeout -1;set deadlock_priority normal")
    q(A,"drop table if exists T;create table T(id int primary key,v int,s varchar(20),g int);create index ig on T(g);insert T select top 1000 row_number() over(order by (select 1)),0,'x',0 from sys.all_objects;update T set v=id*10,g=id%10")
def etats(b=True):
    try:q(m,f"alter database VER set read_committed_snapshot {'on' if b else 'off'};alter database VER set allow_snapshot_isolation {'on' if b else 'off'}")
    except Exception as e:print(e)
# ---- lignes
init();q(A,"begin tran;update T set v=1 where id=5")
chk('deux écrivains sur des lignes différentes',not Bg(B,"begin tran;update T set v=2 where id=6").bloque())
chk('lecture d\'une autre ligne sans attente',q(C,"select v from T where id=7")==[(70,)])
b=Bg(C,"select v from T where id=5");chk('READ COMMITTED attend la ligne modifiée',b.bloque())
D=con();b2=Bg(D,"select count(*) from T where g=3");chk('prédicat étranger à la ligne modifiée : pas d\'attente',not b2.bloque() and b2.r==[(100,)],b2.r)
q(A,"commit");chk('puis lit la valeur validée',b.fin() and b.r==[(1,)],b.r);q(B,"rollback")
init();q(A,"begin tran;update T set v=1 where id=5");chk('READ UNCOMMITTED lit la valeur en cours',q(B,"set transaction isolation level read uncommitted;select v from T where id=5")==[(1,)])
chk('NOLOCK aussi',q(C,"select v from T with(nolock) where id=5")==[(1,)])
chk('READPAST saute la ligne',q(C,"select count(*) from T with(readpast)")==[(999,)])
try:q(C,"select v from T with(nowait) where id=5");chk('NOWAIT',False)
except Exception as e:chk('NOWAIT 1222','Lock request' in str(e))
try:q(C,"set lock_timeout 150;select v from T where id=5");chk('LOCK_TIMEOUT',False)
except Exception as e:chk('LOCK_TIMEOUT 1222','Lock request' in str(e))
q(A,"rollback");chk('ROLLBACK rend la valeur',q(C,"select v from T where id=5")==[(50,)])
init();q(A,"begin tran;delete T where id=5");b=Bg(B,"select count(*) from T where id=5");chk('suppression en cours : le lecteur attend',b.bloque());q(A,"rollback");chk('... et la ligne est toujours là',b.fin() and b.r==[(1,)],b.r)
init();q(A,"begin tran;update T set g=99 where id=5");b=Bg(B,"select count(*) from T where g=5");chk('ligne déplacée dans l\'index : attente sur l\'ancienne clé',b.bloque());b2=Bg(C,"select count(*) from T where g=99");chk('... et sur la nouvelle',b2.bloque());q(A,"commit");chk('comptes justes ensuite',b.fin() and b2.fin() and b.r==[(99,)] and b2.r==[(1,)],(b.r,b2.r))
# ---- intégrité
init();q(A,"begin tran;insert T values(5000,1,'a',1)");b=Bg(B,"insert T values(5000,2,'b',2)");chk('clé en double non validée : attente',b.bloque());q(A,"rollback");chk('annulée : l\'autre insertion passe',b.fin() and b.e is None,b.e)
init();q(A,"begin tran;insert T values(5000,1,'a',1)");b=Bg(B,"insert T values(5000,2,'b',2)");q(A,"commit");chk('validée : erreur 2627',b.fin() and 'PRIMARY KEY' in str(b.e),b.e)
init();q(A,"begin tran;delete T where id=5");b=Bg(B,"insert T values(5,2,'b',2)");chk('clé en cours de suppression : attente',b.bloque());q(A,"commit");chk('... puis insertion',b.fin() and b.e is None,b.e)
init();q(A,"drop table if exists F;create table F(i int primary key,t int references T(id))")
q(A,"begin tran;delete T where id=9");b=Bg(B,"insert F values(1,9)");chk('parent en cours de suppression : l\'enfant attend',b.bloque());q(A,"commit");chk('... puis erreur 547',b.fin() and 'FOREIGN KEY' in str(b.e),b.e)
q(A,"begin tran;insert F values(2,10)");b=Bg(B,"delete T where id=10");chk('enfant en cours d\'insertion : la suppression du parent attend',b.bloque());q(A,"commit");chk('... puis erreur 547',b.fin() and 'REFERENCE' in str(b.e),b.e);q(A,"drop table F")
# ---- REPEATABLE READ, SERIALIZABLE
init();q(A,"set transaction isolation level repeatable read;begin tran;select v from T where id between 10 and 12")
b=Bg(B,"update T set v=0 where id=11");chk('REPEATABLE READ bloque la modification d\'une ligne lue',b.bloque());chk('... pas les autres lignes',not Bg(C,"update T set v=0 where id=13").bloque())
D=con();b2=Bg(D,"insert T values(2000,1,'z',1)");chk('... ni les insertions (fantômes permis)',not b2.bloque());q(A,"commit");chk('libérée au COMMIT',b.fin())
init();q(A,"set transaction isolation level serializable;begin tran;select count(*) from T where id between 2000 and 3000")
b=Bg(B,"insert T values(2500,1,'z',1)");chk('SERIALIZABLE : insertion bloquée dans l\'intervalle lu',b.bloque());chk('... libre en dehors',not Bg(C,"insert T values(3500,1,'z',1)").bloque());chk('... toujours aucun fantôme',q(A,"select count(*) from T where id between 2000 and 3000")==[(0,)]);q(A,"commit");chk('libérée au COMMIT',b.fin() and b.e is None)
init();q(A,"set transaction isolation level serializable;begin tran;select count(*) from T where g=4 ");b=Bg(B,"update T set g=4 where id=5");chk('SERIALIZABLE : une mise à jour ne peut pas entrer dans l\'intervalle',b.bloque());q(A,"rollback");chk('... puis passe',b.fin())
# ---- indications
init();q(A,"begin tran;select v from T with(updlock) where id=20");b=Bg(B,"select v from T with(updlock) where id=20");chk('UPDLOCK exclut UPDLOCK',b.bloque());chk('... mais pas une lecture',q(C,"select v from T where id=20")==[(200,)]);q(A,"commit");b.fin()
init();q(A,"begin tran;select count(*) from T with(tablockx)");b=Bg(B,"select v from T where id=1");chk('TABLOCKX exclut tout lecteur',b.bloque());q(A,"commit");b.fin()
init();q(A,"begin tran;select top 1 id from T with(holdlock,tablock)");chk('TABLOCK partagé : lecteurs admis',not Bg(C,"select v from T where id=1").bloque());b=Bg(B,"update T set v=1 where id=1");chk('... écrivains exclus',b.bloque());q(A,"commit");b.fin()
# ---- jointures : la recherche par index ne bloque que sur les lignes visées
init();q(A,"create table #k(id int);insert #k values(1),(2)");q(B,"begin tran;update T set v=5 where id=500");b=Bg(A,"update t set v=7 from T t join #k k on k.id=t.id");chk('UPDATE avec jointure : seules les lignes jointes comptent',not b.bloque(),b.e);q(B,"rollback");q(A,"drop table #k")
# ---- versions
etats(True)
init();q(A,"begin tran;update T set v=1 where id=5;delete T where id=6;insert T values(4000,1,'n',5)")
b=Bg(B,"select v from T where id in(5,6) order by id");chk('READ_COMMITTED_SNAPSHOT : lecture sans attente de l\'état validé',not b.bloque() and b.r==[(50,),(60,)],b.r)
chk('... comptes compris',q(B,"select count(*),sum(v) from T")==[(1000,5005000)] and q(B,"select count(*) from T where g=5")==[(100,)])
chk('... la session voit ses propres modifications',q(A,"select count(*),(select v from T where id=5) from T")==[(1000,1)])
q(C,"set transaction isolation level snapshot;begin tran");chk('SNAPSHOT : premier regard',q(C,"select v from T where id=5")==[(50,)])
q(A,"commit");chk('RCSI voit la validation',q(B,"select count(*),(select v from T where id=5) from T")==[(1000,1)])
chk('SNAPSHOT garde son instant',q(C,"select v from T where id=5")==[(50,)] and q(C,"select count(*) from T where id=6")==[(1,)] and q(C,"select count(*) from T where id=4000")==[(0,)])
q(B,"update T set v=2 where id=5;update T set v=3 where id=5");chk('... à travers plusieurs versions',q(C,"select v from T where id=5")==[(50,)] and q(C,"select t.v from T t join (select 5 i) x on x.i=t.id")==[(50,)])
try:q(C,"update T set v=9 where id=5");chk('conflit de mise à jour',False)
except Exception as e:chk('conflit de mise à jour 3960','update conflict' in str(e),e)
q(C,"if @@trancount>0 rollback");chk('nouvel instant après la transaction',q(C,"select v from T where id=5")==[(3,)])
chk('READCOMMITTEDLOCK redemande les verrous',(q(A,"begin tran;update T set v=8 where id=5"),Bg(D:=con(),"select v from T with(readcommittedlock) where id=5").bloque())[1]);q(A,"rollback")
etats(False)
try:q(C,"set transaction isolation level snapshot;select * from T where id=1");chk('SNAPSHOT non autorisé',False)
except Exception as e:chk('SNAPSHOT non autorisé 3952','not allowed' in str(e),e)
# ---- interblocage
init();q(A,"begin tran;update T set v=1 where id=1");q(B,"set deadlock_priority low;begin tran;update T set v=1 where id=2")
b=Bg(A,"update T set v=1 where id=2;commit");b2=Bg(B,"update T set v=1 where id=1;commit");chk('interblocage : la priorité basse est sacrifiée',b.fin() and b2.fin() and b.e is None and 'deadlock' in str(b2.e),(b.e,b2.e))
# ---- catalogue et escalade
init();q(A,"begin tran;update T set v=1 where id=1");b=Bg(B,"select v from T where id=1")
r=q(C,"select request_session_id,resource_type,request_mode,request_status from sys.dm_tran_locks");chk('sys.dm_tran_locks : X accordé, S en attente',any(x[1]=='RID' and x[2]=='X' and x[3]=='GRANT' for x in r) and any(x[3]=='WAIT' for x in r),r)
chk('sp_who montre la session bloquante',any(x[4] for x in q(C,"exec sp_who")));q(A,"rollback");b.fin()
init();q(A,"insert T select 10000+a.id*1000+b.id,1,'e',1 from T a cross join T b where a.id<=12 and b.id<=1000");q(A,"begin tran;update T set v=0 where id>=10000")
r=q(C,"select resource_type,request_mode,count(*) from sys.dm_tran_locks group by resource_type,request_mode");chk('escalade en verrou de table',('OBJECT','X',1) in [tuple(x) for x in r] and not any(x[0]=='RID' for x in r),r);q(A,"rollback");chk('annulation exacte',q(C,"select count(*),sum(v) from T where id>=10000")==[(12000,12000)])
q(A,"begin tran;update T set v=5 where id=1;save tran s;update T set v=6 where id=2;rollback tran s;commit");chk('point de sauvegarde',q(C,"select sum(v) from T where id<=2")==[(25,)])
chk('aucun verrou oublié',q(C,"select count(*) from sys.dm_tran_locks")==[(0,)])
D=con();sp=q(D,"begin tran;update T set v=0 where id=3;select @@spid")[0][0];b=Bg(B,"select v from T where id=3");x=b.bloque();q(C,f"kill {sp}");chk('KILL libère les verrous de la session coupée',x and b.fin() and b.r==[(30,)],b.r)
# ---- invariants sous charge
def charge(iso,etat,n=6,tours=60):
    etats(etat);init();q(A,"create table K(id int primary key,v int);insert K select id,100 from T where id<=20")
    err=[];conf=[0];stop=[0];lect=[0]
    def w(g):
        k=con();rnd=random.Random(g);q(k,"set transaction isolation level "+iso)
        for _ in range(tours):
            a,b2=rnd.sample(range(1,21),2);x=rnd.randint(1,9)
            for essai in range(200):
                try:
                    q(k,f"begin tran;declare @s int;select @s=v from K {'with(updlock)' if iso in('read committed','repeatable read') else ''} where id={a};update K set v=@s-{x} where id={a};declare @t int;select @t=v from K {'with(updlock)' if iso in('read committed','repeatable read') else ''} where id={b2};update K set v=@t+{x} where id={b2};commit");break
                except Exception as e:
                    conf[0]+=1
                    if not any(z in str(e) for z in('deadlock','update conflict')): err.append(str(e));return
                    q(k,"if @@trancount>0 rollback")
    def l():
        k=con();q(k,"set transaction isolation level "+iso)
        while not stop[0]:
            try:
                s=q(k,"select sum(v),count(*) from K")[0]
                if tuple(s)!=(2000,20): err.append(f'somme lue {s}')
                lect[0]+=1
            except Exception as e:
                if 'deadlock' not in str(e): err.append(str(e))
    ts=[threading.Thread(target=w,args=(g,)) for g in range(n)];tl=[threading.Thread(target=l) for _ in range(2)];t0=time.time()
    for t in ts+tl:t.start()
    for t in ts:t.join()
    stop[0]=1
    for t in tl:t.join()
    s=q(C,"select sum(v) from K")[0][0];q(A,"drop table K")
    chk(f'{n}x{tours} virements, {iso}{", versions" if etat else ""} : {conf[0]} reprises, {lect[0]} lectures cohérentes, {time.time()-t0:.1f} s',s==2000 and not err,(s,err[:3]))
charge('read committed',False);charge('repeatable read',False);charge('serializable',False);charge('read committed',True);charge('snapshot',True);etats(False)
def biais(iso,etat):
    # chaque session lit les deux comptes et n'en débite un que si la somme le permet : la somme ne doit jamais devenir négative
    etats(etat);init();q(A,"create table W(id int primary key,v int);insert W values(1,50),(2,50)");neg=[0];err=[]
    def w(g):
        k=con();rnd=random.Random(g);q(k,"set transaction isolation level "+iso)
        for _ in range(80):
            try:
                i=rnd.randint(1,2);q(k,f"begin tran;declare @s int;select @s=sum(v) from W");q(k,f"if (select sum(v) from W)>=60 update W set v=v-60 where id={i};commit")
                if q(k,"select sum(v) from W")[0][0]<0:neg[0]+=1
                q(k,f"begin tran;if (select sum(v) from W)<60 update W set v=50;commit")
            except Exception as e:
                if not any(z in str(e) for z in('deadlock','update conflict')):err.append(str(e))
                q(k,"if @@trancount>0 rollback")
    ts=[threading.Thread(target=w,args=(g,)) for g in range(5)]
    for t in ts:t.start()
    for t in ts:t.join()
    q(A,"drop table W");return neg[0],err[:2]
for iso in('serializable','repeatable read'):r=biais(iso,False);chk('pas de biais d\'écriture en '+iso,r==(0,[]),r)
r=biais('snapshot',True);chk(f'biais d\'écriture en snapshot (admis, comme SQL Server) : {r[0]} cas',not r[1],r);etats(False)
print(ok,'réussis,',ko,'échecs')
