# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Blocage après plusieurs échecs de connexion, audit (serveur, base, filtres, rotation, pannes), déclencheurs LOGON."""
import atexit, glob, json, os, signal, subprocess, sys, tempfile, threading, time, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); A = 14397; D = tempfile.mkdtemp(prefix='secu'); W = {}
atexit.register(lambda: [w.kill() for w in W.values()])
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
def lance(p, mdp, *o):
    W[p] = subprocess.Popen([X, f'--dossier={D}/{p}', '--mot_de_passe=' + mdp, f'--port={p}', *o], stdout=open(f'{D}/log{p}', 'w'), stderr=subprocess.STDOUT, cwd=D); time.sleep(1.2)
def cx(mdp='Test-1234', u='sa', b='master', p=A): return pymssql.connect(server='127.0.0.1', port=p, user=u, password=mdp, database=b, autocommit=True, charset='UTF-8').cursor()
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
def entre(mdp, u='sa', b='master'):
    try: cx(mdp, u, b).connection.close(); return True
    except pymssql.Error: return False
def essais(n, mdp, u): return [entre(mdp, u) for _ in range(n)]
lance(A, 'Test-1234', '--echecs_max=3', '--echecs_adresse_max=12', '--blocage_min=1', '--echecs_periode_min=1'); k = cx()
q(k, "create login u1 with password='Motdepasse1'; create login u2 with password='Motdepasse2', check_policy=off; create login u3 with password='Motdepasse3'")
# --- blocage par compte
bien('deux échecs puis un succès', essais(2, 'faux', 'u1') == [False] * 2 and entre('Motdepasse1', 'u1')); egal(k, "select loginproperty('u1','BadPasswordCount'), loginproperty('u1','IsLocked')", [(0, 0)])
essais(2, 'faux', 'u1'); egal(k, "select loginproperty('u1','BadPasswordCount')", [(2,)]); bien('entrée après deux échecs', entre('Motdepasse1', 'u1'))
essais(3, 'faux', 'u1'); bien('compte bloqué : le bon mot de passe ne passe plus', not entre('Motdepasse1', 'u1'))
egal(k, "select loginproperty('U1','IsLocked'), loginproperty('u1','BadPasswordCount'), datediff(second,cast(loginproperty('u1','LockoutTime') as datetime),getdate())/30", [(1, 3, 0)])
egal(k, "select loginproperty('u3','IsLocked'), loginproperty('nul','IsLocked'), loginproperty('u1','DefaultDatabase')", [(0, None, 'master')])
q(k, "alter login u1 with password='Motdepasse1b' unlock"); bien('déblocage par UNLOCK', entre('Motdepasse1b', 'u1'))
essais(3, 'faux', 'u1'); W[A].send_signal(signal.SIGKILL); W[A].wait(); lance(A, 'Test-1234', '--echecs_max=3', '--echecs_adresse_max=12', '--blocage_min=1', '--echecs_periode_min=1'); k = cx()
bien('blocage gardé après un arrêt brutal', not entre('Motdepasse1b', 'u1')); q(k, 'alter login u1 with unlock'); bien('UNLOCK seul', entre('Motdepasse1b', 'u1'))
q(k, "exec sp_atlas_blocages '127.0.0.1'"); essais(3, 'faux', 'u1'); q(k, 'alter login u1 with check_policy=off; alter login u1 with check_policy=on'); bien('CHECK_POLICY remis : débloqué', entre('Motdepasse1b', 'u1'))
q(k, "exec sp_atlas_blocages '*'"); essais(6, 'faux', 'u2'); bien('CHECK_POLICY = OFF : jamais bloqué', entre('Motdepasse2', 'u2')); q(k, "alter login u2 with password='court', check_policy=off"); bien('... ni longueur minimale', entre('court', 'u2'))
# essais simultanés : pas plus de tentatives utiles que le maximum
q(k, "exec sp_atlas_blocages '*'"); R = []; T = [threading.Thread(target=lambda: R.append(entre('faux', 'u3'))) for _ in range(8)]; [t.start() for t in T]; [t.join() for t in T]
egal(k, "select loginproperty('u3','BadPasswordCount'), loginproperty('u3','IsLocked')", [(3, 1)])
# --- le compte de serveur.ini : adresse par adresse, les sessions ouvertes continuent
q(k, "exec sp_atlas_blocages '*'"); essais(3, 'faux', 'sa'); bien('sa bloqué depuis ce poste', not entre('Test-1234')); r = q(k, 'exec sp_atlas_blocages'); bien('liste des blocages', ('compte', 'sa', '127.0.0.1', 3) in [x[:4] for x in r] and ('adresse', None, '127.0.0.1', 3) in [x[:4] for x in r], r)
q(k, 'alter login sa with unlock'); bien('sa débloqué', entre('Test-1234'))
# --- par adresse, sur des comptes divers
q(k, "exec sp_atlas_blocages '*'"); [entre('faux', f'inconnu{i}') for i in range(12)]; bien('adresse bloquée : même un bon compte', not entre('Motdepasse3', 'u3')); q(k, "exec sp_atlas_blocages '127.0.0.1'"); bien('adresse libérée', entre('Motdepasse3', 'u3'))
refus(cx('Motdepasse3', 'u3'), 'exec sp_atlas_blocages', 15247)
# --- audit
refus(k, "create server audit a1 to application_log", 33000); refus(cx('Motdepasse3', 'u3'), "create server audit a1 to file(filepath='x')", 15247)
q(k, "create server audit a1 to file (filepath='aud', maxsize=2 mb, max_rollover_files=3) with (queue_delay=0, on_failure=continue)"); refus(k, "create server audit A1 to file(filepath='aud')", 33075)
q(k, "create server audit specification s1 for server audit a1 add (failed_login_group), add (successful_login_group), add (audit_change_group), add(server_principal_change_group), add(login_change_password_group), add(schema_object_change_group), add(server_role_member_change_group), add (database_change_group), add(backup_restore_group), add(server_permission_change_group) with (state=on)")
refus(k, 'create server audit specification s2 for server audit a1 add (rien_group)', 33088); refus(k, 'create server audit specification s2 for server audit nul add (failed_login_group)', 33073)
egal(k, "select count(*) from sys.dm_server_audit_status", [(0,)]); q(k, 'alter server audit a1 with (state=on)'); refus(k, 'drop server audit a1', 33071); refus(k, "alter server audit a1 to file(filepath='z')", 33071); refus(k, 'alter server audit specification s1 add (dbcc_group)', 33071)
def lit(w='1=1', c='action_id, succeeded, server_principal_name, object_name', f='aud/a1*'): return q(k, f"select {c} from sys.fn_get_audit_file('{f}', default, default) where {w} order by event_time")
entre('faux', 'u3'); entre('Motdepasse3', 'u3'); q(k, "create login u4 with password='Motdepasse4'; alter login u4 with password='Motdepasse4b'; alter server role dbcreator add member u4; create database ab; grant view server state to u4"); kb = cx(b='ab')
q(kb, 'create table t(i int, s varchar(20)); create table x(i int); create user u3 for login u3; create role lect; alter role lect add member u3; grant select on t to lect; grant insert on t to u3'); q(kb, 'create procedure p as select i from t'); q(kb, 'grant execute on p to u3'); q(kb, 'begin tran; create table annulee(i int); rollback')
bien('connexions', lit("action_id in ('LGIF','LGIS') and server_principal_name='u3'") == [('LGIF', False, 'u3', None), ('LGIS', True, 'u3', None)], lit())
bien('motif et adresse', lit("action_id='LGIF'", 'additional_information, client_ip') == [('mot de passe incorrect', '127.0.0.1')], lit("action_id='LGIF'", 'additional_information, client_ip'))
bien('comptes', lit("class_type in ('SL','SG') ", 'action_id, object_name, target_principal_name') == [('CR', 'u4', None), ('PWC', 'u4', None), ('APRL', 'dbcreator', 'u4')], lit())
bien('objets, même annulés', [x[0] for x in lit("action_id='CR' and class_type='U'", 'object_name')] == ['t', 'x', 'annulee'], lit("action_id='CR'", 'object_name,class_type'))
bien('mise en route', lit("action_id='AUSC'", 'additional_information') == [('démarrage',)], lit("action_id='AUSC'"))
bien('aucun mot de passe', not any('Motdepasse' in open(f).read() or 'faux' in open(f).read() for f in glob.glob(f'{D}/{A}/aud/*')))
# une base, des objets, des personnes, un filtre
refus(kb, 'create database audit specification d1 for server audit a2 add (select on t by public)', 33073); q(kb, "create server audit a2 to file(filepath='aud') where database_name='ab' and server_principal_name<>'sa'"); refus(kb, "create server audit a3 to file(filepath='aud') where nulle='a'", 207)
q(kb, 'create database audit specification d1 for server audit a2 add (select, insert, delete on dbo.t by u3), add (execute on object::p by public), add (select on schema::dbo by lect) with (state=on)'); q(kb, 'alter server audit a2 with (state=on)'); refus(kb, 'create database audit specification d2 for server audit a2 add (failed_login_group)', 33088)
c3 = cx('Motdepasse3', 'u3', 'ab'); q(c3, 'insert t values(1,\'a\'); select * from t; select count(*) from t a join t b on a.i=b.i; exec p'); refus(c3, 'delete t', 229); refus(c3, 'select * from x', 229); q(kb, 'select * from t')
r = lit(f='aud/a2*', c='action_id, succeeded, object_name, database_principal_name, class_type', w="action_id<>'AUSC'"); bien('accès aux objets', r == [('IN', True, 't', 'u3', 'U'), ('SL', True, 't', 'u3', 'U'), ('SL', True, 't', 'u3', 'U'), ('EX', True, 'p', 'u3', 'P'), ('SL', True, 't', 'u3', 'U'), ('DL', False, 't', 'u3', 'U'), ('SL', False, 'x', 'u3', 'U')], r)
r = lit(f='aud/a2*', c='statement', w="action_id='IN'"); bien('texte de l’instruction', r == [("insert t values(1,'a')",)], r)
egal(kb, "select audit_action_name, class_desc, audited_principal_name from sys.database_audit_specification_details where object_name<>'dbo.t' order by 1", [('EXECUTE', 'OBJECT_OR_COLUMN', 'public'), ('SELECT', 'SCHEMA', 'lect')]); egal(kb, 'select count(*) from sys.database_audit_specification_details', [(5,)])
q(kb, 'alter server audit a2 with (state=off); alter server audit a2 remove where; alter server audit a2 modify name=a4; alter server audit a4 with (state=on)'); q(kb, 'select * from x'); q(kb, 'alter database audit specification d1 with (state=off)'); q(kb, 'alter database audit specification d1 drop (select on schema::dbo by lect), add (select on x by public) with (state=on)'); q(kb, 'select * from x')
r = lit(f='aud/a4*', c='action_id, object_name, server_principal_name', w="action_id<>'AUSC'"); bien('spécification modifiée, audit renommé', r == [('SL', 'x', 'sa')], r)
# redémarrage, rotation, panne
W[A].terminate(); W[A].wait(); lance(A, 'Test-1234'); k = cx(); entre('faux', 'u3'); bien('audit repris au démarrage', len(lit("action_id='LGIF' and server_principal_name='u3'")) == 2, lit())
q(k, 'alter server audit specification s1 with (state=off); alter server audit specification s1 add (batch_completed_group) with (state=on)'); g = "select '" + 'x' * 7000 + "' z"
for _ in range(1300): k.execute(g); k.fetchall()
f = sorted(glob.glob(f'{D}/{A}/aud/a1_*')); bien('rotation : trois fichiers au plus', len(f) == 3 and all(os.path.getsize(x) < 2.2e6 for x in f), [(x, os.path.getsize(x)) for x in f]); bien('fichiers lisibles du seul propriétaire', all(os.stat(x).st_mode & 0o77 == 0 for x in f))
bien('lots', lit("action_id='BCM' and statement like 'select ''xx%'", 'top 1 duration_milliseconds, succeeded')[0][1] is True)
q(k, "alter server audit a1 with (state=off); alter server audit a1 to file(filepath='aud', maxsize=2 mb, max_files=1) with (on_failure=fail_operation)"); refus(k, 'alter server audit a1 with (state=on)', 33206); egal(k, "select is_state_enabled from sys.server_audits where name='a1'", [(False,)]); [os.remove(x) for x in glob.glob(f'{D}/{A}/aud/a1_*')]; q(k, 'alter server audit a1 with (state=on)'); [err(k, g) for _ in range(330)]; 
try: k = cx(); refus(k, 'select 1', 33206)
except pymssql.Error: W[A].terminate(); W[A].wait(); open(D + '/arret.sql', 'w').write('alter server audit a1 with (state=off)'); subprocess.run([X, f'--dossier={D}/{A}', '--mot_de_passe=Test-1234', '--sans-serveur', '--script', D + '/arret.sql'], cwd=D, stdout=subprocess.DEVNULL); lance(A, 'Test-1234'); k = cx()
err(k, 'alter server audit a1 with (state=off)'); q(k, 'alter server audit specification s1 with (state=off); drop server audit specification s1'); q(k, 'drop server audit a1'); egal(k, "select name from sys.server_audits", [('a4',)])
# --- déclencheurs LOGON
refus(k, 'create trigger tl on database for logon as print 1', 1098); q(k, "create table master.dbo.entrees(n sysname, e xml, u sysname default suser_sname(), quand datetime2 default sysdatetime())"); q(k, "exec sp_atlas_blocages '*'")
q(k, "create trigger tl on all server with execute as 'dbo' for logon as begin insert master.dbo.entrees(n,e) values(original_login(), eventdata()); print 'entrée'; if original_login()='u3' rollback; if original_login()='u4' select 1/0 x end")
bien('LOGON : entrée permise', entre('Motdepasse1b', 'u1')); bien('LOGON : ROLLBACK refuse', not entre('Motdepasse3', 'u3')); bien('LOGON : une erreur refuse', not entre('Motdepasse4b', 'u4'))
try: cx('Motdepasse3', 'u3')
except pymssql.Error as e: bien('erreur 17892', '17892' in str(e.args) and 'trigger' in str(e.args), e.args)
egal(k, "select n, e.value('(/EVENT_INSTANCE/EventType)[1]','varchar(20)'), e.value('(/EVENT_INSTANCE/LoginName)[1]','sysname'), e.value('(/EVENT_INSTANCE/ClientHost)[1]','sysname') from master.dbo.entrees", [('u1', 'LOGON', 'u1', '<local machine>')])
bien('PRINT au journal, pas au client', 'entrée' in open(f'{D}/log{A}').read()); c = cx('Motdepasse1b', 'u1'); egal(c, 'select @@trancount, db_name()', [(0, 'master')])
q(k, 'disable trigger tl on all server'); bien('LOGON désactivé', entre('Motdepasse3', 'u3')); q(k, 'enable trigger tl on all server'); q(k, "alter trigger tl on all server for logon as rollback"); bien('plus personne n’entre', not entre('Test-1234'))
W[A].terminate(); W[A].wait(); lance(A, 'Test-1234', '--declencheurs_connexion=non'); k = cx(); q(k, 'drop trigger tl on all server'); W[A].terminate(); W[A].wait(); lance(A, 'Test-1234'); bien('porte de secours', entre('Test-1234'))
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
