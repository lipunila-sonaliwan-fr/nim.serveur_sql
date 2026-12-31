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
# explorateur : objets nouveaux, menus, F2
k.execute("create table dbo.Livre(id int primary key, titre nvarchar(80), texte nvarchar(max)); insert Livre values(1,N'Le chat noir',N'un chat et un chien'),(2,N'Le jardin',N'un arbre')")
k.execute("create lucene index lxl on dbo.Livre(id,titre,texte)");k.execute("create synonym dbo.Ouvrage for dbo.Livre")
k.execute("create xml schema collection dbo.Bon as N'<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"bon\"><xs:complexType><xs:attribute name=\"n\" type=\"xs:int\"/></xs:complexType></xs:element></xs:schema>'")
k.execute("create trigger garde on database for drop_table as print 'non'")
def ligne(t): return next((i for i,x in enumerate(c.scr.display) if x[:32].strip(' ▸▾').startswith(t)),-1)
def expl():
    if '127.0.0.1,'+P not in c.scr.display[1][:32]: c.tape(F['F8'],.3)
    c.tape('\x1b[<0;25;2M',.2)
    if '▾' not in c.scr.display[1][:4]: c.tape(F['DROITE'],.3)
def va(t):
    """curseur de l'explorateur sur un nœud"""
    expl();c.tape('\x1b[H',.2)
    for _ in range(80):
        y=ligne(t)
        if y>=0: c.tape(f'\x1b[<0;25;{y+1}M',.3);return True
        c.tape(F['BAS']*3,.1)
    return False
expl();c.tape('\x1b[H'+F['F5'],.6);va('CON');c.tape(F['F5'],.6)
chk('dossiers de la base',all(ligne(x)>=0 for x in('Synonymes','Schémas XML','Index Lucene','Déclencheurs de la base','Utilisateurs')),c)
for d_,o in (('Index Lucene','lxl'),('Schémas XML','dbo.Bon'),('Synonymes','Ouvrage'),('Déclencheurs de la base','garde')):
    va(d_);c.tape(F['DROITE'],.6);chk(d_+' : '+o,c.attend(o,3),c)
va('lxl');c.tape(' ',.4);chk('menu d\'un index Lucene','Chercher' in c.ecran(),c);c.tape('\r',.3);c.tape('titre:chat -oiseau\r',1.2);chk('recherche Lucene lancée','Le chat noir' in c.ecran() and '1 ligne(s)' in c.ecran() and 'score' in c.ecran(),c);image(c,'/tmp/e_luc.png')
va('CON');c.tape(' ',.4);chk('menu d\'une base : sauvegardes',all(x in c.ecran() for x in('Sauvegarder','Sauvegarde différentielle','Sauvegarder le journal','Revenir à un instant')),c);c.tape(F['BAS']*3+'\r',.6);chk('script du journal','backup log [CON]' in c.ecran(),c)
va('dbo.Bon');c.tape(' ',.4);c.tape('\r',.8);chk('schéma mis en forme',any(x[32:].strip().endswith('<xs:complexType>') for x in c.scr.display),c)
va('garde');c.tape(' ',.4);c.tape('\r',.8);chk('définition du déclencheur','create trigger garde on database' in c.ecran(),c)
va('Tables');c.tape(F['F5'],.6);va('dbo.Livre');c.tape(' ',.4);e=c.ecran();chk('menu d\'une table : imports et index',all(x in e for x in('Importer un CSV','natif de bcp','fichier de format','index Lucene','plein texte','IDENTITY')),c)
n=[i for i,x in enumerate([l for l in c.scr.display if '  ' in l]) if 'Créer un index Lucene' in x]
for _ in range(20):
    c.tape(F['BAS'],.03)
    if c.scr.buffer[[i for i,x in enumerate(c.scr.display) if 'Créer un index Lucene' in x][0]][c.w//2-4].bg.lower()=='2c4a63': break
c.tape('\r',.6);chk('modèle Lucene rempli avec la clé et les textes','[id], [titre], [texte]' in c.ecran().replace('\n',' '),c)
k.execute("create login bloque with password='Mot-2-passe', check_policy=on")
for _ in range(6):
    try: pytds.connect('127.0.0.1','master','bloque','faux',port=int(P),login_timeout=3)
    except Exception: pass
va('Comptes');c.tape(F['F5'],.6);c.tape(F['DROITE'],.5);y=[x for x in c.scr.display if 'bloque' in x[:32]];chk('compte bloqué signalé',c.attend('BLOQUÉ',2),c)
va('bloque');c.tape(' ',.4);c.tape('\r',.3);c.tape('\r',.8);k.execute("select loginproperty('bloque','IsLocked')");chk('compte débloqué',k.fetchall()[0][0]==0,c)
c.tape(F['ECHAP'],.3);c.tape('\x1bOQ',.4);chk('F2 : outils',all(x in c.ecran() for x in('Surveiller','Entretenir','Modèles')),c);c.tape('\r',.4);chk('surveiller','Sessions et verrous' in c.ecran(),c)
c.tape(F['BAS']*5+'\r',1);chk('index Lucene surveillés','a_relire' in c.ecran() and 'lxl' in c.ecran(),c)
c.tape('\x1bOQ',.3);c.tape(F['BAS']*2+'\r',.3);c.tape(F['BAS']+'\r',.5);chk('modèle de fichier de format','SQLCHAR' in c.ecran() and '14.0' in c.ecran(),c)
c.tape('\x0e',.3);c.tape("select * from lucene(lx",.2);c.tape('\0',.5);chk('index Lucene proposé à la saisie','index Lucene' in c.ecran(),c);c.tape(F['ECHAP'],.2)
k.execute("exec msdb.dbo.sp_add_job N'Ronde'; exec msdb.dbo.sp_add_jobstep @job_name=N'Ronde',@step_name=N'e',@command=N'print 1'; exec msdb.dbo.sp_add_jobserver @job_name=N'Ronde'")
va("Travaux de l'Agent");c.tape(F['F5'],.6);c.tape(F['DROITE'],.8);chk('travail de l’Agent','Ronde' in c.ecran() and 'jamais lancé' in c.ecran(),c)
va('Ronde');c.tape(' ',.4);chk('menu d’un travail',all(x in c.ecran() for x in('Lancer maintenant','Historique','Suspendre')),c);c.tape('\r',1.5);k.execute("select count(*) from msdb.dbo.sysjobhistory");chk('travail lancé depuis la console',k.fetchall()[0][0]==2,c)
k.execute("disable trigger garde on database");k.execute("drop login bloque")
# petite fenêtre
fcntl.ioctl(c.fd,termios.TIOCSWINSZ,struct.pack('HHHH',20,70,0,0));c.scr.resize(20,70);c.lire(1);chk('fenêtre réduite','Lig' in c.scr.display[19],c)
c.tape('\x11',.4);c.tape(F['BAS']);c.tape('\r',2)
time.sleep(.6)
try: p=os.waitpid(c.pid,os.WNOHANG)
except ChildProcessError: p=(1,0)
chk('sortie propre '+str(p),p[0]!=0 and p[1]==0,c)
r=os.popen(f"SQLNIM_MDP=Test-1234 {B} -S 127.0.0.1,{P} -d CON -Q \"select top 2 id,nom from Client; print 'fin'\"").read();chk('mode texte -Q','Nom é2' in r and 'fin' in r);print(ok,'réussis,',ko,'échecs')
