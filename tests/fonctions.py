# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Fonctions du langage : comparées à Python (re, gzip, base64, difflib maison, calendrier) sur des tirages au hasard.
Avec le paquet google-re2, les expressions régulières le sont aussi à RE2, le moteur dont SQL Server reprend les règles."""
import base64, datetime as dt, gzip, json, random, re, sys, pymssql
try: import re2
except ImportError: re2 = None
P = int(sys.argv[1]) if len(sys.argv) > 1 else 14330
random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 5)
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
k = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True, charset='UTF-8').cursor()
def q(s):
    k.execute(s); return k.fetchall()
def v(s): return q('select ' + s)[0][0]
def err(s):
    try: k.execute(s); k.fetchall(); return 0
    except pymssql.Error as e: return e.args[0]
def T(s): return "N'" + s.replace("'", "''") + "'"
def egal(s, x): r = v(s); bien(s[:120], r == x, (r, x))
def refus(s, n): r = err(s); bien('refus ' + s[:100], r == n, (r, n))

# --- expressions régulières
def atome(p):
    r = random.random()
    if r < .45: return random.choice('abcé1 ')
    if r < .7: return random.choice(['.', '[ab]', '[^a]', r'\d', r'\w', '[b-é]', r'\s', r'\D', '[a-c1]'])
    if p > 2: return 'a'
    return random.choice(['(%s)', '(?:%s)', '(%s)']) % motif(p + 1)
def motif(p=0):
    l = []
    for _ in range(random.randint(1, 3)):
        l.append(atome(p) + random.choice(['', '', '', '*', '+', '?', '*?', '+?', '{1,2}', '{2}']))
    s = ''.join(l)
    if random.random() < .2: s = '^' + s
    if random.random() < .15: s += '$'
    return s + ('|' + motif(p + 1) if random.random() < .2 and p < 2 else '')
R = re2 or re
def trouves(m, t):
    """occurrences successives : une occurrence vide collée à la précédente ne compte pas"""
    i, fin, l = 0, -1, []
    while i <= len(t):
        x = m.search(t, i)
        if not x: break
        if x.end() == x.start() and x.start() == fin: i = fin + 1; continue
        l.append(x); fin = x.end(); i = x.end() if x.end() > x.start() else x.end() + 1
        if x.end() == x.start(): fin = x.end()
    return l
cas = []
while len(cas) < 1200:
    p = motif(); t = ''.join(random.choice('aabbcé1 ') for _ in range(random.randint(0, 12)))
    try: m = R.compile(p)
    except Exception: continue
    # \w et \s d'Unicode diffèrent entre moteurs : on reste sur le sens ASCII de RE2
    if R is re: m = re.compile(p, re.A)
    cas.append((p, t, m))
for a in range(0, len(cas), 100):
    lot = cas[a:a + 100]
    r = q("select n, regexp_like(t,p), regexp_count(t,p), regexp_replace(t,p,N'<\\0>'), regexp_substr(t,p,1,2), regexp_instr(t,p,1,1,1) from (values " +
          ','.join('(%d,%s,%s)' % (i, T(p), T(t)) for i, (p, t, _) in enumerate(lot)) + ") x(n,p,t) order by n")
    for (p, t, m), x in zip(lot, r):
        l = trouves(m, t); s, f = '', 0
        for y in l: s += t[f:y.start()] + '<' + y.group() + '>'; f = y.end()
        w = (bool(l), len(l), s + t[f:], l[1].group() if len(l) > 1 else None, l[0].end() + 1 if l else 0)
        bien('regexp %r sur %r' % (p, t), tuple(x[1:]) == w, (x[1:], w))
egal(r"regexp_replace('Jean Martin','(\w+) (\w+)','\2, \1')", 'Martin, Jean')
egal("regexp_replace('aaaa','a','b',2,2)", 'aaba')
egal("regexp_like('ABC','b')", False); egal("regexp_like('ABC','b','i')", True); egal("regexp_like(null,'b')", None)
egal("regexp_like('a'+char(10)+'b','^b$','m')", True); egal("regexp_like('a'+char(10)+'b','a.b')", False); egal("regexp_like('a'+char(10)+'b','a.b','s')", True)
egal("regexp_count(replicate('a',30),'(a*)*b')", 0)   # pas d'explosion
bien('regexp motif faux', err("select regexp_like('a','(')") > 0)
bien('regexp dans WHERE sans comparaison', q("select x from (values('a1'),('b')) t(x) where regexp_like(x,'[0-9]') or not regexp_like(x,'.')") == [('a1',)])
bien('regexp_split', q("select value,ordinal from regexp_split_to_table('a, b;c','[,;] ?')") == [('a', 1), ('b', 2), ('c', 3)])
r = q(r"select match_id,start_position,end_position,match_value,substring_matches from regexp_matches('x=1 y=22','(\w)=(\d+)')")
bien('regexp_matches', [y[:4] for y in r] == [(1, 1, 3, 'x=1'), (2, 5, 8, 'y=22')] and json.loads(r[1][4])[1] == {'value': '22', 'start': 7, 'length': 2}, r)

# --- compression
for n in (0, 1, 2, 5, 300, 70000):
    for f in (lambda: bytes(random.choice(b'abc') for _ in range(n)), lambda: random.randbytes(n), lambda: b'abcdefgh' * (n // 8)):
        b = f(); x = v('compress(0x' + b.hex() + ')')
        bien('compress %d' % n, gzip.decompress(x) == b, len(x))
        for niv in (0, 1, 9): bien('decompress %d %d' % (n, niv), v('decompress(0x' + gzip.compress(b, niv).hex() + ')') == b)
egal("cast(decompress(compress(N'été 😃 €')) as nvarchar(max))", 'été 😃 €'); egal("decompress(null)", None)
bien('decompress refuse', err("select decompress(0x1f8b0011)") > 0)
egal("cast(cast(N'é😃' as varbinary(max)) as nvarchar(max))", 'é😃'); egal("cast(N'é😃' as varbinary(max))", 'é😃'.encode('utf-16-le')); egal("cast(0xE9 as varchar(5))", 'é')

# --- séries, extrêmes, dates
for _ in range(60):
    a, b, p = random.randint(-50, 50), random.randint(-50, 50), random.choice([-7, -1, 1, 3])
    bien('generate_series', [x[0] for x in q(f'select value from generate_series({a},{b},{p})')] == list(range(a, b + (1 if p > 0 else -1), p)), (a, b, p))
bien('série décimale', [str(x[0]) for x in q('select value from generate_series(0.0,0.5,0.2)')] == ['0.0', '0.2', '0.4'])
bien('série nulle', q('select value from generate_series(1,null)') == []); refus('select value from generate_series(1,5,0)', 4199)
bien('série : colonne renommée, jointure', q("select t.a,s.n from (values(2),(1)) t(a) cross apply generate_series(1,t.a) s(n) order by 1,2") == [(1, 1), (2, 1), (2, 2)])
bien('série de bigint au bord', [x[0] for x in q('select value from generate_series(cast(9223372036854775806 as bigint),cast(9223372036854775807 as bigint))')] == [2**63 - 2, 2**63 - 1])
bien('un million', v("count(*) from generate_series(1,1000000)") == 1000000)
egal('greatest(1,null,3,2)', 3); egal('least(null,null)', None); egal("greatest('a','B')", 'B'); egal("least(cast('2026-02-01' as date),'2026-01-05')", dt.date(2026, 1, 5))
bien('greatest par ligne', q('select greatest(a,b) from (values(1,2),(5,3)) t(a,b)') == [(2,), (5,)])
base = dt.datetime(1900, 1, 1)
for _ in range(150):
    d = base + dt.timedelta(seconds=random.randint(-10**9, 4 * 10**9)); u, s = random.choice([('week', 604800), ('day', 86400), ('hour', 3600), ('minute', 60), ('second', 1)]); n = random.randint(1, 40)
    x = int((d - base).total_seconds()) // (n * s) * n * s
    egal(f"date_bucket({u},{n},cast('{d}' as datetime2(0)))", base + dt.timedelta(seconds=x))
    n = random.randint(1, 30); m = (d.year - 1900) * 12 + d.month - 1; m = m // n * n + 1900 * 12
    egal(f"date_bucket(month,{n},cast('{d}' as datetime2(0)))", dt.datetime(m // 12, m % 12 + 1, 1))
    egal(f"datetrunc(iso_week,cast('{d}' as datetime2(0)))", dt.datetime.combine(d.date() - dt.timedelta(days=d.weekday()), dt.time()))
    egal(f"datetrunc(week,cast('{d}' as datetime2(0)))", dt.datetime.combine(d.date() - dt.timedelta(days=(d.weekday() + 1) % 7), dt.time()))
egal("date_bucket(month,1,cast('2026-03-30' as date),cast('2026-01-31' as date))", dt.date(2026, 2, 28)); refus("select date_bucket(day,0,getdate())", 9834)
egal("datetrunc(millisecond,cast('2026-01-02 03:04:05.6789012' as datetime2))", dt.datetime(2026, 1, 2, 3, 4, 5, 678000)); egal("datetrunc(dayofyear,cast('2026-01-02 03:04' as datetime))", dt.datetime(2026, 1, 2))
egal('timefromparts(23,59,58,5,1)', dt.time(23, 59, 58, 500000)); refus('select timefromparts(24,0,0,0,0)', 289)
egal('datetime2fromparts(2026,1,2,3,4,5,12,3)', dt.datetime(2026, 1, 2, 3, 4, 5, 12000)); refus('select datetime2fromparts(2026,1,2,3,4,5,10,1)', 289)
bien('current_date', v('current_date') == v('cast(getdate() as date)'))

# --- JSON
egal("""json_object('n':1,'d':1.50,'t':'a"b','b':cast(1 as bit),'v':null,'q':json_query('[1]'),'o':json_object('x':N'é'))""", r'{"n":1,"d":1.50,"t":"a\"b","b":true,"v":null,"q":[1],"o":{"x":"é"}}')
egal("json_object('a':1,'v':null absent on null)", '{"a":1}'); egal("json_array(1,null,'x')", '[1,"x"]'); egal("json_array(1,null null on null)", '[1,null]'); egal('json_object()', '{}'); egal('json_array()', '[]')
egal("json_object('d':cast('2026-01-02 03:04' as datetime2(0)),'e':cast('2026-01-02' as date))", '{"d":"2026-01-02T03:04:00","e":"2026-01-02"}')
bien('json agrégats', q("select g, json_arrayagg(v order by v desc), json_arrayagg(v order by v null on null), json_objectagg(k:v) from (values(1,'a',1),(1,'b',2),(2,'c',null)) t(g,k,v) group by g order by g") == [(1, '[2,1]', '[1,2]', '{"a":1,"b":2}'), (2, '[]', '[null]', '{"c":null}')])
bien('json lisible', json.loads(v("json_object('t':" + T('é\\\n\t"/') + ")")) == {'t': 'é\\\n\t"/'})
egal("isjson('{\"a\":1}',object)", 1); egal("isjson('1')", 0); egal("isjson('1',scalar)", 1); egal("json_path_exists('{\"a\":[1,{\"b\":2}]}','$.a[1].b')", 1); egal("json_path_exists('{\"a\":1}','$.z')", 0)

# --- PARSE
egal("parse('1.234,56' as decimal(10,2) using 'de-DE')", __import__('decimal').Decimal('1234.56')); egal("parse('1 234,56 €' as money using 'fr-FR')", __import__('decimal').Decimal('1234.56')); egal("parse('$1,234.5' as money using 'en-US')", __import__('decimal').Decimal('1234.5'))
egal("parse('Monday, 13 December 2010' as datetime2 using 'en-US')", dt.datetime(2010, 12, 13)); egal("parse('13 décembre 2010 14:05' as datetime2(0) using 'fr-FR')", dt.datetime(2010, 12, 13, 14, 5))
egal("parse('03/04/2026' as date using 'en-GB')", dt.date(2026, 4, 3)); egal("parse('03/04/2026' as date using 'en-US')", dt.date(2026, 3, 4)); egal("parse('12:30' as time using 'fr-FR')", dt.time(12, 30))
egal("try_parse('31/02/2026' as date using 'fr-FR')", None); egal("try_parse('300' as tinyint)", None); egal("try_parse('12.5' as int)", None); egal('try_parse(null as int)', None)
refus("select parse('x' as int)", 9819); refus("select try_parse('1' as int using 'xx-YY')", 9818); refus("select parse('1' as varchar(5))", 10761)

# --- bits, texte
for _ in range(120):
    t, n = random.choice([('int', 32), ('bigint', 64), ('smallint', 16)]); x = random.randint(-2**(n - 1), 2**(n - 1) - 1); d = random.randint(0, n + 2); u = x & (2**n - 1)
    sg = lambda y: (y & (2**n - 1)) - (2**n if y & (1 << (n - 1)) else 0)
    b = random.randint(0, n - 1); c = f'cast({x} as {t})'
    r = q(f'select bit_count({c}),left_shift({c},{d}),right_shift({c},{d}),get_bit({c},{b}),set_bit({c},{b}),set_bit({c},{b},0),left_shift({c},-{d})')[0]
    w = (bin(u).count('1'), sg(u << d), sg(u >> d), bool(u >> b & 1), sg(u | 1 << b), sg(u & ~(1 << b)), sg(u >> d))
    bien(f'bits {t} {x} {d} {b}', r == w, (r, w))
egal('left_shift(0x00FF,4)', b'\x0f\xf0'); egal('bit_count(0xFF01)', 9); refus('select get_bit(1,32)', 9837)
for _ in range(60):
    b = random.randbytes(random.randint(0, 40)); h = '0x' + b.hex()
    egal(f'base64_encode({h})', base64.b64encode(b).decode()); egal(f'base64_encode({h},1)', base64.urlsafe_b64encode(b).decode().rstrip('=')); egal(f"base64_decode('{base64.b64encode(b).decode()}')", b)
refus("select base64_decode('a$b')", 9803)
def dist(a, b):
    m = [[max(i, j) if not i or not j else 0 for j in range(len(b) + 1)] for i in range(len(a) + 1)]
    for i in range(1, len(a) + 1):
        for j in range(1, len(b) + 1):
            m[i][j] = min(m[i-1][j] + 1, m[i][j-1] + 1, m[i-1][j-1] + (a[i-1] != b[j-1]))
            if i > 1 and j > 1 and a[i-1] == b[j-2] and a[i-2] == b[j-1]: m[i][j] = min(m[i][j], m[i-2][j-2] + 1)
    return m[-1][-1]
for _ in range(80):
    a, b = (''.join(random.choice('abcé') for _ in range(random.randint(0, 9))) for _ in range(2))
    egal(f'edit_distance({T(a)},{T(b)})', dist(a, b))
for a, b in (('Robert', 'R163'), ('Rupert', 'R163'), ('Tymczak', 'T522'), ('Pfister', 'P236'), ('Honeyman', 'H555'), ('Lee', 'L000'), ('', '0000')): egal(f"soundex('{a}')", b)
egal("difference('Smithers','Smythers')", 4)
egal(r"unistr(N'\0041\00e9 \+01F603 \\ \D83D\DE03')", 'Aé 😃 \\ 😃'); egal("unistr(N'x#00e9','#')", 'xé')
egal("trim(leading '0' from '0010')", '10'); egal("trim(trailing '0' from '0010')", '001'); egal("trim(both '01' from '00210')", '2'); egal("trim('x' from 'xax')", 'a'); egal("trim('  a ')", 'a'); egal("ltrim('00a0','0')", 'a0'); egal("rtrim('0a00','0')", '0a')
bien('string_split', q("select value,ordinal from string_split('a b c',' ',1) order by ordinal desc") == [('c', 3), ('b', 2), ('a', 1)] and len(q("select * from string_split('a b',' ')")[0]) == 1 and len(q("select * from string_split('a b',' ',0)")[0]) == 1)
bien('string_split sans enable_ordinal', err("select ordinal from string_split('a b',' ')") == 207)
k.execute("create table #c(a varchar(20), b as greatest(len(a),3), c as regexp_replace(a,'[0-9]','')); insert #c values('a1b2c3'),('z')")
bien('fonctions en colonne calculée', q("select b,c from #c order by b") == [(3, 'z'), (6, 'abc')])
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
