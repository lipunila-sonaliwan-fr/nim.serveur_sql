# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Plusieurs cœurs : mêmes résultats et mêmes erreurs qu'avec un seul, lectures simultanées, écritures exactes, KILL.
   python3 tests/multicoeur.py [exécutable] [secondes]   (lance ses propres serveurs, port 14390)"""
import os,random,shutil,signal,subprocess,sys,threading,time
import pymssql
EXE=sys.argv[1] if len(sys.argv)>1 else 'bin/serveur';DUREE=float(sys.argv[2]) if len(sys.argv)>2 else 12
D='/tmp/dmc';P=14390;ok=ko=0
def lance(*o):
    p=subprocess.Popen([EXE,f'--port={P}','--mot_de_passe=Test-1234',f'--dossier={D}',*o],stdout=subprocess.DEVNULL)
    for _ in range(100):
        try: cx('master').close();return p
        except Exception: time.sleep(.1)
    raise SystemExit('le serveur ne démarre pas')
def cx(db='MC'): return pymssql.connect(server='127.0.0.1',port=P,user='sa',password='Test-1234',database=db,autocommit=True)
def q(c,s):
    k=c.cursor();k.execute(s);r=[]
    while True:
        if k.description: r+=k.fetchall()
        if not k.nextset(): return r
def essai(n,b,d=''):
    global ok,ko
    if b: ok+=1
    else: ko+=1
    print(('OK    ' if b else 'ÉCHEC ')+n+(' : '+str(d)[:300] if d!='' and not b else ''),flush=True)
def res(c,s):
    try: return q(c,s)
    except pymssql.Error as e: return ('erreur',e.args[0],str(e.args[1])[:120])
shutil.rmtree(D,ignore_errors=True)
s=lance('--coeurs=4','--seuil_parallele=1000')
c=cx('master');q(c,"create database MC");c=cx()
q(c,"""create table dix(x int); insert dix values(0),(1),(2),(3),(4),(5),(6),(7),(8),(9)
create table t(id int primary key,g int,b bigint null,m decimal(12,2) null,s nvarchar(20) null,v varchar(10),d date,f float null)
insert t select n,n*7%97,case when n%11=0 then null else n*13%5000 end,case when n%13=0 then null else cast(n*31%99991 as decimal(12,2))/7 end,
 case when n%17=0 then null when n%2=0 then concat(N'Clé',n%50) else concat(N'cLé',n%50,' ') end,concat('v',n%7),dateadd(day,n%900,'2024-01-01'),n%1000/8.0
 from (select a.x+10*b.x+100*c.x+1000*d.x+10000*e.x+100000*z.x n from dix a,dix b,dix c,dix d,dix e,(select x from dix where x<2)z)y
