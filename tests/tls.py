# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Chiffrement TLS du dialogue client-serveur, avec de vrais clients.
   python3 tests/tls.py [serveur] [console]   (lance ses propres serveurs, port 14392)
   Clients employés s'ils sont installés : pymssql (FreeTDS), python-tds + pyOpenSSL, mssql-python (ODBC 18 de Microsoft)."""
import os,random,re,shutil,socket,ssl,struct,subprocess,sys,threading,time,atexit
import pymssql
serveurs=[];atexit.register(lambda:[x.kill() for x in serveurs])
EXE=os.path.abspath(sys.argv[1] if len(sys.argv)>1 else 'bin/serveur');CON=os.path.abspath(sys.argv[2] if len(sys.argv)>2 else 'bin/console')
R='/tmp/dtls';D=R+'/donnees';P=14392;J=R+'/journal.txt';MDP='Secret-En-Clair-77';ok=ko=0
def essai(n,b,d=''):
    global ok,ko
    if b: ok+=1
    else: ko+=1
    print(('OK    ' if b else 'ÉCHEC ')+n+(' : '+str(d)[:300] if not b else ''),flush=True)
def lance(*o):
    for x in serveurs: x.kill();x.wait()
    p=subprocess.Popen([EXE,f'--port={P}',f'--mot_de_passe={MDP}',f'--dossier={D}',*o],stdout=open(J,'w'),stderr=subprocess.STDOUT);serveurs.append(p)
    for _ in range(100):
        if p.poll() is not None: return p
        try: socket.create_connection(('127.0.0.1',P),1).close();time.sleep(.1);return p
        except OSError: time.sleep(.05)
    raise SystemExit('le serveur ne démarre pas')
QC="select encrypt_option,encrypt_protocol from sys.dm_exec_connections where session_id=@@spid"
def cx(enc='require',port=P,**k): return pymssql.connect(server='127.0.0.1',port=port,user='sa',password=MDP,database='master',autocommit=True,encryption=enc,**k)
def q(c,s):
    u=c.cursor();u.execute(s);return u.fetchall() if u.description else None
def tente(f):
    try: return f()
    except Exception as e: return 'ERR '+str(e)
def con(*a,sql=QC,port=P):
    r=subprocess.run([CON,'-S',f'127.0.0.1,{port}','-U','sa','-P',MDP,*a,'-Q',sql],capture_output=True,text=True,timeout=60);return r.stdout+r.stderr
class Ecoute:
    """relais qui note tout ce qui passe sur le réseau"""
    def __init__(s,couper=None,abime=None):
        s.l=socket.create_server(('127.0.0.1',0));s.port=s.l.getsockname()[1];s.vu=b'';s.abime=abime;s.ls=[];threading.Thread(target=s.boucle,daemon=True).start()
    def boucle(s):
        while True:
            try: a,_=s.l.accept()
            except OSError: return
            b=socket.create_connection(('127.0.0.1',P))
            for x,y,sens in((a,b,0),(b,a,1)): threading.Thread(target=s.passe,args=(x,y,sens),daemon=True).start()
    def passe(s,x,y,sens):
        n=0
        try:
            while True:
                d=x.recv(65536)
                if not d: break
                s.vu+=d;n+=1
                if s.abime and sens==0 and n==s.abime: d=d[:-3]+bytes([d[-3]^1])+d[-2:]
                y.sendall(d)
        except OSError: pass
        for z in(x,y):
            try: z.shutdown(2)
            except OSError: pass
def brouille(m): return bytes(((c<<4|c>>4)&255)^0xA5 for c in m.encode('utf-16le'))
shutil.rmtree(R,ignore_errors=True);os.makedirs(R)
SEC='PHRASE-CONFIDENTIELLE-4242';u16=SEC.encode('utf-16le')

