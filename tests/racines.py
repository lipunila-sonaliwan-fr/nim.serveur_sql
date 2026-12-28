# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Recherche par racine : FREETEXT, FORMSOF(INFLECTIONAL), clause LANGUAGE, analyseurs de Lucene ; avec et sans index inversé.
python3 tests/racines.py [bin/serveur]"""
import atexit, subprocess, sys, tempfile, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; P = 14419; w = subprocess.Popen([X, '--dossier=' + tempfile.mkdtemp(), '--mot_de_passe=Test-1234', f'--port={P}'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); atexit.register(w.kill)
for _ in range(200):
    try: c = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True, charset='UTF-8').cursor(); break
    except Exception: time.sleep(.1)
ok = ko = 0
def q(s): c.execute(s); return c.fetchall() if c.description else None
def vu(t, a, b):
    global ok, ko
    if a == b: ok += 1
    else: ko += 1; print('ÉCHEC', t, a, 'attendu', b)
textes = ['Nous chanterons sous la pluie', 'Elle chantait une chanson', 'Les chevaux sont rapides', 'Un cheval rapide', 'the runners were running fast', 'he runs every day', 'Activités nationales', "L'activité nationale", 'Le jardinier a planté des fleurs', 'organization of happy ponies', 'a happy pony', 'Il mange']
q('create table T(id int not null constraint pk_T primary key, f nvarchar(200), e nvarchar(200), n nvarchar(200))')
def ids(cond): return [r[0] for r in q(f'select id from T where {cond} order by id') if r[0] < 100]
for tour, plus in ('sans index', 0), ('avec index', 400):
    q('delete T'); q('insert T values ' + ','.join(f"({i},N'{t}',N'{t}',N'{t}')".replace("L'a", "L''a") for i, t in enumerate(textes)))
    if plus: q('insert T values ' + ','.join(f"({100 + i},N'texte {i}',N'text {i}',N'x{i}')" for i in range(plus)))
    q('create fulltext index on T(f language 1036, e language 1033, n) key index pk_T')
    for cond, att in [("freetext(f,N'chanter')", [0, 1]), ("freetext(f,N'cheval')", [2, 3]), ("freetext(f,N'les activité')", [6, 7]), ("contains(f,N'formsof(inflectional,chanter)')", [0, 1]), ("contains(f,N'chantait')", [1]), ("contains(f,N'formsof(thesaurus,chantait)')", [1]),
                      ("contains(f,N'formsof(inflectional,\"cheval rapide\")')", [3]), ("contains(e,N'formsof(inflectional,run)')", [4, 5]), ("freetext(e,N'the pony')", [9, 10]), ("contains(e,N'formsof(inflectional,chanter)')", []), ("contains(e,N'formsof(inflectional,chanter)',language 1036)", [0, 1]),
                      ("contains(e,N'formsof(inflectional,chanter)',language N'French')", [0, 1]), ("contains(f,N'formsof(inflectional,runs)',language 1033)", [4, 5]), ("contains(f,N'formsof(inflectional,chanterons)',language 0)", [0]), ("freetext(n,N'chanter')", [0, 1]), ("freetext(n,N'pony')", [9, 10]), ("freetext(*,N'fleur')", [8]),
                      ("contains(f,N'formsof(inflectional,cheval) and formsof(inflectional,rapide)')", [2, 3]), ("contains(f,N'near((formsof),5)')", None)]:
        if att is not None: vu(f'{tour} {cond}', ids(cond), att)
    vu(tour + ' freetexttable', sorted(r[0] for r in q("select [key] from freetexttable(T,f,N'chanter')")), [0, 1]); vu(tour + ' containstable', sorted(r[0] for r in q("select [key] from containstable(T,e,N'formsof(inflectional,cheval)',language 1036)")), [2, 3])
for nom, an in ('lf', "with (analyseur = 'francais')"), ('le', "with (analyseur = 'anglais')"), ('ls', ''): q(f'create lucene index {nom} on T(id, {"n" if nom == "ls" else nom[1]}) {an}')
def luc(nom, r): return sorted(x[0] for x in q(f"select id from lucene({nom}, N'{r}')") if x[0] < 100)
for a, b, att in [('lf', 'chanter', [0, 1]), ('lf', '"cheval rapide"', [2, 3] if False else [3]), ('lf', '"chevaux rapide"~2', [2, 3]), ('lf', 'chanter -pluie', [1]), ('le', 'pony', [9, 10]), ('le', 'chanter', []), ('ls', 'chanter', []), ('ls', 'chantait', [1]), ('lf', 'chant*', [0, 1])]: vu(f'lucene {a} {b}', luc(a, b), att)
q("insert T(id,f,e,n) values(50,N'Je chanterai demain',N'',N'')"); vu('ligne ajoutée', luc('lf', 'chanter'), [0, 1, 50]); vu('ligne ajoutée, freetext', ids("freetext(f,N'chanter')"), [0, 1, 50])
vu('sys.lucene_indexes', sorted(q('select name,analyzer from sys.lucene_indexes')), [('le', 'anglais'), ('lf', 'français'), ('ls', 'standard')])
for s, n in ("select 1 from T where contains(f,N'x',language 99999)", 7696), ("create lucene index lz on T(id,f) with (analyseur='klingon')", 50000):
    try: q(s); vu(s, None, n)
    except pymssql.Error as e: vu(s, e.args[0], n)
w.kill(); print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
