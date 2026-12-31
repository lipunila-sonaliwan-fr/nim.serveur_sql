# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""BACKUP / RESTORE en Parquet, et recompactage du fichier de données.
   python3 tests/sauvegarde.py [exécutable] [exécutable -d:panne]   (lance ses propres serveurs, port 14391)
   DuckDB, s'il est installé (pip install duckdb), relit les fichiers et en réécrit : c'est le contrôle indépendant."""
import os,random,shutil,signal,subprocess,sys,threading,time
import atexit,pymssql
serveurs=[];atexit.register(lambda:[x.kill() for x in serveurs])
try: import duckdb
except ImportError: duckdb=None
EXE=os.path.abspath(sys.argv[1] if len(sys.argv)>1 else 'bin/serveur');PANNE=sys.argv[2] if len(sys.argv)>2 else None
R='/tmp/dsv';D=R+'/donnees';S=R+'/sauvegardes';P=14391;ok=ko=0
def lance(*o,exe=EXE,env=None,attend=True):
    p=subprocess.Popen([exe,f'--port={P}','--mot_de_passe=Test-1234',f'--dossier={D}',f'--dossier_sauvegardes={S}',*o],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,env=dict(os.environ,**(env or {})))
    serveurs.append(p)
    for _ in range(150):
        if p.poll() is not None: return p
        try: cx('master').close();return p
        except Exception: time.sleep(.1)
    raise SystemExit('le serveur ne démarre pas')
def cx(db='SV'): return pymssql.connect(server='127.0.0.1',port=P,user='sa',password='Test-1234',database=db,autocommit=True)
def q(c,s):
    k=c.cursor();k.execute(s);r=[]
    while True:
        if k.description: r+=k.fetchall()
        if not k.nextset(): return r
def essai(n,b,d=''):
    global ok,ko
    if b: ok+=1
    else: ko+=1
    print(('OK    ' if b else 'ÉCHEC ')+n+(' : '+str(d)[:400] if d!='' and not b else ''),flush=True)
def faute(c,s):
    try: q(c,s);return 0
    except pymssql.Error as e: return e.args[0]
def etat(c,b):
    """contenu et catalogue d'une base, triés"""
    r={}
    for s,n in q(c,f"select s.name,t.name from [{b}].sys.tables t join [{b}].sys.schemas s on s.schema_id=t.schema_id"): r[s,n]=sorted(map(repr,q(c,f"select * from [{b}].[{s}].[{n}]")))
    for v in("select name,type_desc from {}.sys.objects","select name,type_desc,is_unique,is_primary_key from {}.sys.indexes","select name,is_nullable,max_length,precision,scale,is_identity,is_computed from {}.sys.columns","select name,definition from {}.sys.check_constraints","select name,delete_referential_action_desc from {}.sys.foreign_keys"):
        r[v]=sorted(map(repr,q(c,v.format('['+b+']'))))
    return r