# ---- mode « possible » (défaut)
lance()
essai('certificat et clé créés',os.path.exists(D+'/certificat.pem') and (os.stat(D+'/cle.pem').st_mode&0o77)==0)
r=subprocess.run(['openssl','x509','-in',D+'/certificat.pem','-noout','-text'],capture_output=True,text=True).stdout
essai('certificat : RSA 2048, SHA-256, noms, usage serveur',all(x in r for x in('2048 bit','sha256WithRSA','DNS:localhost','IP Address:127.0.0.1','TLS Web Server','CA:FALSE')),r)
c1=open(D+'/certificat.pem').read()
essai('FreeTDS sans chiffrement',q(cx('off'),QC)==[('FALSE',None)])
essai('FreeTDS chiffré',(tente(lambda:q(cx(),QC)) or [['']])[0][0]=='TRUE',tente(lambda:q(cx(),QC)))
for enc,clair,passe in(('off',True,True),('request',True,False),('require',False,False)):
    e=Ecoute();c=cx(enc,port=e.port);q(c,f"select N'{SEC}'");c.close()
    essai(f'écoute du réseau, FreeTDS {enc} : données {"lisibles" if clair else "illisibles"}',(u16 in e.vu)==clair)
    essai(f'écoute du réseau, FreeTDS {enc} : mot de passe {"exposé" if passe else "illisible"}',(brouille(MDP) in e.vu)==passe)
for a,t in((['-Nn'],'FALSE'),([],'TLSv1.2'),(['-N','-C'],'TLSv1.2'),(['-Ns','-C'],'TLSv1.3'),(['--certificat',D+'/certificat.pem'],'TLSv1.2'),(['-Ns','--certificat',D+'/certificat.pem'],'TLSv1.3')):
    r=con(*a);essai('console '+' '.join(x if '/' not in x else '…' for x in a)+' : '+t,t in r,r)
r=con('-N');essai('console -N refuse un certificat inconnu','certificat refusé' in r,r)
subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-keyout',R+'/a.key','-out',R+'/a.pem','-days','9','-subj','/CN=serveur','-addext','subjectAltName=IP:127.0.0.1,DNS:localhost'],capture_output=True)
r=con('--certificat',R+'/a.pem');essai('console --certificat refuse un autre certificat',"n'est pas celui" in r,r)
e=Ecoute();con(port=e.port,sql=f"select N'{SEC}'");essai('écoute du réseau, console : rien de lisible',u16 not in e.vu and brouille(MDP) not in e.vu)
try:
    import pytds,OpenSSL
    for k,t in(({},'FALSE'),(dict(cafile=D+'/certificat.pem',validate_host=False),'TRUE'),(dict(cafile=D+'/certificat.pem',validate_host=False,enc_login_only=True),'FALSE')):
        def f():
            with pytds.connect('localhost',port=P,user='sa',password=MDP,database='master',**k) as c: return q(c,QC)[0][0]
        r=tente(f);essai(f'python-tds {list(k)} : {t}',r==t,r)
except ImportError: print('      python-tds ou pyOpenSSL absent')
try: import mssql_python
except ImportError: mssql_python=None;print('      mssql-python absent')
def ms(x): return mssql_python.connect(f'Server=localhost,{P};Database=master;UID=sa;PWD={MDP};'+x)
if mssql_python:
    for x,t in(('Encrypt=no;','FALSE'),('Encrypt=yes;TrustServerCertificate=yes;','TRUE'),('Encrypt=yes;','ERR'),(f'Encrypt=strict;ServerCertificate={D}/certificat.pem;','TRUE')):
        r=tente(lambda:q(ms(x),QC)[0][0]);essai('ODBC 18 '+x.replace(D,'…')+' : '+t,r.startswith(t),r)

