# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Schémas XML : collections, colonnes, variables et paramètres typés, reprise, restauration, typeswitch ; puis des milliers de documents tirés au
hasard, dont le verdict est comparé à celui de libxml2 (module lxml, facultatif)."""
import atexit, os, random, re, signal, subprocess, sys, tempfile, time, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14398; D = tempfile.mkdtemp(prefix='xsd'); W = {}
atexit.register(lambda: [w.kill() for w in W.values()])
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:700])
def lance(): W[P] = subprocess.Popen([X, f'--dossier={D}/d', '--mot_de_passe=Test-1234', f'--port={P}', f'--dossier_sauvegardes={D}/s', f'--dossier_imports={D}/i'], stdout=open(f'{D}/log', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def cx(b='master'): return pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', database=b, autocommit=True, charset='UTF-8').cursor()
def q(k, s):
    k.execute(s); r = []
    while True:
        if k.description: r = k.fetchall()
        if not k.nextset(): return r
def err(k, s):
    try: q(k, s); return 0
    except pymssql.Error as e: return e.args[0]
def egal(k, s, x): r = q(k, s); bien(s[:160], r == x, (r, x))
def refus(k, s, n): r = err(k, s); bien('refus ' + s[-160:], r == n, (r, n))
def lit(s): return "N'" + s.replace("'", "''") + "'"
lance(); k = cx(); q(k, 'create database xs'); k = cx('xs')
S = '''<xsd:schema xmlns:xsd="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:c" xmlns="urn:c" elementFormDefault="qualified">
<xsd:simpleType name="Ref"><xsd:restriction base="xsd:string"><xsd:pattern value="[A-Z]{2}\\d{3}"/></xsd:restriction></xsd:simpleType>
<xsd:complexType name="Ligne"><xsd:sequence><xsd:element name="ref" type="Ref"/><xsd:element name="qte" type="xsd:positiveInteger" default="1"/><xsd:element name="prix" type="xsd:decimal" minOccurs="0" nillable="true"/></xsd:sequence>
<xsd:attribute name="n" type="xsd:int" use="required"/><xsd:attribute name="etat" default="neuf"><xsd:simpleType><xsd:restriction base="xsd:string"><xsd:enumeration value="neuf"/><xsd:enumeration value="vieux"/></xsd:restriction></xsd:simpleType></xsd:attribute></xsd:complexType>
<xsd:complexType name="LigneR"><xsd:complexContent><xsd:extension base="Ligne"><xsd:sequence><xsd:element name="remise" type="xsd:float"/></xsd:sequence></xsd:extension></xsd:complexContent></xsd:complexType>
<xsd:element name="commande"><xsd:complexType><xsd:sequence><xsd:element name="date" type="xsd:date"/><xsd:element name="ligne" type="Ligne" maxOccurs="unbounded"/></xsd:sequence></xsd:complexType></xsd:element></xsd:schema>'''
q(k, 'create xml schema collection dbo.Cmd as ' + lit(S)); q(k, 'create table t(i int primary key, x xml(Cmd), y xml(document dbo.Cmd))')
B = '<commande xmlns="urn:c"><date>2026-12-27</date>%s</commande>'; L = '<ligne n="%s"><ref>%s</ref><qte>%s</qte></ligne>'; I = ' xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
def verdict(x, c='Cmd'): return err(k, f'declare @x xml({c})={lit(x)}')
for x, n in ((B % (L % (1, 'AB123', 5)), 0), (B % (L % (1, 'AB1234', 5)), 6926), (B % (L % (1, 'AB123', 0)), 6926), (B % (L % ('x', 'AB123', 1)), 6926), (B % '<ligne><ref>AB123</ref><qte>1</qte></ligne>', 6906), (B % '', 6908),
    (B % '<ligne n="1"><qte>1</qte></ligne>', 6965), (B % (L % (1, 'AB123', 5) + '<fin/>'), 6965), ('<autre/>', 6913), ('texte', 6909), (B.replace('12-27', '02-30') % (L % (1, 'AB123', 5)), 6926), (B % (L % (1, 'AB123', 5)).replace('<qte>', 'x<qte>'), 6909),
    (B % (L % (1, 'AB123', 5)).replace('n=', 'z="1" n='), 6905), (B % (L % (1, 'AB123', 5)).replace('</qte>', f'</qte><prix{I} xsi:nil="true"/>'), 0), (B % (L % (1, 'AB123', 5)).replace('</qte>', f'</qte><prix{I} xsi:nil="true">1</prix>'), 6914),
    (B % (L % (1, 'AB123', 5)).replace('<ligne', f'<ligne{I} xsi:type="LigneR"').replace('</qte>', '</qte><remise>.1</remise>'), 0), (B % (L % (1, 'AB123', 5)).replace('<ligne', f'<ligne{I} xsi:type="LigneR"'), 6908), (B % (L % (1, 'AB123', 5)).replace('<ligne', f'<ligne{I} xsi:type="Ref"'), 6928)): r = verdict(x); bien('verdict ' + x[60:220], r == n, (r, n))
C = B % (L % (1, 'AB123', 5) + L % (2, 'CD456', '')); N = "with xmlnamespaces(default 'urn:c') "
q(k, f'insert t values(1,{lit(C)},{lit(C)})'); refus(k, f'insert t(i,y) values(2,{lit(C + C)})', 6901); q(k, f'insert t(i,x) values(2,{lit(C + C)})'); refus(k, "insert t(i,x) values(3,'<z/>')", 6913); refus(k, "update t set y='<z/>'", 6913)
egal(k, N + "select x.value('sum(/commande/ligne/qte)','int'), x.value('(/commande/ligne/@etat)[1]','varchar(9)') from t where i=1", [(6, 'neuf')])
q(k, N + "update t set x.modify('replace value of (/commande/ligne/qte)[1] with 9') where i=1"); refus(k, N + "update t set x.modify('replace value of (/commande/ligne/qte)[1] with 0') where i=1", 6926); refus(k, N + "update t set x.modify('delete /commande/date') where i=1", 6965)
egal(k, N + "select n.value('ref[1]','varchar(9)'), cast(n.query('typeswitch(data(qte[1])) case $i as xs:integer return $i*2 default return \"?\"') as varchar(9)) from t cross apply x.nodes('/commande/ligne') a(n) where i=1", [('AB123', '18'), ('CD456', '2')])
T = "declare @x xml='<a><b>1</b><c z=\"2\"/>txt</a>'; select cast(@x.query('%s') as varchar(99))"
for e, r in (('for $n in (/a/node(), /a/c/@z, 5, "s", 1.5) return typeswitch($n) case element(b) return "b" case $e as element() return local-name($e) case text() return "T" case attribute() return "@" case xs:integer return "i" case xs:string return "s" default return "d"', 'b c T @ i s d'),
    ('typeswitch(()) case empty() return "vide" default return "non"', 'vide'), ('typeswitch((1,2)) case xs:integer return "un" case $l as xs:integer+ return count($l) default return 0', '2'), ('typeswitch(/a) case element(z) return 1 default $d return local-name($d[1])', 'a'), ('(5 treat as xs:integer)+1', '6')): egal(k, T % e.replace("'", "''"), [(r,)])
refus(k, T % '("a" treat as xs:integer)', 2389); refus(k, T % 'typeswitch(1) default return 2', 9303)
refus(k, 'drop xml schema collection Cmd', 6328); refus(k, 'create xml schema collection Cmd as N\'<a/>\'', 2714); q(k, "alter xml schema collection Cmd add '<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"libre\" type=\"xs:int\"/></xs:schema>'")
q(k, "insert t(i,x) values(4,'<libre> 12 </libre>')"); egal(k, 'select cast(x as varchar(99)) from t where i=4', [('<libre>12</libre>',)]); refus(k, "begin tran; alter xml schema collection Cmd add '<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"libre2\"/></xs:schema>'; rollback; declare @x xml(Cmd)='<libre2/>'", 6913)
q(k, "create function ff(@v varchar(99)) returns xml(Cmd) as begin return @v end"); egal(k, "select cast(dbo.ff('<libre>1</libre>') as varchar(99))", [('<libre>1</libre>',)]); refus(k, "select dbo.ff('<autre/>')", 6913); q(k, 'create procedure pp @x xml(Cmd) as select 1'); refus(k, "exec pp '<non/>'", 6913); q(k, "exec pp '<libre>4</libre>'"); refus(k, "select cast('<non/>' as xml(Cmd))", 6913); refus(k, 'create table z(x xml(Nulle))', 6314)
for x, n in (('<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="a" type="nul"/></xs:schema>', 2306), ('<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:include schemaLocation="a"/></xs:schema>', 4860), ('<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:include schemaLocation="../d/a"/></xs:schema>', 6967), ('<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:include schemaLocation="http://a/b"/></xs:schema>', 6967), ('<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:redefine schemaLocation="a"/></xs:schema>', 6967), ('<a/>', 2307)): refus(k, 'create xml schema collection M as ' + lit(x), n)
egal(k, "select c.name from sys.xml_schema_collections c join sys.columns k on k.xml_collection_id=c.xml_collection_id where k.object_id=object_id('t')", [('Cmd',), ('Cmd',)])
W[P].send_signal(signal.SIGKILL); W[P].wait(); lance(); k = cx('xs'); refus(k, "insert t(i,x) values(9,'<z/>')", 6913); q(k, "insert t(i,x) values(9,'<libre>3</libre>')")
q(k, "backup database xs to disk='xs'; create xml schema collection Autre as '<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"q\"/></xs:schema>'; restore database xs2 from disk='xs'"); k2 = cx('xs2'); refus(k2, "insert t(i,x) values(10,'<z/>')", 6913); q(k2, "insert t(i,x) values(10,'<libre>3</libre>')"); refus(k2, 'drop xml schema collection Cmd', 6328)
# --- au hasard, contre libxml2
# (le modèle de contenu est jugé par une expression régulière de Python : libxml2 se trompe quand des répétitions facultatives s'imbriquent)
try: from lxml import etree
except ImportError: etree = None; print('  lxml absent : comparaison omise')
if etree:
    R = random.Random(7); NS = 'xmlns:xs="http://www.w3.org/2001/XMLSchema"'
    ST = {'xs:int': ['1', '-5', '2147483648', 'a', ' 7 ', '', '1.0', '+3'], 'xs:decimal': ['1.50', '.5', '5.', '-0', 'x', '1e3', '00012.3400'], 'xs:boolean': ['true', '0', 'TRUE', 'oui'], 'xs:date': ['2026-01-31', '2026-02-29', '2024-02-29', '2026-1-1', '2026-01-31Z', '2026-01-31+02:00', '-0044-03-15'],
        'xs:dateTime': ['2026-01-31T24:00:00', '2026-01-31T10:00:00.123Z', '2026-01-31', '2026-01-31T25:00:00'], 'xs:double': ['1e3', 'INF', '-INF', 'NaN', 'e1', 'inf'], 'xs:NMTOKEN': ['a-b', '1:x', 'a b', ''], 'xs:NCName': ['ab', 'a:b', '1a'], 'xs:unsignedByte': ['255', '256', '-1'], 'xs:hexBinary': ['0fB7', '0', 'xy'], 'xs:base64Binary': ['QUJD', 'QUI=', 'QU', 'A==='],
        'xs:duration': ['P1Y2M', 'PT1.5S', 'P', 'PT', 'P1H', '-P3D'], 'xs:gYearMonth': ['2026-05', '2026'], 'xs:gMonthDay': ['--05-20', '05-20'], 'xs:language': ['fr', 'fr-FR', 'f_r'], 'xs:time': ['10:20:30', '10:20', '24:00:00'],
        'S1': ['abc', 'ab', 'abcdef', 'a c'], 'S2': ['3', '7', '10', '4.5', '6.25', '6.125'], 'S3': ['x', 'y', 'z'], 'S4': ['1 2 3', '1', '', '1 a', '1 2 3 4'], 'S5': ['12', 'x', 'w', '-3'], 'S6': ['A-12', 'B-9', 'A-123', 'xA-12']}
    SX = '''<xs:simpleType name="S1"><xs:restriction base="xs:string"><xs:minLength value="3"/><xs:maxLength value="5"/></xs:restriction></xs:simpleType><xs:simpleType name="S2"><xs:restriction base="xs:decimal"><xs:minExclusive value="3"/><xs:maxInclusive value="10"/><xs:fractionDigits value="2"/></xs:restriction></xs:simpleType>
<xs:simpleType name="S3"><xs:restriction base="xs:token"><xs:enumeration value="x"/><xs:enumeration value="y"/></xs:restriction></xs:simpleType><xs:simpleType name="S4"><xs:restriction><xs:simpleType><xs:list itemType="xs:int"/></xs:simpleType><xs:maxLength value="3"/></xs:restriction></xs:simpleType><xs:simpleType name="S5"><xs:union memberTypes="S3 xs:int"/></xs:simpleType><xs:simpleType name="S6"><xs:restriction base="xs:string"><xs:pattern value="[AB]-\\d{1,2}"/></xs:restriction></xs:simpleType>'''
    def occ(): return R.choice(['', '', ' minOccurs="0"', ' maxOccurs="unbounded"', ' minOccurs="0" maxOccurs="2"', ' minOccurs="2" maxOccurs="3"'])
    def modele(p, noms):
        g = R.choice(['sequence', 'choice', 'sequence']); o = f'<xs:{g}{occ()}>'
        for _ in range(R.randint(1, 3)):
            if p < 2 and R.random() < .3: o += modele(p + 1, noms)
            elif not noms: break
            else:
                n = noms.pop(); T[n] = R.choice(list(ST)) if R.random() < .6 else None
                o += f'<xs:element name="{n}"{occ()}' + (f' type="{T[n]}"/>' if T[n] else ' type="Vide"/>')
        return o + f'</xs:{g}>'
    def exp(x):
        t = etree.QName(x).localname; o = (x.get('minOccurs', '1'), x.get('maxOccurs', '1')); r = '{%s,%s}' % (o[0], '' if o[1] == 'unbounded' else o[1])
        if t == 'element': return x.get('name') + r
        return '(?:' + ('' if t == 'sequence' else '|').join(exp(y) for y in x) + ')' + r
    n = div = refusX = bons = 0; t0 = time.time()
    for essai in range(120):
        T = {}; noms = list('abcdefgh'); m = R.choice(['', ' mixed="true"']) if R.random() < .3 else ''
        if R.random() < .15: M = '<xs:all>' + ''.join(f'<xs:element name="{c}" type="xs:int"{R.choice(["", " minOccurs=" + chr(34) + "0" + chr(34)])}/>' for c in 'abc') + '</xs:all>'; T = dict.fromkeys('abc', 'xs:int')
        else: M = modele(0, noms)
        A = {a: R.choice(list(ST)) for a in ('u', 'v')}
        sx = f'<xs:schema {NS}>{SX}<xs:complexType name="Vide"/><xs:element name="r"><xs:complexType{m}>{M}' + ''.join(f'<xs:attribute name="{a}" type="{t}"{R.choice(["", " use=" + chr(34) + "required" + chr(34)])}/>' for a, t in A.items()) + '</xs:complexType></xs:element></xs:schema>'
        sv = sx.replace(M, '<xs:choice minOccurs="0" maxOccurs="unbounded">' + ''.join(f'<xs:element name="{a}" type="{t or "Vide"}"/>' for a, t in T.items()) + '</xs:choice>'); tous = M.startswith('<xs:all>'); mo = None if tous else re.compile(exp(etree.fromstring(M.replace('<xs:', f'<xs:', 1).replace('>', f' {NS}>', 1))))
        try: V = etree.XMLSchema(etree.fromstring(sx if tous else sv))
        except etree.XMLSchemaParseError: refusX += 1; continue
        c = f'H{essai}'; q(k, f'create xml schema collection {c} as {lit(sx)}'); docs = []
        for _ in range(60):
            ks = [R.choice(list(T) or ['a']) for _ in range(R.randint(0, 5))]
            if R.random() < .6: ks.sort(key=lambda z: M.find(f'name="{z}"'))
            d = '<r' + ''.join(f' {a}="{R.choice(ST[t])}"' for a, t in A.items() if R.random() < .8) + '>' + ''.join(f'<{z}>{R.choice(ST[T[z]]) if T.get(z) else ""}</{z}>' + (' mot ' if m and R.random() < .3 else '') for z in ks) + '</r>'
            docs.append(d)
        lot = ''.join(f'begin try set @x={lit(d)}; insert @r values({i},0) end try begin catch insert @r values({i},error_number()) end catch;' for i, d in enumerate(docs))
        res = dict(q(k, f'set nocount on; declare @r table(i int, e int); declare @x xml({c}); {lot} select i,e from @r'))
        for i, d in enumerate(docs):
            n += 1; xd = etree.fromstring(d); attendu = V.validate(xd) and (tous or mo.fullmatch(''.join(y.tag for y in xd)) is not None)
            bons += attendu
            if attendu != (res[i] == 0): div += 1; (div <= 12) and print('  divergence', res[i], attendu, d, '\n     ', M, A, V.error_log.last_error)
    print(f'  {n} documents comparés à libxml2 ({bons} valides) en {time.time() - t0:.1f} s ({refusX} schémas écartés par lui)'); bien('mêmes verdicts que libxml2', div == 0, div)
# --- include : fichiers du dossier des imports
os.makedirs(D + '/i/commun', exist_ok=True); XH = '<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"'
open(D + '/i/cli.xsd', 'w', encoding='utf-16').write('<?xml version="1.0" encoding="utf-16"?>' + XH + ' targetNamespace="urn:i" xmlns="urn:i"><xs:include schemaLocation="commun/types.xsd"/><xs:element name="client" type="Client"/></xs:schema>')
open(D + '/i/commun/types.xsd', 'w').write(XH + '><xs:include schemaLocation="../cli.xsd"/><xs:include schemaLocation="base.xsd"/><xs:complexType name="Client"><xs:sequence><xs:element name="nom" type="Nom"/></xs:sequence></xs:complexType></xs:schema>')
open(D + '/i/commun/base.xsd', 'w').write(XH + '><xs:simpleType name="Nom"><xs:restriction base="xs:string"><xs:maxLength value="5"/></xs:restriction></xs:simpleType></xs:schema>')
q(k, 'create xml schema collection Inc as ' + lit(XH + ' targetNamespace="urn:i" xmlns="urn:i"><xs:include schemaLocation="cli.xsd"/><xs:element name="autre" type="Nom"/></xs:schema>'))
IC = '<c:client xmlns:c="urn:i"><nom>%s</nom></c:client>'
def trois(): return [verdict(IC % 'Léa', 'Inc'), verdict(IC % 'Léopoldine', 'Inc'), verdict('<autre xmlns="urn:i">ok</autre>', 'Inc')]
bien('include : schéma sans espace, cycle, dossier voisin', trois() == [0, 6926, 0], trois())
q(k, 'create table ti(x xml(Inc)); insert ti values(' + lit(IC % 'Léa') + ')'); os.rename(D + '/i/cli.xsd', D + '/i/parti'); W[P].send_signal(signal.SIGKILL); W[P].wait(); lance(); k = cx('xs')
bien('include : les fichiers ne servent plus après la création', trois() == [0, 6926, 0], trois())
q(k, "create login lx with password='Mot-2-passe', check_policy=off; create user lx; grant create xml schema collection to lx; grant alter on schema::dbo to lx"); kl = pymssql.connect(server='127.0.0.1', port=P, user='lx', password='Mot-2-passe', database='xs', autocommit=True).cursor()
SI = 'create xml schema collection dbo.%s as ' + lit(XH + '>%s<xs:element name="a"/></xs:schema>'); refus(kl, SI % ('I2', '<xs:include schemaLocation="commun/base.xsd"/>'), 4834); q(kl, SI % ('I3', ''))
# --- validate
XV = XH + ' targetNamespace="urn:v" xmlns="urn:v" elementFormDefault="qualified"><xs:complexType name="P"><xs:sequence><xs:element name="q" type="xs:int" default="7"/></xs:sequence></xs:complexType><xs:element name="p" type="P"/><xs:element name="r"><xs:complexType><xs:sequence><xs:any maxOccurs="9" processContents="skip"/></xs:sequence></xs:complexType></xs:element></xs:schema>'
q(k, 'create xml schema collection V as ' + lit(XV)); DV = "declare @x xml(V)=" + lit('<r xmlns="urn:v"><p><q/></p><p><q>x</q></p><z><q>5</q></z></r>') + "; with xmlnamespaces(default 'urn:v') "
for e, a in (('validate {(/r/p)[1]}', '<p xmlns="urn:v"><q>7</q></p>'), ('data((validate strict {(/r/p)[1]})/q) + 1', '8'), ('data((validate {<p><q>{40+1}</q></p>})/q) + 1', '42'), ('validate lax {(/r/z)[1]}', '<z xmlns="urn:v"><q>5</q></z>'),
    ('(validate type P {(/r/z)[1]}) instance of element(z, P)', 'true'), ('(/r/p)[1] instance of element(p, P)', 'false'), ('(validate {(/r/p)[1]}) instance of element(p, P)', 'true'), ('count(/r/validate)', '0')): egal(k, DV + f"select cast(@x.query('{e}') as nvarchar(max))", [(a,)])
for e, n in (('validate {(/r/p)[2]}', 6926), ('validate {(/r/z)[1]}', 6913), ('validate lax {<w><p><q>y</q></p></w>}', 6926), ('validate type Nul {(/r/z)[1]}', 6929), ('validate {/r/p}', 2389), ('validate {1}', 6901)): refus(k, DV + f"select @x.query('{e}')", n)
# --- key, unique, keyref
XC = XH + '''><xs:element name="b"><xs:complexType><xs:choice maxOccurs="unbounded"><xs:element name="art"><xs:complexType><xs:sequence><xs:element name="ean" type="xs:decimal" minOccurs="0" nillable="true"/></xs:sequence><xs:attribute name="id" type="xs:int"/><xs:attribute name="l" type="xs:string"/></xs:complexType></xs:element>
<xs:element name="cde"><xs:complexType><xs:attribute name="a" type="xs:integer"/><xs:attribute name="l" type="xs:string"/></xs:complexType></xs:element></xs:choice></xs:complexType>
<xs:key name="kArt"><xs:selector xpath="art"/><xs:field xpath="@id"/><xs:field xpath="@l"/></xs:key><xs:unique name="uEan"><xs:selector xpath=".//art"/><xs:field xpath="ean"/></xs:unique><xs:keyref name="rArt" refer="kArt"><xs:selector xpath="cde"/><xs:field xpath="@a"/><xs:field xpath="@l"/></xs:keyref></xs:element></xs:schema>'''
q(k, 'create xml schema collection Cles as ' + lit(XC)); a = lambda i, l='x', e='': f'<art id="{i}" l="{l}">{e and "<ean>" + e + "</ean>"}</art>'
for x, n in ((a(1) + a(2), 0), (a(1) + a('+01'), 6970), (a(1) + a(1, 'y'), 0), ('<art l="x"/>', 6971), (a(1, e='1.50') + a(2, e='1.5'), 6970), (a(1, e='1.5') + a(2) + a(3), 0), ('<cde a="01" l="x"/>' + a(1), 0), (a(1) + '<cde a="2" l="x"/>', 6972), (a(1) + '<cde a="2"/>', 0),
    (a(1) + f'<art id="2" l="x"><ean{I} xsi:nil="true"/></art><art id="3" l="x"><ean{I} xsi:nil="true"/></art>', 0)): r = verdict(f'<b>{x}</b>', 'Cles'); bien('clés ' + x[:90], r == n, (r, n))
q(k, f"create table tk(x xml(Cles)); insert tk values({lit('<b>' + a(1) + '</b>')})"); refus(k, """update tk set x.modify('insert <art id="1" l="x"/> into (/b)[1]')""", 6970); q(k, """update tk set x.modify('insert <art id="2" l="x"/> into (/b)[1]')"""); egal(k, "select x.value('count(/b/art)','int') from tk", [(2,)])
for x, n in ((XC.replace('refer="kArt"', 'refer="kNul"'), 2306), (XC.replace('xpath="cde"', 'xpath="/cde"'), 2314), (XC.replace('xpath="cde"', 'xpath="cde[1]"'), 2314), (XC.replace('<xs:field xpath="@a"/>', ''), 2314), (XC.replace('name="uEan"', 'name="kArt"'), 2314)): refus(k, 'create xml schema collection M as ' + lit(x), n)
if etree:
    # au hasard : clés à un ou deux champs, à deux étages, comparées à libxml2
    R = random.Random(8); n = div = bons = lib = 0
    NORME = {'01': '1', '+3': '3', '1.0': '1', '2.50': '2.5', 'true': '1'}
    VAL = {'xs:int': ['1', '01', '2', '3', '+3'], 'xs:string': ['a', 'b', 'c', 'a '], 'xs:decimal': ['1.0', '1', '2.50', '2.5'], 'xs:boolean': ['1', 'true', '0'], 'xs:date': ['2026-01-01', '2026-01-02']}
    for essai in range(60):
        T = [R.choice(list(VAL)) for _ in 'uv']; deux = R.random() < .5; att = ''.join(f'<xs:attribute name="{x}" type="{t}"/>' for x, t in zip('uv', T))
        cl = lambda g, nom, sel, ref='': f'<xs:{g} name="{nom}"{ref}><xs:selector xpath="{sel}"/><xs:field xpath="@u"/>' + ('<xs:field xpath="@v"/>' if deux else '') + f'</xs:{g}>'
        haut = R.random() < .5; k1 = cl(R.choice(['key', 'unique']), 'k', R.choice(['p', './/p', 'p|g/p'] if haut else ['p', '*'])); rf = cl('keyref', 'f', R.choice(['.//c', 'g/c', 'c']), ' refer="k"') if R.random() < .7 else ''
        sx = XH + f'><xs:complexType name="A">{att}</xs:complexType><xs:element name="g"><xs:complexType><xs:choice minOccurs="0" maxOccurs="unbounded"><xs:element name="p" type="A"/><xs:element name="c" type="A"/></xs:choice></xs:complexType>{"" if haut else k1}</xs:element><xs:element name="r"><xs:complexType><xs:choice minOccurs="0" maxOccurs="unbounded"><xs:element name="p" type="A"/><xs:element name="c" type="A"/><xs:element ref="g"/></xs:choice></xs:complexType>{k1 if haut else ""}{rf}</xs:element></xs:schema>'
        V = etree.XMLSchema(etree.fromstring(sx)); c = f'K{essai}'; q(k, f'create xml schema collection {c} as {lit(sx)}')
        def el(t): return f'<{t}' + ''.join(f' {x}="{R.choice(VAL[y])}"' for x, y in zip('uv', T) if R.random() < .93) + '/>'
        def regle(xd):
            def val(x): v = [x.get(f) for f in ('uv' if deux else 'u')]; return tuple(y if t == 'xs:string' else NORME.get(y, y) for y, t in zip(v, T)) if None not in v else None
            def choisir(x, ch): return [y for c in ch.split('|') for y in x.iterfind(c if c.startswith('.') else './' + c)]
            sel = re.search('xpath="(.*?)"', k1)[1]; genre = k1[4:7]; vues = []
            for x in ([xd] if haut else xd.iterfind('g')):
                t = [val(y) for y in dict.fromkeys(choisir(x, sel))]
                if genre == 'key' and None in t or len([y for y in t if y]) != len({y for y in t if y}): return False
                vues += [y for y in t if y]
            return not rf or all(v is None or vues.count(v) == 1 for v in map(val, choisir(xd, re.search('xpath="(.*?)"', rf)[1])))
        docs = ['<r>' + ''.join(el(R.choice('pppc')) if R.random() < .6 else '<g>' + ''.join(el(R.choice('ppc')) for _ in range(R.randint(0, 3))) + '</g>' for _ in range(R.randint(0, 4))) + '</r>' for _ in range(60)]
        lot = ''.join(f'begin try set @x={lit(d)}; insert @r values({i},0) end try begin catch insert @r values({i},error_number()) end catch;' for i, d in enumerate(docs))
        res = dict(q(k, f'set nocount on; declare @r table(i int, e int); declare @x xml({c}); {lot} select i,e from @r'))
        for i, d in enumerate(docs):
            # libxml2 perd parfois une clé présente une seule fois quand une autre se répète d'un étage à l'autre : la règle est donc aussi écrite ici
            n += 1; xd = etree.fromstring(d); at = V.validate(xd); juste = regle(xd); bons += juste; lib += at != juste
            if juste != (res[i] == 0): div += 1; (div <= 8) and print('  divergence', res[i], juste, d, '\n     ', T, k1, rf, haut)
    print(f'  {n} documents à clés comparés à libxml2 ({bons} valides ; {lib} où libxml2 ne suit pas la norme)'); bien('mêmes verdicts sur les clés', lib < 10 and div == 0, (div, lib))
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