create table r(id int primary key,nom nvarchar(20),p int); insert r select id,concat(N'nom',id%9),id%5 from t where id<90
delete t where id%101=0
create index ib on t(b) include(m)""")
# ---- 1. mêmes lignes, même ordre, mêmes erreurs qu'avec MAXDOP 1
R=random.Random(7)
Q=["select * from t where g=5","select id,s from t where s like 'clé1%' and m>1000","select g,count(*),count(m),sum(b),sum(m),avg(m),avg(b),min(s),max(s),min(d),max(m) from t group by g",
"select s,count(*),min(v) from t group by s","select min(s),max(s),sum(m),count(b),avg(f),stdev(f) from t","select count(distinct s),sum(f) from t where id%3=1",
"select top 5000 id,s,m from t order by s,m desc","select id,s from t order by s desc,g,id offset 900 rows fetch next 3000 rows only",
"select t.id,r.nom from t join r on r.id=t.g where t.m<3000","select r.nom,count(*),sum(t.m) from r left join t on t.g=r.id and t.v='v3' group by r.nom",
"select t.id,r.id from t full join r on r.id=t.g and r.p=2 where t.id is null or t.id<3000","select a.id,b.id from t a join t b on a.id=b.g*7+1 and a.s=b.s where b.id<20000",
"select id,row_number() over(partition by g order by m desc,id),sum(b) over(partition by v) from t where id<60000","select distinct g,v from t where b>100","select upper(s)+'-'+v,round(m*1.196,1),datediff(month,d,'2026-05-01') from t where year(d)=2025",
"select v,g,sum(b),grouping(g) from t group by rollup(v,g)","select x.g,x.n from(select g,count(*) n from t group by g having count(*)>1990)x order by x.n desc,x.g","select g from t where id<9000 union select g+50 from t where id>9000",
"select sum(id*b) from t","select 1/(id-77777) from t","select cast(s as int) from t where id>50000","select g,sum(b*b*b*b*b) from t group by g","select max(m/(g-3)) from t where v='v1'","select cast(sum(b) as tinyint) from t","select * from t where b between 100 and 400",
"select id from t where g in(1,2,3,5,8) and not(v='v2' or s is null)","select case when m is null then N'sans' when m>5000 then N'grand' else s end k,count_big(*) from t group by case when m is null then N'sans' when m>5000 then N'grand' else s end"]
def alea():
    p=[f"b>{R.randint(0,5000)}",f"g%{R.randint(2,9)}={R.randint(0,3)}",f"s like '%{R.choice('123É')}%'","m is not null",f"d<'2025-{R.randint(1,12):02}-11'",f"v in('v1','v{R.randint(2,6)}','v0','V5')",f"len(s)>{R.randint(3,5)}",f"isnull(m,0)/{R.randint(1,9)}>{R.randint(0,900)}"]
    w=' and '.join(R.sample(p,R.randint(1,3)))
    k=R.choice(['g','v','s','g,v','year(d)','upper(s)'])
    return R.choice([f"select id,s,m,f from t where {w}",f"select {k},count(*),sum(m),min(s),max(b),avg(b) from t where {w} group by {k}",f"select top {R.randint(1,9000)} id,{k} from t where {w} order by {R.choice(['s,id','m desc,id','v,g desc,id'])}",
     f"select r.nom,t.id,t.m+r.p from t {R.choice(['','left ','right '])}join r on r.id=t.g and {w.replace('id','t.id') if 0 else 'r.p<'+str(R.randint(1,6))} where t.id<{R.randint(5000,190000)}"])
Q+=[alea() for _ in range(150)]
mal=[]
for x in Q:
    a,b=res(c,x+' option(maxdop 1)'),res(c,x)
    if a!=b and repr(a)!=repr(b): mal.append((x,repr(a)[:80],repr(b)[:80]))
essai(f'{len(Q)} requêtes : lignes, ordre et erreurs identiques avec 1 et 4 fils',not mal,mal[:2])
n=q(c,"select count(*) from sys.dm_os_workers")[0][0]
essai('des fils auxiliaires ont travaillé',n>=1,n)
q(c,"set statistics tree on");r=repr(q(c,"select g,sum(m) from t where b>5 group by g"));q(c,"set statistics tree off");essai('le plan indique les fils employés','fils' in r,r[-300:])
# ---- 2. lectures simultanées pendant des écritures ; petite mémoire pour forcer les évictions
def melee(nom,ini,*opts):
    global s,c
    s.terminate();s.wait();s=lance('--coeurs=4','--seuil_parallele=1000',*opts);c=cx()
    q(c,"drop table if exists cpt; create table cpt(id int primary key,solde int,lot int); insert cpt select id,100,id%20 from t where id between 1 and 4000; create index il on cpt(lot)")
    q(c,ini)
    q(c,"create or alter function f1(@x int) returns int as begin declare @t table(a int); insert @t values(@x),(@x+1); return (select sum(a) from @t) end")
    q(c,"create or alter function f2(@g int) returns @r table(id int primary key,s nvarchar(20)) as begin insert @r select top 20 id,s from t where g=@g order by id; update @r set s=upper(s); return end")
    q(c,"""create or alter procedure rapport @g int as begin
 set nocount on; declare @n int; create table #w(g int,n int,m decimal(38,2));
 insert #w select g,count(*),sum(m) from t where g>=@g group by g; create index iw on #w(g); update #w set n=n+1; select @n=sum(n-1) from #w;
 if @n<>(select count(*) from t where g>=@g) raiserror('rapport faux',16,1);
 declare @v table(k int primary key,x int); declare @k int,@z int=0; insert @v select id,dbo.f1(id) from dbo.f2(@g);
 declare cu cursor local for select k from @v order by k; open cu; fetch next from cu into @k;
 while @@fetch_status=0 begin set @z+=@k; fetch next from cu into @k end; close cu; deallocate cu;
 if @z*2+20<>(select sum(x) from @v) raiserror('fonctions fausses',16,1); select count(*),@n from #w end""")
    fin=time.time()+DUREE;err=[];nb={}
    att=[q(c,x)[0] for x in("select count(*),sum(m),min(s) from t","select sum(b),count(distinct s) from t where g<40")]
    tot=q(c,"select sum(solde) from cpt")[0][0]
    def fil(nm,f):
        try:
            k=cx();i=0
            while time.time()<fin and not err: f(k,i);i+=1
            nb[nm]=nb.get(nm,0)+i
        except Exception as e: err.append((nm,repr(e)[:250]))
    def lit(k,i):
        if q(k,"select count(*),sum(m),min(s) from t")[0]!=att[0]: raise Exception('agrégat faux')
        if q(k,"select sum(b),count(distinct s) from t where g<40")[0]!=att[1]: raise Exception('agrégat faux')
    def solde(k,i):
        x=q(k,"select sum(solde) from cpt")[0][0]
        if x!=tot: raise Exception(f'somme {x} au lieu de {tot}')
    def vire(k,i):
        a,b=random.sample(range(1,4001),2)
        try:
            if q(k,f"select count(*) from cpt where id in({a},{b})")[0][0]==2: q(k,f"set xact_abort on; begin tran; update cpt set solde=solde-1 where id={min(a,b)}; update cpt set solde=solde+1 where id={max(a,b)}; commit")
        except pymssql.Error as e:
            if '1205' not in str(e): raise
    def ajoute(k,i):
        z=5000+threading.get_ident()%1000*100+i%50
        try: q(k,f"insert cpt values({z*10+i%7},0,{i%20}); delete cpt where id={z*10+i%7}")
        except pymssql.Error as e:
            if '2627' not in str(e) and '1205' not in str(e): raise
    def rapport(k,i):
        r=q(k,f"exec rapport {i%90}")
        if r[0][0]!=97-i%90: raise Exception('rapport '+repr(r))
    def divers(k,i):
        q(k,"select count(*) from sys.dm_exec_requests; select name from sys.tables; select r.nom,count(*) from t join r on r.id=t.g group by r.nom order by 1; select newid(),(select max(id) from t where g=r.id) from r")
    th=[threading.Thread(target=fil,args=a) for a in(('lit',lit),('lit',lit),('solde',solde),('solde',solde),('vire',vire),('vire',vire),('ajoute',ajoute),('rapport',rapport),('rapport',rapport),('divers',divers))]
    [x.start() for x in th]
    for x in th: x.join(120)
    coince=any(x.is_alive() for x in th)
    essai(nom,not err and not coince,err or 'bloqué');print('      ',nb,flush=True)
    essai('... table et index cohérents',q(c,"select sum(solde) from cpt")[0][0]==tot and q(c,"select sum(solde) from cpt with(index(il)) where lot between 0 and 19")[0][0]==tot and s.poll() is None)
    k=c.cursor();k.execute("dbcc checkdb");essai('... DBCC CHECKDB',s.poll() is None)
