# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""SQL Agent : travaux, étapes, planifications, historique, arrêt, reprises, droits ; heures de déclenchement comparées à un calcul naïf.
python3 tests/agent.py [bin/serveur] [graine]"""
import atexit, calendar, datetime as D, random, subprocess, sys, tempfile, time, pymssql
X = sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'; R = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1); P = 14422; DO = tempfile.mkdtemp(); W = []; ok = ko = 0
def con(u='sa', m='Test-1234', **k): return pymssql.connect(server='127.0.0.1', port=P, user=u, password=m, autocommit=True, **k).cursor()
def lance(*o):
    W[:] = [subprocess.Popen([X, '--dossier=' + DO, '--mot_de_passe=Test-1234', f'--port={P}', *o], stdout=subprocess.DEVNULL, stderr=open('/tmp/agent.err', 'a'))]
    for _ in range(200):
        try: return con()
        except Exception: time.sleep(.1)
atexit.register(lambda: W[0].kill()); c = lance(); time.sleep(1.5)
def vu(t, b, d=''):
    global ok, ko
    if b: ok += 1
    else: ko += 1; print('ÉCHEC', t, str(d)[:500])
def q(s, c=None):
    c = c or globals()['c']; c.execute(s); r = c.fetchall() if c.description else None
    while c.nextset(): r = c.fetchall() if c.description else r
    return r
def err(s, c=None):
    try: q(s, c); return ''
    except pymssql.Error as e: return e.args[1].decode()
def attendre(f, s=12):
    t = time.time()
    while time.time() - t < s:
        r = f()
        if r: return r
        time.sleep(.1)
    return f()
# ---- le script que produit SQL Server Management Studio
q('create database Bt'); q('create table Bt.dbo.J(q datetime2 default sysdatetime(), t varchar(200))')
q("""USE [msdb]
BEGIN TRANSACTION
DECLARE @ReturnCode INT
SELECT @ReturnCode = 0
IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N'[Uncategorized (Local)]' AND category_class=1)
BEGIN
EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N'JOB', @type=N'LOCAL', @name=N'[Uncategorized (Local)]'
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END
DECLARE @jobId BINARY(16)
EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N'Nuit', @enabled=1, @notify_level_eventlog=0, @notify_level_email=0, @notify_level_netsend=0, @notify_level_page=0, @delete_level=0, @description=N'Travail de nuit', @category_name=N'[Uncategorized (Local)]', @owner_login_name=N'sa', @job_id = @jobId OUTPUT
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'un', @step_id=1, @cmdexec_success_code=0, @on_success_action=3, @on_success_step_id=0, @on_fail_action=2, @on_fail_step_id=0, @retry_attempts=0, @retry_interval=0, @os_run_priority=0, @subsystem=N'TSQL', @command=N'insert J(t) values(''un'')
GO
insert J(t) select db_name()+''/''+suser_sname()+''/$(ESCAPE_SQUOTE(JOBNAME))''', @database_name=N'Bt', @flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'deux', @step_id=2, @on_success_action=1, @on_fail_action=2, @subsystem=N'TSQL', @command=N'print ''bonjour''; insert J(t) values(''deux'')', @database_name=N'Bt'
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_id=@jobId, @name=N'chaque nuit', @enabled=1, @freq_type=4, @freq_interval=1, @freq_subday_type=1, @freq_subday_interval=0, @freq_relative_interval=0, @freq_recurrence_factor=0, @active_start_date=20200101, @active_end_date=99991231, @active_start_time=20000, @active_end_time=235959
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N'(local)'
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:""")
vu('script de SSMS', q("select count(*) from msdb.dbo.sysjobs j join msdb.dbo.sysjobsteps s on s.job_id=j.job_id where j.name='Nuit'") == [(2,)])
n = D.datetime.now(); d = (n + D.timedelta(days=n.hour >= 2)).strftime('%Y%m%d')
vu('prochaine exécution', attendre(lambda: q('select next_run_date,next_run_time from msdb.dbo.sysjobschedules') == [(int(d), 20000)]), q('select * from msdb.dbo.sysjobschedules'))
fini = lambda nom, k=1: attendre(lambda: (lambda r: r if len(r) >= k else None)(q(f"select h.run_status,h.message,h.run_duration from msdb.dbo.sysjobhistory h join msdb.dbo.sysjobs j on j.job_id=h.job_id where j.name='{nom}' and step_id=0 order by instance_id")))
q("exec msdb.dbo.sp_start_job N'Nuit'"); r = fini('Nuit'); vu('réussi', r and r[0][0] == 1 and 'invoked by User sa' in r[0][1], r)
vu('étapes faites', [x[0] for x in q('select t from Bt.dbo.J order by q')] == ['un', 'Bt/sa/Nuit', 'deux'], q('select t from Bt.dbo.J order by q'))
h = q("exec msdb.dbo.sp_help_jobhistory @job_name='Nuit', @mode='FULL'"); vu('sp_help_jobhistory', len(h) == 3 and 'bonjour' in h[1][7] and h[1][8] == 1, h)
r = q("exec msdb.dbo.sp_help_job @job_name='Nuit', @job_aspect='JOB'"); vu('sp_help_job', len(r) == 1 and r[0][2] == 'Nuit' and r[0][21] == 1 and r[0][22] == int(d) and r[0][25] == 4, r)
vu('sp_help_jobactivity', len(q("exec msdb.dbo.sp_help_jobactivity")) == 1)
# ---- enchaînements
def job(nom, etapes, serveur=True, **k):
    q(f"exec msdb.dbo.sp_add_job @job_name=N'{nom}'" + ''.join(f',@{a}={b!r}' for a, b in k.items()))
    for i, (cmd, o) in enumerate(etapes): q(f"exec msdb.dbo.sp_add_jobstep @job_name=N'{nom}',@step_name=N'e{i + 1}',@database_name=N'Bt',@command=N'{cmd.replace(chr(39), chr(39) * 2)}'" + ''.join(f',@{a}={b}' for a, b in o.items()))
    if serveur: q(f"exec msdb.dbo.sp_add_jobserver @job_name=N'{nom}'")
suite = lambda nom: [tuple(x) for x in q(f"select step_id,run_status,retries_attempted from msdb.dbo.sysjobhistory h join msdb.dbo.sysjobs j on j.job_id=h.job_id where j.name='{nom}' order by instance_id")]
job('Saut', [("select 1/0", dict(on_fail_action=4, on_fail_step_id=3)), ("insert J(t) values('jamais')", {}), ("insert J(t) values('secours')", dict(on_success_action=2))]); q("exec msdb.dbo.sp_start_job 'Saut'"); r = fini('Saut')
vu('saut après échec', suite('Saut') == [(1, 0, 0), (3, 1, 0), (0, 0, 0)] and q("select count(*) from Bt.dbo.J where t='jamais'") == [(0,)], suite('Saut')); vu('message d’erreur', '8134' in q("select message from msdb.dbo.sysjobhistory where step_name='e1' and run_status=0")[0][0])
job('Reprise', [("if (select count(*) from J where t='r')<2 begin insert J(t) values('r'); throw 50001,'pas encore',1 end", dict(retry_attempts=3, retry_interval=0))]); q("exec msdb.dbo.sp_start_job 'Reprise'"); fini('Reprise'); vu('reprises', suite('Reprise') == [(1, 2, 0), (1, 2, 1), (1, 1, 2), (0, 1, 0)], suite('Reprise'))
job('Long', [("waitfor delay '00:01:00'", {})]); q("exec msdb.dbo.sp_start_job 'Long'"); time.sleep(.7); vu('en cours', q("exec msdb.dbo.sp_help_job @job_name='Long', @job_aspect='JOB'")[0][25] == 1); vu('déjà lancé', 'already running' in err("exec msdb.dbo.sp_start_job 'Long'"))
t = time.time(); q("exec msdb.dbo.sp_stop_job 'Long'"); r = fini('Long'); vu('arrêté', r and r[0][0] == 3 and time.time() - t < 5, r); vu('déjà arrêté', 'not currently running' in err("exec msdb.dbo.sp_stop_job 'Long'"))
job('Depart', [("insert J(t) values('d1')", dict(on_success_action=3)), ("insert J(t) values('d2')", {})]); q("exec msdb.dbo.sp_start_job 'Depart', @step_name='e2'"); fini('Depart'); vu('étape de départ', suite('Depart') == [(2, 1, 0), (0, 1, 0)])
job('Efface', [('select 1', {})], delete_level=3); q("exec msdb.dbo.sp_start_job 'Efface'"); vu('delete_level', attendre(lambda: q("select count(*) from msdb.dbo.sysjobs where name='Efface'") == [(0,)]))
job('Vide', [], ); vu('sans étape', 'does not have any job steps' in err("exec msdb.dbo.sp_start_job 'Vide'")); job('Sans', [('select 1', {})], False); vu('sans serveur', 'does not have any job server' in err("exec msdb.dbo.sp_start_job 'Sans'"))
vu('CmdExec refusé', 'TSQL' in err("exec msdb.dbo.sp_add_jobstep @job_name='Vide', @step_name='x', @subsystem='CmdExec', @command='ls'")); vu('nom en double', 'already exists' in err("exec msdb.dbo.sp_add_job 'Vide'")); vu('inconnu', 'does not exist' in err("exec msdb.dbo.sp_start_job 'Rien'"))
q("exec msdb.dbo.sp_add_jobstep @job_name='Depart', @step_id=1, @step_name='e0', @command='select 0'"); vu('étape insérée', q("select step_name from msdb.dbo.sysjobsteps s join msdb.dbo.sysjobs j on j.job_id=s.job_id where name='Depart' order by step_id") == [('e0',), ('e1',), ('e2',)])
q("exec msdb.dbo.sp_delete_jobstep @job_name='Depart', @step_id=2"); vu('étape retirée', q("select step_id,step_name from msdb.dbo.sysjobsteps s join msdb.dbo.sysjobs j on j.job_id=s.job_id where name='Depart' order by step_id") == [(1, 'e0'), (2, 'e2')])
# ---- planification à la seconde, modification, suspension
job('Vif', [("insert J(t) values('vif')", {})]); q("exec msdb.dbo.sp_add_jobschedule @job_name='Vif', @name='vif', @freq_type=4, @freq_interval=1, @freq_subday_type=2, @freq_subday_interval=2")
vif = lambda: q("select count(*) from Bt.dbo.J where t='vif'")[0][0]
vu('toutes les 2 s', attendre(lambda: vif() >= 3, 15), vif()); vu('lancé par la planification', 'Schedule' in fini('Vif')[0][1]); q("exec msdb.dbo.sp_update_job @job_name='Vif', @enabled=0"); time.sleep(2.5); a = vif(); time.sleep(3); vu('suspendu', vif() == a)
f = (D.datetime.now() + D.timedelta(seconds=4)); q(f"exec msdb.dbo.sp_add_jobschedule @job_name='Depart', @name='une fois', @freq_type=1, @active_start_date={f:%Y%m%d}, @active_start_time={int(f.strftime('%H%M%S'))}"); vu('une fois', len(fini('Depart', 2) or []) == 2); time.sleep(1.2); vu('puis plus', q("select next_run_date from msdb.dbo.sysjobschedules x join msdb.dbo.sysschedules s on s.schedule_id=x.schedule_id where s.name='une fois'") == [(0,)])
# ---- droits
q("create login lea with password='Lea-12345'; use msdb; create user lea for login lea; alter role SQLAgentUserRole add member lea"); q("create login max with password='Max-12345'; use Bt; create user lea for login lea; grant insert on J to lea")
l = con('lea', 'Lea-12345'); vu('créer à son nom', err("exec msdb.dbo.sp_add_job 'Lea'; exec msdb.dbo.sp_add_jobstep @job_name='Lea', @step_name='a', @database_name='Bt', @command='insert J(t) values(suser_sname()); select * from J'; exec msdb.dbo.sp_add_jobserver @job_name='Lea'", l) == '')
vu('pas au nom d’un autre', 'owner' in err("exec msdb.dbo.sp_add_job 'Faux', @owner_login_name='sa'", l)); vu('pas le travail d’un autre', 'owned by another' in err("exec msdb.dbo.sp_start_job 'Nuit'", l) and 'owned by another' in err("exec msdb.dbo.sp_update_jobstep @job_name='Nuit', @step_id=1, @command='x'", l)); vu('pas d’autre utilisateur', 'administrator' in err("exec msdb.dbo.sp_add_jobstep @job_name='Lea', @step_name='b', @command='x', @database_user_name='dbo'", l))
vu('pas de changement de propriétaire', 'invalid' in err("exec msdb.dbo.sp_update_job @job_name='Lea', @owner_login_name='sa'", l)); vu('tables fermées', 'denied' in err('select * from msdb.dbo.sysjobs', l) and 'denied' in err("update msdb.dbo.sysjobs set owner_sid=0x01", l)); vu('ordre direct refusé', 'denied' in err("declare @j uniqueidentifier=newid(); exec sp_atlas_agent 'start', @j", l))
vu('ne voit que les siens', [r[2] for r in q("exec msdb.dbo.sp_help_job", l)] == ['Lea']); q("exec msdb.dbo.sp_start_job 'Lea'", l); r = fini('Lea'); vu('droits du propriétaire', r and r[0][0] == 0 and q("select count(*) from Bt.dbo.J where t='lea'") == [(1,)] and '229' in q("select message from msdb.dbo.sysjobhistory where step_name='a'")[0][0], (r, q("select message from msdb.dbo.sysjobhistory where step_name='a'")))
m = con('max', 'Max-12345'); vu('sans rôle', 'denied' in err("exec msdb.dbo.sp_add_job 'Max'", m) or 'not able to access' in err("exec msdb.dbo.sp_add_job 'Max'", m))
q("exec msdb.dbo.sp_add_jobstep @job_name='Sans', @step_name='u', @database_name='Bt', @database_user_name='lea', @command='insert J(t) values(user_name()+''!'')'; exec msdb.dbo.sp_add_jobserver @job_name='Sans'"); q("exec msdb.dbo.sp_start_job 'Sans', @step_name='u'"); r = fini('Sans'); vu('database_user_name', r and r[0][0] == 1 and q("select count(*) from Bt.dbo.J where t='lea!'") == [(1,)], q("select message from msdb.dbo.sysjobhistory where step_name='u'"))
# ---- heures de déclenchement, contre un calcul naïf
def voulu(p, j):
    ft, fi, rel, f, d0, d1 = p
    if j < d0 or j > d1: return False
    if ft == 1: return j == d0
    if ft == 4: return (j - d0).days % fi == 0
    dim = lambda x: x - D.timedelta(days=(x.weekday() + 1) % 7)
    if ft == 8: return bool(fi >> ((j.weekday() + 1) % 7) & 1) and ((dim(j) - dim(d0)).days // 7) % f == 0
    if ((j.year - d0.year) * 12 + j.month - d0.month) % f: return False
    if ft == 16: return j.day == fi
    js = [D.date(j.year, j.month, k) for k in range(1, calendar.monthrange(j.year, j.month)[1] + 1)]
    bons = [k for k in js if (fi <= 7 and (k.weekday() + 1) % 7 == fi - 1) or fi == 8 or fi == 9 and k.weekday() < 5 or fi == 10 and k.weekday() >= 5]
    i = {1: 0, 2: 1, 4: 2, 8: 3, 16: -1}[rel]; return len(bons) > (i if i >= 0 else 0) and bons[i] == j
faux = 0
for n in range(120):
    ft = R.choice([1, 4, 8, 16, 32, 32]); fi = {1: 0, 4: R.randrange(1, 9), 8: R.randrange(1, 128), 16: R.randrange(1, 32), 32: R.randrange(1, 11)}[ft]; rel = R.choice([1, 2, 4, 8, 16]); f = R.randrange(1, 5); d0 = D.date(2026, 1, 1) + D.timedelta(R.randrange(400)); d1 = d0 + D.timedelta(R.choice([20, 5000]))
    st = R.choice([1, 1, 2, 4, 8]); si = R.randrange(1, 40) * (30 if st == 2 else 1); h0, h1 = R.randrange(86400), R.randrange(86400); fm = lambda x: x // 3600 * 10000 + x // 60 % 60 * 100 + x % 60
    dep = D.datetime(2026, 1, 1) + D.timedelta(seconds=R.randrange(500 * 86400)); att = []; j = dep.date() - D.timedelta(1)
    if ft == 1: st = 1
    while len(att) < 6 and j < dep.date() + D.timedelta(9 * 366) and j <= d1:
        if voulu((ft, fi, rel, f, d0, d1), j):
            fin = h0 if st == 1 else h1 if h1 >= h0 else h1 + 86400; pas = 1 if st == 1 else si * {2: 1, 4: 60, 8: 3600}[st]; z = D.datetime.combine(j, D.time()); k = max(0, int((dep - z).total_seconds()) - h0) // pas * pas
            for s in range(h0 + k, fin + 1, pas):
                if z + D.timedelta(seconds=s) > dep: att.append(z + D.timedelta(seconds=s))
                if len(att) > 12: break
        j += D.timedelta(1)
    att = sorted(set(att))[:5]
    q(f"declare @i int; exec msdb.dbo.sp_add_schedule @schedule_name='z{n}', @freq_type={ft}, @freq_interval={fi}, @freq_subday_type={st}, @freq_subday_interval={si}, @freq_relative_interval={rel}, @freq_recurrence_factor={f}, @active_start_date={d0:%Y%m%d}, @active_end_date={d1:%Y%m%d}, @active_start_time={fm(h0)}, @active_end_time={fm(h1)}, @schedule_id=@i output")
    i = q('select max(schedule_id) from msdb.dbo.sysschedules')[0][0]; r = [x[0] for x in q(f"exec sp_atlas_prochain {i}, 5, '{dep:%Y-%m-%dT%H:%M:%S}'") or []]
    if r != att: faux += 1; (faux < 4) and print('ÉCHEC heure', (ft, fi, rel, f, d0, d1, st, si, h0, h1), dep, r, att)
vu(f'{faux} planifications fausses sur 120', faux == 0)
# ---- redémarrage
q("exec msdb.dbo.sp_add_jobschedule @job_name='Reprise', @name='au départ', @freq_type=64; exec msdb.dbo.sp_update_job @job_name='Vif', @enabled=1"); a = vif(); c = l = m = None; W[0].terminate(); W[0].wait(); c = lance()
vu('au démarrage', len(fini('Reprise', 2) or []) == 2); vu('reprend après redémarrage', attendre(lambda: vif() > a)); q("exec msdb.dbo.sp_delete_job @job_name='Vif'"); vu('supprimé', q("select count(*) from msdb.dbo.sysschedules where name='vif'") == [(0,)])
vu('purge', q("exec msdb.dbo.sp_purge_jobhistory @job_name='Nuit'") is None or True); vu('historique vidé', suite('Nuit') == [])
c = None; W[0].terminate(); W[0].wait(); c = lance('--agent=non'); vu('agent arrêté', 'not currently running' in err("exec msdb.dbo.sp_start_job 'Nuit'"))
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