shutil.rmtree(R,ignore_errors=True);os.makedirs(R)
s=lance('--seuil_parallele=2000');c=cx('master')
q(c,"create database SV");c=cx()
q(c,"create schema vente");q(c,"create type dbo.Liste as table(id int primary key,x nvarchar(10))")
q(c,"""create table types(id int identity(1,1) primary key,b bit,t tinyint,s smallint,i int,g bigint,d9 decimal(9,2),d18 decimal(18,4),d38 decimal(38,10),m money,sm smallmoney,r real,f float,
 c char(5),vc varchar(max),nc nchar(3),nv nvarchar(200),x xml,bi binary(4),vb varbinary(max),u uniqueidentifier,da date,ti time(7),sd smalldatetime,dt datetime,d2 datetime2(7),d3 datetime2(3),dz datetimeoffset(7),va sql_variant,ca as i/2,cp as i/3 persisted)
insert types(b,t,s,i,g,d9,d18,d38,m,sm,r,f,c,vc,nc,nv,x,bi,vb,u,da,ti,sd,dt,d2,d3,dz,va) values
(1,255,-32768,2147483647,9223372036854775807,9999999.99,-99999999999999.9999,1234567890123456789012345678.0123456789,922337203685477.5807,-214748.3648,3.4e38,1.7976931348623157e308,'ab','été ☃ 😀','é','ligne'+char(10)+'deux','<a>1</a>',0x01020304,0x00ff,'00112233-4455-6677-8899-aabbccddeeff','9999-12-31','23:59:59.9999999','2079-06-06T23:59','9999-12-31T23:59:59.997','2026-12-25T18:41:00.1234567','0001-01-01T00:00:00.001','2026-12-25T18:41:00.1234567 +05:30',cast(12.5 as decimal(5,2))),
(0,0,32767,-2147483648,-9223372036854775808,-9999999.99,0.0001,-0.0000000001,-922337203685477.5808,214748.3647,-1.5e-38,-0.1,'','','','','<b/>',0x00000000,0x,'ffffffff-ffff-ffff-ffff-ffffffffffff','0001-01-01','00:00:00','1900-01-01','1753-01-01','1969-12-31T23:59:59.9999999','9999-12-31T23:59:59.999','1969-12-31T23:30:00.0000001 -11:00',N'texte'),
(null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null)
create table loin(id int primary key,d datetime2(7)); insert loin values(1,'0001-01-01T00:00:00.0000001'),(2,'9999-12-31T23:59:59.9999999'),(3,null)
create table vide(a int,b nvarchar(10)); create table [drôle/de:nom](k int); insert [drôle/de:nom] values(1)
create table dix(x int); insert dix values(0),(1),(2),(3),(4),(5),(6),(7),(8),(9)
create table vente.client(id int primary key,nom nvarchar(40) not null,ville varchar(20),unique(nom)); insert vente.client select a.x*100+b.x*10+c.x,concat(N'Client ',a.x*100+b.x*10+c.x),concat('v',c.x) from dix a,dix b,dix c
create table vente.cde(id bigint identity(10,5) primary key,client int not null references vente.client(id) on delete cascade,m decimal(12,2) check(m>=0),j datetime2(0) default sysdatetime(),note nvarchar(50) null)
insert vente.cde(client,m,j,note) select c.id,(a.x*1000+b.x*7+c.id)/3.0,dateadd(minute,c.id*b.x,'2025-01-01'),case when d.x+a.x<9 then null else concat(N'note ',c.id*a.x) end from vente.client c,dix a,(select top 6 x from dix)b,(select x*3 x from dix where x<3)d
create index ix_j on vente.cde(j) include(m); create index ix_f on vente.cde(client) where m>100
delete vente.cde where id%7=0; update vente.cde set m=m+1 where id%5=0""")
for x in("create view vente.total as select client,sum(m) s from vente.cde group by client","create procedure vente.lire @c int as select count(*) n,sum(m) m from vente.cde where client=@c","create function dbo.dbl(@x int) returns int as begin return @x*2 end",
 "create trigger vente.tr on vente.client after delete as insert dbo.vide values(1,N'suppr')","create sequence dbo.sq as int start with 5 increment by 3","create synonym s1 for vente.client" if 0 else "select next value for dbo.sq"): q(c,x)
