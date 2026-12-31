# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Fuseaux horaires (AT TIME ZONE) comparés à la bibliothèque zoneinfo de Python, et réponses relevées sur un vrai SQL Server 2025.
    python3 tests/fuseaux.py [port] [graine]        (serveur déjà lancé, sa / Test-1234)"""
import datetime as dt, decimal, random, sys, pymssql
from zoneinfo import ZoneInfo
P = int(sys.argv[1]) if len(sys.argv) > 1 else 14330
random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 5)
ok = ko = 0
def bien(n, c, i=''):
    global ok, ko
    if c: ok += 1
    else: ko += 1; print('ÉCHEC', n, str(i)[:600])
k = pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True, charset='UTF-8').cursor()
def q(s):
    k.execute(s)
    while k.description is None and k.nextset(): pass
    return k.fetchall() if k.description else []
def egal(s, x): r = q(s); bien(s[:140], r == x, (r, x))
def refus(s, n):
    try: r = q(s); bien('refus ' + s[:120], False, r)
    except pymssql.Error as e: bien('refus ' + s[:120], e.args[0] == n, (e.args[0], n))
def types(s): return [x[0] for x in q("select system_type_name from sys.dm_exec_describe_first_result_set(N'" + s.replace("'", "''") + "', null, 0)")]
def type_(s, t): r = types(s); bien('type ' + s[:120], r == [t], (r, t))
def nul(s, x): r = q("select is_nullable from sys.dm_exec_describe_first_result_set(N'" + s.replace("'", "''") + "', null, 0)"); bien('nul ' + s[:120], r == [(x,)], (r, x))

# --- fuseaux : l'heure locale d'un instant, puis le décalage d'une heure locale
Z = {'Romance Standard Time': 'Europe/Paris', 'GMT Standard Time': 'Europe/London', 'Eastern Standard Time': 'America/New_York', 'Pacific Standard Time': 'America/Los_Angeles',
     'Tokyo Standard Time': 'Asia/Tokyo', 'India Standard Time': 'Asia/Kolkata', 'AUS Eastern Standard Time': 'Australia/Sydney', 'E. South America Standard Time': 'America/Sao_Paulo',
     'Newfoundland Standard Time': 'America/St_Johns', 'UTC': 'UTC', 'New Zealand Standard Time': 'Pacific/Auckland', 'Lord Howe Standard Time': 'Australia/Lord_Howe'}
for z, py in Z.items():
    ds = [dt.datetime(2008, 1, 1) + dt.timedelta(minutes=random.randrange(0, 60 * 24 * 365 * 22)) for _ in range(60)]
    # autour des changements d'heure de chaque année
    for a in range(2008, 2030):
        t = dt.datetime(a, 1, 1)
        for h in range(0, 8760, 6):
            u, w = t + dt.timedelta(hours=h), t + dt.timedelta(hours=h + 6)
            f = lambda x: x.replace(tzinfo=dt.timezone.utc).astimezone(ZoneInfo(py)).utcoffset()
            if a % 4 == 0 and f(u) != f(w): ds += [u + dt.timedelta(minutes=m) for m in (0, 59, 119, 180, 241, 359)]
    v = ','.join(f"('{d:%Y-%m-%dT%H:%M:%S}')" for d in ds)
    r = q(f"select convert(varchar(33), cast(x as datetime2(0)) at time zone 'UTC' at time zone '{z}', 126) from (values {v}) v(x)")
    for d, (g,) in zip(ds, r):
        x = d.replace(tzinfo=dt.timezone.utc).astimezone(ZoneInfo(py)).isoformat()
        if z == 'UTC': g = g.replace('Z', '+00:00')
        bien(f'{z} {d}', g.replace('Z', '+00:00') == x, (g, x))
egal("select convert(varchar(40), cast('2024-07-14T12:00' as datetime2(0)) at time zone 'Romance Standard Time', 120)", [('2024-07-14 12:00:00 +02:00',)])
egal("select convert(varchar(40), cast('2024-01-14T12:00' as datetime2(0)) at time zone 'Romance Standard Time', 120)", [('2024-01-14 12:00:00 +01:00',)])
refus("select getdate() at time zone 'Paris'", 9820)
refus("select switchoffset(sysdatetimeoffset(), 'x')", 9812)
bien('sys.time_zone_info', q("select count(*) from sys.time_zone_info")[0][0] > 130)
egal("select name, current_utc_offset from sys.time_zone_info where name in ('UTC','Tokyo Standard Time') order by name", [('Tokyo Standard Time', '+09:00'), ('UTC', '+00:00')])

# --- réponses relevées sur SQL Server 2025
type_('select 1.5 as r', 'numeric(2,1)'); type_('select cast(1 as decimal(9,2)) as r', 'decimal(9,2)'); type_('select -2147483648 as r', 'int'); type_('select 2147483648 as r', 'numeric(10,0)')
type_('select scope_identity() as r', 'numeric(38,0)'); type_('select radians(180.0) as r', 'numeric(38,18)')
nul('select radians(180) as r', False); nul('select degrees(1) as r', True); nul("select json_object('a':1) as r", True)
nul('with r(n) as (select 1 union all select n + 1 from r where n < 5) select n from r', True)
egal('select type_name(108), type_name(106)', [('numeric', 'decimal')])
refus('select cast(getdate() as date) + 1', 206)
refus("select cast(cast('2024-01-02' as date) as int)", 529)
for s in ('fz_v', 'fz_c'): q(f'drop view if exists {s}')
q('drop table if exists fz_t'); q('create table fz_t(i int not null, t time(3), d datetime2(2))'); q('insert fz_t(i) values(1),(9)')
q('create view fz_v as select i from fz_t where i > 5 with check option')
refus('insert fz_v values(2)', 550); refus('update fz_v set i = 1', 550); q('insert fz_v values(7)'); q('update fz_v set i = 8 where i = 7'); egal('select i from fz_t order by i', [(1,), (8,), (9,)])
egal("select precision, scale from sys.columns where object_id = object_id('fz_t') and name in ('t','d') order by name", [(22, 2), (12, 3)])
k.execute('declare @n int; select @n = count(*) from fz_t; if @n > 0 select @@rowcount'); bien('IF remet @@rowcount à zéro', k.fetchall() == [(0,)])
k.execute("begin try select 1/0 as a end try begin catch select 5 as b end catch"); a = [x[0] for x in k.description]; l = k.fetchall(); k.nextset(); bien('TRY : le résultat vide précède celui de CATCH', (a, l, k.fetchall()) == (['a'], [], [(5,)]))
q('drop view fz_v'); q('drop table fz_t')
print(ok, 'réussis,', ko, 'échecs'); sys.exit(ko > 0)
