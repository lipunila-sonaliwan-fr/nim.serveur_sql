# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""python3 tests/arbre.py BASE "exec dbo.ma_procedure" [largeur du détail]   (PORT et MDP par variables d'environnement)"""
import pytds,sys,os
c=pytds.connect('127.0.0.1',sys.argv[1],'sa',os.environ.get('MDP','Test-1234'),port=int(os.environ.get('PORT','14330')),autocommit=True,timeout=1200); k=c.cursor()
L=int(sys.argv[3]) if len(sys.argv)>3 else 90
k.execute("set statistics tree on"); k.execute(sys.argv[2]); d=r=None
while True:
    if k.description:
        h=[x[0] for x in k.description]; z=k.fetchall()
        if h[0]=='Noeud': d,r=h,z
    if not k.nextset(): break
i={n:d.index(n) for n in d}
print(f"{'':72} {'exéc.':>6} {'lues':>10} {'filtrées':>10} {'produites':>10} {'cumul lues':>12} {'cumul agr.':>12} {'pages':>8} {'conv.':>8} {'durée ms':>10} {'propre ms':>10}")
for x in r:
    g=lambda n:x[i[n]]
    print(f"{g('Arbre')[:72]:72} {g('Executions'):6} {g('LignesLues'):10} {g('LignesFiltrees'):10} {g('LignesProduites'):10} {g('CumulLignesLues'):12} {g('CumulAgregees'):12} {g('CumulPages'):8} {g('CumulConversions'):8} {float(g('DureeMs')):10.1f} {float(g('DureePropreMs')):10.1f}  {(g('Detail') or '')[:L]}")
print('\nProvenance :',r[0][i['Provenance']],'\n\nCONSEILS')
k.execute("exec sp_atlas_conseils")
for x in k.fetchall():
    print(f"\n[priorité {x[0]}, {x[9]} % du temps] {x[1]} — {x[2] or ''}\n  constat : {x[3]}\n  conseil : {x[4]}"+(f"\n  script  : {x[5]}" if x[5] else ''))
