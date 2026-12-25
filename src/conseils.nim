# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- arbre d'exécution consolidé et conseils d'optimisation ----
proc total(n: StatNode, f: proc(n: StatNode): int): int =
  result = f(n)
  for k in n.kids: result += total(k, f)
proc origin(n: StatNode): string =
  ## lignes lues par table, tous descendants confondus, de la plus lue à la moins lue
  var t: OrderedTable[string, int]
  proc go(x: StatNode) =
    if x.access != "" and x.obj != "": t.mgetOrPut(x.obj.split(" AS ")[0], 0).inc x.read
    for k in x.kids: go(k)
  go(n)
  t.sort(proc(a, b: (string, int)): int = cmp(b[1], a[1]))
  var o: seq[string]
  for k, v in t: (if o.len < 12: o.add k & "=" & $v)
  o.join("; ")
proc treeRel*(s: Sess, root: StatNode): Rel =
  let r = mkRel("Noeud i;Parent i?;Niveau i;Arbre x;Operateur;Objet x?;Acces n?;Ligne i?;Executions B;LignesLues B;LignesFiltrees B;LignesProduites B;PagesEstimees B;Conversions B;CumulLignesLues B;CumulPages B;CumulConversions B;CumulFiltrees B;CumulAgregees B;CumulCalculees B;CumulPagesDisque B;Provenance x?;Fonctions x?;Detail x?")
  r.cols.add RCol(name: "DureeMs", typ: ty(tDec, 0, 18, 3)); r.cols.add RCol(name: "DureePropreMs", typ: ty(tDec, 0, 18, 3))
  var id = 0
  proc ms(x: int64): Value = dv(decOf(max(0'i64, x) div 1000, 3))
  proc go(n: StatNode, par, lv: int) =
    inc id
    let me = id
    var kn = 0'i64
    for k in n.kids: kn += k.ns
    var fn: seq[string]
    for k, c in n.calls: fn.add k & (if c > 0: " x" & $c else: "")
    r.rows.add @[iv(me), (if par == 0: Null else: iv(par)), iv(lv), sv(repeat("  ", lv) & (if lv > 0: "|-- " else: "") & n.op & (if n.obj != "": " " & n.obj else: "")), sv(n.op), sN(n.obj), sN(n.access), (if n.line > 0: iv(n.line) else: Null), iv(n.execs), iv(n.read), iv(n.kept), iv(n.outp), iv(n.pages), iv(n.conv),
      iv(total(n, proc(x: StatNode): int = x.read)), iv(total(n, proc(x: StatNode): int = x.pages)), iv(total(n, proc(x: StatNode): int = x.conv)),
      iv(total(n, proc(x: StatNode): int = (if x.access != "": x.kept else: 0))), iv(total(n, proc(x: StatNode): int = (if "Aggregate" in x.op or "Distinct" in x.op: x.read else: 0))), iv(total(n, proc(x: StatNode): int = (if x.op == "Compute Scalar": x.outp else: 0))), iv(total(n, proc(x: StatNode): int = x.phys)), sN(origin(n)), sN(fn.join(", ")), sN(n.detail & (if n.par > 1: (if n.detail == "": "" else: " ; ") & $n.par & " fils" else: "")), ms(n.ns), ms(n.ns - kn)]
    for k in n.kids: go(k, me, lv + 1)
  go(root, 0, 0)
  r
proc sendTree*(s: Sess) =
  if (var seul = true; (for k in s.root.kids: (if k.op notin ["SET", "PRINT", "USE", "DECLARE"] and not ("statistics" in k.detail.toLowerAscii and k.kids.len == 0): seul = false)); seul): (s.lastTree = s.prevTree; return)
  if s.root.kids.len == 1 and "sp_atlas" in s.root.kids[0].detail.toLowerAscii: (s.lastTree = s.prevTree; return)
  s.prevTree = s.root
  s.statsOn = false
  s.sendRel(s.treeRel(s.root))
  s.statsOn = true
proc br(t: string): string = (var p: seq[string]; (for x in t.split('.'): p.add "[" & x & "]"); p.join("."))
proc adviceRel*(s: Sess, root: StatNode): Rel =
  let r = mkRel("Priorite i;Type;Objet x?;Constat x;Conseil x;Script x?;LignesLues B;Ligne i?")
  r.cols.add RCol(name: "DureeMs", typ: ty(tDec, 0, 18, 3)); r.cols.add RCol(name: "PartDuree", typ: ty(tDec, 0, 5, 1))
  var seen: Table[string, int]
  let tot = max(1'i64, root.ns)
  proc add(k, typ, obj, cons, adv, script: string, n: StatNode, line: int, boost = 0) =
    let pct = n.ns.float * 100 / tot.float
    let pr = max(1, (if pct >= 20: 1 elif pct >= 5: 2 else: 3) - boost)
    let d = dv(decOf(n.ns div 1000, 3))
    if k in seen:
      let i = seen[k]
      r.rows.edit(i)[6] = iv(r.rows[i][6].i + n.read)
      r.rows.edit(i)[8] = dv(addDec(r.rows[i][8].d, d.d))
      let p2 = min(100.0, toFloat(r.rows[i][8].d) * 1e6 * 100 / tot.float)
      r.rows.edit(i)[9] = convertTo(fv(p2), ty(tFloat), ty(tDec, 0, 5, 1))
      r.rows.edit(i)[0] = iv(min(r.rows[i][0].i, (if p2 >= 20: 1 elif p2 >= 5: 2 else: 3)))
      return
    seen[k] = r.rows.len
    r.rows.add @[iv(pr), sv(typ), sN(obj), sv(cons), sv(adv), sN(script), iv(n.read), (if line > 0: iv(line) else: Null), d, convertTo(fv(min(100.0, pct)), ty(tFloat), ty(tDec, 0, 5, 1))]
  type U = object
    n: int
    cols: seq[string]
    rows: int
    node: StatNode
    line: int
  var ups: OrderedTable[string, U]
  var into: HashSet[string]
  # colonnes incluses réunies pour une même clé d'index
  var incl: Table[string, seq[string]]
  proc ixKey(p: seq[string]): string =
    var e = p[2].split(','); e.sort
    lc(p[1]) & "|" & lc(e.join(",")) & "|" & lc(p[3])
  proc pre(n: StatNode) =
    for t in n.tips:
      let p = t.split('|')
      if p[0] == "INDEX":
        var x = incl.getOrDefault(ixKey(p))
        for c in p[4].split(','): (if c != "" and c notin x: x.add c)
        incl[ixKey(p)] = x
    for k in n.kids: pre(k)
  pre(root)
  proc go(n: StatNode, line0: int, loop: bool) =
    let line = if n.line > 0: n.line else: line0
    let lp = loop or n.op == "WHILE"
    if n.op == "Insertion (SELECT INTO)": into.incl lc(n.obj)
    for t in n.tips:
      let p = t.split('|')
      case p[0]
      of "INDEX":
        if n.read < 1000: continue   # table trop petite pour que l'index compte
        let keys = (p[2] & (if p[2] != "" and p[3] != "": "," else: "") & p[3]).split(',')
        let inc0 = incl[ixKey(p)]
        let tmp = p[1].startsWith("#")
        var kl: seq[string]
        for k in keys: kl.add "[" & k & "]"
        var il: seq[string]
        for k in inc0: il.add "[" & k & "]"
        let nm = "IX_" & p[1].split('.')[^1].replace("#", "") & "_" & keys.join("_")
        let sc = if tmp: "create clustered index [" & nm & "] on " & br(p[1]) & "(" & kl.join(", ") & ");" else: "create nonclustered index [" & nm & "] on " & br(p[1]) & "(" & kl.join(", ") & ")" & (if il.len in 1..12: " include (" & il.join(", ") & ")" else: "") & ";"
        add("I" & ixKey(p), "Index manquant", p[1], $n.read & " lignes lues pour " & $n.outp & " retenues, en " & $n.execs & " exécution(s).", "Créer un index sur les colonnes filtrées" & (if p[2] != "" and p[3] != "": " (égalités d'abord, puis plage)" else: "") & ". À confirmer avec le plan réel : l'index ralentit aussi les écritures.", sc, n, line)
      of "SARG": add("S" & t, "Filtre non indexable", p[1], $n.read & " lignes lues pour " & $n.outp & " retenues : " & p[2], "Réécrire le filtre pour que la colonne soit seule d'un côté (pas de fonction ni de calcul sur la colonne), ou créer une colonne calculée persistante indexée.", "", n, line)
      of "CONV": add("C" & t, "Conversion implicite", p[1], "La colonne " & p[1] & " (" & p[2] & ") est convertie en " & p[3] & " à chaque ligne.", "Donner le même type aux deux côtés de la comparaison : la conversion empêche la recherche par index sur cette colonne.", "", n, line)
      of "UDF":
        let c = n.calls.getOrDefault(p[1])
        if c <= 100: continue   # sans effet mesurable
        add("F" & p[1] & $line, "Fonction scalaire par ligne", p[1], $c & " appel(s) depuis « " & n.op & " ».", "Remplacer par une expression en ligne ou une fonction table inline avec CROSS APPLY : une fonction scalaire est exécutée ligne par ligne et empêche souvent le parallélisme.", "", n, line)
      of "LOOP": add("L" & t, "Jointure sans égalité", p[1], p[2] & " couples testés pour " & $n.outp & " lignes : " & p[3], "Ajouter une égalité à la condition de jointure si c'est possible, ou réduire les deux côtés avant de joindre.", "", n, line)
      of "FANOUT": add("X" & t, "Jointure multipliante", p[1], "La jointure passe de " & p[2] & " à " & p[3] & " lignes.", "Dédoublonner ou agréger avant cette jointure, et fusionner les groupes qui ont les mêmes feuilles : chaque étape suivante traite ces lignes en trop.", "", n, line)
      of "DISTINCT": add("D" & t, "Dédoublonnage coûteux", "", p[1] & " calculé sur " & p[2] & " lignes pour " & p[3] & " groupes.", "Dédoublonner plus tôt (select distinct des seules colonnes utiles), remplacer les clés binaires ou texte par un entier, puis compter.", "", n, line)
      of "CURSOR": add("K" & t, "Curseur", p[1], "Curseur ouvert sur " & p[2] & " ligne(s).", "Remplacer la boucle par une instruction ensembliste (UPDATE ... FROM, INSERT ... SELECT, fonctions de fenêtre).", "", n, line)
      of "UPDATE":
        var u = ups.getOrDefault(lc(p[1]))
        u.n += n.execs; u.rows += n.outp
        for c in p[2].split(','): (if c notin u.cols: u.cols.add c)
        if u.node == nil: u.node = StatNode(op: n.op)
        u.node.ns += n.ns; u.node.read += n.read
        if u.line == 0: u.line = line
        ups[lc(p[1])] = u
      else: discard
    if lp and n.op in ["INSERT", "UPDATE", "DELETE", "SELECT"] and n.execs > 100:
      add("W" & $line & n.op, "Traitement ligne à ligne", "", n.op & " exécuté " & $n.execs & " fois dans une boucle.", "Traiter toutes les lignes en une seule instruction.", "", n, line)
    if n.op == "Index temporaire (seek)" and n.execs > 50:
      discard
    for k in n.kids: go(k, line, lp)
  go(root, 0, false)
  for t, u in ups:
    if lc(t) in into and u.rows > 1000: add("U" & t, "Mise à jour après création", t, $u.n & " UPDATE (" & $u.rows & " lignes écrites) sur une table créée dans le même traitement ; colonnes " & u.cols.join(", ") & ".", "Calculer ces colonnes avant ou pendant le SELECT ... INTO : la table n'est alors écrite qu'une fois, avec une journalisation minimale.", "", u.node, u.line, 1)
    elif u.n > 1 and u.rows > 1000: add("U" & t, "Mises à jour multiples", t, $u.n & " UPDATE (" & $u.rows & " lignes écrites) ; colonnes " & u.cols.join(", ") & ".", "Regrouper ces mises à jour en une seule instruction.", "", u.node, u.line)
  var ks: Rows
  for x in r.rows: ks.add @[x[0], x[8]]
  sortRows(r.rows, ks, @[false, true], 0)
  r
