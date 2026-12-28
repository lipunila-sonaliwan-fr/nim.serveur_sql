# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Types json, vector, geography et geometry : valeurs, fonctions, erreurs, réseau, sauvegarde.
python3 tests/objets.py [bin/serveur]"""
import atexit, json, math, os, socket, struct, subprocess, sys, tempfile, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; P = 14431; D = tempfile.mkdtemp(); ok = ko = 0
def lance():
    global w, c, k
    w = subprocess.Popen([X, '--dossier=' + D + '/d', '--mot_de_passe=Test-1234', f'--port={P}', '--dossier_sauvegardes=' + D], stdout=subprocess.DEVNULL); atexit.register(w.kill)
    for _ in range(300):
        try: k = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True); c = k.cursor(); return
        except Exception: time.sleep(.1)
def q(s):
    try:
        c.execute(s); r = None
        while True:
            if c.description: r = c.fetchall()
            if not c.nextset(): return r
    except pymssql.Error as e: return e.args[0]
def v(s, att, tol=None):
    """valeur unique attendue, liste de lignes, ou numéro d'erreur (entier négatif)"""
    global ok, ko
    r = q(s)
    if isinstance(att, int) and not isinstance(att, bool) and att < 0: bon = r == -att
    elif isinstance(att, list): bon = r == att
    else:
        r = r[0][0] if isinstance(r, list) and r else r
        bon = r == att if tol is None else r is not None and abs(r - att) <= tol * max(1, abs(att))
    ok += bon; ko += not bon
    if not bon: print('ÉCHEC', s[:200], '\n   obtenu :', str(r)[:200], '\n   attendu :', str(att)[:200])
