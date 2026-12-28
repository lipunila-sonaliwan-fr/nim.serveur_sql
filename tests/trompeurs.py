# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Ce qui était accepté sans agir : synonymes, WITH ENCRYPTION, SET SHOWPLAN, CONTEXT_INFO, XQuery. Persistance et sauvegarde comprises."""
import subprocess, sys, tempfile, time, os, signal, glob, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14393; D = tempfile.mkdtemp(prefix='tromp'); W = None
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
def lance(*o):
    global W
    W = subprocess.Popen([X, '--dossier=' + D + '/d', '--mot_de_passe=Test-1234', '--port=%d' % P, *o], stdout=open(D + '/log', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def tue(): W.send_signal(signal.SIGKILL); W.wait()
def cx(b='m1', u='sa', p='Test-1234'): return pymssql.connect(server='127.0.0.1', port=P, user=u, password=p, database=b, autocommit=True, charset='UTF-8').cursor()
def q(k, s):
    k.execute(s)
    while k.description is None:
        if not k.nextset(): return []
    return k.fetchall()
def err(k, s):
    try: q(k, s); return 0
    except pymssql.Error as e: return e.args[0]
def egal(k, s, x): r = q(k, s); bien(s[:110], r == x, (r, x))
def refus(k, s, n): r = err(k, s); bien('refus ' + s[:100], r == n, (r, n))
lance(); k = cx('master'); q(k, 'create database m1'); q(k, 'create database m2'); k = cx()

# --- synonymes
q(k, "create table m2.dbo.t(id int primary key, a varchar(20)); insert m2.dbo.t values(1,'un'),(2,'deux')")
for s in ("create synonym dbo.s for m2.dbo.t", "create synonym dbo.absent for dbo.nulle_part"): q(k, s)
q(k, "create table dbo.loc(id int identity primary key, v int)")
q(k, "create procedure dbo.p @x int as select @x*2 r"); q(k, "create function dbo.f(@x int) returns int as begin return @x+1 end"); q(k, "create function dbo.ft(@x int) returns table as return select @x a")
q(k, "create view dbo.v as select id, a from dbo.s where id > 1")
q(k, "create synonym sp for dbo.p; create synonym sf for dbo.f; create synonym sft for dbo.ft; create synonym sv for dbo.v; create synonym sl for dbo.loc")
egal(k, 'select a from s order by id', [('un',), ('deux',)]); egal(k, 'select s.a, x.a from dbo.s join s x on x.id=s.id where s.id=2', [('deux', 'deux')])
egal(k, 'exec sp 21', [(42,)]); egal(k, 'exec dbo.sp @x=4', [(8,)]); egal(k, 'select dbo.sf(1)', [(2,)]); egal(k, 'select a from sft(7)', [(7,)]); egal(k, 'select a from dbo.sft(7) z', [(7,)]); egal(k, 'select * from sv', [(2, 'deux')])
q(k, "insert s values(3,'trois'); update s set a='TROIS' where id=3; delete s where id=1; update x set a=a+'!' from s x where x.id=2")
egal(k, 'select * from m2.dbo.t order by id', [(2, 'deux!'), (3, 'TROIS')])
q(k, "merge s c using (values(3,'c'),(4,'d')) n(id,a) on c.id=n.id when matched then update set a=n.a when not matched then insert values(n.id,n.a);")
egal(k, 'select * from m2.dbo.t order by id', [(2, 'deux!'), (3, 'c'), (4, 'd')])
q(k, 'insert sl(v) values(5); insert sl(v) output inserted.id values(6)'); egal(k, 'select count(*), ident_current(\'dbo.loc\') from sl', [(2, 2)])
q(k, 'begin tran; delete s; rollback'); egal(k, 'select count(*) from s', [(3,)])
egal(k, "select name, base_object_name from sys.synonyms where name in ('s','sp') order by name", [('s', '[m2].[dbo].[t]'), ('sp', '[dbo].[p]')])
egal(k, "select type, type_desc from sys.objects where name='s'", [('SN', 'SYNONYM')]); egal(k, "select object_name(object_id('s'))", [('s',)])
bien('object_id', q(k, "select object_id('dbo.s'), object_id('dbo.s','SN')")[0][0] == q(k, "select object_id from sys.synonyms where name='s'")[0][0])
refus(k, 'select * from absent', 5313); bien('exec d’un synonyme sans cible', err(k, 'exec absent') > 0)
refus(k, 'create synonym s for dbo.loc', 2714); refus(k, 'create table s(a int)', 2714); refus(k, 'create synonym loc for dbo.v', 2714); refus(k, 'create synonym d for srv.m2.dbo.t', 7202)
q(k, 'create synonym chaine for dbo.s'); refus(k, 'select * from chaine', 470); q(k, 'drop synonym chaine')
refus(k, 'drop table s', 3701)
bien('la table est toujours là', q(k, 'select count(*) from m2.dbo.t') == [(3,)])
for s in ('alter table s add z int', 'truncate table s', 'create index i on s(a)', 'create trigger tr on s after insert as print 1'): bien('refus ' + s, err(k, s) > 0)
refus(k, 'drop synonym rien', 3701); q(k, 'drop synonym if exists rien'); refus(k, 'drop synonym dbo.loc', 3701)
q(k, 'create synonym tmp1 for m2.dbo.t; begin tran; drop synonym tmp1; rollback'); bien('drop annulé', q(k, 'select count(*) from tmp1') == [(3,)]); q(k, 'drop synonym tmp1'); refus(k, 'select * from tmp1', 208)
q(k, "exec sp_rename 'dbo.sl','sl2'"); egal(k, 'select count(*) from sl2', [(2,)])
q(k, 'create schema a'); q(k, 'create synonym a.s for dbo.loc'); egal(k, 'select count(*) from a.s', [(2,)])
# droits : ceux de la cible
q(k, "create login u1 with password='Test-1234'; create user u1 for login u1"); q(k, 'grant select on dbo.loc to u1')
u = cx('m1', 'u1'); egal(u, 'select count(*) from a.s', [(2,)]); refus(u, 'insert a.s(v) values(1)', 229); refus(u, 'exec sp 1', 229); refus(u, 'create synonym u for dbo.loc', 262)
q(k, 'grant execute on sp to u1'); egal(u, 'exec sp 1', [(2,)])

# --- WITH ENCRYPTION
SECRET = 'motsecret_9317'
q(k, f"create procedure dbo.pc @a int with encryption as begin declare @{SECRET} int = @a; select @{SECRET} + 1 r end")
q(k, f"create view dbo.vc with encryption as select id, '{SECRET}' z from dbo.loc"); q(k, f"create function dbo.fc(@a int) returns int with encryption as begin declare @{SECRET} int = @a; return @{SECRET} * 3 end")
q(k, f"create trigger dbo.tc on dbo.loc with encryption after update as begin declare @{SECRET} int = 1 end")
def chiffre(k, ou):
    egal(k, 'exec dbo.pc 1', [(2,)]); egal(k, 'select count(*) from dbo.vc', [(2,)]); egal(k, 'select dbo.fc(2)', [(6,)])
    for o in ('pc', 'vc', 'fc', 'tc'):
        egal(k, f"select definition from sys.sql_modules where object_id=object_id('dbo.{o}')", [(None,)]); egal(k, f"select object_definition(object_id('dbo.{o}')), objectproperty(object_id('dbo.{o}'),'IsEncrypted')", [(None, 1)]); refus(k, f"exec sp_helptext 'dbo.{o}'", 15471)
    egal(k, "select objectproperty(object_id('dbo.p'),'IsEncrypted')", [(0,)])
chiffre(k, 'neuf')
for i in range(30): q(k, 'exec dbo.pc 1')
r = str(q(k, "select st.text from sys.dm_exec_query_stats s cross apply sys.dm_exec_sql_text(s.sql_handle) st")) + str(q(k, "exec sp_atlas_historique 'executions'"))
bien('historique muet', SECRET + ' + 1' not in r and SECRET + ' int' not in r, r[-500:])
k.execute('set statistics tree on')
k.execute('exec dbo.pc 1; select * from dbo.vc'); r = ''
while True:
    if k.description: r += str([x for x in k.fetchall()])
    if not k.nextset(): break
bien('arbre muet', SECRET + ' + 1' not in r, r[-600:]); k = cx()
q(k, f"alter procedure dbo.pc @a int with encryption as begin declare @{SECRET} int = @a; select @{SECRET} + 1 r end"); chiffre(k, 'modifié')
q(k, 'create procedure dbo.clair as select 1 x'); q(k, 'alter procedure dbo.clair with encryption as select 2 x'); egal(k, "select object_definition(object_id('dbo.clair'))", [(None,)]); q(k, 'alter procedure dbo.clair as select 3 x'); bien('déchiffré par ALTER', 'select 3 x' in q(k, "select object_definition(object_id('dbo.clair'))")[0][0])
def disque(d): return [f for f in glob.glob(d + '/**/*', recursive=True) if os.path.isfile(f) and (SECRET.encode() in (b := open(f, 'rb').read()) or SECRET.encode('utf-16-le') in b)]
# le lot client CREATE lui-même peut figurer dans l'historique : on regarde les fichiers après sauvegarde
q(k, f"backup database m1 to disk='{D}/sauve'"); bien('rien en clair dans la sauvegarde', disque(D + '/sauve') == [], disque(D + '/sauve'))
tue(); bien('rien en clair sur le disque', disque(D + '/d') == [], disque(D + '/d'))
lance(); k = cx(); chiffre(k, 'relu'); egal(k, 'select count(*) from s', [(3,)]); egal(k, 'select count(*) from sl2', [(2,)]); refus(k, 'select * from tmp1', 208)
W.terminate(); W.wait(); lance(); k = cx(); chiffre(k, 'relu 2'); egal(k, 'exec sp 5', [(10,)])
q(cx('master'), f"restore database m3 from disk='{D}/sauve'"); k3 = cx('m3'); chiffre(k3, 'restauré'); egal(k3, 'select count(*) from s', [(3,)]); egal(k3, 'exec sp 5', [(10,)])
k = cx()

for s in ('create external table e(a int) with (location=\'x\')', 'create queue dbo.q', 'create service s1 on queue dbo.q', 'create assembly a from \'x.dll\''): refus(k, s, 40517)

# --- SET et contexte
for o in ('SHOWPLAN_XML', 'SHOWPLAN_ALL', 'SHOWPLAN_TEXT'): bien('off ' + o, err(k, f'set {o} on') == 0 and err(k, f'set {o} off') == 0)
q(k, 'set context_info 0x0102'); egal(k, 'select substring(context_info(),1,3)', [(b'\x01\x02\x00',)])
q(k, 'declare @b varbinary(128)=cast(\'abc\' as varbinary(128)); set context_info @b'); egal(k, 'select cast(substring(context_info(),1,3) as varchar(3))', [('abc',)])
bien('contexte propre à la session', q(cx(), 'select context_info()') == [(None,)])

# --- XQuery
DX = "declare @x xml='<r><p id=\"1\" prix=\"5\"><n>a</n></p><p id=\"2\" prix=\"15\"><n>b</n></p><p id=\"3\" prix=\"25\"><n>c</n></p></r>'; "
for ch, w in (("/r/p[@prix>10]", '23'), ("/r/p[@prix<=15]", '12'), ("/r/p[@prix!=15]", '13'), ("/r/p[last()]", '3'), ("/r/p[2]", '2'), ("/r/p[n=\"b\"]", '2'), ("/r/p[@prix>10 and n=\"c\"]", '3'), ("/r/p[@id=1 or @id=3]", '13'), ("/r/p[not(@id=1)]", '23'), ("//p[n]", '123'), ("/r/p[@id=\"9\"]", ''), ("/r/p[n/text()=\"a\"]", '1')):
    r = q(k, DX + f"select x.value('@id','varchar(5)') from @x.nodes('{ch}') t(x)"); bien('xpath ' + ch, ''.join(y[0] for y in r) == w, r)
egal(k, DX + "select @x.value('(/r/p[@id=2]/n)[1]','varchar(5)'), @x.exist('/r/p[@prix>20]'), @x.exist('/r/p[@prix>30]'), @x.value('(/r/p/@prix)[3]','int')", [('b', 1, 0, 25)])
for ch in ('typeswitch(1) default return 2', '/r/p[1', '/r/p/@id/following::x', '1 +'): refus(k, DX + f"select @x.query('{ch}')", 9303)
refus(k, DX + "select @x.query('validate {/r}')", 6913)
# --- options qui passaient sans rien faire ; DBCC CHECKIDENT
for x in ('create database z as snapshot of master on (name=a, filename=b)', 'create database z on (name=a, filename=b) as snapshot of master', 'create table lg(id int) with (ledger = on)', 'create table lg(id int) with (data_deletion = on)'): refus(k, x, 40517)
q(k, "create table ci(id int identity(1,5), a int); dbcc checkident('ci', reseed, 100); insert ci values(1); insert ci values(2)"); egal(k, 'select id from ci order by id', [(100,), (105,)])
q(k, "dbcc checkident('dbo.ci', reseed, 200); insert ci values(3); delete ci where a = 3; dbcc checkident(ci, noreseed); insert ci values(4)"); egal(k, 'select max(id) from ci', [(210,)])
q(k, "set identity_insert ci on; insert ci(id,a) values(1000,9); set identity_insert ci off; dbcc checkident('ci', reseed, 1); dbcc checkident('ci'); insert ci values(5)"); egal(k, 'select max(id) from ci', [(1005,)])
q(k, "begin tran; dbcc checkident('ci', reseed, 5000); rollback; insert ci values(6)"); egal(k, 'select max(id) from ci', [(1010,)]); refus(k, "dbcc checkident('nul')", 2501)
q(k, "create table sid(a int)"); refus(k, "dbcc checkident('sid')", 7997)
tue(); print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