# ---- usage soutenu, comparé au même travail en clair
G="with a as(select 1 n union all select n+1 from a where n<999) insert gros select a.n*1000+b.n,replicate(nchar(200+a.n%50),1+(a.n*b.n)%200),a.n*1.5 from a cross join(select top 60 n from a)b option(maxrecursion 2000)"
c=cx();q(c,"create table gros(id int primary key,t nvarchar(200),f float)");q(c,G)
s="select * from gros order by id"
t=time.time();a=q(cx('off'),s);t1=time.time()-t;t=time.time();b=q(cx(),s);t2=time.time()-t
essai(f'{len(a)} lignes identiques (clair {t1:.2f} s, chiffré {t2:.2f} s)',a==b and len(a)==59940,len(a))
if mssql_python:
    m=ms(f'Encrypt=strict;ServerCertificate={D}/certificat.pem;');essai('ODBC 18 strict : mêmes lignes',[tuple(x) for x in q(m,s)]==a)
gr='é☃'*400000
u=c.cursor();u.execute("select len(%s),%s",(gr,gr));r=u.fetchone();essai('message de 1,6 Mo dans les deux sens',r==(len(gr),gr))
q(c,"create table masse(a int,b nvarchar(50))")
if hasattr(c,'bulk_copy'):
    l=[(i,f'ligne {i} é') for i in range(20000)];c.bulk_copy('masse',l);essai('copie en masse de 20 000 lignes',q(c,"select count(*),sum(cast(a as bigint)) from masse")==[(20000,sum(range(20000)))])
pb=[]
def fil(k):
    al=random.Random(k)
    try:
        c=cx('require' if k%3 else 'off')
        for _ in range(60):
            n=al.randrange(1,3000);r=q(c,f"select top {n} id,t from gros where id>{al.randrange(900000)} order by id")
            if al.random()<.1: c.close();c=cx()
            q(c,f"insert masse values({k},N'x')")
    except Exception as e: pb.append(repr(e))
ts=[threading.Thread(target=fil,args=(k,)) for k in range(16)];[x.start() for x in ts];[x.join() for x in ts]
essai('16 clients mêlés, chiffrés ou non',not pb,pb[:2])
LONG="declare @i bigint=0; while @i<4000000000 set @i=@i+1"
if mssql_python:
    for x in('Encrypt=yes;TrustServerCertificate=yes;',f'Encrypt=strict;ServerCertificate={D}/certificat.pem;'):
        m=ms(x);u=m.cursor();t=time.time();threading.Timer(.7,u.cancel).start();r=tente(lambda:u.execute(LONG));d=time.time()-t
        essai(f'annulation chiffrée ({x[8:14]})',str(r).startswith('ERR') and d<4,(d,r))
        r=tente(lambda:q(m,"select 5")[0][0]);essai('  la connexion sert encore',r==5,r)
c=cx('require');sp=q(c,"select @@spid")[0][0];threading.Timer(.6,lambda:q(cx(),f"kill {sp}")).start();t=time.time();r=tente(lambda:q(c,LONG));essai('KILL d’une connexion chiffrée',str(r).startswith('ERR') and time.time()-t<4,r)

# ---- agressions
pre=bytes.fromhex('1201001a00000100')+bytes.fromhex('00000b00060100110001ff')+b'\x0f\0\x07\xd0\0\0'
def brut(d,attente=1.5):
    s=socket.create_connection(('127.0.0.1',P));s.settimeout(attente);r=b''
    try:
        for x in d: s.sendall(x);time.sleep(.05);r+=s.recv(65536)
    except OSError: pass
    s.close();return r
al=random.Random(5)
for k in range(60):
    n=al.choice([1,5,30,300,5000]);g=bytes(al.randrange(256) for _ in range(n))
    brut(al.choice([[pre+b'\1',b'\x12\1'+struct.pack('>H',n+8)+b'\0\0\0\0'+g],[b'\x16\3\1'+struct.pack('>H',n)+g],[b'\x16'+g],[pre+b'\1',g],[pre+b'\0',b'\x10\1'+struct.pack('>H',n+8)+b'\0\0\0\0'+g]]),.15)
