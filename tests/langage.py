# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Langage : octets d'un varchar, << >> ||, encryptbypassphrase, WHERE CURRENT OF, XML (.modify, XQuery), CONTAINSTABLE, déclencheurs DDL.
Les chemins XQuery tirés au hasard sont comparés à lxml, les chiffrements à cryptography, s'ils sont installés."""
import hashlib, gzip, os, random, signal, subprocess, sys, tempfile, time, pymssql
try: from lxml import etree
except ImportError: etree = None
try: from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
except ImportError: Cipher = None
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14394; D = tempfile.mkdtemp(prefix='lang'); W = None
random.seed(11)
import atexit; atexit.register(lambda: W and W.kill())
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
def lance():
    global W
    W = subprocess.Popen([X, '--dossier=' + D + '/d', '--mot_de_passe=Test-1234', '--port=%d' % P], stdout=open(D + '/log', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def cx(b='master', u='sa'): return pymssql.connect(server='127.0.0.1', port=P, user=u, password='Test-1234', database=b, autocommit=True, charset='UTF-8').cursor()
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
def T(s): return "'" + s.replace("'", "''") + "'"
lance(); k = cx(); q(k, 'create database m1'); k = cx('m1')

# --- octets d'un varchar : Windows-1252, comme SQL Server
for t in ('été', '€uro œuvre Ž', 'abc', '', 'ÿ£¿ñ'):
    b = t.encode('cp1252')
    egal(k, f"select cast({T(t)} as varbinary(50)), cast(cast({T(t)} as varbinary(50)) as varchar(50)), datalength(cast({T(t)} as varchar(50)))", [(b, t, len(b))])
    egal(k, f"select hashbytes('SHA2_256',{T(t)}), hashbytes('MD5',N{T(t)})", [(hashlib.sha256(b).digest(), hashlib.md5(t.encode('utf-16-le')).digest())])
    bien('compress ' + t, gzip.decompress(q(k, f'select compress({T(t)})')[0][0]) == b)
egal(k, "select cast('a😃' as varbinary(9)), datalength(N'😃'), cast(0x80 as varchar(3)), cast(N'€' as varbinary(4))", [(b'a??', 4, '€', b'\xac\x20')])
q(k, "create table u8(a varchar(20) collate Latin1_General_100_CI_AS_SC_UTF8, b varchar(20)); insert u8 values('é€','é€')")
egal(k, 'select cast(a as varbinary(20)), cast(b as varbinary(20)), datalength(a), datalength(b) from u8', [('é€'.encode(), b'\xe9\x80', 5, 2)])

# --- opérateurs
for _ in range(80):
    a, n = random.randint(-2**31, 2**31 - 1), random.randint(0, 34); u = a & 0xffffffff
    s = lambda y: (y & 0xffffffff) - (2**32 if y & 0x80000000 else 0)
    egal(k, f'select cast({a} as int) << {n}, cast({a} as int) >> {n}, left_shift(cast({a} as int),{n})', [(s(u << n), s(u >> n), s(u << n))])
egal(k, "select 1+1<<2, 2*3<<1, 1|2<<1, 'a'||'b'||1, null||'x', 0x01||0x0203, 1<<null, cast(1 as bigint)<<40, 16>>-2", [(8, 12, 6, 'ab1', None, b'\x01\x02\x03', None, 2**40, 64)])
egal(k, "declare @x int=5,@s varchar(9)='a'; set @x<<=3; set @x>>=1; set @s||='bc'; select @x,@s", [(20, 'abc')])
r = tous(k, "set concat_null_yields_null off; select 'a'||null, 'a'+null"); bien('|| ignore CONCAT_NULL_YIELDS_NULL', r == [[(None, 'a')]], r); q(k, 'set concat_null_yields_null on')
refus(k, 'select 1||2', 402); q(k, 'create table op(v int); insert op values(3)'); q(k, 'update op set v<<=2'); egal(k, 'select v from op where v>>2=3', [(12,)])

# --- encryptbypassphrase
egal(k, "select cast(decryptbypassphrase('tEst1234',0x010000001E8E7DCDBD4061B951999E25D18445D2305474D2D71EEE98A241C755246F58AB) as varchar(50))", [('Hello world.',)])      # produit par SQL Server 2008
for n in (0, 1, 7, 8, 9, 23, 24, 25, 3000):
    t = bytes(random.randrange(256) for _ in range(n)); h = '0x' + t.hex()
    egal(k, f"declare @c varbinary(8000)=encryptbypassphrase(N'clé{n}',{h}); select decryptbypassphrase('clé{n}',@c), decryptbypassphrase('non',@c)", [(t, None)])
    if Cipher:
        c = q(k, f"select encryptbypassphrase('phrase',{h})")[0][0]; d = Cipher(algorithms.AES(hashlib.sha256('phrase'.encode('utf-16-le')).digest()), modes.CBC(c[4:20])).decryptor(); p = d.update(c[20:]) + d.finalize(); p = p[:-p[-1]]
        bien('format 2, %d octets' % n, c[:4] == b'\2\0\0\0' and p == b'\x0d\xf0\xad\xba\0\0' + n.to_bytes(2, 'little') + t, p)
egal(k, "declare @c varbinary(8000)=encryptbypassphrase('p','x',1,'z'); select cast(decryptbypassphrase('p',@c,1,'z') as varchar(9)), decryptbypassphrase('p',@c,1,'y'), decryptbypassphrase('p',@c), encryptbypassphrase('p',null)", [('x', None, None, None)])
bien('deux chiffrements diffèrent', len(set(q(k, "select encryptbypassphrase('p','x'), encryptbypassphrase('p','x')")[0])) == 2)

# --- WHERE CURRENT OF
q(k, "create table c(id int primary key, v int, n varchar(9)); insert c values(1,10,'a'),(2,20,'b'),(3,30,'c'),(4,40,'d')")
q(k, "create view vc as select id,v from c"); q(k, "create table tr(m varchar(50))"); q(k, "create trigger tc on c after update as insert tr select 'maj '+cast(id as varchar) from inserted")
q(k, "declare c1 cursor for select id,v from c where v>10 order by v desc; declare @i int,@v int; open c1; fetch next from c1 into @i,@v; while @@fetch_status=0 begin if @i=3 delete c where current of c1 else update c set v=v+@i where current of c1; fetch next from c1 into @i,@v end; close c1; deallocate c1")
egal(k, 'select id,v from c order by id', [(1, 10), (2, 22), (4, 44)]); egal(k, 'select m from tr order by m', [('maj 2',), ('maj 4',)])
q(k, "declare @c cursor; set @c = cursor for select c.id, x.z from c join (values(1,'p'),(4,'q')) x(i,z) on x.i=c.id order by c.id desc; open @c; fetch @c; update c set n='cur' where current of @c; begin tran; delete from c where current of @c; rollback")
egal(k, "select id from c where n='cur'", [(4,)])
q(k, 'declare c2 cursor for select id from vc; open c2; fetch c2'); bien('à travers une vue : refusé', err(k, 'update c set v=1 where current of c2') in (16929, 16933)); q(k, 'close c2; deallocate c2')
for opt, req in (('read_only', 'select id from c'), ('insensitive', 'select id from c'), ('', 'select distinct id from c'), ('', 'select count(*) from c'), ('', 'select id from c union select 1')):
    q(k, f'declare c3 {opt} cursor for {req}; open c3; fetch c3' if opt == 'insensitive' else f'declare c3 cursor {opt} for {req}; open c3; fetch c3'); refus(k, 'delete c where current of c3', 16929); q(k, 'close c3; deallocate c3')
q(k, 'declare c4 cursor for select id from c for update of v; open c4'); refus(k, 'update c set v=1 where current of c4', 16931); q(k, 'fetch c4'); refus(k, "update c set n='x' where current of c4", 16932); q(k, 'update c set v=1 where current of c4'); q(k, 'delete c where current of c4'); refus(k, 'delete c where current of c4', 16947); refus(k, 'delete op where current of c4', 16933); q(k, 'close c4; deallocate c4')
refus(k, 'delete c where current of nul', 16916)
q(k, 'create table g(i int primary key, v int); insert g select value,0 from generate_series(1,20000)'); t0 = time.time()
q(k, 'set nocount on; declare c5 cursor for select i from g; declare @i int; open c5; fetch c5 into @i; while @@fetch_status=0 begin update g set v=@i where current of c5; fetch c5 into @i end; close c5; deallocate c5'); egal(k, 'select sum(v) from g', [(200010000,)]); bien('20 000 lignes sans parcours complet', time.time() - t0 < 20, time.time() - t0)

# --- XML : .modify()
def mod(doc, *ms): return q(k, f'declare @x xml={T(doc)}; ' + ' '.join(f'set @x.modify({T(m)});' for m in ms) + ' select @x')[0][0]
for doc, ms, w in (('<r><p id="1">t</p></r>', ['insert <q/> into (/r)[1]'], '<r><p id="1">t</p><q/></r>'), ('<r><p/></r>', ['insert <q/> as first into (/r)[1]', 'insert <z/> after (/r/q)[1]', 'insert (<a/>,"t",<b/>) before (/r/p)[1]'], '<r><q/><z/><a/>t<b/><p/></r>'),
    ('<r><p/></r>', ['insert attribute k {"v&amp;"} into (/r/p)[1]'], '<r><p k="v&amp;"/></r>'), ('<r><p a="1" b="2">x</p><p/></r>', ['delete /r/p/@a', 'delete (/r/p)[2]'], '<r><p b="2">x</p></r>'), ('<r><p a="1">x</p></r>', ['replace value of (/r/p/@a)[1] with (/r/p/@a)[1]+1', 'replace value of (/r/p/text())[1] with "é<"'.replace('<"', '&lt;"')], '<r><p a="2">é&lt;</p></r>'),
    ('<r><n>5</n></r>', ['replace value of (/r/n/text())[1] with if (/r/n > 3) then "grand" else "petit"'], '<r><n>grand</n></r>'), ('<r/>', ['delete /r/rien', 'replace value of (/r/rien/text())[1] with "x"', 'insert <a/> into (/r/rien)[1]'], '<r/>')): r = mod(doc, *ms); bien('modify ' + ms[0], r == w, (r, w))
for m, n in (('insert <a/> into /r/p', 2226), ('replace value of /r/p/text() with "x"', 2337), ('replace value of (/r/p)[1] with "x"', 2356), ('insert attribute a {"1"} into (/r/p)[1]', 2307), ('/r/p', 2207)): refus(k, f"declare @x xml='<r><p a=\"1\">x</p><p>y</p></r>'; set @x.modify({T(m)})", n)
refus(k, "declare @x xml; set @x.modify('delete /a')", 5302)
q(k, "create table tx(id int primary key, d xml, n varchar(9)); insert tx values(1,'<a><b>1</b></a>','é'),(2,'<a/>','z')"); q(k, "declare @v int=9; update tx set d.modify('insert <c v=\"{sql:variable(\"@v\")}\">{sql:column(\"tx.n\")}</c> into (/a)[1]') where id>0")
egal(k, 'select d from tx order by id', [('<a><b>1</b><c v="9">é</c></a>',), ('<a><c v="9">z</c></a>',)]); q(k, "update t set d.modify('delete //c'), n='fait' from tx t where id=1"); egal(k, 'select d,n from tx where id=1', [('<a><b>1</b></a>', 'fait')])

for n in (128, 129): r = err(k, "select cast('" + '<a>' * n + '</a>' * n + "' as xml)"); bien('profondeur %d' % n, r == (0 if n == 128 else 6335), r)
refus(k, "declare @x xml='<a/>'; select @x.query('" + '(' * 5000 + '1' + ')' * 5000 + "')", 9303); refus(k, "declare @x xml='<a/>'; select @x.query('" + '<a>' * 5000 + "')", 9303)

# --- XQuery : cas choisis
DX = "declare @x xml='<r><p id=\"1\" prix=\"5\"><n>a</n></p><p id=\"2\" prix=\"15\"><n>b</n></p><p id=\"3\" prix=\"25\"><n>c</n></p></r>'; "
for e, w in (('for $i in /r/p return $i/n', '<n>a</n><n>b</n><n>c</n>'), ('for $i in /r/p where $i/@prix > 10 order by $i/@prix descending return <x>{data($i/@id)}</x>', '<x>3</x><x>2</x>'), ('let $s := sum(/r/p/@prix) return <t v="{$s}"/>', '<t v="45"/>'), ('<l>{for $i at $k in /r/p return <e n="{$k}">{$i/n/text()}</e>}</l>', '<l><e n="1">a</e><e n="2">b</e><e n="3">c</e></l>'),
    ('if (count(/r/p) > 2) then "oui" else "non"', 'oui'), ('some $i in /r/p satisfies $i/@prix = 15', 'true'), ('every $i in /r/p satisfies $i/@prix > 10', 'false'), ('/r/p[position() > 1]/n', '<n>b</n><n>c</n>'), ('/r/p[contains(n,"b")]/@id/..', '<p id="2" prix="15"><n>b</n></p>'), ('(1+2)*3, 7 div 2, 7 idiv 2, 7 mod 2, -3 + 1.5', '9 3.5 3 1 -1.5'), ('"a", 1 to 3, true()', 'a 1 2 3 true'),
    ('<a b="{1+1}x">{{t}}<!--c--><?pi d?></a>', '<a b="2x">{t}<!--c--><?pi d?></a>'), ('element z {attribute k {"v"}, text {"t"}}', '<z k="v">t</z>'), ('distinct-values((1,2,1)), string-join(("a","b"),"-"), upper-case("é"), substring("abcdef",2,3)', '1 2 a-b É bcd'), ('avg(/r/p/@prix), min(/r/p/@prix), max((3,9,2)), round(2.5), floor(-1.5)', '15 5 9 3 -2'), ('/r/p[1] << /r/p[2], /r/p[1] is /r/p[1]', 'true true'), ('(/r/p except /r/p[2])/n, count(/r/p | /r/p[1])', '<n>a</n><n>c</n>3'), ('"5" cast as xs:int?, xs:decimal("1.50") + 1, "x" castable as xs:int', '5 2.5 false'), ('(: remarque :) local-name(/r/p[1]/@id)', 'id'), ('for $a in (1,2), $b in ("x","y") return concat(string($a),$b)', '1x 1y 2x 2y')):
    r = q(k, DX + f'select @x.query({T(e)})')[0][0]; bien('xquery ' + e, r == w, (r, w))
egal(k, DX + "select x.c.value('@id','int'), x.c.value('(../p/@prix)[last()]','int') from @x.nodes('/r/p[n!=\"b\"]') x(c)", [(1, 25), (3, 25)])
egal(k, DX + "select y.c.value('.','varchar(5)'), y.c.value('../@id','int') from @x.nodes('/r/p') x(c) cross apply x.c.nodes('n') y(c) where x.c.exist('@prix[. > 10]')=1", [('b', 2), ('c', 3)])
refus(k, DX + "select x.c from @x.nodes('/r/p') x(c)", 493); refus(k, DX + "select c into ko from @x.nodes('/r/p') x(c)", 493)
NS = "declare @x xml='<a xmlns=\"urn:x\" xmlns:q=\"urn:q\"><b q:k=\"7\">1</b></a>'; "
egal(k, NS + "select @x.value('declare namespace p=\"urn:x\"; (/p:a/p:b)[1]','int'), @x.value('declare default element namespace \"urn:x\"; declare namespace z=\"urn:q\"; (/a/b/@z:k)[1]','int'), @x.value('(/a/b)[1]','int'), @x.query('/*:a/*:b')", [(1, 7, None, '<b xmlns="urn:x" xmlns:q="urn:q" q:k="7">1</b>')])
egal(k, NS + "with xmlnamespaces('urn:x' as p) select @x.exist('/p:a')", [(True,)]); egal(k, "with xmlnamespaces('urn:x' as p, default 'urn:d') select 1 as 'p:a', 2 as b for xml path('p:r'), root('z')", [('<z xmlns="urn:d" xmlns:p="urn:x"><p:r><p:a>1</p:a><b>2</b></p:r></z>',)])
refus(k, NS + "select @x.query('/z:a')", 2229); refus(k, DX + "select @x.query('foo(1)')", 2395); refus(k, DX + "select @x.query('$z')", 2373); refus(k, DX + "select @x.query('/r/p/@id')", 2396)
for x, n in (('<a><b></a>', 9436), ('<a b=1/>', 9413), ('<a>&nope;</a>', 9448), ('<a', 9400), ('<p:a/>', 9459), ('<a b="1" b="2"/>', 9437)): refus(k, f'select cast({T(x)} as xml)', n)
egal(k, "select cast('<a> <b></b><c>&#233; &amp;</c>\n</a>' as xml), convert(xml,'<a> </a>',1)", [('<a><b/><c>é &amp;</c></a>', '<a>&#x20;</a>')])

# --- XQuery : chemins au hasard, comparés à lxml
if etree is not None:
    def arbre(p=0):
        e = etree.Element(random.choice('abc'))
        for a in 'xy': (random.random() < .5 and e.set(a, str(random.randint(1, 4))))
        if random.random() < .5: e.text = random.choice(['1', '2', 'u'])
        if p < 4:
            for _ in range(random.randint(0, 3)): e.append(arbre(p + 1))
        return e
    def pred(p):
        r = random.random()
        if r < .2: return str(random.randint(1, 3))
        if r < .3: return 'last()'
        if r < .4: return 'position() %s %d' % (random.choice(['<', '>', '=']), random.randint(1, 3))
        if r < .55: return '@%s = "%d"' % (random.choice('xy'), random.randint(1, 4))
        if r < .65: return '@%s > %d' % (random.choice('xy'), random.randint(1, 4))
        if r < .8: return chemin(p + 1, False)
        if r < .88: return 'not(%s)' % chemin(p + 1, False)
        return '%s %s %s' % ('@x', random.choice(['and', 'or']), chemin(p + 1, False))
    def chemin(p=0, abs=True):
        s = random.choice(['/', '//', '//']) if abs else ''
        for i in range(random.randint(1, 3)):
            if i: s += random.choice(['/', '/', '//'])
            r = random.random()
            s += random.choice(['a', 'b', 'c', '*']) if r < .75 else ('..' if r < .82 and (i or not abs) else random.choice(['descendant::', 'ancestor::', 'following-sibling::', 'preceding-sibling::', 'self::', 'parent::', 'child::']) + random.choice(['a', 'b', '*']))
            if not s.endswith('..') and random.random() < .4 and p < 2: s += '[%s]' % pred(p)
        return s
    for _ in range(60):
        a = arbre(); doc = etree.tostring(a, encoding='unicode'); q(k, f"if object_id('tempdb..#d') is not null drop table #d; select cast({T(doc)} as xml) d into #d")
        t = etree.ElementTree(a); ps = ['(' + chemin() + ')[self::*]' for _ in range(12)]; col = []; att = []      # sans le nœud document, que lxml ne rend pas
        for p in ps:
            try: l = t.xpath(p)
            except etree.XPathError: continue
            # l'ordre du document, et l'identité de chaque nœud par son chemin
            col.append(p); att.append((len(l), ''.join('%d,' % list(a.iter()).index(z) for z in l)))
        for p, w in zip(col, att):
            r = q(k, f"select d.value({T('count(' + p + ')')},'int'), cast(d.query({T('for $n in ' + p + ' return <i>{count(//*[. << $n])}</i>')}) as nvarchar(max)) from #d")[0]
            bien('chemin %s sur %s' % (p, doc), (r[0], r[1].replace('<i>', '').replace('</i>', ',')) == w, (r, w))

# --- CONTAINSTABLE
q(k, "create table a(id int not null constraint pk_a primary key, code varchar(9) not null constraint uq_a unique, titre nvarchar(100), txt nvarchar(max)); insert a values(1,'c1',N'Le serveur SQL',N'un serveur rapide et un serveur sûr'),(2,'c2',N'La base',N'données et serveur dans la base de données'),(3,'c3',N'Cuisine',N'recette de tarte aux pommes'),(4,'c4',N'Tartes',N'la pomme verte, puis longtemps après une bonne grosse tarte')")
refus(k, "select * from containstable(a,*,'x')", 7601); q(k, 'create fulltext index on a(titre,txt) key index pk_a')
egal(k, "select [key] from containstable(a,*,'serveur') order by [rank] desc", [(1,), (2,)])
for c, w in (("'\"serv*\" and not rapide'", [2]), ("'near((tarte,pommes),2)'", [3]), ("'near((pommes,tarte),5,true)'", []), ("'near((tarte,pommes),0)'", []), ("'near((pomme,tarte),max,true)'", [4]), ("'base or tarte'", [2, 3, 4]), ("'\"base de données\"'", [2]), ("'formsof(inflectional,pomme)'", [3, 4]), ("'isabout(serveur weight(.9), données weight(.1))'", [1, 2])):
    r = sorted(x[0] for x in q(k, f'select [key] from containstable(a,txt,{c})')); s = sorted(x[0] for x in q(k, f'select id from a where contains(txt,{c})')); bien('plein texte ' + c, r == w == s, (r, s, w))
bien('rang entre 0 et 1000, limité', (lambda r: len(r) == 1 and 0 < r[0][1] <= 1000)(q(k, "select * from freetexttable(a,*,'les pommes du serveur',language 'French',1)")))
egal(k, "select a.titre from containstable(dbo.a,(titre,txt),'tarte') as z join a on a.id=z.[KEY] order by a.id", q(k, "select titre from a where contains((titre,txt),'tarte') order by id"))
refus(k, "select * from containstable(a,txt,'serveur and')", 7630); refus(k, "select * from containstable(a,code,'x')", 7601); refus(k, "select * from containstable(a,txt,'')", 7645)
q(k, 'drop fulltext index on a; create fulltext index on a(txt) key index uq_a'); egal(k, "select [key] from containstable(a,txt,'pommes')", [('c3',)])

# --- déclencheurs DDL
q(k, 'create table jr(id int identity, ev varchar(50), nom varchar(50), cible varchar(50), cmd nvarchar(max))')
q(k, "create trigger j on database for ddl_database_level_events as begin declare @e xml=eventdata(); insert jr(ev,nom,cible,cmd) values(@e.value('(/EVENT_INSTANCE/EventType)[1]','varchar(50)'),@e.value('(/EVENT_INSTANCE/ObjectName)[1]','varchar(50)'),@e.value('(/EVENT_INSTANCE/TargetObjectName)[1]','varchar(50)'),@e.value('(/EVENT_INSTANCE/TSQLCommand/CommandText)[1]','nvarchar(max)')) end")
for s in ('create table d1(i int)', 'alter table d1 add j int', 'create index ix on d1(i)', 'drop index ix on d1', "exec sp_rename 'd1','d2'", 'create view w1 as select 1 x', 'alter view w1 as select 2 x', 'create or alter view w1 as select 3 x', 'drop view w1', 'create procedure p1 as select 1', 'drop procedure if exists p1', 'drop procedure if exists p1', 'create function f1() returns int as begin return 1 end', 'create schema sc', 'create sequence sq', 'create synonym sy for d2', 'create user uu without login', 'create role ro', 'grant select on d2 to ro', 'create trigger td on d2 after insert as print 1', 'select 1 z into d3', 'drop table d2, d3', 'create table #t(i int)', 'drop table #t'): 
    if s.startswith('create user'): s = "create user uu"; q(cx(), "create login uu with password='Test-1234'")
    q(k, s)
r = [x[0] for x in q(k, 'select ev from jr order by id')]
bien('événements', r == 'CREATE_TABLE ALTER_TABLE CREATE_INDEX DROP_INDEX RENAME CREATE_VIEW ALTER_VIEW ALTER_VIEW DROP_VIEW CREATE_PROCEDURE DROP_PROCEDURE CREATE_FUNCTION CREATE_SCHEMA CREATE_SEQUENCE CREATE_SYNONYM CREATE_USER CREATE_ROLE GRANT_DATABASE CREATE_TRIGGER CREATE_TABLE DROP_TABLE DROP_TABLE'.split(), r)
egal(k, "select nom,cible,cmd from jr where ev in ('CREATE_INDEX','CREATE_TRIGGER')", [('ix', 'd1', 'create index ix on d1(i)'), ('td', 'd2', 'create trigger td on d2 after insert as print 1')])
q(k, "create trigger garde on database after drop_table as rollback"); q(k, 'create table e1(i int); insert e1 values(1)'); n = q(k, 'select count(*) from jr')
refus(k, 'drop table e1', 3609); egal(k, 'select count(*) from e1', [(1,)]); egal(k, 'select count(*) from jr', n)
refus(k, 'begin tran; insert e1 values(2); drop table e1', 3609); egal(k, 'select @@trancount, count(*) from e1', [(0, 1)])
q(k, 'disable trigger garde on database'); q(k, 'drop table e1'); q(k, 'enable trigger garde on database'); egal(k, "select is_disabled, parent_class_desc from sys.triggers where name='garde'", [(False, 'DATABASE')])
bien('absent de sys.objects', q(k, "select count(*) from sys.objects where name in ('garde','j')") == [(0,)] and q(k, "select count(*) from sys.trigger_events e join sys.triggers t on t.object_id=e.object_id where t.name='garde'") == [(1,)])
u = cx('m1', 'uu'); bien('droits : créer un déclencheur DDL', err(u, 'create trigger h on database for create_table as print 1') == 1088); bien('droits : DDL', err(u, 'drop trigger garde on database') > 0)
W.send_signal(signal.SIGKILL); W.wait(); lance(); k = cx('m1'); q(k, 'create table e2(i int)'); refus(k, 'drop table e2', 3609); bien('relu après arrêt brutal', q(k, 'select top 1 ev from jr order by id desc') == [('CREATE_TABLE',)])
q(k, f"backup database m1 to disk='{D}/s'"); q(cx(), f"restore database m2 from disk='{D}/s'"); refus(cx('m2'), 'drop table e2', 3609); q(k, 'drop trigger garde on database; drop table e2')
q(k, "create trigger sv on all server for create_database, ddl_table_events, ddl_login_events as if eventdata().value('(//EventType)[1]','varchar(50)') like '%LOGIN%' throw 50001,'non',1")
refus(k, "create login l9 with password='Test-1234'", 50001); egal(k, "select count(*) from sys.server_principals where name='l9'", [(0,)]); q(k, 'create table e3(i int); create database m3'); egal(k, 'select name from sys.server_triggers', [('sv',)]); refus(k, 'create trigger z on database for create_login as print 1', 1098); refus(k, 'create trigger z on database for toto as print 1', 1084); refus(k, 'create trigger z on database for logon as print 1', 1098)
q(k, 'drop trigger sv on all server'); q(k, "create login l9 with password='Test-1234'"); egal(k, 'select eventdata()', [(None,)])
# --- imbrications extrêmes : une erreur, jamais l'arrêt du serveur
for nom, f in (('parenthèses', lambda n: 'select ' + '(' * n + '1' + ')' * n), ('sommes', lambda n: 'select 1' + '+1' * n), ('or', lambda n: 'select 1 where 1=2' + ' or 1=1' * n), ('not', lambda n: 'select 1 where ' + 'not ' * n * 2 + '1=1'), ('case', lambda n: 'select ' + 'case when 1=1 then ' * n + '1' + ' end' * n), ('begin', lambda n: 'begin ' * n + 'select 1' + ' end' * n), ('union', lambda n: 'select 1 where 1=0' + ' union all select 1 where 1=0' * n + ' union all select 1'), ('sous-requêtes', lambda n: 'select ' + '(select ' * n + '1' + ')' * n), ('moins', lambda n: 'select abs(' + '- ' * n + '1)')):
    if nom != 'sous-requêtes': bien(nom + ' : 3 000', (lambda r: r and r[0][0] in (1, 3001))(q(cx('m1'), f(3000))))
    bien(nom + ' : 300 000', err(cx('m1'), f(300000)) == 191)
bien('le serveur répond encore', q(cx('m1'), 'select 1') == [(1,)]); refus(cx('m1'), 'select count(*) from ' + ' cross join '.join(f'(values(1)) a{i}(x)' for i in range(257)), 106)
import threading
vus = []
def rafale(j):
    for n in range(25):
        try: vus.append(q(cx('m1'), f'select {j * 1000 + n}') == [(j * 1000 + n,)])
        except pymssql.Error: vus.append(False)
fs = [threading.Thread(target=rafale, args=(j,)) for j in range(12)]; [f.start() for f in fs]; [f.join() for f in fs]; bien('300 connexions en rafale', len(vus) == 300 and all(vus), vus.count(False))
W.kill(); print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
