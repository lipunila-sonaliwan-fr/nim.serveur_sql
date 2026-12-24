# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
import pymssql,pytds,datetime,decimal,uuid,sys
P=dict(server='127.0.0.1',port=14330,user='sa',password='Test-1234')
def go(nm,c,ph):
    k=c.cursor()
    k.execute("select @@version v, serverproperty('ProductVersion') p, db_name() d"); print(nm,[str(x)[:60] for x in k.fetchone()])
    k.execute("select count(*) from cache.AXES where xuid="+ph,(491674,)); print('  axes',k.fetchone())
    k.execute("select cast(1 as bit) b, cast(255 as tinyint) t, cast(-5 as smallint) s, cast(-70000 as int) i, cast(9e15 as bigint) g, cast(1.5 as real) r, cast(-2.25e10 as float) f, cast(-12345.678 as decimal(20,5)) d, cast(-12.34 as money) m, cast('2024-02-29 13:05:06.123' as datetime) dt, cast('2024-02-29 13:05:06.1234567' as datetime2) d2, cast('2024-02-29' as date) da, cast('13:05:06' as time(3)) ti, cast('2024-02-29 13:05:06 +02:00' as datetimeoffset) o, cast('3F2504E0-4F89-11D3-9A0C-0305E82C3301' as uniqueidentifier) u, N'é€漢😀' n, 'é€' v, 0x01FF bi, cast(null as int) z, replicate(cast('a' as varchar(max)),9000) x")
    r=k.fetchone(); print('  ',[ (x if len(str(x))<60 else len(x)) for x in r])
    try: k.execute("select 1/0")
    except Exception as e: print('  err',str(e)[:120])
    k.execute("create table #x(a int, b nvarchar(50), c datetime, d decimal(10,3))")
    k.execute(f"insert into #x values({ph},{ph},{ph},{ph})",(1,"l'été",datetime.datetime(2026,12,23,1,2,3),decimal.Decimal('1.250')))
    k.execute("select * from #x"); print('  ',k.fetchall())
    c.rollback(); 
    k.execute("select object_id('tempdb..#x') i, @@trancount t"); print('  apres rollback',k.fetchall())
c=pymssql.connect(P['server'],P['user'],P['password'],'DASHBOARD',port=str(P['port'])); go('pymssql',c,'%s')
c=pytds.connect('127.0.0.1','DASHBOARD','sa','Test-1234',port=14330); go('pytds',c,'%s')
try:
    import mssql_python
    c=mssql_python.connect("Server=127.0.0.1,14330;Database=DASHBOARD;UID=sa;PWD=Test-1234;Encrypt=no;TrustServerCertificate=yes;"); go('mssql-python (Microsoft)',c,'?')
except Exception as e: print('MS',repr(e)[:700])
