# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Les 22 requêtes de TPC-H : temps écoulé et temps de processeur du serveur, réponses comparées à DuckDB.
Ce n'est pas un résultat TPC officiel. Données : pip install tpchgen-cli duckdb pymssql.
python3 tests/tpch.py [échelle] [bin/serveur] [options du serveur...]"""
import atexit, decimal, os, re, subprocess, sys, tempfile, time, pymssql, duckdb
SF = sys.argv[1] if len(sys.argv) > 1 else '1'; X = os.path.abspath(sys.argv[2] if len(sys.argv) > 2 else 'bin/serveur'); OPT = sys.argv[3:]
D = os.environ.get('TPCH', '/tmp/tpch') + '/sf' + SF; P = 14396
if not os.path.exists(D + '/imp/lineitem.parquet'):
    os.makedirs(D + '/imp', exist_ok=True); subprocess.run(['tpchgen-cli', 'parquet', '-s', SF, '--output-dir=' + D + '/imp'], check=True)
C, V = 'char', 'varchar'; M = 'decimal(15,2)'
T = {'region': 'r_regionkey int,r_name char(25),r_comment varchar(152)|r_regionkey', 'nation': 'n_nationkey int,n_name char(25),n_regionkey int,n_comment varchar(152)|n_nationkey',
     'part': f'p_partkey bigint,p_name varchar(55),p_mfgr char(25),p_brand char(10),p_type varchar(25),p_size int,p_container char(10),p_retailprice {M},p_comment varchar(23)|p_partkey',
     'supplier': f's_suppkey bigint,s_name char(25),s_address varchar(40),s_nationkey int,s_phone char(15),s_acctbal {M},s_comment varchar(101)|s_suppkey',
     'partsupp': f'ps_partkey bigint,ps_suppkey bigint,ps_availqty bigint,ps_supplycost {M},ps_comment varchar(199)|ps_partkey,ps_suppkey',
     'customer': f'c_custkey bigint,c_name varchar(25),c_address varchar(40),c_nationkey int,c_phone char(15),c_acctbal {M},c_mktsegment char(10),c_comment varchar(117)|c_custkey',
     'orders': f'o_orderkey bigint,o_custkey bigint,o_orderstatus char(1),o_totalprice {M},o_orderdate date,o_orderpriority char(15),o_clerk char(15),o_shippriority int,o_comment varchar(79)|o_orderkey',
     'lineitem': f'l_orderkey bigint,l_partkey bigint,l_suppkey bigint,l_linenumber bigint,l_quantity {M},l_extendedprice {M},l_discount {M},l_tax {M},l_returnflag char(1),l_linestatus char(1),l_shipdate date,l_commitdate date,l_receiptdate date,l_shipinstruct char(25),l_shipmode char(10),l_comment varchar(44)|l_orderkey,l_linenumber'}
R = 'l_extendedprice*(1-l_discount)'
Q = {1: f"select l_returnflag,l_linestatus,sum(l_quantity),sum(l_extendedprice),sum({R}),sum({R}*(1+l_tax)),avg(l_quantity),avg(l_extendedprice),avg(l_discount),count(*) from lineitem where l_shipdate<='1998-09-02' group by l_returnflag,l_linestatus order by l_returnflag,l_linestatus",
2: "select top 100 s_acctbal,s_name,n_name,p_partkey,p_mfgr,s_address,s_phone,s_comment from part,supplier,partsupp,nation,region where p_partkey=ps_partkey and s_suppkey=ps_suppkey and p_size=15 and p_type like '%BRASS' and s_nationkey=n_nationkey and n_regionkey=r_regionkey and r_name='EUROPE' and ps_supplycost=(select min(ps_supplycost) from partsupp,supplier,nation,region where p_partkey=ps_partkey and s_suppkey=ps_suppkey and s_nationkey=n_nationkey and n_regionkey=r_regionkey and r_name='EUROPE') order by s_acctbal desc,n_name,s_name,p_partkey",
3: f"select top 10 l_orderkey,sum({R}) revenue,o_orderdate,o_shippriority from customer,orders,lineitem where c_mktsegment='BUILDING' and c_custkey=o_custkey and l_orderkey=o_orderkey and o_orderdate<'1995-03-15' and l_shipdate>'1995-03-15' group by l_orderkey,o_orderdate,o_shippriority order by revenue desc,o_orderdate",
4: "select o_orderpriority,count(*) from orders where o_orderdate>='1993-07-01' and o_orderdate<'1993-10-01' and exists(select * from lineitem where l_orderkey=o_orderkey and l_commitdate<l_receiptdate) group by o_orderpriority order by o_orderpriority",
5: f"select n_name,sum({R}) revenue from customer,orders,lineitem,supplier,nation,region where c_custkey=o_custkey and l_orderkey=o_orderkey and l_suppkey=s_suppkey and c_nationkey=s_nationkey and s_nationkey=n_nationkey and n_regionkey=r_regionkey and r_name='ASIA' and o_orderdate>='1994-01-01' and o_orderdate<'1995-01-01' group by n_name order by revenue desc",
6: "select sum(l_extendedprice*l_discount) from lineitem where l_shipdate>='1994-01-01' and l_shipdate<'1995-01-01' and l_discount between .05 and .07 and l_quantity<24",
7: f"select supp_nation,cust_nation,l_year,sum(volume) from (select n1.n_name supp_nation,n2.n_name cust_nation,year(l_shipdate) l_year,{R} volume from supplier,lineitem,orders,customer,nation n1,nation n2 where s_suppkey=l_suppkey and o_orderkey=l_orderkey and c_custkey=o_custkey and s_nationkey=n1.n_nationkey and c_nationkey=n2.n_nationkey and ((n1.n_name='FRANCE' and n2.n_name='GERMANY') or (n1.n_name='GERMANY' and n2.n_name='FRANCE')) and l_shipdate between '1995-01-01' and '1996-12-31') s group by supp_nation,cust_nation,l_year order by supp_nation,cust_nation,l_year",
8: f"select o_year,sum(case when nation='BRAZIL' then volume else 0 end)/sum(volume) from (select year(o_orderdate) o_year,{R} volume,n2.n_name nation from part,supplier,lineitem,orders,customer,nation n1,nation n2,region where p_partkey=l_partkey and s_suppkey=l_suppkey and l_orderkey=o_orderkey and o_custkey=c_custkey and c_nationkey=n1.n_nationkey and n1.n_regionkey=r_regionkey and r_name='AMERICA' and s_nationkey=n2.n_nationkey and o_orderdate between '1995-01-01' and '1996-12-31' and p_type='ECONOMY ANODIZED STEEL') a group by o_year order by o_year",
9: f"select nation,o_year,sum(amount) from (select n_name nation,year(o_orderdate) o_year,{R}-ps_supplycost*l_quantity amount from part,supplier,lineitem,partsupp,orders,nation where s_suppkey=l_suppkey and ps_suppkey=l_suppkey and ps_partkey=l_partkey and p_partkey=l_partkey and o_orderkey=l_orderkey and s_nationkey=n_nationkey and p_name like '%green%') p group by nation,o_year order by nation,o_year desc",
10: f"select top 20 c_custkey,c_name,sum({R}) revenue,c_acctbal,n_name,c_address,c_phone,c_comment from customer,orders,lineitem,nation where c_custkey=o_custkey and l_orderkey=o_orderkey and o_orderdate>='1993-10-01' and o_orderdate<'1994-01-01' and l_returnflag='R' and c_nationkey=n_nationkey group by c_custkey,c_name,c_acctbal,c_phone,n_name,c_address,c_comment order by revenue desc",
11: "select ps_partkey,sum(ps_supplycost*ps_availqty) v from partsupp,supplier,nation where ps_suppkey=s_suppkey and s_nationkey=n_nationkey and n_name='GERMANY' group by ps_partkey having sum(ps_supplycost*ps_availqty)>(select sum(ps_supplycost*ps_availqty)*@FR from partsupp,supplier,nation where ps_suppkey=s_suppkey and s_nationkey=n_nationkey and n_name='GERMANY') order by v desc,ps_partkey",
12: "select l_shipmode,sum(case when o_orderpriority='1-URGENT' or o_orderpriority='2-HIGH' then 1 else 0 end),sum(case when o_orderpriority<>'1-URGENT' and o_orderpriority<>'2-HIGH' then 1 else 0 end) from orders,lineitem where o_orderkey=l_orderkey and l_shipmode in('MAIL','SHIP') and l_commitdate<l_receiptdate and l_shipdate<l_commitdate and l_receiptdate>='1994-01-01' and l_receiptdate<'1995-01-01' group by l_shipmode order by l_shipmode",
13: "select c_count,count(*) custdist from (select c_custkey,count(o_orderkey) c_count from customer left join orders on c_custkey=o_custkey and o_comment not like '%special%requests%' group by c_custkey) c group by c_count order by custdist desc,c_count desc",
14: f"select 100.00*sum(case when p_type like 'PROMO%' then {R} else 0 end)/sum({R}) from lineitem,part where l_partkey=p_partkey and l_shipdate>='1995-09-01' and l_shipdate<'1995-10-01'",
15: f"with revenue as (select l_suppkey supplier_no,sum({R}) total_revenue from lineitem where l_shipdate>='1996-01-01' and l_shipdate<'1996-04-01' group by l_suppkey) select s_suppkey,s_name,s_address,s_phone,total_revenue from supplier,revenue where s_suppkey=supplier_no and total_revenue=(select max(total_revenue) from revenue) order by s_suppkey",
16: "select p_brand,p_type,p_size,count(distinct ps_suppkey) n from partsupp,part where p_partkey=ps_partkey and p_brand<>'Brand#45' and p_type not like 'MEDIUM POLISHED%' and p_size in(49,14,23,45,19,3,36,9) and ps_suppkey not in(select s_suppkey from supplier where s_comment like '%Customer%Complaints%') group by p_brand,p_type,p_size order by n desc,p_brand,p_type,p_size",
17: "select sum(l_extendedprice)/7.0 from lineitem,part where p_partkey=l_partkey and p_brand='Brand#23' and p_container='MED BOX' and l_quantity<(select 0.2*avg(l_quantity) from lineitem where l_partkey=p_partkey)",
18: "select top 100 c_name,c_custkey,o_orderkey,o_orderdate,o_totalprice,sum(l_quantity) from customer,orders,lineitem where o_orderkey in(select l_orderkey from lineitem group by l_orderkey having sum(l_quantity)>300) and c_custkey=o_custkey and o_orderkey=l_orderkey group by c_name,c_custkey,o_orderkey,o_orderdate,o_totalprice order by o_totalprice desc,o_orderdate",
19: f"select sum({R}) from lineitem,part where (p_partkey=l_partkey and p_brand='Brand#12' and p_container in('SM CASE','SM BOX','SM PACK','SM PKG') and l_quantity>=1 and l_quantity<=11 and p_size between 1 and 5 and l_shipmode in('AIR','AIR REG') and l_shipinstruct='DELIVER IN PERSON') or (p_partkey=l_partkey and p_brand='Brand#23' and p_container in('MED BAG','MED BOX','MED PKG','MED PACK') and l_quantity>=10 and l_quantity<=20 and p_size between 1 and 10 and l_shipmode in('AIR','AIR REG') and l_shipinstruct='DELIVER IN PERSON') or (p_partkey=l_partkey and p_brand='Brand#34' and p_container in('LG CASE','LG BOX','LG PACK','LG PKG') and l_quantity>=20 and l_quantity<=30 and p_size between 1 and 15 and l_shipmode in('AIR','AIR REG') and l_shipinstruct='DELIVER IN PERSON')",
20: "select s_name,s_address from supplier,nation where s_suppkey in(select ps_suppkey from partsupp where ps_partkey in(select p_partkey from part where p_name like 'forest%') and ps_availqty>(select 0.5*sum(l_quantity) from lineitem where l_partkey=ps_partkey and l_suppkey=ps_suppkey and l_shipdate>='1994-01-01' and l_shipdate<'1995-01-01')) and s_nationkey=n_nationkey and n_name='CANADA' order by s_name",
21: "select top 100 s_name,count(*) numwait from supplier,lineitem l1,orders,nation where s_suppkey=l1.l_suppkey and o_orderkey=l1.l_orderkey and o_orderstatus='F' and l1.l_receiptdate>l1.l_commitdate and exists(select * from lineitem l2 where l2.l_orderkey=l1.l_orderkey and l2.l_suppkey<>l1.l_suppkey) and not exists(select * from lineitem l3 where l3.l_orderkey=l1.l_orderkey and l3.l_suppkey<>l1.l_suppkey and l3.l_receiptdate>l3.l_commitdate) and s_nationkey=n_nationkey and n_name='SAUDI ARABIA' group by s_name order by numwait desc,s_name",
22: "select cntrycode,count(*),sum(c_acctbal) from (select substring(c_phone,1,2) cntrycode,c_acctbal from customer where substring(c_phone,1,2) in('13','31','23','29','30','18','17') and c_acctbal>(select avg(c_acctbal) from customer where c_acctbal>0.00 and substring(c_phone,1,2) in('13','31','23','29','30','18','17')) and not exists(select * from orders where o_custkey=c_custkey)) s group by cntrycode order by cntrycode"}
Q[11] = Q[11].replace('@FR', f'{0.0001 / float(SF):.10f}')
def lance():
    w = subprocess.Popen([X, f'--dossier={D}/d', '--mot_de_passe=Test-1234', f'--port={P}', f'--dossier_imports={D}/imp', *OPT], stdout=subprocess.DEVNULL); atexit.register(w.kill)
    for _ in range(600):
        try: return w, pymssql.connect(server='127.0.0.1', port=P, user='sa', password='Test-1234', autocommit=True).cursor()
        except Exception: time.sleep(.1)
def cpu(w): s = open(f'/proc/{w.pid}/stat').read().rsplit(')', 1)[1].split(); return (int(s[11]) + int(s[12])) / os.sysconf('SC_CLK_TCK')
def pic(w): return int(re.search(r'VmHWM:\s+(\d+)', open(f'/proc/{w.pid}/status').read())[1]) >> 10
# DuckDB d'abord, dans un processus à part : sa mémoire est rendue avant que le serveur ne démarre
qs = [int(x) for x in os.environ.get('QUI', '').split(',') if x] or list(Q)
def temoin():
    k = duckdb.connect(); k.execute('set threads=' + os.environ.get('FILS', str(os.cpu_count())))
    for n in T: k.execute(f"create table {n} as select * from '{D}/imp/{n}.parquet'")
    o = {}
    for n in qs:
        x = re.sub(r'^(.*?)select top (\d+) (.*)$', r'\1select \3 limit \2', Q[n], flags=re.S); b = []
        for _ in range(3): t = time.time(); att = k.execute(x).fetchall(); b.append(time.time() - t)
        o[n] = (min(b), att)
    pickle.dump(o, open(D + '/temoin', 'wb'))
import multiprocessing, pickle
temoins = pickle.load(open(D + '/temoin', 'rb')) if os.environ.get('GARDE') and os.path.exists(D + '/temoin') else {}
if not all(n in temoins for n in qs): m = multiprocessing.get_context('fork').Process(target=temoin); m.start(); m.join(); temoins = pickle.load(open(D + '/temoin', 'rb'))
neuf = not os.path.exists(D + '/d'); w, c = lance(); t0 = time.time()
if neuf:
    for n, d in T.items():
        l, k = d.split('|'); c.execute(f"create table {n}({','.join(x + ' not null' for x in re.split(r',(?=[a-z])', l))}, constraint pk_{n} primary key({k}))")
        t = time.time(); c.execute(f"bulk insert {n} from '{n}.parquet' with (format='parquet')"); print(f'  {n:10s} chargée en {time.time() - t:6.1f} s', flush=True)
    c.execute('checkpoint'); print(f'  chargement complet : {time.time() - t0:.0f} s, donnees.sdb {os.path.getsize(D + "/d/donnees.sdb") >> 20} Mo')
def forme(r): return [[None if x is None else x.strip() if isinstance(x, str) else float(x) if isinstance(x, (int, float, decimal.Decimal)) else str(x) for x in l] for l in r]
def pareil(a, b): return len(a) == len(b) and all(x == y or isinstance(x, float) and isinstance(y, float) and abs(x - y) <= 1e-4 + 1e-6 * max(abs(x), abs(y)) for l, m in zip(a, b) for x, y in zip(l, m))
tot = [0, 0, 0, 0]; faux = 0
print(' Q   écoulé s  processeur s   DuckDB s  réponse')
for n in qs:
    t = time.time(); u = cpu(w); c.execute(Q[n]); r = c.fetchall(); e1, p1 = time.time() - t, cpu(w) - u
    for _ in range(int(os.environ.get('REP', 2))): t = time.time(); u = cpu(w); c.execute(Q[n]); c.fetchall(); e, p = time.time() - t, cpu(w) - u; e1, p1 = min((e1, p1), (e, p))
    b, att = temoins[n]
    bon = pareil(forme(r), forme(att)); faux += not bon
    tot = [tot[0] + e1, tot[1] + p1, tot[2] + b, 0]; print(f'{n:2d} {e1:10.3f} {p1:13.2f} {b:10.3f}  {"juste" if bon else "FAUX " + str(r[:2])[:150] + " / " + str(att[:2])[:150]}', flush=True)
print(f'total {tot[0]:7.2f} {tot[1]:13.2f} {tot[2]:10.3f}  {faux} fausses ; mémoire au plus fort {pic(w)} Mo')