lance()
# ---- json
v("""select cast(N' { "b" : 1.50, "a" : [1 , 2, "x y"] } ' as json)""", '{"b":1.50,"a":[1,2,"x y"]}')
v("select cast('{\"a\":' as json)", -13609); v("select cast(5 as json)", -529); v("declare @j json = '[1,2]'; select @j", '[1,2]')
v("declare @j json = '[1,2]'; select 1 where @j = '[1,2]'", -305); v("create table #a(j json primary key)", -1978); v("select cast('[1]' as json) union select cast('[1]' as json)", -5335)
v("create table dbo.jj(id int identity primary key, j json null)", None)
v("insert jj(j) values('{\"n\":\"Ana\",\"age\":31,\"t\":[1,2,3],\"o\":{\"v\":true}}'),(null),('[{\"a\":1},{\"a\":56}]'); select count(*) from jj where j is null", 1)
v("insert jj(j) values('pas du json')", -13609); v("select distinct j from jj", -421); v("select j from jj order by j", -305); v("select count(*) from jj group by j", -249); v("select max(j) from jj", -305)
v("select json_value(j,'$.n') from jj where id=1", 'Ana'); v("select json_value(j,'$.age' returning int)+1 from jj where id=1", 32); v("select json_query(j,'$.o') from jj where id=1", '{"v":true}')
v("select json_query(j,'$[*].a' with array wrapper) from jj where id=3", '[1,56]')
v("update jj set j.modify('$.age', 32) where id=1; select json_value(j,'$.age') from jj where id=1", '32'); v("update jj set j.modify('$.t', cast('[9]' as json)) where id=1; select j from jj where id=1", '{"n":"Ana","age":32,"t":[9],"o":{"v":true}}')
J = """declare @j as json = '{"a": 1, "b": 2, "c": {"d": 4, "ce":["dd"]}, "d": [1, 3, {"df": [89]}, false], "e":null, "f":true}'; """
for e, a in (("1, '$.a'", 1), ("'dd', '$.c.ce[*]'", 1), ("cast(0 as bit), '$.d[*]'", 1), ("89, '$.d[*].df[*]'", 1), ("2, '$.a'", 0), ("'1', '$.a'", 0), ("1, '$.zz'", None), ("'d%', '$.c.ce[*]', 1", 1), ("'d%', '$.c.ce[*]'", 0)): v(J + f"select json_contains(@j, {e})", a)
v("select json_object('x': j, 'y': cast('[1,2]' as vector(2))) from jj where id=3", '{"x":[{"a":1},{"a":56}],"y":[1.0000000000,2.0000000000]}'); v("select id, j from jj where id=3 for json path", '[{"id":3,"j":[{"a":1},{"a":56}]}]')
v("select [value] from openjson((select j from jj where id=3)) with([value] int '$.a')", [(1,), (56,)]); v("select json_array(1,'a' returning json)", '[1,"a"]'); v("select isjson(j, object) from jj where id=1", 1)
v("select type_name(user_type_id) from sys.columns where object_id=object_id('jj') and name='j'", 'json'); v("select data_type from information_schema.columns where table_name='jj' and column_name='j'", 'json')
v("create function dbo.fj(@x json) returns json as begin return json_modify(@x,'$.z',1) end", None); v("select dbo.fj('{}')", '{"z":1}')
# ---- vector
v("select cast('[1, 2.5,-3]' as vector(3))", '[1.0000000e+000,2.5000000e+000,-3.0000000e+000]'); v("select cast(cast('[1, 2.5,-3]' as vector(3)) as json)", '[1.0000000000,2.5000000000,-3.0000000000]')
v("select cast('[1,2]' as vector(3))", -42204); v("select cast('abc' as vector(3))", -13670); v("select cast('[1,\"a\"]' as vector(2))", -13670); v("select cast(cast('[1,2]' as vector(2)) as varchar(10))", -42211); v("select cast(5 as vector(2))", -529)
v("declare @a vector(2)='[1,2]', @b vector(3)='[1,2,3]'; set @a=@b", -42204); v("declare @a vector(1999)", -42205); v("declare @a vector(2)='[1,2]'; select 1 where @a=@a", -305); v("declare @a vector(2)='[1,2]'; select @a+@a", -8117)
v("select cast(cast('[0.1,65504,1e-7]' as vector(3,float16)) as json)", '[0.0999755859,65504.0000000000,0.0000001192]')
V = "declare @a vector(3)='[1,2,3]', @b vector(3)='[4,-5,6]'; "
a, b = (1, 2, 3), (4, -5, 6); dot = sum(x * y for x, y in zip(a, b)); na, nb = math.hypot(*a), math.hypot(*b)
v(V + "select vector_distance('cosine',@a,@b)", 1 - dot / na / nb, 1e-6); v(V + "select vector_distance('euclidean',@a,@b)", math.dist(a, b), 1e-6); v(V + "select vector_distance('dot',@a,@b)", float(-dot), 1e-6); v(V + "select vector_distance('x',@a,@b)", -42203); v("select vector_distance('dot','[1]','[2]')", -8116)
v(V + "select vector_norm(@b,'norm1')", 15.0); v(V + "select vector_norm(@b,'norm2')", nb, 1e-6); v(V + "select vector_norm(@b,'norminf')", 6.0); v(V + "select vector_norm(vector_normalize(@b,'norm2'),'norm2')", 1.0, 1e-6)
v(V + "select vectorproperty(@a,'Dimensions')", 3); v(V + "select vectorproperty(@a,'BaseType')", 'float32')
v("create table dbo.vv(id int primary key, nom varchar(9), e vector(8) null, u vector(2,float16))", None)
import random; R = random.Random(4); L = {i: [R.uniform(-1, 1) for _ in range(8)] for i in range(3000)}
for i in range(0, 3000, 500): q('insert vv values' + ','.join(f"({j},'n{j % 7}','{json.dumps(L[j])}','[{j % 9},1]')" for j in range(i, i + 500)))
q('insert vv(id) values(9999)'); z = L[77]
def cos(x, y): return 1 - sum(p * q for p, q in zip(x, y)) / math.hypot(*x) / math.hypot(*y)
att = [(i,) for i in sorted(L, key=lambda i: cos(L[i], z))[:10]]; S = f"declare @q vector(8)='{json.dumps(z)}'; "
v(S + "select top 10 id from vv where e is not null order by vector_distance('cosine',e,@q)", att)
v(S + "select t.id from vector_search(table = dbo.vv as t, column = e, similar_to = @q, metric = 'cosine', top_n = 10) as s order by s.distance", att)
v(S + "select top(10) with approximate t.id from vector_search(table = dbo.vv as t, column = e, similar_to = @q, metric = 'cosine') as s order by s.distance", att)
v(S + "select count(*) from vector_search(table = dbo.vv as t, column = e, similar_to = @q, metric = 'dot', top_n = 50) as s where s.distance < 0 and t.nom='n0'", sum(1 for i in sorted(L, key=lambda i: -sum(p * q for p, q in zip(L[i], z)))[:50] if i % 7 == 0 and sum(p * q for p, q in zip(L[i], z)) > 0))
v(S + "select count(*) from vv where vector_distance('euclidean',e,@q) < 1", sum(math.dist(L[i], z) < 1 for i in L)); v("select cast(sum(vector_norm(e,'norm2')) as int) from vv", int(sum(math.hypot(*L[i]) for i in L)))
v("select vector_dimensions, vector_base_type_desc from sys.columns where object_id=object_id('vv') and name in('e','u') order by column_id", [(8, 'float32'), (2, 'float16')])
v("create vector index vx on vv(e) with (metric='cosine', type='diskann')", None)
# ---- geometry
G = lambda t, s=0: f"geometry::STGeomFromText('{t}',{s})"
for m, a in (("STAsText()", 'POLYGON ((0 0, 4 0, 4 3, 0 3, 0 0))'), ("STArea()", 12.0), ("STLength()", 14.0), ("STCentroid().STAsText()", 'POINT (2 1.5)'), ("STNumPoints()", 5), ("STGeometryType()", 'Polygon'), ("STDimension()", 2), ("STIsValid()", True), ("STSrid", 0),
    ("STEnvelope().STArea()", 12.0), ("STBoundary().STLength()", 14.0), ("STPointN(2).STX", 4.0), ("STExteriorRing().STIsRing()", True), ("STNumInteriorRing()", 0), ("InstanceOf('Surface')", True)): v(f"declare @g geometry={G('POLYGON((0 0,4 0,4 3,0 3,0 0))')}; select @g.{m}", a)
