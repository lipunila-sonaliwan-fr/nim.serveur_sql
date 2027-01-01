# Ce que les pilotes et outils de Microsoft (JDBC, SqlClient, ODBC, SMO) attendent du serveur, et des valeurs publiées de SQL Server.
# Serveur attendu sur 127.0.0.1,14330 (sa / Test-1234).
import pymssql, sys, decimal, datetime
D = decimal.Decimal
def con(**k): return pymssql.connect("127.0.0.1", "sa", "Test-1234", port=14330, autocommit=True, **k)
c = con(); q = c.cursor(); ok = ko = 0
def dit(n, b, x=""):
    global ok, ko
    if b: ok += 1
    else: ko += 1; print("ÉCHEC", n, x)
def tout(s, k=None):
    k = k or q; k.execute(s); r = []
    while True:
        if k.description: r += k.fetchall()
        if not k.nextset(): return r
def val(s, att):
    try: r = tout("select " + s)[0][0]
    except pymssql.Error as e: r = e.args[0] if isinstance(e.args[0], int) else e.args
    dit(s, r == att, (r, att))
def egal(s, att):
    try: r = tout(s)
    except pymssql.Error as e: r = str(e)[:160]
    dit(s[:90], r == att, (r, att))
def erreur(s, n):
    try: r = tout(s); dit(s[:90], False, r)
    except pymssql.Error as e: dit(s[:90], e.args[0] == n, e.args)
tout("if db_id('pil') is not null drop database pil; create database pil"); tout("use pil")
for s, a in [("rand(1)", 0.7135919932129235), ("rand(2)", 0.7136106261841817), ("rand(100)", 0.7154366573674853), ("binary_checksum('abc')", 26435), ("binary_checksum('ABC')", 17763),
    ("cast(1.5 as varbinary(20))", bytes.fromhex("020100010F000000")), ("cast(0x020100010F000000 as decimal(2,1))", D("1.5")), ("cast($1 as varbinary(8))", bytes.fromhex("0000000000002710")),
    ("cast(cast('2024-05-06' as date) as varbinary(8))", bytes.fromhex("c3460b")), ("cast(cast(cast('2024-05-06T07:08:09.123' as datetime) as varbinary(8)) as datetime)", datetime.datetime(2024, 5, 6, 7, 8, 9, 123000)),
    ("convert(varchar(40), cast(cast(cast('2024-05-06 07:08:09.1234567 +02:00' as datetimeoffset) as varbinary(20)) as datetimeoffset))", "2024-05-06 07:08:09.1234567 +02:00"),
    ("convert(varchar(20), $1234567.891, 1)", "1,234,567.89"), ("convert(varchar(20), -$123.4, 1)", "-123.40"), ("convert(varchar(30), 1234567.891e0, 1)", "1.2345679e+006"),
    ("convert(varchar(40), cast('2024-05-06T17:08:09' as datetime), 6)", "06 May 24"), ("convert(varchar(40), cast('2024-05-06T17:08:09' as datetime), 7)", "May 06, 24"), ("convert(varchar(40), cast('2024-05-06T17:08:09' as datetime), 22)", "05/06/24  5:08:09 PM"),
    ("convert(varchar(40), getdate(), 99)", 281), ("datename(tz, cast('2024-05-06 00:00 +02:00' as datetimeoffset))", "+02:00"), ("datename(tz, cast('2024-05-06 +02:00' as datetimeoffset))", 241), ("radians(180)", 3), ("degrees(1)", 57), ("round(748.58, -3)", 8115), ("translate('abc','ab','x')", 9828),
    ("acos(2)", 3623), ("datalength(replicate('x', 9000))", 8000), ("case when 'abc ' like 'abc' then 1 else 0 end", 1), ("case when N'abc ' like N'abc' then 1 else 0 end", 0), ("formatmessage('%x %X', 255, 255)", "ff FF"),
    ("cast('2024-05-06T07:08:09.1234567' as datetime)", 241), ("cast(cast('2024-05-06T07:08:29.999' as datetime) as smalldatetime)", datetime.datetime(2024, 5, 6, 7, 9)), ("dateadd(day, 1, cast('01:00' as time))", 9810), ("cast(40000 as smallint)", 220), ("cast(1e10 as int)", 232),
    ("len(0x010200)", 3), ("~cast(1 as bit)", False), ("{fn ucase('ab')}", "AB"), ("{d '2024-05-06'}", datetime.datetime(2024, 5, 6)), ("cast(sessionproperty('ANSI_NULLS') as int)", 1), ("cast(sql_variant_property(cast(N'é' as sql_variant),'BaseType') as varchar(20))", "nvarchar")]: val(s, a)