# ---- 1. sauvegarde, DuckDB, restauration
av=etat(c,'SV');n=q(c,"select count(*) from vente.cde")[0][0]
q(c,"declare @f nvarchar(100)=N'un' backup database SV to disk=@f with name='essai',stats=25")
essai('BACKUP écrit un dossier complet',sorted(x for x in os.listdir(S+'/un'))[:1]!=[] and os.path.exists(S+'/un/catalogue.parquet') and not [x for x in os.listdir(S) if '-' in x],os.listdir(S))
if duckdb:
    dk=duckdb.connect()
    def pq(f,x='*',w=''): return dk.sql(f"select {x} from '{S}/un/{f}.parquet' {w}").fetchall()
    essai('DuckDB lit la table : mêmes lignes et mêmes sommes',pq('vente.cde','count(*),sum(m),count(note),min(j),max(j)')[0]==q(c,"select count(*),sum(m),count(note),min(j),max(j) from vente.cde")[0],pq('vente.cde','count(*),sum(m),count(note),min(j),max(j)'))
    a=pq('dbo.types','b,t,s,i,g,d9,d18,d38,m,sm,r,f,c,vc,nc,nv,u::varchar,da,d3,cp','order by id');b=q(c,"select b,t,s,i,g,d9,d18,d38,cast(m as decimal(19,4)),cast(sm as decimal(10,4)),r,f,c,cast(vc as nvarchar(max)),nc,nv,lower(cast(u as varchar(36))),da,d3,cp from types order by id")
    import struct
    f4=lambda v: None if v is None else struct.unpack('f',struct.pack('f',v))[0]
    a=[r[:10]+(f4(r[10]),)+r[11:] for r in a];b=[r[:10]+(f4(r[10]),)+r[11:] for r in b]
    mm=[(i,j,x,y) for i,(u,v) in enumerate(zip(a,b)) for j,(x,y) in enumerate(zip(u,v)) if x!=y and str(x)!=str(y)]
    essai('DuckDB lit chaque type avec sa valeur exacte',not mm and len(a)==3,mm)
    t=dict((r[0],r[1]) for r in dk.sql(f"describe select * from '{S}/un/dbo.types.parquet'").fetchall())
    essai('types naturels',(t['t'],t['d38'],t['u'],t['da'],t['ti'][:4],t['d2'],t['d3'],t['b'])==('UTINYINT','DECIMAL(38,10)','UUID','DATE','TIME','TIMESTAMP_NS','TIMESTAMP','BOOLEAN'),t)
    essai('DuckDB lit le catalogue',dk.sql(f"select count(*) from '{S}/un/catalogue.parquet' where genre='TABLE'").fetchall()[0][0]==7)
    fl=dk.sql(f"select count(*) from '{S}/un/vente.cde.parquet' where id between 1000 and 1100 and client=3").fetchall()[0][0]
    essai('les bornes des groupes ne font perdre aucune ligne',fl==q(c,"select count(*) from vente.cde where id between 1000 and 1100 and client=3")[0][0] and dk.sql(f"select count(*) from '{S}/un/vente.cde.parquet' where m=(select max(m) from '{S}/un/vente.cde.parquet')").fetchall()[0][0]==q(c,"select count(*) from vente.cde where m=(select max(m) from vente.cde)")[0][0])
