# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
import pytds,time,sys
c=pytds.connect('127.0.0.1','DASHBOARD','sa','Test-1234',port=14330,autocommit=True,timeout=600); k=c.cursor()
def script(f):
    import re
    for b in re.split(r'(?im)^\s*go\s*$',open(f,encoding='utf-8-sig').read()):
        if b.strip(): k.execute(b)
for f in('CUBE_491674_create_opt.sql','CUBE_create_opt.sql'): script('/home/claude/w/livraison/'+f)
t=time.time(); k.execute("exec [cache].[CUBE_491674_create]"); 
while k.nextset(): pass
print('original',round(time.time()-t,2)); k.execute("drop table if exists dbo.orig; select * into dbo.orig from cache.CUBE_491674")
t=time.time(); k.execute("exec [cache].[CUBE_491674_create_opt]"); 
while k.nextset(): pass
print('optimisée',round(time.time()-t,2))
C="SupportType,OperationType,Market,Distribution,Brand,Retailer,Period,Wu_C,WuM2_C,I8,I9"
k.execute(f"select (select count(*) from dbo.orig),(select count(*) from cache.CUBE_491674),(select count(*) from (select {C} from dbo.orig except select {C} from cache.CUBE_491674) a),(select count(*) from (select {C} from cache.CUBE_491674 except select {C} from dbo.orig) a),(select count(*) from dbo.orig where Wu_C<>0)"); print('lignes orig/opt, écarts, non vides',k.fetchone())
# le générateur, exécuté pour de vrai
k.execute("exec [cubes].[CUBE_create_opt] @xuid=491674")
k.execute(f"select count(*) from (select {C} from dbo.orig except select {C} from cache.CUBE_491674) a"); print('générateur : écarts',k.fetchone())
k.execute("exec [cubes].[CUBE_create_opt] @xuid=488105, @executer=0"); k.execute("select object_id('cache.CUBE_488105_create_opt')"); print('488105',k.fetchone())
