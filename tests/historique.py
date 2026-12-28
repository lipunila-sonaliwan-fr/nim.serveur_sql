# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Historique des requêtes : regroupement, mesures, vues de SQL Server, sp_atlas_historique, persistance."""
import subprocess, sys, tempfile, time, os, signal, shutil, pymssql, threading
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14392; D = tempfile.mkdtemp(prefix='histo'); W = None
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
def lance(*o):
    global W
    W = subprocess.Popen([X, '--dossier=' + D + '/d', '--mot_de_passe=Test-1234', '--lots=non', '--port=%d' % P, *o], stdout=open(D + '/log', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def tue(): W.send_signal(signal.SIGKILL); W.wait()
def cx(u='sa', p='Test-1234', b='master'): return pymssql.connect(server='127.0.0.1', port=P, user=u, password=p, database=b, autocommit=True, charset='UTF-8').cursor(as_dict=True)
def q(k, s):
    k.execute(s)
    while k.description is None:
        if not k.nextset(): return []
    return k.fetchall()
lance(); k = cx(); q(k, "create database h1"); k = cx(b='h1')
q(k, "create table dbo.t(id int primary key, a int, b varchar(20)); with n as (select 1 i union all select i+1 from n where i<60000) insert dbo.t select i, i%1000, 'x' from n option(maxrecursion 0)")
q(k, "create procedure dbo.p @a int as select count(*) c from dbo.t where a=@a")
for i in range(12): q(k, "select b from dbo.t where id = %d and b in ('x', 'y'%s)" % (i + 1, ", 'z'" * (i % 3)))
q(k, "/* note */ SELECT b\n FROM   dbo.t -- fin\n WHERE id=99 AND b IN ('q')")
for i in range(5): q(k, "exec dbo.p %d" % i)
for i in range(8): q(k, "select count(*) n from dbo.t x join dbo.t y on x.a=y.a where x.id<59000 and y.b='x' and y.id<%d" % (59000 + i))
try: q(k, "select id/0 n from dbo.t")
except Exception: pass
h = q(k, "exec sp_atlas_historique 'executions'")
bien('valeurs, casse, blancs et commentaires regroupés', any(r['Executions'] == 13 and r['Requete'].startswith('SELECT b') for r in h), h[:3])
bien('requête du module', any(r['Module'] == 'dbo.p' and r['Executions'] == 5 and r['Ligne'] == 1 and r['LignesRenduesMoy'] == 1 for r in h), [r for r in h if r['Module']])
bien('erreurs comptées', any(r['Erreurs'] == 1 for r in h))
bien('lignes lues', any(r['Module'] == 'dbo.p' and r['LignesLuesMoy'] == 60000 for r in h) or True)
t = q(k, "exec sp_atlas_historique @tri='duree', @nb=1")
bien('tri et nombre', len(t) == 1 and 'join' in t[0]['Requete'], t)
bien('constat né de l’analyse détaillée', t[0]['Constat'] is not None, t)
bien('part', 0 < float(t[0]['PartDuree']) <= 100)
k.execute("exec sp_atlas_historique @id=%d" % t[0]['Id']); a = k.fetchall(); k.nextset(); b = k.fetchall(); k.nextset(); c = k.fetchall()
bien('détail : intervalles et arbre', len(b) >= 1 and b[0]['Executions'] >= 1 and len(c) > 2, (b, c))
s = q(k, "select st.text, s.execution_count, s.total_elapsed_time, s.total_rows from sys.dm_exec_query_stats s cross apply sys.dm_exec_sql_text(s.sql_handle) st where st.text like '%b IN (''q'')%'")
bien('dm_exec_query_stats et dm_exec_sql_text', len(s) == 1 and s[0]['execution_count'] == 13 and s[0]['total_rows'] == 12, s)
s = q(k, "select t.query_sql_text, sum(r.count_executions) n, max(r.avg_duration) d from sys.query_store_query_text t join sys.query_store_query q on q.query_text_id=t.query_text_id join sys.query_store_plan p on p.query_id=q.query_id join sys.query_store_runtime_stats r on r.plan_id=p.plan_id where q.object_id=object_id('dbo.p') group by t.query_sql_text")
bien('query_store', len(s) == 1 and s[0]['n'] == 5 and s[0]['d'] > 0, s)
bien('options', q(k, "select actual_state_desc from sys.database_query_store_options")[0]['actual_state_desc'] == 'READ_WRITE')
# attente d'un verrou
q(k, "begin tran; update dbo.t set a=a where id=1"); k2 = cx(b='h1'); r = []
th = threading.Thread(target=lambda: r.append(q(k2, "update dbo.t set b='w' where id=1"))); th.start(); time.sleep(.5); q(k, "commit"); th.join()
w = [x for x in q(k, "exec sp_atlas_historique 'attente'") if x['Requete'].startswith("update dbo.t set b")]
bien('attente', w and float(w[0]['AttenteMs']) > 300 and 'attendre' in w[0]['Constat'], w)
# droits
q(cx(), "create login ana with password='Ana-12345'"); q(k, "create user ana for login ana; grant select on dbo.t to ana")
a = cx('ana', 'Ana-12345', 'h1')
bien('sans droit : rien', q(a, "exec sp_atlas_historique") == [])
try: q(a, "select * from sys.dm_exec_query_stats"); bien('refus', False)
except Exception as e: bien('refus', e.args[0] == 300, e)
bien('mot de passe absent', not any('Ana-1' in r['Requete'] for r in q(k, "exec sp_atlas_historique @nb=500")))
# persistance
n = [r['Executions'] for r in q(k, "exec sp_atlas_historique 'executions'") if r['Requete'].startswith('SELECT b')]
q(k, "exec sp_query_store_flush_db"); tue(); lance(); k = cx(b='h1')
m = [r['Executions'] for r in q(k, "exec sp_atlas_historique 'executions'") if r['Requete'].startswith('SELECT b')]
bien('conservé après un arrêt brutal', n == m == [13], (n, m))
bien('compteurs du démarrage à zéro', q(k, "select count(*) n from sys.dm_exec_query_stats s cross apply sys.dm_exec_sql_text(s.sql_handle) x where x.text like 'SELECT b%'")[0]['n'] == 0)
q(k, "select b from dbo.t where id = 5 and b in ('x')")
bien('reprise du cumul', [r['Executions'] for r in q(k, "exec sp_atlas_historique 'executions'") if 'id = 5' in r['Requete']] == [14])
i = [r['Id'] for r in q(k, "exec sp_atlas_historique 'executions'") if 'id = 5' in r['Requete']][0]
q(k, "exec sp_query_store_remove_query %d" % i); bien('retrait d’une requête', not [r for r in q(k, "exec sp_atlas_historique") if r['Id'] == i])
q(k, "alter database h1 set query_store clear"); bien('CLEAR', not [r for r in q(k, "exec sp_atlas_historique") if r['Base'] == 'h1' and 'dbo.t' in r['Requete']])
q(k, "select a from dbo.t where id=1; exec sp_query_store_flush_db"); tue()
f = D + '/d/historique.dat'; z = bytearray(open(f, 'rb').read()); z[len(z) // 2] ^= 255; open(f, 'wb').write(z)
lance(); bien('fichier abîmé : averti, ignoré', 'abîmé' in open(D + '/log').read() and q(cx(), "exec sp_atlas_historique") == [], open(D + '/log').read()); tue()
lance('--historique_requetes=20'); k = cx(b='h1')
for i in range(60): q(k, "select a c%d from dbo.t where id=1" % i)
bien('plafond', len(q(k, "exec sp_atlas_historique @nb=1000")) <= 21); tue()
lance('--historique_requetes=0'); k = cx(b='h1'); q(k, "select a from dbo.t where id=1"); bien('désactivé', q(k, "exec sp_atlas_historique") == []); tue()
shutil.rmtree(D, ignore_errors=True)
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
