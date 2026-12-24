# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Chemins d'accès : la même requête sur une table indexée et sur sa copie sans index doit rendre le même résultat.
   python3 tests/acces.py [nombre] [graine]   (serveur sur 14330, mot de passe Test-1234)"""
import sys,random,pytds
N=int(sys.argv[1]) if len(sys.argv)>1 else 1500;R=random.Random(int(sys.argv[2]) if len(sys.argv)>2 else 1)
k=pytds.connect('127.0.0.1','master','sa','Test-1234',port=14330,autocommit=True,timeout=60).cursor()
def q(s):
    k.execute(s);return k.fetchall() if k.description else None
q('drop database if exists ACCES;create database ACCES');q('use ACCES')
MOTS=['','a','A','ab','Abel','abÉ','Ker','kerann','KÉR','ker ','Zoé','zoo','œuf','oeuf','50%','a_b','[x]','été','ETE','ete ']
for t in('I','H'):q(f'create table {t}(Id int not null {"primary key" if t=="I" else ""},A int null,B int null,T nvarchar(20) null,D datetime null)')
L=[]
for i in range(1,1201):
    a=R.choice([None,*range(12)]);b=R.choice([None,*range(200)]);t=R.choice([None]+[m+R.choice(['','x','1','é']) for m in MOTS]);d=None if R.random()<.1 else f"dateadd(hour,{R.randrange(2000)},'20250101')"
    L.append(f"({i},{'null' if a is None else a},{'null' if b is None else b},{'null' if t is None else chr(78)+chr(39)+t+chr(39)},{d or 'null'})")
for t in('I','H'):
    for i in range(0,1200,300):q(f'insert {t} values '+','.join(L[i:i+300]))
q('create index IA on I(A,B desc) include(T);create index IB on I(B);create index IT on I(T);create index ID on I(D desc,Id)')
for t in('I','H'):
    q(f"create view V{t} as select Id,A as X,B,T,D from {t} where B>=0 or B is null")
    q(f"create view G{t} as select A,B,count(*) n,max(D) m from {t} group by A,B")
    q(f"create view U{t} as select Id,A,T from {t} union all select Id+5000,B,T from {t}")
    q(f"create function F{t}(@p int) returns table as return select Id,A,B,T from {t} where Id>@p")
def cond(c):
    x=R.random();op=R.choice(['=','<','>','<=','>='])
    if c in('A','X','B','Id'):
        v=R.randrange(12 if c in'AX' else 200)
        return R.choice([f'{{p}}{c} {op} {v}',f'{v} {op} {{p}}{c}',f'{{p}}{c} between {v} and {v+R.randrange(9)}',f'{{p}}{c} is null',f'{{p}}{c} = @v'])
    if c=='T':
        m=R.choice(MOTS);return R.choice([f"{{p}}T like N'{m}%'",f"{{p}}T like @t",f"{{p}}T = N'{m}'",f"{{p}}T like N'{m[:1]}_%'",f"{{p}}T >= N'{m}'"])
    return f"{{p}}D {op} dateadd(hour,{R.randrange(2000)},'20250101')"
def ou(cs,p=''):
    w=[cond(R.choice(cs)) for _ in range(R.choice([0,1,1,2]))];return (' where '+' and '.join(w)).replace('{p}',p) if w else ''
ko=0
for i in range(N):
    g=R.randrange(8);d=R.choice(['',' desc']);n=R.choice([1,3,10,100])
    if g<2:
        o=R.sample(['A','B','T','D'],R.choice([1,2]));s=f"select top ({n}) Id,A,B,T,D from {{t}}{ou(['A','B','T','D','Id'])} order by "+','.join(x+R.choice(['',' desc',d]) for x in o)+','+'Id'+d
        if R.random()<.2:s=f"select Id,A from {{t}}{ou(['A','B'])} order by A{d},B{d},Id offset {n} rows fetch next 7 rows only"
    elif g==2:s=f"select {R.choice(['min','max'])}({R.choice(['A','B','T','D','Id'])}) from {{t}}{ou(['A','B','T','D'])}"
    elif g==3:s=f"select Id,X,B,T from V{{t}} v{ou(['X','B','T','Id'],R.choice(['','v.']))} order by Id"
    elif g==4:s=f"select A,B,n,m from G{{t}} g{ou(['A','B'])} order by A,B"
    elif g==5:s=f"with c as (select * from {{t}}), e as (select Id,A,B b2,T from c) select x.Id,y.n from e x left join (select B,count(*) n from {{t}} group by B) y on y.B=x.b2 and y.B<{R.randrange(200)}{ou(['A','T','Id'],'x.')} order by x.Id"
    elif g==6:s=f"select Id,A,T from U{{t}}{ou(['A','T','Id'])} order by Id"
    else:s=f"select f.Id,z.Id from F{{t}}({R.randrange(1200)}) f cross apply (select top 1 Id from {{t}} j where j.A=f.A order by D desc,Id) z{ou(['A','B'],'f.')} order by f.Id"
    if g==2 and '(T)' in s:s=s.replace('(T)','(B)')
    pre=f"declare @v int={R.choice(['null',str(R.randrange(12))])},@t nvarchar(20)=N'{R.choice(MOTS)}%';"
    r=[]
    for t in('I','H'):
        try:r.append(q(pre+s.replace('{t}',t)))
        except Exception as e:r.append('erreur '+str(e)[:200])
    if r[0]!=r[1]:
        ko+=1
        if ko<6:print('ÉCART',pre,s,'\n  indexée :',str(r[0])[:300],'\n  sans    :',str(r[1])[:300])
print(f'{N} requêtes, {ko} écarts')
q('use master');q('drop database ACCES')
sys.exit(ko>0)