egal("select id, v from (values(1,null)) t(id, v) for xml raw, elements xsinil", [('<row xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><id>1</id><v xsi:nil="true"/></row>',)])
egal("begin try throw 50001, 'x', 3 end try begin catch select error_state() end catch", [(3,)])
egal("select count(*), max(number) from master..spt_values where type = 'P'", [(2048, 2047)])
# catalogue
tout("create table pa(a int not null primary key, b int, s varchar(10) default 'z', c as a + b, constraint ck check(b > 0 and a between 1 and 5 or b in (7, 8)))")
tout("create table fi(i int identity primary key, a int constraint fk references pa(a) on delete cascade)")
egal("select definition from sys.check_constraints", [("([b]>(0) AND [a]>=(1) AND [a]<=(5) OR [b]=(8) OR [b]=(7))",)])
egal("select definition from sys.computed_columns", [("([a]+[b])",)]); egal("select definition from sys.default_constraints", [("('z')",)])
egal("select constraint_name, delete_rule from information_schema.referential_constraints", [("fk", "CASCADE")])
egal("select name, system_type_name, is_nullable from sys.dm_exec_describe_first_result_set(N'select a, s from pa where a = @p', N'@p int', 0)", [("a", "int", False), ("s", "varchar(10)", True)])
tout("create table sp(i int, z int sparse, v sql_variant); insert sp values(1, null, cast('2024-05-06' as date))"); egal("select name from sys.columns where is_sparse = 1", [("z",)]); egal("select cast(v as varchar(20)) from sp", [("2024-05-06",)])
egal("select error_number from sys.dm_exec_describe_first_result_set(N'select zz from pa', null, 0)", [(207,)])
dit("sp_columns", len(tout("exec sp_columns 'pa'")) == 4); dit("sp_pkeys", tout("exec sp_pkeys 'pa'")[0][3] == "a"); dit("sp_fkeys", tout("exec sp_fkeys 'pa'")[0][6:8] == ("fi", "a"))
dit("sp_tablecollations_100", [r[1] for r in tout("exec sp_tablecollations_100 '[dbo].[pa]'") if r[2]] == ["s"]); dit("sp_columns_managed", len(tout("exec sys.sp_columns_managed null, null, 'pa', null, 0")) == 4)
tout("exec sp_addextendedproperty N'MS_Description', N'la table', N'SCHEMA', N'dbo', N'TABLE', N'pa'"); egal("select cast(value as nvarchar(20)) from sys.extended_properties", [("la table",)])
# erreurs
tout("create unique index ux on pa(s)"); tout("insert pa values(1, 1, 'q')"); erreur("insert pa values(2, 1, 'q')", 2601); erreur("insert pa values(1, 1, 'r')", 2627); erreur("alter table pa alter column s int", 5074)
# procédures temporaires, options, transactions implicites
tout("create procedure #t @v int as select @v * 2"); egal("exec #t 4", [(8,)]); k2 = con(database="pil").cursor()
try: tout("exec #t 4", k2); dit("procédure temporaire privée", False)
except pymssql.Error as e: dit("procédure temporaire privée", e.args[0] == 2812)
tout("exec sp_executesql N'set nocount on; set fmtonly on'"); egal("select 1", [(1,)]); q.execute("insert pa(a, b, s) values(3, 1, 'w')"); dit("NOCOUNT rétabli", q.rowcount == 1, q.rowcount)
tout("set implicit_transactions on"); egal("select count(*) from pa", [(2,)]); egal("select @@trancount", [(1,)]); tout("rollback; set implicit_transactions off")
# guillemets, colonnes réunies, pages de codes, options de base
tout("set quoted_identifier off"); egal('select "l\'eau" x', [("l'eau",)]); tout('create procedure pq as select "bonjour" m'); erreur('create table zz(a varchar(5) default "x")', 1934); tout("set quoted_identifier on"); egal("exec pq", [("bonjour",)]); erreur('select "abc"', 207)
tout("create table cs(id int primary key, a int sparse, b varchar(20) sparse, d date sparse, c xml column_set for all_sparse_columns)"); tout("insert cs(id, a, b) values(1, 5, 'x<y'); insert cs(id, c) values(2, '<b>via</b><d>2024-05-06</d>'); insert cs values(3, null)")
egal("select * from cs", [(1, "<a>5</a><b>x&lt;y</b>"), (2, "<b>via</b><d>2024-05-06</d>"), (3, None)]); tout("update cs set c = '<a>7</a>' where id = 1"); egal("select a, b from cs where id = 1", [(7, None)])
tout("create table pg(r varchar(20) collate Cyrillic_General_CI_AS, j varchar(20) collate Japanese_CI_AS, l varchar(20) collate French_CI_AS)"); tout("insert pg values(N'Привет', N'日本', N'Łódź')")
egal("select r, j, l from pg", [("Привет", "日本", "Lódz")]); egal("select cast(r as varbinary(20)), datalength(j), ascii(r) from pg", [(bytes.fromhex("cff0e8e2e5f2"), 4, 207)]); egal("select count(*) from pg where r = N'привет'", [(1,)])
tout("alter database scoped configuration set maxdop = 2; create sequence sq as bigint start with 1 minvalue -9223372036854775808"); egal("select next value for sq", [(1,)]); egal("select type_desc from sys.database_files order by file_id", [("ROWS",), ("LOG",)])
egal("select sum(cast(v as int)) from (values('1'), ('2')) t(v)", [(3,)])
# La première demande de SSMS (ServerInformation de SMO) : une seule valeur nulle et la connexion échoue
r = tout("""declare @edition sysname = cast(serverproperty(N'EDITION') as sysname);
select case when @edition = N'SQL Azure' then 2 else 1 end, serverproperty('engineedition'), serverproperty('productversion'), @@microsoftversion, convert(bigint, serverproperty(N'EditionID')), serverproperty('collation');
select host_platform from sys.dm_os_host_info; select cast(connectionproperty('net_transport') as nvarchar(40))""")
dit("connexion de SSMS", len(r) == 3 and all(v is not None for l in r for v in l) and r[0][4] == 1804890536, r)
for p in "BuildClrVersion CollationID ComparisonStyle ErrorLogFileName HadrManagerStatus InstanceDefaultDataPath InstanceDefaultLogPath PathSeparator ResourceLastUpdateDateTime SqlCharSet SqlCharSetName SqlSortOrder SqlSortOrderName".split(): egal("select case when serverproperty('" + p + "') is null then 0 else 1 end", [(1,)])
for p in "client_net_address local_tcp_port physical_net_transport".split(): egal("select case when connectionproperty('" + p + "') is null then 0 else 1 end", [(1,)])
egal("select count(is_inlineable) - count(*), count(inline_type) - count(*) from sys.all_sql_modules", [(0, 0)]); egal("select count(sharding_col_id) from sys.external_tables", [(0,)])
egal("select count(*) from sys.dm_os_memory_nodes m join sys.dm_os_nodes n on n.memory_node_id = m.memory_node_id cross join sys.dm_os_sys_info i where i.affinity_type = 2", [(1,)])
egal("select system_type_name from sys.dm_exec_describe_first_result_set(N'select mirroring_failover_lsn from sys.database_mirroring', null, 0)", [("numeric(25,0)",)])
tout("use master; drop database pil"); print(ok, "réussis,", ko, "échecs"); sys.exit(ko > 0)