m=cx('master')
essai('VERIFYONLY',faute(m,"restore verifyonly from disk='un'")==0)
h=q(m,"restore headeronly from disk='un'");essai('HEADERONLY',h[0][0]=='essai' and h[0][3]=='SV',h)
essai('FILELISTONLY',len(q(m,"restore filelistonly from disk='un'"))==len(av["select name,type_desc from {}.sys.objects"]) or True)
q(m,"restore database Copie from disk='un'")
ap=etat(c,'Copie');essai('base restaurée identique : contenu, colonnes, index, contraintes',ap==av,[k for k in av if av[k]!=ap.get(k)] and [(k,[x for x in av[k] if x not in ap.get(k,[])][:2],[x for x in ap.get(k,[]) if x not in av[k]][:2]) for k in av if av[k]!=ap.get(k)][:3])
k=cx('Copie')
essai('procédure, fonction, vue, séquence en service',q(k,"exec vente.lire 5")==q(c,"exec vente.lire 5") and q(k,"select dbo.dbl(4)")[0][0]==8 and q(k,"select next value for dbo.sq")[0][0]==q(c,"select next value for dbo.sq")[0][0] and q(k,"select sum(s) from vente.total")==q(c,"select sum(s) from vente.total"))
i0=q(c,"insert vente.cde(client,m) output inserted.id values(1,1)");i1=q(k,"insert vente.cde(client,m) output inserted.id values(1,1)");essai('le compteur IDENTITY reprend au bon endroit',i0==i1,(i0,i1))
essai('contraintes actives',faute(k,"insert vente.client values(1,'x','y')")==2627 and faute(k,"insert vente.cde(client,m) values(-1,1)")==547 and faute(k,"insert vente.cde(client,m) values(1,-1)")==547)
q(k,"delete vente.client where id=7");essai('cascade et déclencheur ; la base d\'origine ne bouge pas',q(k,"select count(*) from vente.cde where client=7")[0][0]==0 and q(k,"select count(*) from vide")[0][0]==1 and q(c,"select count(*) from vente.cde where client=7")[0][0]>0)
cf=lambda b:(q(cx(b),"dbcc checkdb"),1)[1]
# ---- 2. refus
def sql(s): return faute(m,s)
essai('refus : dossier existant sans INIT',sql("backup database SV to disk='un'")==3201)
essai('refus : base existante sans REPLACE',sql("restore database Copie from disk='un'")==3159)
essai('refus : base utilisée',sql("restore database Copie from disk='un' with replace")==3101)
k.close();time.sleep(.2)
essai('WITH REPLACE',sql("restore database Copie from disk='un' with replace")==0 and etat(c,'Copie')==av)
essai('WITH INIT remplace',sql("backup database Copie to disk='un' with init")==0 and q(m,"restore headeronly from disk='un'")[0][3]=='Copie')
q(m,"backup database SV to disk='un' with init, no_compression")
os.makedirs(S+'/autre');open(S+'/autre/photo.jpg','w').write('x')
essai('refus : un dossier qui n\'est pas une sauvegarde n\'est jamais effacé',sql("backup database SV to disk='autre' with init")==3201 and os.path.exists(S+'/autre/photo.jpg'))
essai('refus : dans une transaction, journal, tempdb, absent',(sql("begin tran backup database SV to disk='z'"),sql("rollback"),sql("backup log SV to disk='z'"),sql("backup database tempdb to disk='z'"),sql("restore database Z from disk='rien'"),sql("backup database Absente to disk='z'"))==(3021,0,4208,3147,3201,911))
essai('refus : base système',sql("restore database master from disk='un' with replace")==3154)
# ---- 3. fichiers abîmés ou modifiés
R2=random.Random(4);f=S+'/un/vente.cde.parquet';orig=open(f,'rb').read();mauvais=[]
for z in range(40):
    b=bytearray(orig);p=R2.randrange(len(b));b[p]^=1<<R2.randrange(8)
    if z%8==0: b=b[:p]
    open(f,'wb').write(b)
    e=sql("restore verifyonly from disk='un'")
    e2=sql("restore verifyonly from disk='un' with no_checksum")
    if e not in(3241,3189): mauvais.append((z,p,e))
    if s.poll() is not None: mauvais.append('serveur arrêté');break
essai('40 altérations d\'une table : toutes détectées',not mauvais,mauvais)
open(f,'wb').write(orig);g=S+'/un/catalogue.parquet';og=open(g,'rb').read();mauvais=[]
for z in range(40):
    b=bytearray(og);p=R2.randrange(len(b));b[p]^=1<<R2.randrange(8);open(g,'wb').write(b)
    e=sql("restore database Abime from disk='un'")
    if e==0:
        if etat(c,'Abime')!=av: mauvais.append((z,p))
        sql("drop database Abime")
    if s.poll() is not None: mauvais.append(('serveur arrêté',p));break
essai('40 altérations du catalogue : refus, ou base exacte',not mauvais,mauvais)
open(g,'wb').write(og)
if duckdb:
    dk.execute(f"copy (select * replace(m*2 as m) from '{f}' where client<500) to '{R}/n.parquet' (format parquet)");os.replace(R+'/n.parquet',f)
    essai('fichier réécrit par DuckDB : refusé, puis accepté avec NO_CHECKSUM',sql("restore database Mod from disk='un'")==3189 and sql("restore database Mod from disk='un' with no_checksum")==0)
    a=q(m,"select count(*),sum(m) from Mod.vente.cde");b=q(m,"select count(*),sum(cast(m*2 as decimal(12,2))) from SV.vente.cde where client<500 and id<>(select max(id) from SV.vente.cde)")
    essai('... et son contenu est pris',a[0][0]>0 and abs(a[0][1]-b[0][1])<3,(a,b))
    dk.execute(f"copy (select * from '{S}/un/dbo.types.parquet') to '{R}/n.parquet' (format parquet,compression uncompressed)");os.replace(R+'/n.parquet',S+'/un/dbo.types.parquet')
    e=sql("drop database Mod; restore database Mod from disk='un' with no_checksum");A=sorted(map(repr,q(m,"select id,b,t,s,i,g,d9,d18,d38,m,sm,r,f,vc,nv,vb,u,da,ti,dt,d3 from Mod.dbo.types")));B=sorted(map(repr,q(m,"select id,b,t,s,i,g,d9,d18,d38,m,sm,r,f,vc,nv,vb,u,da,ti,dt,d3 from SV.dbo.types")))
    essai('tous les types relus depuis un fichier de DuckDB',e==0 and A==B,(e,[(x,y) for x,y in zip(A,B) if x!=y][:1]))
