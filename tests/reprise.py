# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Collations, comptes, droits, masques et historique : conservés après un arrêt brutal, un point de contrôle, une sauvegarde."""
import subprocess, sys, tempfile, time, os, signal, shutil, pymssql
X = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else 'bin/serveur'); P = 14391; D = tempfile.mkdtemp(prefix='reprise'); W = None
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, i)
def lance():
    global W
    W = subprocess.Popen([X, '--dossier=' + D + '/d', '--mot_de_passe=Test-1234', '--port=%d' % P, '--dossier_sauvegardes=' + D], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=D); time.sleep(1.2)
def tue(): W.send_signal(signal.SIGKILL); W.wait()
def cx(u='sa', p='Test-1234', b='master'): return pymssql.connect(server='127.0.0.1', port=P, user=u, password=p, database=b, autocommit=True, charset='UTF-8').cursor()
def q(k, s):
    k.execute(s)
    while k.description is None:
        if not k.nextset(): return []
    return k.fetchall()
def refuse(k, s):
    try: q(k, s); return 0
    except Exception as e: return e.args[0]
def controle(nom, base='b1'):
    k = cx(b=base)
    bien(nom + ' collations', q(k, "select collation_name from sys.columns where object_id=object_id('dbo.t') and column_id<4 order by column_id") == [('French_CS_AS',), ('Latin1_General_BIN2',), ('French_CI_AI',)])
    bien(nom + ' recherche', q(k, "select count(*) from dbo.t where a='x1'") == [(1,)] and q(k, "select count(*) from dbo.t where c='E1'") == [(2,)])
    bien(nom + ' unicité', refuse(k, "insert dbo.t values('x1','q','q',1)") == 2627 and q(k, "insert dbo.t values('Zz','q','q',1); delete dbo.t where a='Zz'; select 1") == [(1,)])
    a = cx('ana', 'Ana-12345', base)
    bien(nom + ' droits', q(a, "select count(*) from dbo.t") == [(802,)] and refuse(a, "delete dbo.t") == 229 and refuse(a, "select b from dbo.t") == 230)
    bien(nom + ' rôle', q(a, "select is_member('r1')") == [(1,)])
    bien(nom + ' masque', q(a, "select max(s) from dbo.t") == [(0,)] and q(k, "select max(s) from dbo.t") == [(9,)])
    bien(nom + ' collation de la base', q(k, "select cast(databasepropertyex(db_name(),'Collation') as varchar(40))") == [('French_CS_AS',)])
lance(); k = cx()
q(k, "create login ana with password='Ana-12345'; create login bis with password='Bis-12345'; create database b1 collate French_CS_AS"); k = cx(b='b1')
q(k, "create table dbo.t(a varchar(20) primary key, b varchar(20) collate Latin1_General_BIN2, c varchar(20) collate French_CI_AI, s int masked with (function='default()')); create index i2 on dbo.t(b); create index i3 on dbo.t(c)")
q(k, "with n as (select 1 i union all select i+1 from n where i<400) insert dbo.t select 'x'+cast(i as varchar),'b'+cast(i as varchar),'e'+cast(i as varchar),1 from n option(maxrecursion 500); insert dbo.t select upper(a),upper(b),replace(c,'e','é'),1 from dbo.t; insert dbo.t values('m','m','m',9),('M','M','M',9)")
q(k, "create user ana for login ana; create role r1; alter role r1 add member ana; grant select on dbo.t to r1; deny select(b) on dbo.t to ana")
controle('avant'); tue(); lance(); controle('journal rejoué')
q(cx(), "checkpoint"); tue(); lance(); controle('point de contrôle')
k = cx(b='b1'); q(k, "begin tran; revoke select on dbo.t from r1; drop login bis"); tue(); lance(); controle('transaction perdue')
bien('compte gardé', q(cx(), "select count(*) from sys.sql_logins where name='bis'") == [(1,)])
q(cx(), "backup database b1 to disk='s1'"); q(cx(), "restore database b2 from disk='s1'"); controle('base restaurée', 'b2'); tue(); lance(); controle('restaurée puis relancée', 'b2')
k = cx(b='b1'); q(k, "create schema s1; "); q(k, "create schema s2"); q(k, "create table s2.x(i int); grant select on schema::s2 to ana; drop schema s1")
bien('schéma renuméroté', q(cx('ana', 'Ana-12345', 'b1'), "select count(*) from s2.x") == [(0,)] and refuse(cx('ana', 'Ana-12345', 'b1'), "insert s2.x values(1)") == 229)
tue(); shutil.rmtree(D, ignore_errors=True)
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