essai('60 poignées de main malformées : le serveur répond toujours',serveurs[-1].poll() is None and q(cx(),"select 1")==[(1,)])
pend=[socket.create_connection(('127.0.0.1',P)) for _ in range(20)];[x.sendall(pre+b'\1') for x in pend[:10]];essai('20 connexions muettes ne bloquent personne',q(cx(),"select 1")==[(1,)]);[x.close() for x in pend]
for n in(4,5): 
    e=Ecoute(abime=n);r=con(port=e.port);essai(f'un bit changé en route (envoi {n}) : connexion rompue','Erreur' in r,r)
def vieux(v):
    x=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT);x.check_hostname=False;x.verify_mode=ssl.CERT_NONE;x.set_alpn_protocols(['tds/8.0'])
    x.set_ciphers('DEFAULT:@SECLEVEL=0');x.minimum_version=x.maximum_version=v
    with x.wrap_socket(socket.create_connection(('127.0.0.1',P))) as s: return s.version()
import warnings;warnings.simplefilter('ignore')
essai('TLS 1.0 et 1.1 refusés',all(str(tente(lambda:vieux(v))).startswith('ERR') for v in(ssl.TLSVersion.TLSv1,ssl.TLSVersion.TLSv1_1)))
essai('TLS 1.2 et 1.3 acceptés en mode strict',[tente(lambda:vieux(v)) for v in(ssl.TLSVersion.TLSv1_2,ssl.TLSVersion.TLSv1_3)]==['TLSv1.2','TLSv1.3'])
def alpn(p):
    x=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT);x.check_hostname=False;x.verify_mode=ssl.CERT_NONE;x.set_alpn_protocols([p])
    with x.wrap_socket(socket.create_connection(('127.0.0.1',P))) as s: return s.selected_alpn_protocol()
essai('mode strict : protocole « tds/8.0 » seulement',tente(lambda:alpn('tds/8.0'))=='tds/8.0' and str(tente(lambda:alpn('http/1.1'))).startswith('ERR'))
def fds(): return len(os.listdir(f'/proc/{serveurs[-1].pid}/fd')),int(re.search(r'VmRSS:\s+(\d+)',open(f'/proc/{serveurs[-1].pid}/status').read())[1])
if os.path.exists('/proc/self/fd'):
    [cx().close() for _ in range(100)];time.sleep(.5);a=fds();[cx().close() for _ in range(400)];time.sleep(.7);b=fds();essai(f'400 connexions chiffrées : ni descripteur ni mémoire perdus ({a} -> {b})',b[0]<=a[0]+1 and b[1]<a[1]+6000)
subprocess.run(['true']);lance();essai('certificat conservé au redémarrage',open(D+'/certificat.pem').read()==c1 and q(cx(),"select count(*) from gros")==[(59940,)])

# ---- mode « obligatoire »
lance('--chiffrement=obligatoire')
e=Ecoute();r=tente(lambda:q(cx('off',port=e.port),QC));essai('obligatoire : FreeTDS sans chiffrement refusé ou chiffré',str(r).startswith('ERR') or r[0][0]=='TRUE',r);essai('  mot de passe jamais en clair',brouille(MDP) not in e.vu)
r=tente(lambda:q(cx('request'),QC));essai('obligatoire : FreeTDS request, tout est chiffré',r[0][0]=='TRUE',r)
essai('obligatoire : console','TLSv1.2' in con());r=con('-Nn');essai('obligatoire : console -Nn refusée','exige' in r,r)
if mssql_python: r=tente(lambda:q(ms('Encrypt=no;TrustServerCertificate=yes;'),QC)[0][0]);essai('obligatoire : ODBC 18 Encrypt=no est chiffré quand même',r=='TRUE',r)
login=lambda:b'\x10\1\0\x66\0\0\1\0'+struct.pack('<IIIIII',94,0x74000004,4096,7,1,0)+b'\0'*70
essai('obligatoire : identification sans négociation, coupée sans réponse',brut([login()])==b'')

