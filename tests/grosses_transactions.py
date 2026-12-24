# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Transactions bien plus grosses que la mémoire accordée : UPDATE, DELETE, annulation totale et partielle,
lecteurs simultanés, arrêt brutal au milieu, reprise. Usage : grosses_transactions.py LIGNES CACHE_MO [exécutable] [court]"""
import pytds,subprocess,sys,time,shutil,os,signal,glob,threading
N=int(sys.argv[1]);M=sys.argv[2];EXE=sys.argv[3] if len(sys.argv)>3 else os.path.join(os.path.dirname(os.path.abspath(__file__)),'../bin/serveur');D='/tmp/dgt';P=14378
shutil.rmtree(D,ignore_errors=True);ok=ko=0
def chk(n,b,i=''):
    global ok,ko;print('OK    ' if b else 'ÉCHEC ',n,'' if b else i,flush=True);ok+=bool(b);ko+=not b
def lance():
    p=subprocess.Popen([EXE,'--dossier='+D,'--mot_de_passe=Test-1234',f'--port={P}','--memoire_max_mo='+M],stdout=subprocess.DEVNULL)
    for _ in range(2000):
        try:pytds.connect('127.0.0.1','master','sa','Test-1234',port=P).close();return p
        except Exception:time.sleep(.05)
def con(db='GT'):return pytds.connect('127.0.0.1',db,'sa','Test-1234',port=P,autocommit=True,timeout=900).cursor()
def q(k,s):
    k.execute(s);r=None
    while True:
        if k.description:r=k.fetchall()
        if not k.nextset():return r
def mem(p,c='VmHWM'):
    return int([l for l in open(f'/proc/{p.pid}/status') if l.startswith(c)][0].split()[1])//1024
def zero(p):open(f'/proc/{p.pid}/clear_refs','w').write('5')
def t(p,nom,k,s):
    zero(p);t0=time.time();r=q(k,s);print(f'       {nom} : {time.time()-t0:.1f} s, pic {mem(p)} Mo',flush=True);return r
ETAT="select count(*),sum(cast(a as bigint)),sum(cast(len(s) as bigint)),checksum_agg(checksum(id,a,s)) from G"
p=lance();q(con('master'),"create database GT");k=con()
q(k,"create table G(id int primary key,a int,s varchar(60));create index ia on G(a)")
t(p,'chargement',k,f"insert G select top {N} row_number() over(order by (select 1)),0,'valeur initiale assez longue '+cast(row_number() over(order by (select 1)) as varchar(9)) from (select top 2000 1 x from sys.all_objects) a cross join (select top {N//2000+1} 1 x from (select 1 x from sys.all_objects union all select 1 from sys.all_objects union all select 1 from sys.all_objects) z) b")
q(k,"checkpoint");e0=q(k,ETAT);U="update G set a=id%1000,s=s+' modifiée'"
q(k,"begin tran");t(p,f'UPDATE de {N} lignes',k,U);e1=q(k,ETAT);chk('modifié',e1!=e0)
if 'court' in sys.argv:p.kill();sys.exit()
print('      ',q(k,"exec sp_atlas_transactions")[0][:8]);print('       journal',sum(map(os.path.getsize,glob.glob(D+'/journal-*')))>>20,'Mo, données',os.path.getsize(D+'/donnees.sdb')>>20,'Mo, tempdb',{os.path.basename(f):os.path.getsize(f)>>20 for f in glob.glob(D+'/tempdb/*')})
q(k,"save tran s");t(p,'DELETE partiel',k,"delete G where id%2=0");chk('supprimé',q(k,"select count(*) from G")==[(N-N//2,)])
t(p,'retour au point de sauvegarde',k,"rollback tran s");chk('état du point de sauvegarde',q(k,ETAT)==e1)
t(p,'ROLLBACK',k,"rollback");chk('état initial',q(k,ETAT)==e0);chk("fichier d'annulation supprimé",not glob.glob(D+'/tempdb/annulation*'))
q(k,"dbcc checkdb")
# arrêt brutal avant validation
q(k,"begin tran");q(k,U);p.send_signal(signal.SIGKILL);p.wait();t0=time.time();p=lance();print(f'       redémarrage sans validation : {time.time()-t0:.1f} s, pic {mem(p)} Mo');k=con();chk('arrêt brutal avant COMMIT : rien',q(k,ETAT)==e0)
# annulation partielle, puis validation, puis arrêt brutal
q(k,"begin tran");q(k,U);q(k,"save tran s");q(k,"delete G where id%3=0");q(k,"rollback tran s");q(k,"update G set a=-1 where id=1");e2=q(k,ETAT);q(k,"commit")
g=sum(map(os.path.getsize,glob.glob(D+'/journal-*')))>>20;p.send_signal(signal.SIGKILL);p.wait();t0=time.time();p=lance();print(f'       reprise d\'un journal de {g} Mo : {time.time()-t0:.1f} s, pic {mem(p)} Mo');k=con();chk('arrêt brutal après COMMIT : tout',q(k,ETAT)==e2);q(k,"dbcc checkdb")
chk('index exact',q(k,"select count(*) from G where a=7")==[(N//1000,)])
# lecteurs pendant la modification, avec versions
q(con('master'),"alter database GT set read_committed_snapshot on");q(con('master'),"alter database GT set allow_snapshot_isolation on");k=con();L=con()
S=con();q(S,"set transaction isolation level snapshot;begin tran");chk('instantané ouvert',q(S,"select a from G where id=5")==[(5,)])
q(k,"begin tran");t(p,'UPDATE avec versions',k,"update G set a=a+1,s='court'");e3=q(k,ETAT)
chk('lecteur : état validé, sans attendre',t(p,'lecture pendant la modification',L,ETAT)==e2)
t0=time.time();r=[q(L,f"select a from G where id={i}")[0][0] for i in range(5,205)];chk(f'200 recherches par clé en {time.time()-t0:.2f} s',r==[i%1000 for i in range(5,205)])
q(k,"commit");chk('après COMMIT',q(L,ETAT)==e3);chk('instantané inchangé après COMMIT',t(p,"lecture de l'instantané",S,ETAT)==e2)
q(k,"delete G where id%2=1");chk('... ni après une deuxième validation',q(S,ETAT)==e2 and q(S,"select count(*) from G where a=7")==[(N//1000,)])
try:q(S,"update G set a=0 where id=6");chk('conflit',False)
except Exception as e:chk('conflit de mise à jour 3960','update conflict' in str(e),e)
q(S,"if @@trancount>0 rollback");q(k,"update G set a=0 where id=2");chk('versions rendues',not glob.glob(D+'/tempdb/versions*'),glob.glob(D+'/tempdb/*'))
# déclencheur et OUTPUT
q(k,"create table J(n int,d bigint,i bigint)");q(k,"create trigger tg on G after update as insert J select (select count(*) from deleted),(select sum(cast(a as bigint)) from deleted),(select sum(cast(a as bigint)) from inserted)")
s0=q(k,"select sum(cast(a as bigint)),count(*) from G")[0];t(p,'UPDATE avec déclencheur',k,"update G set a=a+2");chk('inserted et deleted complets',q(k,"select * from J")==[(s0[1],s0[0],s0[0]+2*s0[1])])
t(p,'DELETE total',k,"delete G");chk('vide',q(k,"select count(*) from G")==[(0,)]);q(k,"checkpoint");q(k,"dbcc checkdb")
p.kill();print(ok,'réussis,',ko,'échecs');shutil.rmtree(D,ignore_errors=True)
