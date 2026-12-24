# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Tables temporaires : isolement entre sessions, portée, catalogue, quota, fichier rendu à la déconnexion."""
import pytds,sys,os,glob,time
P=int(sys.argv[1]) if len(sys.argv)>1 else 14330;DIR=sys.argv[2] if len(sys.argv)>2 else None
def cx(): return pytds.connect('127.0.0.1','master','sa','Test-1234',port=P,autocommit=True,timeout=120)
ok=ko=0
def chk(n,b,i=''):
    global ok,ko;print('OK    ' if b else 'ÉCHEC ',n,'' if b else i);ok+=bool(b);ko+=not b
def q(k,s):
    k.execute(s);r=None
    while True:
        if k.description:r=k.fetchall()
        if not k.nextset():return r
def er(k,s):
    try:q(k,s);return ''
    except Exception as e:return str(e)
X,Y=cx(),cx();A,B=X.cursor(),Y.cursor()
q(A,"create table #t(id int primary key,v varchar(9));insert #t values(1,'a'),(2,'a')");q(B,"create table #t(x float,y int);insert #t values(9,9)")
chk('même nom, deux tables',q(A,"select count(*),max(v) from #t")==[(2,'a')] and q(B,"select x from #t")==[(9.0,)])
chk("les colonnes de l'autre session n'existent pas ici",'Invalid column' in er(B,"select v from #t"))
chk('tempdb.sys.tables montre les deux, noms uniques',(lambda r:len(r)==2 and len({x[0] for x in r})==2)(q(A,"select name from tempdb.sys.tables where name like '#t%'")))
chk("object_id('tempdb..#t') : la sienne",q(A,"select count(*) from tempdb.sys.columns where object_id=object_id('tempdb..#t') and name in('id','v')")==[(2,)] and q(B,"select name from tempdb.sys.columns where object_id=object_id('tempdb..#t') order by column_id")==[('x',),('y',)])
chk('object_name',q(A,"select object_name(object_id('tempdb..#t'))")==[('#t',)])
chk('invisible depuis master.sys.tables',q(A,"select count(*) from sys.tables where name like '#t%'")==[(0,)])
q(A,"create or alter procedure ptmp as begin create table #p(i int);insert #p values(1);insert #t values(3,'p');select * from #p end")
chk("table locale d'une procédure détruite à la sortie",q(A,"exec ptmp")==[(1,)] and 'Invalid object' in er(A,"select * from #p"));chk("... la procédure voit celle de l'appelant",q(A,"select count(*) from #t")==[(3,)])
chk('ROLLBACK sur une table temporaire',q(A,"begin tran;delete #t;create table #r(i int);rollback;select count(*),object_id('tempdb..#r') from #t")==[(3,None)])
q(A,"create table ##g(i int);insert ##g values(7)");chk('##globale visible des autres',q(B,"select i from ##g")==[(7,)])
q(A,"begin tran;update ##g set i=8");chk('... et verrouillée comme une table ordinaire','Lock request' in er(B,"set lock_timeout 100;select i from ##g"));q(A,"commit")
q(A,"select a.object_id i,replicate('z',200) s into #gros from sys.all_objects a cross join (select top 30 1 x from sys.all_objects) b")
r=q(A,"select session_id,user_objects_alloc_page_count from sys.dm_db_session_space_usage");chk('espace compté par session',max(r,key=lambda x:x[1])[1]>10,r)
q(A,"exec sp_atlas_temporaires")
sp=q(A,"select @@spid")[0][0]
X.close();time.sleep(.5)
chk('déconnexion : ##globale détruite','Invalid object' in er(B,"select * from ##g"));chk('... tables locales aussi',q(B,"select count(*) from tempdb.sys.tables")==[(1,)])
if DIR:chk('... fichier supprimé',not os.path.exists(f'{DIR}/tempdb/session-{sp}.sdb'),glob.glob(DIR+'/tempdb/*'))
if len(sys.argv)>3:   # serveur lancé avec un quota de 20 Mo
    e=er(B,"select a.object_id i,replicate('z',200) s into #gros from sys.all_objects a cross join (select top 200 1 x from sys.all_objects) b");chk('quota dépassé : erreur 1105','tempdb' in e or 'espace' in e.lower() or 'space' in e.lower(),e)
    chk('... la session continue',q(B,"select count(*) from #t")==[(1,)] and q(B,"select sum(user_objects_alloc_page_count) from sys.dm_db_session_space_usage")[0][0]<400);Z=cx();chk('... les autres aussi',q(Z.cursor(),"select count(*) from sys.databases")[0][0]>3)
print(ok,'réussis,',ko,'échecs')