# ---- mode « non » et mauvais réglages
lance('--chiffrement=non')
essai('non : FreeTDS en clair',q(cx('request'),QC)==[('FALSE',None)]);essai('non : FreeTDS require refusé',str(tente(lambda:cx())).startswith('ERR'))
essai('non : console en clair','FALSE' in con());r=con('-N','-C');essai('non : console -N refuse','ne propose pas' in r,r)
essai('non : mode strict refusé',str(tente(lambda:alpn('tds/8.0'))).startswith('ERR') and q(cx('off'),"select 1")==[(1,)])
lance(f'--certificat={R}/a.pem',f'--cle_privee={R}/a.key');r=con('--certificat',R+'/a.pem');essai('certificat fourni','TLSv1.2' in r and 'a.pem' in open(J).read(),r)
if mssql_python: r=tente(lambda:q(ms(f'Encrypt=strict;ServerCertificate={R}/a.pem;'),QC)[0][0]);essai('certificat fourni, ODBC 18 strict',r=='TRUE',r)
for n,o in(('clé d’un autre certificat',(f'--certificat={R}/a.pem',f'--cle_privee={D}/cle.pem')),('certificat absent',(f'--certificat={R}/rien.pem',)),('valeur inconnue',('--chiffrement=peut-etre',))):
    p=lance(*o);time.sleep(.3);essai('refus de démarrer : '+n,p.poll()==2,open(J).read()[-200:])
# ---- dossiers linOS, macOS, winOS
import ctypes.util,platform
OS={'Linux':'linOS','Darwin':'macOS'}.get(platform.system())
def reelles():
    """fichiers d'OpenSSL employés par un serveur en marche (Linux)"""
    return sorted({x.split()[-1] for x in open(f'/proc/{serveurs[-1].pid}/maps') if 'libssl' in x or 'libcrypto' in x})
if OS=='linOS':
    exe0,con0=EXE,CON;lance();sysl=reelles();essai('sans dossier : OpenSSL du système',len(sysl)==2 and 'du système' in open(J).read(),sysl)
    def pose(d,quoi=('libcrypto','libssl')):
        os.makedirs(d,exist_ok=True)
        for x in sysl:
            if os.path.basename(x).startswith(quoi): shutil.copy(x,d+'/'+os.path.basename(x))
    B=R+'/app/bin';os.makedirs(B);EXE=shutil.copy(exe0,B);CON=shutil.copy(con0,B)
    def vient(d,n,*o):
        lance(*o);l=reelles();essai(n,len(l)==2 and all(os.path.dirname(x)==d for x in l) and q(cx(),QC)[0][0]=='TRUE',(l,open(J).read()[-200:]))
    pose(R+'/app/macOS');pose(R+'/app/winOS');lance();essai('les dossiers des autres systèmes sont ignorés',reelles()==sysl,reelles())
    pose(R+'/app/linOS');vient(R+'/app/linOS','linOS au-dessus du programme')
    essai('  la console aussi','TLSv1.2' in con());pose(B+'/linOS');vient(B+'/linOS','linOS à côté du programme : prioritaire')
    pose(R+'/autre/linOS');vient(R+'/autre/linOS','dossier_openssl/linOS : prioritaire','--dossier_openssl='+R+'/autre')
    pose(R+'/direct');vient(R+'/direct','dossier_openssl direct','--dossier_openssl='+R+'/direct')
    os.remove(B+'/linOS/'+[x for x in os.listdir(B+'/linOS') if 'ssl' in x][0]);vient(R+'/app/linOS','une moitié manque : dossier suivant, jamais de mélange')
    for x in os.listdir(B+'/linOS'): open(B+'/linOS/'+x,'wb').write(b'abime')
    pose(B+'/linOS',('libssl',));vient(R+'/app/linOS','bibliothèque illisible : dossier suivant')
    EXE,CON=exe0,con0
D='memoire';lance();essai('données en mémoire : certificat en mémoire',q(cx(),QC)[0][0]=='TRUE' and not os.path.exists('memoire'))
print(ok,'réussis,',ko,'échecs');sys.exit(ko>0)
