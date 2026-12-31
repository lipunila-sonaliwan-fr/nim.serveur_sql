# Clients qui coupent en pleine réponse, ou qui cessent de lire : le serveur doit rester disponible et ne pas tourner à vide.
# python3 tests/coupures.py [serveur]
import os,sys,time,socket,struct,subprocess,tempfile,threading
import pymssql
ici=os.path.dirname(os.path.abspath(__file__)); B=os.path.abspath(sys.argv[1] if len(sys.argv)>1 else ici+"/../bin/serveur"); PORT=14419
d=tempfile.mkdtemp(); p=subprocess.Popen([B,"--dossier="+d,"--mot_de_passe=Test-1234",f"--port={PORT}"],stdout=subprocess.DEVNULL)
def con(): return pymssql.connect("127.0.0.1","sa","Test-1234",port=PORT,autocommit=True,login_timeout=5,timeout=15)
import atexit; atexit.register(p.kill)
for _ in range(50):
    try: c=con(); break
    except Exception: time.sleep(.1)
q=c.cursor(); q.execute("create table g(i int, t varchar(200)); insert g select value, replicate('x',200) from generate_series(1,300000); create table h(i int); insert h values(5)")
def u(s): return s.encode("utf-16le")
class Brut:
    "client TDS minimal, sans pilote, pour couper ou se taire au moment voulu"
    def __init__(s):
        s.s=socket.create_connection(("127.0.0.1",PORT)); s.s.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,4096)
        s.env(0x12,bytes([0,0,11,0,6,1,0,17,0,1,255])+b"\x0f\0\0\0\0\0\2"); s.lire()
        ch=["poste","sa","Test-1234","brut","","","brut","","master"]
        pwd=bytes(((b<<4|b>>4)&255)^0xA5 for b in u(ch[2])); off=94; tab=b""; corps=b""
        for k,x in enumerate(ch):
            b=pwd if k==2 else u(x); tab+=struct.pack("<HH",off+len(corps),len(b)//2); corps+=b
        tab+=b"\0"*6+struct.pack("<HH",off+len(corps),0)*2+struct.pack("<HH",off+len(corps),0)+b"\0"*4
        t=struct.pack("<IIIIIBBBBiI",0x74000004,4096,7,1,0,0,0,0,0,0,0)+tab+corps
        s.env(0x10,struct.pack("<I",len(t)+4)+t); s.lire()
    def env(s,t,b,st=1): s.s.sendall(struct.pack(">BBHHBB",t,st,len(b)+8,0,1,0)+b)
    def lire(s):
        while True:
            h=s.s.recv(8,socket.MSG_WAITALL)
            if len(h)<8: raise EOFError
            s.s.recv(struct.unpack(">H",h[2:4])[0]-8,socket.MSG_WAITALL)
            if h[1]&1: return
    def lot(s,q): s.env(1,struct.pack("<IIHQI",22,18,2,0,1)+u(q))
    def brutal(s): s.s.setsockopt(socket.SOL_SOCKET,socket.SO_LINGER,struct.pack("ii",1,0)); s.s.close()
ko=0
def dit(n,ok,x=""):
    global ko; ko+=not ok; print("ok " if ok else "KO ",n,x)
def cpu(): f=open(f"/proc/{p.pid}/stat").read().split(); return int(f[13])+int(f[14])
def dispo(n):
    t=time.time()
    try: x=con(); y=x.cursor(); y.execute("select 1"); y.fetchall(); y.execute("update h set i=i where i=5"); x.close(); ok=True
    except Exception as e: ok=False
    dit(n,ok and time.time()-t<3,f"{time.time()-t:.2f} s")
def calme(n):
    if not sys.platform.startswith("linux"): return
    time.sleep(1); a=cpu(); time.sleep(1); b=cpu(); dit(n,b-a<20,f"{b-a} % d'un cœur")
b=Brut(); b.lot("select 1"); b.lire(); dit("client brut",True)
b.lot("select * from g"); time.sleep(.6); dispo("un client ne lit plus : connexion et écriture dans une autre table"); b.brutal(); calme("coupé pendant l'envoi")
for m in ["select * from g","select sum(cast(a.i as bigint)*b.i) from g a join g b on a.i%1000=b.i%1000","waitfor delay '00:00:02'; select 1"]:
    L=[Brut() for _ in range(4)]
    for b in L: b.lot(m)
    time.sleep(.3)
    for b in L: b.brutal()
    dispo("coupé pendant : "+m[:40])
b=Brut(); b.lot("select * from g"); b.env(6,b""); time.sleep(.2); b.brutal(); dispo("annulé puis coupé")
b=Brut(); b.lot("select 1"); b.env(6,b""); b.env(6,b""); b.env(6,b""); b.brutal(); dispo("annulations en trop puis coupure")
b=Brut(); b.lot("raiserror('a',0,1) with nowait; waitfor delay '00:00:01'; raiserror('b',0,1) with nowait; select * from g"); time.sleep(.2); b.brutal(); dispo("coupé entre deux messages immédiats")
time.sleep(2); calme("au repos ensuite")
q.execute("select count(*) from sys.dm_exec_sessions where session_id>50"); n=q.fetchone()[0]; dit("sessions rendues",n<=2,str(n))
p.kill(); p.wait(); print("COUPURES :","tout est bon" if not ko else f"{ko} écart(s)"); sys.exit(ko>0)