melee('lectures versionnées et virements',"alter database MC set read_committed_snapshot on")
melee('lectures versionnées et virements, cache de 16 Mo',"select 1",'--memoire_max_mo=16')
melee('lectures à verrous et virements',"alter database MC set read_committed_snapshot off",'--memoire_max_mo=24')
# ---- 3. une longue lecture n'empêche ni les autres lectures, ni sp_who, ni KILL
q(c,"checkpoint")
long="select count(*) from t a join t b on a.g=b.g and a.id<b.id*2 where a.f+b.f<0"
k=cx();spid=q(k,"select @@spid")[0][0];fini=[]
def lente():
    try: q(k,long);fini.append('fin')
    except Exception as e: fini.append(repr(e)[:80])
h=threading.Thread(target=lente);h.start();time.sleep(1)
t0=time.time();q(c,"select count(*) from r");e1=time.time()-t0
w=threading.Thread(target=lambda:q(cx(),"update r set p=p"));w.start();time.sleep(.3)
t0=time.time();v=q(cx(),f"select status from sys.dm_exec_requests where session_id={spid}");e2=time.time()-t0
t0=time.time();q(cx(),f"kill {spid}");h.join(20);e3=time.time()-t0;w.join(20)
essai('petite lecture pendant une longue',e1<.5 and not (fini and fini[0]=='fin'),(e1,fini))
essai('état des sessions visible, même avec un écrivain en attente',v and v[0][0].strip()=='running' and e2<1,(v,e2))
essai('KILL arrête la requête en cours',e3<3 and fini and fini[0]!='fin' and not w.is_alive(),(e3,fini))
# ---- 4. un seul cœur : même serveur, aucun fil auxiliaire
s.terminate();s.wait();s=lance('--coeurs=1','--seuil_parallele=10');c=cx();q(c,"select g,sum(m) from t group by g")
essai('coeurs = 1 : aucun fil auxiliaire',q(c,"select count(*) from sys.dm_os_workers")[0][0]==0)
s.terminate();s.wait();shutil.rmtree(D,ignore_errors=True)
print(ok,'réussis,',ko,'échecs');sys.exit(ko>0)
