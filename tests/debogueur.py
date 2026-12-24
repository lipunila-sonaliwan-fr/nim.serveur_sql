# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Pas à pas, points d'arrêt, pile, variables, évaluation, erreurs : pilote une session depuis une autre."""
import pytds,threading,time,sys
P=int(sys.argv[1]) if len(sys.argv)>1 else 14330
def con(db='master'): return pytds.connect('127.0.0.1',db,'sa','Test-1234',port=P,autocommit=True,timeout=60)
a=con();ka=a.cursor();b=con();kb=b.cursor();ok=0;ko=0
def chk(n,c,i=''):
    global ok,ko;print('OK    ' if c else 'ÉCHEC ',n,str(i)[:600] if not c else '');ok+=bool(c);ko+=not c
def tout(k,q):
    k.execute(q);r=[]
    while True:
        if k.description: r.append((list(d[0] for d in k.description),k.fetchall()))
        if not k.nextset(): return r
tout(ka,"drop database if exists DBG; create database DBG");ka.execute("use DBG");kb.execute("use DBG")
ka.execute("create table T(i int primary key,v int);create table J(x varchar(50))")
ka.execute("-- commentaire\n\ncreate function dbo.carre(@x int) returns int as\nbegin\n  declare @r int\n  set @r = @x*@x\n  return @r\nend")
ka.execute("create trigger dbo.tg on dbo.T after insert as\nbegin\n  insert J select 'ligne '+cast(i as varchar(9)) from inserted\nend")
ka.execute("create procedure dbo.interne @n int, @s int out as\nbegin\n  create table #w(k int)\n  insert #w values(@n),(@n+1)\n  set @s = dbo.carre(@n)\n  insert T values(@n,@s)\nend")
ka.execute("create procedure dbo.externe as\nbegin\n  declare @i int = 1, @t int\n  while @i <= 3\n  begin\n    exec dbo.interne @i, @t out\n    set @i += 1\n  end\n  select sum(v) total from T\nend")
ka.execute("select @@spid");sp=ka.fetchone()[0]
def etat(att=3000,dep=0):
    r=tout(kb,f"exec sp_debug_etat {sp},{att},{dep}")
    e=dict(zip(r[0][0],r[0][1][0]));e['pile']=r[1][1];e['vars']={(x[0],x[1]):x[3] for x in r[2][1]};e['flux']=r[3][1];e['tables']=r[4][1];e['points']=r[5][1];return e
def cmd(c): kb.execute(f"exec sp_debug_commande {sp},'{c}'")
res=[]
def lance(q):
    def f():
        try: res.append(tout(ka,q))
        except Exception as e: res.append(e)
    res.clear();t=threading.Thread(target=f);t.start();time.sleep(.05);return t
kb.execute(f"exec sp_debug_attacher {sp}")
t=lance("declare @z int = 5\nexec dbo.externe\nprint 'fin'")
e=etat();chk('arrêt à la première instruction',e['Etat']=='pause' and e['Ligne']==1 and e['Module']=='(lot)',e)
cmd('pas');e=etat();chk('pas principal : ligne 2, @z affecté',e['Ligne']==2 and e['vars'][(0,'@z')]=='5',e)
cmd('entrer');e=etat();chk('entrer dans externe',e['Module']=='dbo.externe' and e['Ligne']==3 and len(e['pile'])==2,e)
cmd('pas');e=etat();chk('while',e['Ligne']==4 and e['Texte'].startswith('while @i <= 3') and 'begin' not in e['Texte'],e)
cmd('pas');cmd2=etat();cmd('entrer');e=etat();chk('entrer dans interne : pile à 3 niveaux',[p[1] for p in e['pile']]==['dbo.interne','dbo.externe','(lot)'],e['pile'])
chk('paramètre visible',e['vars'][(0,'@n')]=='1' and e['vars'][(1,'@i')]=='1')
cmd('pas');etat();cmd('pas');e=etat();chk('table temporaire visible',any(x[1]=='#w' and x[2]==2 for x in e['tables']),e['tables'])
r=tout(kb,f"exec sp_debug_evaluer {sp},'select k from #w order by k',0");chk('requête sur #w pendant la pause',r[0][1]==[(1,),(2,)],r)
r=tout(kb,f"exec sp_debug_evaluer {sp},'@n*10+1'");chk('expression',r[0][1][0][0]==11,r)
r=tout(kb,f"exec sp_debug_evaluer {sp},'@i',1");chk("expression dans l'appelant",r[0][1][0][0]==1,r)
cmd('entrer');e=etat();chk('entrer dans la fonction, lignes du texte source',e['Module']=='dbo.carre' and e['Ligne']==6,e)
s=tout(kb,f"exec sp_debug_source {sp},0")[0][1][0][1];chk('source du module',s.split('\n')[5].strip()=='set @r = @x*@x',s)
chk("position de l'instruction",s.encode()[e['Position']:e['Fin']].decode()==e['Texte'],e)
cmd('sortir');e=etat();chk('sortir de la fonction',e['Module']=='dbo.interne' and e['Ligne']==6,e)
cmd('entrer');e=etat();chk('entrer dans le déclencheur',e['Module']=='dbo.tg' and any(x[1]=='inserted' for x in e['tables']),e)
cmd('sortir');e=etat();chk('retour dans externe',e['Module']=='dbo.externe' and e['Ligne']==7,e)
tout(kb,f"exec sp_debug_evaluer {sp},'set @i = 2'");e=etat();chk('variable modifiée',e['vars'][(0,'@i')]=='2',e['vars'])
kb.execute(f"exec sp_debug_point {sp},'dbo.interne',5,'@n = 3'")
cmd('continuer');e=etat();chk("point d'arrêt conditionnel",e['Motif']=="point d'arrêt" and e['vars'][(0,'@n')]=='3',e)
chk('flux tracé',any('insert T' in x[4] and x[6]==1 for x in e['flux']) and e['points'][0][3]==1,(e['flux'],e['points']))
k3=con('DBG').cursor();k3.execute("select count(*) from J");chk('les autres sessions travaillent pendant la pause',k3.fetchone()[0]>=1)
cmd('continuer');t.join(5);chk('résultat final',not t.is_alive() and res[0][-1][1]==[(10,)],res)
kb.execute(f"exec sp_debug_attacher {sp},'continuer'")
t=lance("begin try\n select 1/0\nend try begin catch print error_message() end catch");e=etat();chk('arrêt sur erreur',e['Motif']=='erreur' and '8134' in e['Erreur'] and e['Ligne']==2,e)
cmd('continuer');t.join(5)
t=lance("declare @i int=0 while 1=1 set @i+=1");time.sleep(.2);cmd('pause');e=etat();chk('pause demandée dans une boucle',e['Etat']=='pause' and int(e['vars'][(0,'@i')])>10,e)
cmd('arreter');t.join(5);chk('arrêt',not t.is_alive())
kb.execute(f"exec sp_debug_attacher {sp}");t=lance("select 1 a");e=etat();b.close();t.join(5);chk('contrôleur parti : la session reprend',not t.is_alive() and res[0][0][1]==[(1,)],res)
print(ok,'réussis,',ko,'échecs')
