# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Serveurs liés : deux serveurs (et un serveur lié à lui-même). Types, filtres poussés, écritures, procédures, transactions, pannes, attentes, droits."""
import atexit, os, signal, subprocess, sys, tempfile, threading, time, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); A, B = 14395, 14396; D = tempfile.mkdtemp(prefix='lies'); W = {}
atexit.register(lambda: [w.kill() for w in W.values()])
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
def lance(p, mdp, *o):
    W[p] = subprocess.Popen([X, f'--dossier={D}/{p}', '--mot_de_passe=' + mdp, f'--port={p}', *o], stdout=open(f'{D}/log{p}', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def cx(p, mdp, b='master', u='sa'): return pymssql.connect(server='127.0.0.1', port=p, user=u, password=mdp, database=b, autocommit=True, charset='UTF-8').cursor()
def tous(k, s):
    k.execute(s); r = []
    while True:
        if k.description: r.append(k.fetchall())
        if not k.nextset(): return r
def q(k, s): r = tous(k, s); return r[-1] if r else []
def err(k, s):
    try: tous(k, s); return 0
    except pymssql.Error as e: return e.args[0]
def egal(k, s, x): r = q(k, s); bien(s[:140], r == x, (r, x))
def refus(k, s, n): r = err(k, s); bien('refus ' + s[:140], r == n, (r, n))
lance(A, 'Test-1234'); lance(B, 'Autre-9999'); k = cx(A, 'Test-1234'); b = cx(B, 'Autre-9999')
q(b, 'create database st'); b = cx(B, 'Autre-9999', 'st')
q(b, "create table t(i int identity primary key, bi bigint, de decimal(18,4), mo money, fl float, re real, bt bit, ti tinyint, v varchar(20), n nvarchar(20), vm nvarchar(max), d date, h time(3), dt datetime, d2 datetime2(5), o datetimeoffset(2), g uniqueidentifier, b varbinary(8), x xml)")
V = "(9007199254740993,-12.3456,1.5,1.25e-3,2.5,1,255,'été',N'😃',replicate(cast(N'é' as nvarchar(max)),9000),'2026-02-28','01:02:03.456','2026-02-28 13:14:15.677','2026-02-28 13:14:15.12345','2026-02-28 13:14:15.12 +02:00','6f9619ff-8b86-d011-b42d-00c04fc964ff',0x00ff,'<a>é</a>')"
q(b, 'insert t values' + V + ',(null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null)')
q(k, f"exec sp_addlinkedserver 'loin','','SQLNCLI','127.0.0.1,{B}'"); refus(k, 'select * from loin.st.dbo.t', 7303); q(k, "exec sp_addlinkedsrvlogin 'loin','false',null,'sa','Autre-9999'"); q(k, "exec sp_testlinkedserver N'loin'")
bien('tous les types à la lecture', q(k, 'select * from loin.st.dbo.t order by i') == q(b, 'select * from t order by i'))
# chaque type fait l'aller et le retour par INSERT
q(b, 'select * into u from t where 1=0'); cs = 'bi,de,mo,fl,re,bt,ti,v,n,vm,d,h,dt,d2,o,g,b,x'
q(k, f'select {cs} into #l from loin.st.dbo.t'); q(k, f'insert loin.st.dbo.u({cs}) select {cs} from #l'); bien('tous les types à l’écriture', q(b, f'select {cs} from u order by bi') == q(b, f'select {cs} from t order by bi'), q(b, f'select {cs} from u'))
# --- filtres exécutés là-bas
q(b, 'create table g(i int primary key, m varchar(10), dt datetime2(0)); insert g select value, concat(\'n\', value%10), dateadd(minute,value,\'2026-01-01\') from generate_series(1,200000)')
t0 = time.time(); egal(k, 'select i,m from loin.st.dbo.g where i=77777', [(77777, 'n7')]); t1 = time.time() - t0; bien('un filtre sur la clé ne rapporte pas la table', t1 < .3, t1)
for c, w in (("i between 5 and 7 and m='n6'", 1), ('i>199990', 10), ('199990<i', 10), ("dt>='2026-05-19 21:00' and i<1000000", None), ("m='N3' and i<=20", 2), ('i<10 or i>199999', 10), ('i+0=5', 1), ('i=null', 0)):
    r = q(k, f'select count(*) from loin.st.dbo.g where {c}'); bien('filtre ' + c, r == (q(b, f'select count(*) from g where {c}') if w is None else [(w,)]), r)
egal(k, 'declare @a int=3; select a.i, b.m from (values(1),(2),(3)) a(i) left join loin.st.dbo.g b on b.i=a.i and b.i>=@a order by 1', [(1, None), (2, None), (3, 'n3')])
t0 = time.time(); egal(k, 'select count(*), sum(cast(i as bigint)) from loin.st.dbo.g', [(200000, 20000100000)]); print('  200 000 lignes lues en', round(time.time() - t0, 2), 's')
# --- OPENQUERY, vues, synonymes, base et schéma implicites
egal(k, "select top 2 q.i+1 x from openquery(loin,'select i from st.dbo.g where i in (4,9) order by i desc') q", [(10,), (5,)]); refus(k, "select * from openquery(loin,'print 1')", 7357); refus(k, "select * from openquery(loin,'select * from nulle')", 208)
q(k, "create view v as select i,m from loin.st.dbo.g"); egal(k, 'select m from v where i=12', [('n2',)]); q(k, 'create synonym s for loin.st.dbo.g'); egal(k, 'select x.m from s x where x.i=13', [('n3',)]); refus(k, 'truncate table s', 1088); refus(k, 'alter table loin.st.dbo.g add z int', 117)
q(k, 'create function f(@i int) returns varchar(10) as begin return (select m from loin.st.dbo.g where i=@i) end'); egal(k, 'select dbo.f(4)', [('n4',)])
q(k, "exec sp_addlinkedserver 'avec','','SQLNCLI','127.0.0.1,%d',null,null,'st'" % B); q(k, "exec sp_addlinkedsrvlogin 'avec','false',null,'sa','Autre-9999'"); egal(k, "select * from openquery(avec,'select db_name() x')", [('st',)])
# --- écritures
q(b, "create table w(i int primary key, s nvarchar(20) default 'def', d date)"); E = 'loin.st.dbo.w'
q(k, f"insert {E} values(1,N'l''un','2026-01-02'),(2,default,null)"); q(k, f"insert into {E}(i,s) select i,m from loin.st.dbo.g where i between 3 and 2600"); egal(b, 'select count(*), min(s) from w', [(2600, 'def')])
egal(k, f"declare @s nvarchar(20)=N'é''\"x', @i int=2; update {E} set s=@s, d=getdate() where i<=@i; select @@rowcount", [(2,)]); egal(b, 'select s from w where i=2', [("é'\"x",)])
egal(k, f"update x set s=upper(x.s) from {E} as x join loin.st.dbo.g y on y.i=x.i where y.i in (3,4); select @@rowcount", [(2,)]); egal(b, 'select s from w where i in (3,4)', [('N3',), ('N4',)])
egal(k, f"delete {E} where i>100 and i not in (select i from loin.st.dbo.g where i=150); select @@rowcount", [(2499,)]); egal(k, f"delete top(1) from {E} output deleted.i where i=150", [(150,)])
r = err(k, f'insert {E}(i) select value from generate_series(1001,2500) union all select 5'); bien('insertion en plusieurs paquets : tout ou rien', r == 2627 and q(b, 'select count(*) from w where i>1000') == [(0,)], r)
q(k, f"insert {E}(i,s) values(5000,'après')"); egal(b, 'select @@trancount, count(*) from w where i=5000', [(0, 1)])
q(k, 'create table loc(i int)'); bien('jointure distante avec une table locale refusée', err(k, f'delete {E} where i in (select i from loc)') == 50000); q(k, 'insert loc values(3),(4)'); q(k, f'update loc set i=x.i+10 from loc join {E} x on x.i=loc.i'); egal(k, 'select i from loc order by i', [(13,), (14,)])
for s in (f'insert {E}(i) values(777)', f'update {E} set s=null', f'delete {E}'): q(k, 'begin tran; ' + s + '; rollback'); time.sleep(.1); egal(b, 'select count(*), count(s) from w where i in (1,2,777)', [(2, 2)])
q(k, 'insert s(i,m) values(900000,\'syn\'); delete s where i=900000')
# --- procédures
q(b, "create procedure dbo.p @min int, @n int output, @t datetime2(3)=null as begin print 'bonjour'; select i from g where i<=@min; set @n=@@rowcount; if @t is not null select @t t; return 7 end"); C = "declare @n int=0,@r int,@t datetime2(3)='2026-01-02 03:04:05.678'; exec @r=loin.st.dbo.p 2,@n output,@t=@t; select @r,@n"
refus(k, C, 7411); q(k, "exec sp_serveroption 'loin','rpc out','true'"); r = tous(k, C); bien('procédure distante', len(r) == 3 and r[0] == [(1,), (2,)] and r[1][0][0].microsecond == 678000 and r[2] == [(7, 2)], r)
q(k, 'create table #r(i int); insert #r exec loin.st.dbo.p 3, null'); egal(k, 'select count(*) from #r', [(3,)]); egal(k, "exec('select i+? from st.dbo.g where i=? and ''?''=''?''',10,5) at loin", [(15,)]); refus(k, "exec('select 1/0') at loin", 8134); egal(k, "begin tran; exec('select 1') at loin", [(1,)]); q(k, 'rollback'); q(k, "exec sp_serveroption 'loin','remote proc transaction promotion','false'"); egal(k, "begin tran; exec('select 1') at loin", [(1,)]); q(k, 'rollback'); egal(k, "exec loin.master.dbo.sp_executesql N'select @a+1', N'@a int', 4", [(5,)])
# --- attente : le moteur reste libre, KILL et délai
def fond(s): threading.Thread(target=lambda: err(cx(A, 'Test-1234'), s), daemon=True).start()
fond("exec('waitfor delay ''00:00:03''; select 1') at loin"); time.sleep(.5); t0 = time.time(); q(k, 'insert loc values(1); select count(*) from loc'); bien('une attente distante ne bloque pas les autres', time.time() - t0 < 1, time.time() - t0)
z = cx(A, 'Test-1234'); sp = q(z, 'select @@spid')[0][0]; res = []; th = threading.Thread(target=lambda: res.append(err(z, "exec('waitfor delay ''00:00:20''') at loin"))); th.start(); time.sleep(.5); q(k, f'kill {sp}'); th.join(5); bien('KILL pendant une attente distante', not th.is_alive())
q(k, "exec sp_serveroption 'loin','query timeout','1'"); refus(k, "exec('waitfor delay ''00:00:05''') at loin", 7399); q(k, "exec sp_serveroption 'loin','query timeout','0'"); egal(k, 'select count(*) from loin.st.dbo.w where i=1', [(1,)])
# --- lié à lui-même : ni blocage, ni confusion
q(k, f"exec sp_addlinkedserver 'moi','','SQLNCLI','127.0.0.1,{A}'"); q(k, 'create table m(i int primary key); insert moi.master.dbo.m values(1),(2); insert m select i+10 from moi.master.dbo.m'); egal(k, 'select count(*) from m a join moi.master.dbo.m b on a.i=b.i', [(4,)])
ths = [threading.Thread(target=lambda j=j: [q(cx(A, 'Test-1234'), f'insert m select {j}+{n}*100+count(*)*0 from moi.master.dbo.m') for n in range(5)]) for j in range(1000, 1004)]; [t.start() for t in ths]; [t.join(60) for t in ths]; bien('lectures et écritures croisées', not any(t.is_alive() for t in ths) and q(k, 'select count(*) from m') == [(24,)])
# --- droits, catalogue, reprise, panne
q(k, "create login u1 with password='Test-1234'"); u = cx(A, 'Test-1234', 'master', 'u1')
bien('gérer les serveurs liés : réservé', err(u, "exec sp_addlinkedserver 'x'") > 0 and err(u, "exec sp_dropserver 'loin'") > 0); egal(u, 'select m from loin.st.dbo.g where i=1', [('n1',)]); refus(u, 'select * from moi.master.dbo.m', 7416)
q(k, "exec sp_addlinkedsrvlogin 'loin','false','u1','sa','faux'"); refus(cx(A, 'Test-1234', 'master', 'u1'), 'select m from loin.st.dbo.g where i=1', 7303); q(k, "exec sp_droplinkedsrvlogin 'loin','u1'")
egal(k, "select name,is_linked,is_rpc_out_enabled from sys.servers where is_linked=1 order by name", [('avec', True, False), ('loin', True, True), ('moi', True, False)]); bien('mot de passe invisible', 'Autre-9999' not in str(tous(k, "select * from sys.servers; select * from sys.linked_logins; exec sp_linkedservers; exec sp_helplinkedsrvlogin")))
W[A].send_signal(signal.SIGKILL); W[A].wait(); bien('mot de passe voilé dans les fichiers', not any(b'Autre-9999' in open(os.path.join(r, f), 'rb').read() for r, _, l in os.walk(f'{D}/{A}') for f in l)); lance(A, 'Test-1234'); k = cx(A, 'Test-1234'); egal(k, 'select m from s where i=8', [('n8',)])
W[B].send_signal(signal.SIGKILL); W[B].wait(); r = err(k, 'select count(*) from loin.st.dbo.w'); bien('serveur lié arrêté : erreur claire', r in (7303, 7390), r); lance(B, 'Autre-9999'); egal(k, 'select count(*) from loin.st.dbo.w where i=1', [(1,)])
W[B].terminate(); W[B].wait(); lance(B, 'Autre-9999', '--chiffrement=obligatoire'); k = cx(A, 'Test-1234'); egal(k, "select left(encrypt_protocol,3) from openquery(loin,'select encrypt_protocol from sys.dm_exec_connections where session_id=@@spid')", [('TLS',)])
q(k, f"exec sp_addlinkedserver 'sur','','SQLNCLI','127.0.0.1,{B}',null,'Encrypt=yes'; exec sp_addlinkedsrvlogin 'sur','false',null,'sa','Autre-9999'"); refus(k, "exec sp_testlinkedserver 'sur'", 7303); q(k, f"exec sp_addlinkedserver 'conf','','SQLNCLI','127.0.0.1,{B}',null,'Encrypt=yes;TrustServerCertificate=yes'; exec sp_addlinkedsrvlogin 'conf','false',null,'sa','Autre-9999'; exec sp_testlinkedserver 'conf'")
refus(k, "exec sp_addlinkedserver 'ora','Oracle','OraOLEDB.Oracle','x'", 7403); refus(k, "exec sp_dropserver 'loin'", 15190); q(k, "exec sp_dropserver 'loin','droplogins'"); refus(k, 'select * from loin.st.dbo.w', 7202)
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