v("declare @g geometry='POINT(1 2 3 4)'; select @g.ToString()", 'POINT (1 2 3 4)'); v("declare @g geometry='POINT(1 2 3 4)'; select @g.Z+@g.M", 7.0); v("declare @g geometry='POINT(1 2)'; select @g.Z", None)
for t in ('LINESTRING EMPTY', 'MULTIPOINT ((1 2), (3 4))', 'MULTILINESTRING ((0 0, 1 1), (2 2, 3 3, 4 2))', 'MULTIPOLYGON (((0 0, 1 0, 1 1, 0 0)), ((5 5, 9 5, 9 9, 5 9, 5 5), (6 6, 6 7, 7 7, 7 6, 6 6)))', 'GEOMETRYCOLLECTION (POINT (1 2), LINESTRING (0 0, 1 0.25))'):
    v(f"select {G(t)}.STAsText()", t); v(f"select geometry::STGeomFromWKB({G(t)}.STAsBinary(),0).STAsText()", t); v(f"select cast(cast({G(t)} as varbinary(max)) as geometry).STAsText()", t)
A, B = G('POLYGON((0 0,4 0,4 4,0 4,0 0))'), G('POLYGON((2 2,6 2,6 6,2 6,2 2))')
for m, a in (("STIntersects", True), ("STContains", False), ("STOverlaps", True), ("STTouches", False), ("STDisjoint", False), ("STEquals", False)): v(f"select {A}.{m}({B})", a)
v(f"select {A}.STIntersection({B}).STArea()", 4.0); v(f"select {A}.STUnion({B}).STArea()", 28.0); v(f"select {A}.STDifference({B}).STArea()", 12.0); v(f"select {A}.STSymDifference({B}).STArea()", 24.0); v(f"select {A}.STDistance({G('POINT(7 8)')})", 5.0)
v(f"select {G('POINT(0 0)')}.STBuffer(2).STArea()", math.pi * 4, .01); v(f"select {A}.STContains({G('POINT(1 1)')})", True); v(f"select {G('POINT(1 1)')}.STWithin({A})", True); v(f"select {A}.STRelate({B},'T*T***T**')", True); v(f"select {A}.STIntersects({G('POINT(1 1)', 5)})", None)
v(f"select {G('POLYGON((0 0,2 2,2 0,0 2,0 0))')}.STIsValid()", False); v(f"select {G('POLYGON((0 0,2 2,2 0,0 2,0 0))')}.MakeValid().STArea()", 2.0)
v("select geometry::STGeomFromText('PONT(1 2)',0)", -6522); v("select geometry::STGeomFromText('POLYGON((0 0,1 1,2 2))',0)", -6522); v("select geometry::STGeomFromText('POLYGON((0 0,1 1,2 0,5 5))',0)", -6522)
v("declare @g geometry='POINT(1 2)'; select 1 where @g=@g", -305); v("select geometry::Point(1,2,0).Lat", -6506); v("declare @g geography='POINT(1 2)'; select cast(@g as geometry)", -529); v("select geometry::STGeomFromText('CIRCULARSTRING(0 0,1 1,2 0)',0)", -50000)
v("select geometry::[Null]", None); v("select geometry::Parse('POINT (3 4)').STY", 4.0)
# ---- geography
def g(t): return f"geography::STGeomFromText('{t}',4326)"
v("select geography::Point(48.8566,2.3522,4326).ToString()", 'POINT (2.3522 48.8566)'); v("select geography::Point(48.8566,2.3522,4326).Lat", 48.8566); v("select geography::Point(48.8566,2.3522,4326).Long", 2.3522)
v("select geography::Point(48.8566,2.3522,4326).STDistance(geography::Point(45.764,4.8357,4326))", 392217.26, 2e-3); v("select geography::Point(95,2,4326)", -6522); v("select geography::STGeomFromText('POLYGON((2 48,3 48,3 49,2 49,2 48))',4326).STArea()", 8.2175910e9, 1e-4)
v(f"select {g('POLYGON((2 48,3 48,3 49,2 49,2 48))')}.STIntersects(geography::Point(48.5,2.5,4326))", True); v(f"select {g('POLYGON((2 48,3 48,3 49,2 49,2 48))')}.STDistance(geography::Point(48.5,4,4326))", 73850, 1e-2)
v(f"select {g('POLYGON((179 0,-179 0,-179 1,179 1,179 0))')}.STContains(geography::Point(0.5,180,4326))", True); v(f"select {g('POLYGON((2 48,2 49,3 49,3 48,2 48))')}.STArea()/1e14", 5.1, .01); v(f"select {g('POLYGON((2 48,2 49,3 49,3 48,2 48))')}.ReorientObject().STArea()", 8.2175910e9, 1e-4)
v("select geography::Point(48,2,4326).STBuffer(1000).STArea()", math.pi * 1e6, .01); v("select geography::Point(48,2,4326).STSrid", 4326); v(f"select {g('LINESTRING(2 48,3 48)')}.STLength()", 74625.6, 2e-3)
v("create table dbo.lieux(id int primary key, nom nvarchar(20), pos geography null, zone geometry null, Lat float null)", None)
v("insert lieux(id,nom,pos,zone) values(1,N'Paris',geography::Point(48.8566,2.3522,4326),'POLYGON((0 0,1 0,1 1,0 1,0 0))'),(2,N'Lyon','POINT(4.8357 45.764)',geometry::Point(3,3,0)),(3,N'Nulle part',null,null); select nom from lieux where pos.STDistance(geography::Point(45.7,4.8,4326))<20000", 'Lyon')
v("select id from lieux where pos.Lat>47", 1); v("select l.id from lieux l where l.pos.Lat<47 and l.id=2", 2); v("select l.pos.Long from lieux l where l.id=l.pos.STDimension()+2", 4.8357) ; v("select l.Lat from lieux l where l.id=1", None); v("select id, pos.Lat x from lieux where pos is not null order by pos.Lat", [(2, 45.764), (1, 48.8566)])
v("select top 1 nom from lieux where pos is not null order by pos.STDistance(geography::Point(43.3,5.4,4326))", 'Lyon'); v("select geometry::UnionAggregate(zone).STAsText() from lieux", 'GEOMETRYCOLLECTION (POINT (3 3), POLYGON ((0 0, 1 0, 1 1, 0 1, 0 0)))'); v("select geography::CollectionAggregate(pos).STNumGeometries() from lieux", 2)
v("select geometry::EnvelopeAggregate(zone).STArea() from lieux", 9.0); v("update lieux set pos=geography::Point(1,2,4326) where id=3; select pos.STAsText() from lieux where id=3", 'POINT (2 1)'); v("select count(*) from lieux group by pos", -249)
v("select type_name(user_type_id) from sys.columns where object_id=object_id('lieux') and name='pos'", 'geography'); v("select system_type_id from sys.types where name='geometry'", 240)
r = q("select pos from lieux where id=1")[0][0]; att = struct.pack('<iBBdd', 4326, 1, 0x0C, 48.8566, 2.3522); ok += r == att; ko += r != att; r != att and print('ÉCHEC format CLR', r, att)
q("create table gros(id int, p geography)"); q("insert gros select value, geography::Point(40+value%10+rand(checksum(newid())),value%7,4326) from generate_series(1,20000)")
v("select count(*) from gros where p.STDistance(geography::Point(45,3,4326))<300000", q("select count(*) from gros where p.STDistance(geography::Point(45,3,4326))<300000 option(maxdop 1)")[0][0])
v("select max(p.Lat)-min(p.Lat) from gros", 10, .1)
# ---- sauvegarde, reprise
C = "select checksum_agg(checksum(cast(e as varchar(max)))) from vv", "select cast(j as nvarchar(max)) from jj order by id", "select pos.ToString(), zone.ToString() from lieux order by id", "select cast(sum(p.Lat) as int) from gros"
avant = [q(x) for x in C]
q("create database ob"); q("use ob"); q("create table t(id int, j json, e vector(2,float16), p geography, z geometry)"); q("insert t values(1,'{\"a\":[1,2]}','[1,2.5]','POINT(1 2)','LINESTRING(0 0,1 1)'),(2,null,null,null,null)")
T = "select id,cast(j as nvarchar(max)),cast(e as varchar(max)),p.ToString(),z.ToString() from t order by id"; att = q(T)
v("backup database ob to disk='ob.bak'", None); q("use master"); v("drop database ob; restore database ob from disk='ob.bak'", None); q("use ob"); v(T, att); q("use master")
w.terminate(); w.wait(); lance(); [v(x, y) for x, y in zip(C, avant)]
# ---- réseau : un client qui annonce les types json et vector les reçoit sous leur forme propre
def u16(x): return x.encode('utf-16-le')
def lire(s, n):
    o = b''
    while len(o) < n: x = s.recv(n - len(o)); assert x; o += x
    return o
