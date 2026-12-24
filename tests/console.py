# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Parcours complet de la console dans un terminal émulé."""
import sys,os,time,tempfile;sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
from ecran import *
import pytds
P=sys.argv[1] if len(sys.argv)>1 else '14330';ok=ko=0
def chk(n,b,c=None):
    global ok,ko;print('OK    ' if b else 'ÉCHEC ',n);ok+=bool(b);ko+=not b
    if not b and c: print(c.ecran())
k=pytds.connect('127.0.0.1','master','sa','Test-1234',port=int(P),autocommit=True).cursor()
k.execute("drop database if exists CON; create database CON");k.execute("use CON")
k.execute("create table dbo.Client(id int identity primary key, nom nvarchar(40) not null, ville varchar(20), solde decimal(10,2)); create index ix_ville on dbo.Client(ville)")
k.execute("insert Client(nom,ville,solde) select N'Nom é'+cast(n as varchar(9)), case n%3 when 0 then 'Paris' when 1 then null else 'Lyon' end, n*1.5 from (select top 5000 row_number() over(order by (select 1)) n from sys.all_objects a cross join sys.all_objects b) z")
k.execute("create procedure dbo.total @ville varchar(20) as\nbegin\n  declare @t decimal(12,2), @i int = 0\n  while @i < 3\n  begin\n    set @i += 1\n    select @t = sum(solde) from dbo.Client where ville = @ville and year('20240101') = 2024\n  end\n  select @ville ville, @t total\nend")
B=os.path.join(os.path.dirname(os.path.abspath(__file__)),'../bin/console');d=tempfile.mkdtemp();os.chdir(d)
c=C('-S','127.0.0.1,'+P,'-d','CON')
chk('démarrage, base ouverte dans l\'explorateur',c.attend('Procédures stockées'),c)
c.tape("select id, nom, ville, solde from dbo.Client order by id");c.tape(F['F5'],.2)
chk('résultat, accents et NULL',c.attend('5000 ligne(s)') and 'Nom é1' in c.ecran() and 'NULL' in c.ecran(),c)
c.tape(F['F6']);c.tape('\x1b[1;5F');chk('fin de grille','Nom é5000' in c.ecran(),c)
c.tape('\x13');c.tape('\x15'+'\x7f'*12+'r.csv\r',.4);t=open(d+'/r.csv',encoding='utf-8-sig').read().split('\n');chk('export csv',t[0]=='id;nom;ville;solde' and t[2]=='2;Nom é2;Lyon;3.00' and len(t)==5002)
c.tape('\r');chk('cellule entière','Nom é5000' in c.ecran() or '5000' in c.ecran());c.tape(F['ECHAP'],.4);c.tape(F['ECHAP'],.4)
# saisie assistée
c.tape('\x0e');c.tape("select c. from dbo.Client c");c.tape(F['GAUCHE']*len(' from dbo.Client c'));c.tape('\0',.5)
chk('colonnes proposées pour l\'alias',all(x in c.ecran() for x in('solde','ville','nvarchar')),c)
c.tape('so');c.tape('\t');chk('proposition insérée','select c.solde from dbo.Client c' in c.ecran(),c)
c.tape('\x1a');c.tape('\x1a');c.tape('\x1a');c.tape('\x19');chk('annuler / rétablir','from dbo.Client c' in c.ecran(),c)
# statistiques
c.tape('\x01');c.tape("select ville, count(*) n from dbo.Client where ville = 'Lyon' and upper(nom) like 'NOM%' group by ville");c.tape(F['F7']);c.tape(F['F5'],1)
c.tape('\x1b3',.4);chk('arbre des volumes','Σ lues' in c.ecran() and 'Client' in c.ecran() and 'Hash' in c.ecran() or 'Aggregate' in c.ecran(),c);image(c,'/tmp/e_arbre.png')
c.tape('\x1b4',.4);chk('conseils','non indexable' in c.ecran() or 'Filtre' in c.ecran(),c);c.tape(F['F7'])
# explorateur : ouvrir la procédure et la déboguer avec un point d'arrêt
c.tape(F['F8']);c.tape(F['F8']);c.tape('\x1b[H')
for _ in range(30):
    if '▾ Procédures' in c.ecran(): break
    l=[x for x in c.scr.display if 'Procédures' in x][0];y=c.scr.display.index(l);c.tape(f'\x1b[<0;6;{y+1}M',.2);c.tape(f'\x1b[<0;6;{y+1}m',.2)
