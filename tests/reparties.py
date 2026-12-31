# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Transactions réparties : un coordinateur, deux engagés, et un relais qui coupe la liaison au moment choisi. Toutes les pannes doivent finir
par la même issue des deux côtés : tout, ou rien."""
import atexit, os, random, signal, socket, subprocess, sys, tempfile, threading, time, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); A, B, C, RB, RC = 14402, 14403, 14404, 14405, 14406; D = tempfile.mkdtemp(prefix='rep'); W = {}
atexit.register(lambda: [w.kill() for w in W.values()])
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
def lance(p, *o): W[p] = subprocess.Popen([X, f'--dossier={D}/{p}', '--mot_de_passe=Test-1234', f'--port={p}', '--chiffrement=non', *o], stdout=open(f'{D}/log{p}', 'a'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def tue(p): W[p].send_signal(signal.SIGKILL); W[p].wait()
def cx(p, b='master'): return pymssql.connect(server='127.0.0.1', port=p, user='sa', password='Test-1234', database=b, autocommit=True, charset='UTF-8').cursor()
def tous(k, s):
    k.execute(s); r = []
    while True:
        if k.description: r.append(k.fetchall())
        if not k.nextset(): return r
def q(k, s): r = tous(k, s); return r[-1] if r else []
def err(k, s):
    try: tous(k, s); return 0
    except pymssql.Error as e: return e.args[0]
def egal(k, s, x, n=''): r = q(k, s); bien(n or s[:140], r == x, (r, x))
def refus(k, s, n): r = err(k, s); bien('refus ' + s[-140:], r == n, (r, n))
# relais : quand un message du coordinateur contient le mot choisi, il n'est pas transmis ; avis levé
class Relais:
    def __init__(s, port, vers): s.vers = vers; s.mot = None; s.avis = threading.Event(); s.l = socket.socket(); s.l.setsockopt(1, 2, 1); s.l.bind(('127.0.0.1', port)); s.l.listen(9); s.c = []; threading.Thread(target=s.go, daemon=True).start()
    def go(s):
        while True:
            c, _ = s.l.accept()
            try: o = socket.create_connection(('127.0.0.1', s.vers))
            except OSError: c.close(); continue
            s.c += [c, o]; threading.Thread(target=s.t, args=(c, o, True), daemon=True).start(); threading.Thread(target=s.t, args=(o, c, False), daemon=True).start()
    def t(s, a, b, monte):
        while True:
            try: d = a.recv(65536)
            except OSError: break
            if not d: break
            if monte and s.mot and s.mot.encode('utf-16le') in d: s.avis.set(); continue      # avalé : la liaison paraît lente
            try: b.sendall(d)
            except OSError: break
        for x in (a, b):
            try: x.shutdown(2)
            except OSError: pass
            x.close()
    def bloque(s, mot): s.avis.clear(); s.mot = mot
    def libre(s): s.mot = None
    def coupe(s):
        for x in s.c:
            try: x.shutdown(2)          # close seul n'avertit pas l'autre bout tant qu'un fil lit encore
            except OSError: pass
            x.close()
        s.c = []
for p in (A, B, C): lance(p)
rb, rc = Relais(RB, B), Relais(RC, C); k, b, c = cx(A), cx(B), cx(C)
for z in (b, c): q(z, 'create database d'); q(cx(B if z is b else C, 'd'), "create table t(i int primary key, v int); insert t select value,0 from generate_series(1,100); create table j(i int identity, s varchar(20))")
q(k, 'create database d'); k = cx(A, 'd'); q(k, 'create table t(i int primary key, v int); insert t select value,0 from generate_series(1,100)')
for n, p in (('b', RB), ('c', RC)): q(k, f"exec sp_addlinkedserver '{n}','','SQLNCLI','127.0.0.1,{p}'; exec sp_addlinkedsrvlogin '{n}','false',null,'sa','Test-1234'; exec sp_serveroption '{n}','rpc out','true'; exec sp_serveroption '{n}','query timeout','4'")
def etat(): return tuple(q(z, 'select sum(v) from d.dbo.t')[0][0] for z in (cx(A), cx(B), cx(C)))
def stable(att, n):
    f = time.time() + 15; r = None
    while time.time() < f:
        try:
            z = cx(A); r = tuple(q(x, "set lock_timeout 200; select sum(v) from d.dbo.t")[0][0] for x in (z, cx(B), cx(C)))
            if r == att and not q(z, 'exec sp_atlas_reparties') and not q(cx(B), 'exec sp_atlas_reparties') and not q(cx(C), 'exec sp_atlas_reparties'): break
        except pymssql.Error as e: r = e.args
        time.sleep(.2)
    bien(n, r == att, (r, att))
M = "begin tran; update t set v=v+1 where i=1; update b.d.dbo.t set v=v+1 where i=1; update c.d.dbo.t set v=v+1 where i=1; "
# --- cas ordinaires
q(k, M + 'commit'); bien('validation des trois', etat() == (1, 1, 1), etat()); q(k, M + 'rollback'); time.sleep(.2); bien('annulation des trois', etat() == (1, 1, 1), etat())
q(k, 'begin tran; update b.d.dbo.t set v=v+1 where i=2; commit'); bien('un seul engagé, rien ici', etat() == (1, 2, 1)); q(k, "begin tran; insert b.d.dbo.j(s) select concat('l',value) from generate_series(1,2500); update t set v=v+1 where i=2; commit"); egal(b, 'select count(*) from d.dbo.j', [(2500,)]); bien('insertion par paquets', etat() == (2, 2, 1))
r = q(k, "begin tran; update b.d.dbo.t set v=50 where i=3; select v from b.d.dbo.t where i=3; rollback"); bien('ses propres écritures sont lues', r == [(50,)], r)
r = err(k, "begin tran; insert b.d.dbo.t values(1000,5),(1,5); commit"); q(k, 'if @@trancount>0 rollback'); bien('erreur distante, transaction encore valable', r == 2627); egal(k, "begin tran; begin try insert b.d.dbo.t values(1000,5),(1,5) end try begin catch print 'x' end catch; insert b.d.dbo.t values(1001,0); update t set v=v where i=1; commit; select count(*) from b.d.dbo.t where i>=1000", [(1,)])
q(b, "use d; exec('create procedure p @i int as update t set v=v+1 where i=@i')"); q(b, 'use master'); q(k, "begin tran; exec b.d.dbo.p 4; exec('update d.dbo.t set v=v+1 where i=?',5) at c; update t set v=v+1 where i=4; commit"); bien('procédure et EXEC AT engagés', etat() == (3, 3, 2), etat()); q(k, "begin tran; exec b.d.dbo.p 4; rollback"); time.sleep(.2); bien('procédure annulée', etat() == (3, 3, 2), etat())
q(k, "begin distributed transaction; select count(*) from b.d.dbo.t; update t set v=v+1 where i=6; commit transaction"); bien('BEGIN DISTRIBUTED TRANSACTION', etat() == (4, 3, 2))
refus(k, 'begin tran; update b.d.dbo.t set v=1 where i=1; save tran s', 627); q(k, 'if @@trancount>0 rollback'); q(k, f"exec sp_addlinkedserver 'moi','','SQLNCLI','127.0.0.1,{A}'; exec sp_addlinkedsrvlogin 'moi','false',null,'sa','Test-1234'"); refus(k, 'begin tran; update moi.d.dbo.t set v=1 where i=1', 3910); q(k, 'if @@trancount>0 rollback')
r = err(k, "begin tran; exec('create table z(i int); insert z values(1)') at b; update t set v=v+1 where i=1; commit"); bien('objets créés là-bas : refusé, rien ne reste', r == 8522 and etat() == (4, 3, 2) and q(b, "select object_id('master.dbo.z')") == [(None,)], (r, etat()))
q(k, 'set xact_abort on; ' + M + 'commit; set xact_abort off'); bien('avec XACT_ABORT', etat() == (5, 4, 3)); time.sleep(.3)
E0 = etat()
# --- la promesse, directement : elle survit à la connexion, puis au redémarrage
G = 'AB' * 16; z = cx(B, 'd'); q(z, f"begin tran; update t set v=v+100 where i=7; delete t where i=8; insert t values(500,1); exec sp_atlas_preparer '{G}'"); refus(z, 'select 1', 3930); z.connection.close(); time.sleep(.3)
r = q(b, 'exec sp_atlas_reparties'); bien('promesse suspendue', [x[1:3] for x in r] == [(G, 'en suspens')], r); b2 = cx(B, 'd'); refus(b2, 'set lock_timeout 200; select v from t where i=7', 1222); q(b2, 'update t set v=v where i=9')
tue(B); lance(B); b2 = cx(B, 'd'); b = cx(B); refus(b2, 'set lock_timeout 200; select v from t where i=7', 1222); bien('promesse retrouvée au redémarrage', len(q(b, 'exec sp_atlas_reparties')) == 1); tue(B); lance(B); b2 = cx(B, 'd'); b = cx(B)
q(b, f"exec sp_atlas_terminer '{G}', 1"); egal(b2, 'select v from t where i in (7,8,500) order by i', [(100,), (1,)], 'validée après deux redémarrages'); q(b, f"exec sp_atlas_terminer '{G}', 1"); tue(B); lance(B); b2 = cx(B, 'd'); b = cx(B); egal(b2, 'select v from t where i in (7,8,500) order by i', [(100,), (1,)], 'et elle dure'); q(b2, 'update t set v=0 where i=7; delete t where i=500; insert t values(8,0)')
z = cx(B, 'd'); q(z, f"begin tran; update t set v=v+100 where i=7; exec sp_atlas_preparer '{G}'"); tue(B); lance(B); b2 = cx(B, 'd'); b = cx(B); q(b, f"exec sp_atlas_terminer '{G}', 0"); egal(b2, 'select v from t where i=7', [(0,)], 'annulée après un redémarrage')
z = cx(B, 'd'); q(z, f"begin tran; update t set v=v+100 where i=7; exec sp_atlas_preparer '{G}'"); q(b, f"exec sp_atlas_terminer '{G}', 0"); egal(z, 'select @@trancount, v from t where i=7', [(0, 0)], 'terminée depuis une autre connexion')
# --- pannes au milieu de la validation
def lent(s):
    t = threading.Thread(target=lambda: R.append(err(cx(A, 'd'), s)), daemon=True); t.start(); return t
s0 = etat(); R = []; rc.bloque('sp_atlas_preparer'); t = lent(M + 'commit'); bien('avis', rc.avis.wait(8)); tue(A); rc.libre(); rc.coupe(); t.join(9); lance(A); stable(s0, 'coordinateur arrêté avant la décision : annulée partout')
R = []; rb.bloque('sp_atlas_terminer'); t = lent(M + 'commit'); bien('avis', rb.avis.wait(8)); tue(A); rb.libre(); rb.coupe(); t.join(9); lance(A); s0 = tuple(x + 1 for x in s0); stable(s0, 'coordinateur arrêté après la décision : validée partout')
R = []; rc.bloque('sp_atlas_preparer'); t = lent(M + 'commit'); rc.avis.wait(8); tue(C); rc.libre(); rc.coupe(); t.join(9); lance(C); bien('engagé arrêté avant sa promesse', R == [8522], R); stable(s0, '... : annulée partout')
R = []; rb.bloque('sp_atlas_terminer'); t = lent(M + 'commit'); rb.avis.wait(8); tue(B); rb.libre(); rb.coupe(); t.join(9); bien('engagé arrêté après la décision : le COMMIT réussit', R == [0], R); lance(B); s0 = tuple(x + 1 for x in s0); stable(s0, '... : validée partout')
R = []; rb.bloque('sp_atlas_terminer'); t = lent(M + 'commit'); rb.avis.wait(8); tue(A); tue(B); rb.libre(); rb.coupe(); t.join(9); lance(B); lance(A); s0 = tuple(x + 1 for x in s0); stable(s0, 'les deux arrêtés après la décision')
k = cx(A, 'd'); q(k, 'begin tran; update b.d.dbo.t set v=v+1 where i=1; update t set v=v+1 where i=1'); tue(B); lance(B); r = err(k, 'update b.d.dbo.t set v=v+1 where i=1'); r2 = err(k, 'commit'); q(k, 'if @@trancount>0 rollback'); bien('liaison perdue en cours de transaction', r in (7390, 7303) and r2 != 0, (r, r2)); stable(s0, '... : rien n’est validé')
# --- au hasard : arrêts brutaux pendant un flot de virements entre les trois serveurs ; la somme ne change pas
for p, z in ((A, 'd'), (B, 'd'), (C, 'd')): q(cx(p, z), 'update t set v=100')
fin = time.time() + 16; stop = False; faits = [0, 0]
def flot(g):
    R = random.Random(g)
    while not stop:
        try:
            z = cx(A, 'd'); q(z, 'set lock_timeout 1000')
            while not stop:
                x, y = R.sample(['t', 'b.d.dbo.t', 'c.d.dbo.t'], 2); i = R.randint(1, 100); m = R.randint(1, 9)
                try: q(z, f'set xact_abort on; begin tran; update {x} set v=v-{m} where i={i}; update {y} set v=v+{m} where i={i}; commit'); faits[0] += 1
                except pymssql.OperationalError as e:
                    faits[1] += 1
                    if e.args[0] in (20003, 20004, 20006, 20047, 20017): raise
                    q(z, 'if @@trancount>0 rollback')
        except pymssql.Error: time.sleep(.1)
F = [threading.Thread(target=flot, args=(g,), daemon=True) for g in range(4)]; [f.start() for f in F]; R = random.Random(3); n = 0
while time.time() < fin: time.sleep(R.uniform(.3, 1)); p = R.choice([A, B, C]); tue(p); [r.coupe() for r in (rb, rc)] if p == A else None; time.sleep(R.uniform(0, .4)); lance(p); n += 1
stop = True; [f.join(12) for f in F]; f = time.time() + 25
while time.time() < f:
    try:
        r = [q(cx(p), 'exec sp_atlas_reparties') for p in (A, B, C)]
        if not any(r): break
    except pymssql.Error: pass
    time.sleep(.3)
s = etat(); print(f'  {n} arrêts brutaux, {faits[0]} virements validés, {faits[1]} échoués ; sommes {s}'); bien('aucun virement à moitié', sum(s) == 100 * sum(q(cx(p, 'd'), 'select count(*) from t')[0][0] for p in (A, B, C)) and not any(r) and faits[0] > 50, (s, r))
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