def paquet(t, b): return struct.pack('>BBHHBB', t, 1, len(b) + 8, 0, 1, 0) + b
def recevoir(s):
    o = b''
    while True:
        h = lire(s, 8); o += lire(s, struct.unpack('>H', h[2:4])[0] - 8)
        if h[1] & 1: return o
s = socket.create_connection(('127.0.0.1', P)); s.sendall(paquet(0x12, bytes([0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 0xFF, 17, 0, 0, 0, 0, 0, 2]))); recevoir(s)
champs = [u16('poste'), u16('sa'), bytes(((x & 15) << 4 | x >> 4) ^ 0xA5 for x in u16('Test-1234')), u16('essai'), u16('srv'), b'', u16('essai'), b'', b'']
pos = 94; tab = b''; data = b''
for i, x in enumerate(champs):
    if i == 5: tab += struct.pack('<HH', 0, 4); marque = len(tab) - 4; continue
    tab += struct.pack('<HH', pos + len(data), len(x) // 2); data += x
ix = pos + len(data); tab = tab[:marque] + struct.pack('<HH', ix, 4) + tab[marque + 4:]; data += struct.pack('<I', ix + 4) + bytes([0x0D, 1, 0, 0, 0, 1, 0x0E, 1, 0, 0, 0, 2, 0xFF])
tab += b'\0' * 6 + struct.pack('<HHHHHH', 0, 0, 0, 0, 0, 0) + b'\0' * 4
corps = struct.pack('<IIIIIBBBBii', 0x74000004, 4096, 7, 1, 0, 0xE0, 3, 0, 0x10, 0, 0) + tab + data; corps = struct.pack('<I', len(corps) + 4) + corps
s.sendall(paquet(0x10, corps)); r = recevoir(s)
def dit(nom, b):
    global ok, ko
    ok += b; ko += not b; b or print('ÉCHEC', nom)
dit('extensions acquittées', b'\xAE\x0D\x01\0\0\0\x01\x0E\x01\0\0\0\x02\xFF' in r)
def lot(t): s.sendall(paquet(1, struct.pack('<IIHQI', 22, 18, 2, 0, 1) + u16(t))); return recevoir(s)
r = lot("select cast('[1,2.5]' as vector(2)) v"); dit('vector natif', b'\xF5\x10\0\0' in r and b'\x10\0\xA9\x01\x02\0\0\0\0\0' + struct.pack('<ff', 1, 2.5) in r)
r = lot("select cast('[1,2.5]' as vector(2,float16)) v"); dit('vector float16', b'\xF5\x0C\0\x01' in r and struct.pack('<ee', 1, 2.5) in r)
r = lot("select cast('{\"a\" : \"é\"}' as json) j"); dit('json natif', b'\xF4\x01j\0' in r and '{"a":"é"}'.encode() in r)
r = lot("select geography::Point(1,2,4326) p"); dit('type CLR', b'\xF0\xFF\xFF' in r and u16('geography') in r and struct.pack('<dd', 1, 2) in r)
print(f'{ok} réussis, {ko} échecs'); w.kill(); sys.exit(ko > 0)