chk('dossier ouvert à la souris',c.attend('dbo.total'),c)
y=[i for i,x in enumerate(c.scr.display) if 'dbo.total' in x][0];c.tape(f'\x1b[<0;20;{y+1}M',.3);c.tape('\r',.5)
chk('procédure ouverte en ALTER','ALTER procedure dbo.total' in c.ecran(),c)
c.tape(F['BAS']*6);c.tape(F['F9'],.3);chk("point d'arrêt affiché",'●' in c.ecran())
c.tape('\x0e');c.tape("exec dbo.total 'Lyon'");c.tape(F['aF5'],.6);chk('pause au départ',c.attend('EN PAUSE'),c)
c.tape(F['F5'],.6);chk("arrêt sur le point posé dans l'onglet",c.attend("point d'arrêt — dbo.total, ligne 7"),c);chk('point visible dans la source du débogueur','●' in c.ecran(),c);image(c,'/tmp/e_dbg.png')
c.tape('\x1be');c.tape('select ville, count(*) n from dbo.Client group by ville\r',.6);chk('requête évaluée pendant la pause','1667' in c.ecran() or '1666' in c.ecran(),c)
c.tape('\x1b5');c.tape(F['HAUT']*5);
for _ in range(6):
    l=[x for x in c.scr.display if '@i ' in x and 'int' in x]
    break
y=len(c.scr.display)-1-c.scr.display[::-1].index(l[-1]);c.tape(f'\x1b[<0;40;{y+1}M',.3);c.tape('\r',.3);c.tape('\x7f'*3+'2\r',.6)
chk('variable modifiée à l\'écran',any('@i ' in x and ' 2 ' in x for x in c.scr.display),c)
c.tape(F['F9'] if False else '',.1);c.tape(F['F5'],.6);c.tape(F['F5'],1)
if 'EN PAUSE' in c.ecran(): c.tape(F['F5'],1)
chk('fin du débogage',c.attend('Terminé en'),c);c.tape('\x1b1',.3);chk('résultat de la procédure','Lyon' in c.ecran() and 'total' in c.ecran(),c)
# annulation
c.tape(F['ECHAP'],.3);c.tape('\x01');c.tape("waitfor delay '00:00:30'");c.tape(F['F5'],.6);t=time.time();c.tape(F['ECHAP'],.3);chk('annulation par Échap',c.attend('annulée',5) or c.attend('Terminé',3),c)
c.tape('\x01');c.tape("select 1/0");c.tape(F['F5'],.6);chk('erreur dans Messages',c.attend('Divide by zero'),c)
# petite fenêtre
fcntl.ioctl(c.fd,termios.TIOCSWINSZ,struct.pack('HHHH',20,70,0,0));c.scr.resize(20,70);c.lire(1);chk('fenêtre réduite','Lig' in c.scr.display[19],c)
c.tape('\x11',.4);c.tape(F['BAS']);c.tape('\r',2)
time.sleep(.6)
try: p=os.waitpid(c.pid,os.WNOHANG)
except ChildProcessError: p=(1,0)
chk('sortie propre '+str(p),p[0]!=0 and p[1]==0,c)
r=os.popen(f"SQLNIM_MDP=Test-1234 {B} -S 127.0.0.1,{P} -d CON -Q \"select top 2 id,nom from Client; print 'fin'\"").read();chk('mode texte -Q','Nom é2' in r and 'fin' in r);print(ok,'réussis,',ko,'échecs')
