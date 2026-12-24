# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Tris, jointures et agrégats débordant sur disque dans plusieurs sessions simultanées, mêmes noms de tables temporaires."""
import pytds,threading,sys,glob
P=int(sys.argv[1]) if len(sys.argv)>1 else 14330;err=[]
def f(g):
    try:
        k=pytds.connect('127.0.0.1','master','sa','Test-1234',port=P,autocommit=True,timeout=200).cursor()
        for t in range(3):
            n=20000+g*3000
            k.execute(f"set nocount on;drop table if exists #a,#b;select top {n} row_number() over(order by (select 1)) i,replicate(char(65+{g}),40) s into #a from (select top 300 1 x from sys.all_objects) a cross join (select top 300 1 x from sys.all_objects) b;select i*11%{n} i,s,i j into #b from #a;create index ib on #b(j)")
            k.execute("select count(*),sum(cast(a.i as bigint)),min(a.s+b.s) from #a a join #b b on a.i=b.i");r=k.fetchone()
            k.execute("select a.i,b.j from #a a join #b b on a.i=b.i order by b.s,b.i desc,b.j");l=k.fetchall()
            assert r[0]==len(l) and r[1]==sum(x[0] for x in l) and r[2]==chr(65+g)*80 and [x[0] for x in l]==sorted((x[0] for x in l),reverse=True),(g,r,len(l))
            k.execute("select count(*) from (select s,i%5000 z,count(*) c,count(distinct i) d from #b group by s,i%5000) q where c=d");assert k.fetchone()[0]>0
    except Exception as e:err.append((g,repr(e)[:300]))
ts=[threading.Thread(target=f,args=(g,)) for g in range(6)]
for t in ts:t.start()
for t in ts:t.join()
k=pytds.connect('127.0.0.1','master','sa','Test-1234',port=P).cursor();k.execute("exec sp_atlas_stockage");print('6 sessions :',err or 'résultats exacts',k.fetchall()[0][-1],'Ko temporaires')
