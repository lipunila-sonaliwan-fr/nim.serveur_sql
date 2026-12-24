# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# faits et hiérarchies synthétiques (mêmes générateurs que le banc DuckDB), envoyés par copie en masse
import sys,time; sys.path.insert(0,'/home/claude/w'); import os; os.chdir('/home/claude/w')
from bench import *; import pytds
con=duckdb.connect(); base(con); synth(con,2,int(sys.argv[1]) if len(sys.argv)>1 else 167149,float(sys.argv[2]) if len(sys.argv)>2 else .05,.1)
c=pytds.connect('127.0.0.1','DASHBOARD','sa','Test-1234',port=14330,autocommit=True); k=c.cursor()
def load(t,cols,q,types):
    k.execute('truncate table '+t); rows=con.execute(q).fetchall(); t0=time.time()
    k.copy_to(table_or_view=t.split('.')[1],schema=t.split('.')[0],columns=[pytds.Column(n,ty) for n,ty in zip(cols,types)],data=rows)
    k.execute('select count(*) from '+t); print(t,k.fetchone()[0],len(rows),round(time.time()-t0,2),'s')
from pytds.tds_types import *
I,B=IntType(),BigIntType()
load('dbo.A3D_VerticalBrand',['NumberID','SonNumberID','outdated','noflyer'],'select NumberID,SonNumberID,false,false from dbo.A3D_VerticalBrand',[I,I,BitType(),BitType()])
load('dbo.A3D_VerticalClientMarket',['ClientNumberID','ConfigNumberID','ClientMarketNumberID','SonNumberID'],'from dbo.A3D_VerticalClientMarket',[I]*4)
load('cubes.CALC_FCT_Distribution_DIM',['fd_t','axes_dim','cube_dim'],'from cubes.CALC_FCT_Distribution_DIM',[I]*3)
load('cache.CUBE_WUX_98_287_5',['A3RetailerNumberID','SupportTypeNumberID','POWUSupportTypeNumberID','Distribution','BrandNumberID','MarketNumberID','PeriodStart','_WU_','_PO_','WUM2'],'select A3RetailerNumberID,SupportTypeNumberID,POWUSupportTypeNumberID,Distribution,BrandNumberID,MarketNumberID,PeriodStart,_WU_,_PO_,coalesce(WUM2,0) from cache.CUBE_WUX_98_287_5',[B,I,I,I,I,I,DateType(),VarBinaryType(28),VarBinaryType(16),B])