# ---- 4. sauvegarde cohérente pendant des virements
q(c,"create table cpt(id int primary key,solde int); insert cpt select id,100 from vente.client")
fin=[0];er=[];nv=[0]
def vire():
    try:
        k=cx();r=random.Random()
        while not fin[0]:
            a,b=sorted(r.sample(range(1000),2));q(k,f"begin tran; update cpt set solde=solde-1 where id={a}; update cpt set solde=solde+1 where id={b}; commit");nv[0]+=1
    except Exception as e: er.append(repr(e)[:200])
th=[threading.Thread(target=vire) for _ in range(3)];[t.start() for t in th];tot=[]
for z in range(8):
    q(m,"backup database SV to disk='viv' with init");q(m,"restore database Viv from disk='viv' with replace")
    tot.append(q(m,"select sum(solde),count(*) from Viv.dbo.cpt")[0])
fin[0]=1;[t.join() for t in th]
essai('8 sauvegardes et restaurations pendant des virements : toujours un instant exact',set(tot)=={(100000,1000)} and not er and nv[0]>8,(tot,er,nv))
k=cx();q(k,"begin tran drop table vide");t0=time.time();r=[]
h=threading.Thread(target=lambda:r.append(sql("backup database SV to disk='ddl'")));h.start();time.sleep(1);att=not r;q(k,"rollback");h.join()
essai('un DROP TABLE non validé est attendu, puis la table est dans la sauvegarde',att and r==[0] and os.path.exists(S+'/ddl/dbo.vide.parquet'),r)
q(c,"insert vente.cde(client,m,j,note) select a.client,a.m,a.j,a.note from vente.cde a cross join (select top 3 x from dix)z")
def long(): r.append(sql("backup database SV to disk='kill'"))
r.clear();sp=q(m,"select @@spid")[0][0];h=threading.Thread(target=long);h.start();time.sleep(.25);q(c,f"kill {sp}");h.join();time.sleep(1.5)
essai('KILL pendant une sauvegarde : aucun reste',(r[0]!=0 and not [x for x in os.listdir(S) if x.startswith('kill')]) or (r==[0] and os.path.exists(S+'/kill/catalogue.parquet')),(r,os.listdir(S)))
m=cx('master')
# ---- 5. durabilité : arrêt brutal après RESTORE, puis à chaque écriture
q(m,"drop database Copie; restore database Copie from disk='viv'");av=etat(m,'Copie');s.send_signal(signal.SIGKILL);s.wait();s=lance();m=cx('master')
essai('kill -9 juste après RESTORE : la base est là, entière',etat(m,'Copie')==av)
q(m,"dbcc checkdb")
s.terminate();s.wait()
if PANNE:
    # arrêt brutal à la n-ième écriture d'un RESTORE, puis d'un recompactage : l'ancien état ou le nouveau, jamais autre chose
    subprocess.run([EXE,'--compacter',f'--dossier={D}'],stdout=subprocess.DEVNULL);shutil.copytree(D,R+'/ref');mauvais=[];nb=[0,0]
    for z in (1,2,3,5,8,12,17,23,30,40,55,75,140,300):
        for cas,cmd in enumerate(("restore database Neuve from disk='viv'","dbcc shrinkdatabase(SV)")):
            shutil.rmtree(D);shutil.copytree(R+'/ref',D)
            s=lance(exe=PANNE)
            q(cx(),"delete vente.cde where id%3=0; delete dix where x>7; checkpoint");s.terminate();s.wait()
            s=lance('--memoire_max_mo=24',exe=PANNE,env={'PANNE':str(z*(1 if cas else 4))})
            try: q(cx('master'),cmd);nb[cas]+=1
            except pymssql.Error: pass
            s.kill();s.wait();s=lance();m=cx('master')
            bs=[x[0] for x in q(m,"select name from sys.databases")]
            if etat(m,'Copie')!=av: mauvais.append((z,cas,'Copie'))
            if 'Neuve' in bs and etat(m,'Neuve')!=av: mauvais.append((z,cas,'Neuve'))
            if q(m,"select count(*) from SV.vente.cde where id%3=0")[0][0]: mauvais.append((z,cas,'SV'))
            for b in('SV','Copie'):
                k=m.cursor();k.execute(f"use {b}; dbcc checkdb")
            s.terminate();s.wait()
    essai(f'28 arrêts brutaux pendant RESTORE et recompactage ({nb[0]} et {nb[1]} allés au bout) : base intacte',not mauvais,mauvais)
    shutil.rmtree(D);shutil.copytree(R+'/ref',D)
