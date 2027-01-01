# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Curseurs de l'API : sp_cursoropen et ses voisines appelées par leur nom, puis par le pilote ODBC de Microsoft s'il est installé
(module mssql-python) : défilement, lignes supprimées et modifiées par d'autres, écritures positionnées, contrôle optimiste, verrous."""
import atexit, glob, os, subprocess, sys, tempfile, time, pymssql, ctypes as C
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14399; PORT = P; D = tempfile.mkdtemp(prefix='curs'); W = {}
atexit.register(lambda: [w.kill() for w in W.values()])
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:700])
def lance(): W[P] = subprocess.Popen([X, f'--dossier={D}/d', '--mot_de_passe=Test-1234', f'--port={P}'], stdout=open(f'{D}/log', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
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
lance(); k = cx(); q(k, "create table t(i int primary key, n varchar(20), k int); insert t select value, concat('n',value), value*2 from generate_series(1,10); create table l(i int references t, z int)"); k2 = cx()
def tous(k, s):
    k.execute(s); r = []
    while True:
        if k.description: r.append(k.fetchall())
        if not k.nextset(): return r
# --- par leur nom
O = "declare @c int, @s int=%d, @m int=%d, @r int; exec sp_cursoropen @c output, N'select i,n from t where i<@x', @s output, @m output, @r output, N'@x int', 8; "
r = tous(k, O % (1, 4) + "exec sp_cursorfetch @c, 2, 0, 3; exec sp_cursorfetch @c, 2, 0, 3; exec sp_cursorfetch @c, 8, 0, 2; exec sp_cursorfetch @c, 16, 5, 2; exec sp_cursorfetch @c, 32, -2, 1; declare @p int=0,@n int=0; exec sp_cursorfetch @c, 256, @p output, @n output; select @s,@m,@r,@p,@n; exec sp_cursorclose @c")
bien('ouverture et lectures', [[x[0] for x in y] for y in r[1:6]] == [[1, 2, 3], [4, 5, 6], [6, 7], [5, 6], [3]] and r[6] == [(1, 4, 7, 3, 7)] and r[0] == [] and r[1][0] == (1, 'n1', 1), r)
r = tous(k, O % (1, 4) + "exec sp_cursorfetch @c, 1, 0, 3; exec sp_cursor @c, 33, 2, N'', @n='maj'; exec sp_cursor @c, 34, 3, N''; exec sp_cursor @c, 4, 0, N'', @i=77, @n='neuf'; exec sp_cursorfetch @c, 128, 0, 0; exec sp_cursorclose @c; select i,n from t where i<4 or i>10")
bien('sp_cursor : UPDATE, DELETE, INSERT', r[2] == [(1, 'n1', 1), (2, 'maj', 1), (None, None, 2)] and r[3] == [(1, 'n1'), (2, 'maj'), (77, 'neuf')], r)
r = tous(k, O % (1, 4) + "exec sp_cursorfetch @c, 1, 0, 2; exec sp_cursor @c, 33, 0, N't', N'set n=concat(n,char(33))'; exec sp_cursoroption @c, 2, N'monc'; exec sp_cursorfetch @c, 2, 0, 1; update t set k=0 where current of monc; exec sp_cursorclose @c; select i,n,k from t where i<5")
bien('sur tout le tampon, puis par son nom', r[-1] == [(1, 'n1!', 2), (2, 'maj!', 4), (4, 'n4', 0)], r)
r = tous(k, "declare @h int,@c int,@r int; exec sp_cursorprepare @h output, N'@a int', N'select i from t where i>@a order by i', 1, 8, 1; exec sp_cursorexecute @h, @c output, 8, 1, @r output, 8; exec sp_cursorfetch @c,2,0,9; exec sp_cursorclose @c; exec sp_cursorexecute @h, @c output, 8, 1, @r output, 9; select @r; exec sp_cursorclose -1; exec sp_cursorunprepare @h"); bien('préparé', r[1] == [(9, 1), (10, 1), (77, 1)] and r[3] == [(2,)], r)
r = tous(k, "declare @c int,@s int=0x6010,@m int=1,@r int=50; exec sp_cursoropen @c output, N'select i from t where i<3', @s output, @m output, @r output; select @c, @r"); bien('AUTO_FETCH et AUTO_CLOSE', r == [[(1, 1), (2, 1)], [(0, -1)]], r)
for s, n in (('exec sp_cursorfetch 5, 2, 0, 1', 16909), (O % (8, 1) + "exec sp_cursorfetch @c,2,0,1; exec sp_cursor @c,33,1,N'',@n='x'", 16929), (O % (1, 4) + "exec sp_cursor @c,34,1,N''", 16930), (O % (4, 4) + 'exec sp_cursorfetch @c,8,0,1', 16911), ("declare @c int; exec sp_cursoropen @c output, N'update t set k=k'", 16937), ("declare @c int; exec sp_cursoropen @c output, N'select * from nulle'", 208)): r = err(k, s); bien(s[-90:], r == n, (r, n))
q(k, "exec sp_cursorclose -1"); q(k, "delete l; delete t; insert t select value, concat('n',value), value*2 from generate_series(1,10)")
# --- par le pilote de Microsoft
try: import mssql_python_odbc
except ImportError: mssql_python_odbc = None; print('  pilote ODBC de Microsoft absent : seconde partie omise')
if mssql_python_odbc:
    base=os.path.dirname(mssql_python_odbc.__file__)+'/libs/linux/debian_ubuntu/x86_64/lib/'
    C.CDLL(base+'libodbcinst.so.2',mode=C.RTLD_GLOBAL)
    L=C.CDLL(glob.glob(base+'libmsodbcsql*')[0])
    P=C.c_void_p
    def w(s): return C.create_string_buffer(s.encode('utf-16le')+b'\0\0')
    class Err(Exception): pass
    def diag(t,h):
        st=C.create_string_buffer(12);n=C.c_int();m=C.create_string_buffer(2000);l=C.c_short();r=[]
        for i in range(1,5):
            if L.SQLGetDiagRecW(C.c_short(t),h,C.c_short(i),st,C.byref(n),m,C.c_short(900),C.byref(l)) not in (0,1):break
            r.append((st.raw[:10].decode('utf-16le'),n.value,m.raw[:l.value*2].decode('utf-16le')))
        return r
    class Cx:
        def __init__(s,port=14330,pw='Test-1234',db='master',extra=''):
            s.e=P();L.SQLAllocHandle(C.c_short(1),None,C.byref(s.e));L.SQLSetEnvAttr(s.e,200,P(3),0)
            s.d=P();L.SQLAllocHandle(C.c_short(2),s.e,C.byref(s.d))
            r=L.SQLDriverConnectW(s.d,None,w(f'Driver=x;Server=127.0.0.1,{port};UID=sa;PWD={pw};Database={db};Encrypt=no;{extra}'),C.c_short(-3),None,C.c_short(0),None,C.c_ushort(0))
            if r not in (0,1):raise Err(diag(2,s.d))
        def auto(s,oui): L.SQLSetConnectAttrW(s.d,102,P(1 if oui else 0),0)
        def fin(s,c): return L.SQLEndTran(C.c_short(2),s.d,C.c_short(0 if c else 1))
        def st(s,typ=None,conc=None,n=1,nom=None): return St(s,typ,conc,n,nom)
        def close(s):L.SQLDisconnect(s.d);L.SQLFreeHandle(C.c_short(2),s.d)
    class St:
        def __init__(s,c,typ,conc,n,nom):
            s.h=P();L.SQLAllocHandle(C.c_short(3),c.d,C.byref(s.h));s.n=n
            if typ is not None:s.ck(L.SQLSetStmtAttrW(s.h,6,P(typ),0))      # 0 avant, 1 keyset, 2 dynamic, 3 static
            if conc is not None:s.ck(L.SQLSetStmtAttrW(s.h,7,P(conc),0))    # 1 lecture, 2 verrous, 3 rowver, 4 valeurs
            s.etat=(C.c_ushort*n)();s.lus=C.c_size_t()
            L.SQLSetStmtAttrW(s.h,27,P(n),0);L.SQLSetStmtAttrW(s.h,25,s.etat,0);L.SQLSetStmtAttrW(s.h,26,C.byref(s.lus),0)
            if nom:s.ck(L.SQLSetCursorNameW(s.h,w(nom),C.c_short(-3)))
            s.av=[]
        def ck(s,r):
            if r==1:s.av=diag(3,s.h)
            if r not in (0,1,100):raise Err(diag(3,s.h))
            return r
        def ex(s,q,*a):
            s.p=[]
            for i,x in enumerate(a):
                b=C.create_string_buffer(x.encode('utf-16le')) if isinstance(x,str) else C.c_int(x);l=C.c_ssize_t(len(x)*2 if isinstance(x,str) else 4);s.p.append((b,l))
                s.ck(L.SQLBindParameter(s.h,C.c_ushort(i+1),C.c_short(1),C.c_short(-8 if isinstance(x,str) else 4),C.c_short(-9 if isinstance(x,str) else 4),C.c_size_t(50),C.c_short(0),C.byref(b),C.c_ssize_t(100),C.byref(l)))
            s.ck(L.SQLExecDirectW(s.h,w(q),-3));return s
        def bind(s,*t):
            s.b=[]
            for i,x in enumerate(t):
                b=(C.c_int*s.n)() if x is int else C.create_string_buffer(100*s.n);l=(C.c_ssize_t*s.n)();s.b.append((x,b,l))
                s.ck(L.SQLBindCol(s.h,C.c_ushort(i+1),C.c_short(4 if x is int else 1),b,C.c_ssize_t(4 if x is int else 100),l))
            return s
        def val(s,r,c):
            x,b,l=s.b[c];return None if l[r]==-1 else b[r] if x is int else b.raw[r*100:r*100+l[r]].decode('latin1')
        def met(s,r,c,v):
            x,b,l=s.b[c]
            if x is int:b[r]=v;l[r]=4
            else:C.memmove(C.addressof(b)+r*100,v.encode()+b'\0',len(v)+1);l[r]=len(v)
        def f(s,o=1,k=0):   # 1 next 2 first 3 last 4 prior 5 absolute 6 relative
            r=s.ck(L.SQLFetchScroll(s.h,C.c_short(o),C.c_ssize_t(k)))
            if r==100:return None
            return [tuple(s.val(i,c) for c in range(len(s.b)))+((s.etat[i],) if s.etat[i] else ()) for i in range(s.n) if s.etat[i]!=3]
        def pos(s,r,op,ver=0):return s.ck(L.SQLSetPos(s.h,C.c_ulonglong(r),C.c_ushort(op),C.c_ushort(ver)))      # 0 position 1 refresh 2 update 3 delete 4 add
        def attr(s,a):v=C.c_size_t();L.SQLGetStmtAttrW(s.h,a,C.byref(v),0,None);return v.value
        def nb(s):v=C.c_ssize_t();L.SQLRowCount(s.h,C.byref(v));return v.value
        def close(s):L.SQLFreeHandle(C.c_short(3),s.h)
    c = Cx(PORT); d = Cx(PORT)
    def dq(cx, sql, *t):
        s = cx.st(); s.ex(sql); r = []
        if t:
            s.bind(*t)
            while (l := s.f()): r += l
        s.close(); return r
    def erreur(f):
        try: f(); return 0
        except Err as e: return e.args[0][0][1] or e.args[0][0][0]
    for typ, conc, rt, rc in ((3, 1, 3, 1), (1, 1, 1, 1), (1, 2, 1, 2), (1, 3, 1, 3), (1, 4, 1, 4), (2, 4, 2, 4), (0, 1, 0, 1), (0, 2, 0, 2)):
        s = c.st(typ, conc, 3); s.ex('select i,n from t order by i').bind(int, str); bien(f'type et concurrence obtenus {typ}/{conc}', (s.attr(6), s.attr(7)) == (rt, rc), (s.attr(6), s.attr(7), s.nb()))
        r = [[x[0] for x in s.f() or []]]
        if typ: r += [[x[0] for x in s.f(o, n) or []] for o, n in ((3, 0), (4, 0), (5, 5), (6, -1), (2, 0), (4, 0), (1, 0), (5, -2), (5, 99), (4, 0), (6, -50))]
        bien(f'défilement {typ}/{conc}', r == ([[1, 2, 3], [8, 9, 10], [5, 6, 7], [5, 6, 7], [4, 5, 6], [1, 2, 3], [], [1, 2, 3], [9, 10], [], [8, 9, 10], []] if typ else [[1, 2, 3]]), r); s.close()
    s = c.st(1, 4, 3); s.ex('select i,n,k+1 e from t order by i').bind(int, str); s.f(); dq(d, "update t set n='autre' where i=2; delete t where i=3"); s.pos(0, 1)
    bien('modifications des autres vues, ligne supprimée signalée', [(s.val(i, 0), s.val(i, 1), s.etat[i]) for i in range(2)] == [(1, 'n1', 0), (2, 'autre', 0)] and s.etat[2] == 1, [(s.val(i, 0), s.val(i, 1), s.etat[i]) for i in range(3)])
    s.met(0, 1, 'maj'); s.pos(1, 2); egal(k, 'select n from t where i=1', [('maj',)]); dq(d, "update t set n='concurrent' where i=2"); s.met(1, 1, 'zz'); bien('contrôle optimiste', erreur(lambda: s.pos(2, 2)) == 16934)
    s.pos(1, 3); s.met(0, 0, 50); s.met(0, 1, 'neuf'); s.pos(1, 4); egal(k, 'select i,n from t where i<4 or i>=50', [(2, 'concurrent'), (50, 'neuf')]); s.close()
    s = c.st(1, 2, 1, 'moncurs'); s.ex('select i,n from t where i>? and n like ?', 4, 'n%').bind(int, str); s.f(); s.f(); dq(c, "update t set n='courant' where current of moncurs"); egal(k, 'select n from t where i in (5,6)', [('n5',), ('courant',)]); s.close()
    s = c.st(1, 1, 2); s.ex('select k%2,count(*) from t group by k%2').bind(int, int); bien('GROUP BY : rendu en STATIC', s.attr(6) == 3 and len(s.f()) >= 1); s.close()
    s = c.st(1, 2, 2); s.ex("exec sp_executesql N'select 1 a, 2 b union all select 3,4'").bind(int, int); bien('procédure', s.f() == [(1, 2), (3, 4)] and s.attr(6) == 3); s.close()
    s = c.st(1, 2, 2); s.ex('update t set k=k where i<6'); bien('instruction sans résultat', s.nb() == 3, s.nb()); s.close(); s = c.st(1, 2, 2); bien('erreur transmise', erreur(lambda: s.ex('select * from nulle')) == 208); s.close()
    s = c.st(1, 4, 2); s.ex('select a.i,b.n from t a join t b on a.i=b.i where a.i in (2,4,5)').bind(int, str); bien('jointure', s.f() == [(2, 'concurrent'), (4, 'n4')] and s.f() == [(5, 'n5')] and s.f() is None); s.close()
    # SCROLL_LOCKS dans une transaction retient les lignes lues
    c.auto(False); s = c.st(1, 2, 2); s.ex('select i,n from t order by i').bind(int, str); s.f(); k2.execute('set lock_timeout 200'); bien('ligne lue retenue', err(k2, "update t set n='x' where i=2") == 1222); q(k2, "update t set n='x' where i=9"); s.close(); c.fin(True); c.auto(True); q(k2, "update t set n='x' where i=2")
    # un point de contrôle ne renumérote pas la table sous un curseur ouvert
    q(k, "create table g(i int primary key, s varchar(9)); insert g select value,'a' from generate_series(1,60000)"); s = c.st(1, 4, 1); s.ex('select i,s from g where i>59990 order by i').bind(int, str); s.f(); q(k, 'delete g where i<59000; checkpoint'); s.f(); s.met(0, 1, 'fin'); s.pos(1, 2); egal(k, "select i from g where s='fin'", [(59992,)]); s.close(); q(k, 'checkpoint'); egal(k, 'select count(*) from g', [(1001,)])
    # requête préparée, exécutée deux fois
    s = c.st(3, 1, 9); s.ck(L.SQLPrepareW(s.h, w('select i,n from t where i>?'), -3)); v = C.c_int(8); n = C.c_ssize_t(4); s.ck(L.SQLBindParameter(s.h, C.c_ushort(1), C.c_short(1), C.c_short(4), C.c_short(4), C.c_size_t(0), C.c_short(0), C.byref(v), C.c_ssize_t(4), C.byref(n))); s.bind(int, str); R = []
    for x in (8, 9): v.value = x; s.ck(L.SQLExecute(s.h)); R.append([y[0] for y in s.f()]); L.SQLFreeStmt(s.h, C.c_ushort(0))
    bien('préparée', R == [[9, 10, 50], [10, 50]], R); s.close()
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