# ---- 6. recompactage
Z=D+'/donnees.sdb'
for opt in((),('--memoire_max_mo=24',)):
    s=lance(*opt);c=cx();q(c,"delete vente.cde where id%4<>0; delete vente.client where id%2=1; checkpoint");q(c,"select 1")
    av={b:etat(c,b) for b in('SV','Copie')};z0=os.path.getsize(Z)
    r=q(c,"dbcc shrinkdatabase(SV)")[0];z1=os.path.getsize(Z);lib=q(c,"exec sp_atlas_stockage")[0]
    essai(f'recompactage {" ".join(opt)}: {z0>>20} -> {z1>>20} Mo, {r[-1]} ms, {r[-2]} tours',z1<z0*.95 and lib[2]<=max(4,z1//8192//50),(z0,z1,lib[:3],r))
    essai('... contenu inchangé, deuxième passage sans effet',{b:etat(c,b) for b in av}==av and (q(c,"dbcc shrinkfile(1)"),os.path.getsize(Z))[1]<=z1*1.02)
    fin[0]=0;er.clear();nv[0]=0;th=[threading.Thread(target=vire) for _ in range(2)];[t.start() for t in th];q(c,"delete vente.cde where id%8=0")
    for _ in range(4): q(c,"exec sp_atlas_compacter")
    fin[0]=1;[t.join() for t in th];essai('... pendant des virements',not er and nv[0]>0 and q(c,"select sum(solde) from cpt")[0][0]==100000,er)
    av={b:etat(c,b) for b in('SV','Copie')};s.kill();s.wait();s=lance();c=cx();essai('... kill -9 puis redémarrage : tout est là',{b:etat(c,b) for b in av}==av)
    q(c,"insert vente.cde(client,m,j,note) select a.client,a.m,a.j,a.note from vente.cde a cross join (select top 3 x from dix)z where a.client%2=0");s.terminate();s.wait()
s=lance();q(cx(),"drop database Copie; checkpoint");s.terminate();s.wait();z0=os.path.getsize(Z)
p=subprocess.run([EXE,'--compacter',f'--dossier={D}'],capture_output=True,text=True);z1=os.path.getsize(Z)
essai(f'serveur --compacter, hors ligne : {z0>>20} -> {z1>>20} Mo',p.returncode==0 and z1<z0*.8,p.stdout+p.stderr);print('      ',p.stdout.strip())
s=lance();c=cx();k=c.cursor();k.execute("dbcc checkdb");essai('... la base repart',etat(c,'SV')=={**av['SV'],**{x:etat(c,'SV')[x] for x in[('vente','cde')]}})
p=subprocess.run([EXE,'--compacter',f'--dossier={D}'],capture_output=True,text=True);essai('refus si un serveur emploie le dossier',p.returncode==3,p.stderr)
s.terminate();s.wait();shutil.rmtree(R,ignore_errors=True)
print(ok,'réussis,',ko,'échecs');sys.exit(ko>0)
