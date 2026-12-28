# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- index inversé des tables : CONTAINS, FREETEXT ; CREATE LUCENE INDEX et la fonction table lucene() ----
# L'index se bâtit à sa création et le point de contrôle suivant l'écrit dans donnees.sdb (voir inverse.nim). Chaque écriture ne fait que
# noter les lignes touchées, relues à la recherche suivante. Il ne décide jamais seul : les lignes passent par la lecture ordinaire de la table,
# avec ses verrous, ses versions et ses droits.
const SchLuc = "$luc"
type
  FicheLuc = object
    nom, cle: string
    base: int                      ## identifiant de la table ou de la vue
    champs: seq[string]
    langue: string                ## analyseur : "" (mots exacts), "fr" ou "en"
proc lireLuc(o: Obj): FicheLuc = (let c = o.pf.split('\1'); FicheLuc(nom: o.name, base: parseInt(c[0].split(';')[0]), langue: (if ';' in c[0]: c[0].split(';')[1] else: ""), cle: c[1], champs: c[2 .. ^1]))
proc ecrireLuc(f: FicheLuc): string = $f.base & (if f.langue != "": ";" & f.langue else: "") & "\1" & f.cle & "\1" & f.champs.join("\1")
proc sansAccents(t: SqlType): bool = (t.coll and CollAI) != 0
proc texteIndexe(v: Value, t: SqlType): string =
  if v.isNull: ""
  elif t.id == tXml: (try: texte(lireXml(v.s[])) except SqlErr: "")
  elif v.kind == vStr: v.s[]
  elif v.kind == vBin and t.id != tGuid: ""
  else: toStr(v, t)
proc inverse(s: Sess, t: Tbl, cols: seq[int]): InvIx =
  ## l'index inversé de ces colonnes, à jour
  prendreIndex()
  try:
    for x in t.inv: (if x.cols == cols: result = x)
    if result == nil: (result = neufInv(cols, cols.mapIt(t.cols[it].typ.sansAccents)); t.inv.add result)
    let x = result
    template relire(r: int) =
      var tx = newSeqOfCap[string](cols.len)
      for c in cols: tx.add texteIndexe(t.data[c].get(r), t.cols[c].typ)
      x.ajouter r.int32, tx
    if not x.tout: discard x.ouvrirSocle
    if x.tout or x.socle == nil and x.morts > x.nb + 10_000:
      x.vider
      x.tout = true                  # une interruption laisse l'index à refaire
      for r in 0 ..< t.alive.len: (if t.alive[r]: (s.check; relire(r)))
      x.tout = false
      if x.nb >= 200: indexASauver = true
    elif x.sales.len > 0:
      for r in toSeq(x.sales): ((if r.int < t.alive.len and t.alive[r]: relire(r.int) else: x.retirer r); x.sales.excl r; (if x.socle != nil: x.depuis.incl r))
    x.rangeVoc
  finally: rendreIndex()
proc possiblesFt(x: InvIx, f: FtF, champs: seq[int]): Possibles =
  result = ftPossibles(f, proc(m: seq[string], pre: bool): seq[int32] = x.lignesAvec(m, pre, champs))
  if not result.tous: (for d in result.l.mitems: d = x.ligneDe(d)); result.l.sort
proc possiblesTermes(x: InvIx, l: seq[FtF], champs: seq[int]): seq[int32] =
  result = ftDesTermes(l, proc(m: seq[string], pre: bool): seq[int32] = x.lignesAvec(m, pre, champs))
  for d in result.mitems: d = x.ligneDe(d)
  result.sort
proc languesFt(t: Tbl, cols: seq[int], dite: string): seq[Langue] =
  ## langues d'une recherche : celle de la clause LANGUAGE, sinon celle des colonnes, sinon le français et l'anglais ensemble
  if dite != "":
    let r = languesDe(dite)
    if not r.ok: raise err(7696, "Invalid locale ID was specified. Please verify that the locale ID is correct and corresponding language resource has been installed.")
    return r.l
  var dites = false
  if t != nil:
    for c in t.ftCols:
      if not c.startsWith("\3"): continue
      let x = c[1 .. ^1].split('\2')
      if cols.len == 0 or cols.anyIt(it >= 0 and lc(t.cols[it].name) == x[0]): (dites = true; (for l in languesDe(x[1]).l: (if l notin result: result.add l)))
  if not dites: result = DeuxLangues
proc colonnesFt(t: Tbl): seq[int] = (for i, c in t.cols: (if lc(c.name) in t.ftCols: result.add i))

proc typeeSur(types: seq[SqlType], valeur: proc(ligne, champ: int): Value, lignes: proc(): seq[int]): Typee =
  ## égalité et plage sur un champ qui n'est pas du texte : comparées selon son type
  (proc(c: int, op: char, a, b: string, ina, inb: bool): seq[int32] =
    let t = types[c]
    proc lu(x: string): tuple[ok: bool, v: Value] = (try: (true, convertTo(sv(x), ty(tNVarchar, 4000), t)) except SqlErr: (false, Null))
    let (va, vb) = ((if a == "*" and op == 'p': (true, Null) else: lu(a)), (if op == 'p' and b != "*": lu(b) else: (true, Null)))
    if not va[0] or not vb[0]: return
    for r in lignes():
      let v = valeur(r, c)
      if v.isNull: continue
      if op == '=': (if compare(v, va[1]) == 0: result.add r.int32)
      else:
        let (q, z) = ((if a == "*": 1 else: compare(v, va[1])), (if b == "*": -1 else: compare(v, vb[1])))
        if (q > 0 or q == 0 and ina) and (z < 0 or z == 0 and inb): result.add r.int32)
proc surLignes(q: LuQ, types: seq[SqlType], rows: Rows, n: int, lg: seq[Langue]): Table[int, float32] =
  ## la même recherche sur quelques lignes déjà lues : rang -> note
  let x = neufInv(toSeq(0 ..< types.len), types.mapIt(it.sansAccents))
  x.vider
  for i in 0 ..< n: (var tx: seq[string]; (for c, t in types: tx.add texteIndexe(rows[i][c], t)); x.ajouter i.int32, tx)
  x.rangeVoc
  let r = x.evaluer(q, types.mapIt(it.id in Strs), typeeSur(types, proc(l, c: int): Value = rows[l][c], proc(): seq[int] = toSeq(0 ..< n)), lg)
  for k, d in r.d: result[x.ligneDe(d).int] = r.s[k]

proc objLuc(s: Sess, nom: seq[string]): tuple[d: Db, o: Obj] =
  ## index désigné par [base.[schéma.]]nom
  var d = s.db
  if nom.len == 3 and nom[0] != "": (d = findDb(nom[0]); (if d == nil: raise err(911, "Database '" & nom[0] & "' does not exist. Make sure that the name is entered correctly.")))
  result = (d, d.objs.getOrDefault(okey(SchLuc, nom[^1])))
  if result.o == nil: raise err(7601, "L'index Lucene « " & nom.join(".") & " » n'existe pas dans la base « " & d.name & " ».")
proc objDe(d: Db, id: int): Obj = (for o in d.objs.values: (if o.id == id and o.k in {oTable, oView}: return o))
proc colonnesLuc(s: Sess, f: FicheLuc, o: Obj): tuple[noms: seq[string], rangs: seq[int], types: seq[SqlType]] =
  let cs = (if o.k == oTable: o.tbl.cols.mapIt((it.name, it.typ)) else: s.viewCols(o).mapIt((it.name, it.typ)))
  for n in @[f.cle] & f.champs:
    var k = -1
    for i, c in cs: (if ciEq(c[0], n): k = i)
    if k < 0: raise err(207, "La colonne « " & n & " » de l'index Lucene « " & f.nom & " » n'existe plus : recréez l'index.")
    result.noms.add cs[k][0]; result.rangs.add k; result.types.add cs[k][1]
proc vueAJour(s: Sess, o: Obj, etat: string): VueLuc =
  ## le contenu de la vue a pu changer : il est recalculé, seules les lignes différentes sont indexées de nouveau
  var v: VueLuc
  exclusif:
    v = vuesLuc.getOrDefault(o.id)
    let r = s.viewRel(o, initHashSet[string]())
    let sig = r.cols.mapIt(it.name & "\2" & typeName(it.typ) & (if it.typ.sansAccents: "\2ai" else: "")).join("\1")
    let neuve = v == nil or v.sig != sig
    if neuve:
      v = VueLuc(sig: sig, t: Tbl(id: newId(), name: o.name, schema: o.schema, isView: true, isVar: true))
      for c in r.cols: v.t.cols.add ColInfo(name: c.name, typ: c.typ, nullable: true)
      v.t.initData
    var av: Table[Hash, seq[int32]]
    for i in 0 ..< v.t.alive.len: (if v.t.alive[i]: av.mgetOrPut(empreinte(v.t, i), @[]).add i.int32)
    var neuves: seq[int]
    for i in 0 ..< r.rows.len:
      s.check
      let h = empreinte(r.rows[i])
      if h in av and av[h].len > 0: discard av[h].pop else: neuves.add i
    for l in av.values: (for i in l: v.t.rawDel i.int)
    for i in neuves: discard v.t.rawAdd(r.rows[i])
    v.etat = etat
    if neuve:
      # index écrits avant le dernier démarrage : chaque document y retrouve sa ligne par son contenu
      for x in vuesDisque.getOrDefault(o.id):
        if x.sig != sig: continue
        var ou: Table[Hash, seq[int32]]
        for i in 0 ..< v.t.alive.len: (if v.t.alive[i]: ou.mgetOrPut(empreinte(v.t, i), @[]).add i.int32)
        x.rattacher(ou, v.t.alive.len)
        v.t.inv.add x
      vuesDisque.del o.id
    vuesLuc[o.id] = v
  v
proc chercherLuc(s: Sess, nom: seq[string], q: string, note: bool): Rel =
  let (d, oi) = s.objLuc(nom)
  let f = lireLuc(oi)
  let lg = (if f.langue == "": @[] else: languesDe(f.langue).l)
  let o = d.objDe(f.base)
  if o == nil: raise err(208, "La table ou la vue de l'index Lucene « " & f.nom & " » n'existe plus.")
  let (noms, rangs, types) = s.colonnesLuc(f, o)
  let vers = @[d.name, o.schema, o.name]
  result = relOf(@[])
  for i, n in noms: result.cols.add RCol(name: n, typ: types[i], nullable: (if o.k == oTable: o.tbl.cols[rangs[i]].nullable else: true))
  if note: result.cols.add RCol(name: "score", typ: ty(tReal))
  let t0 = (if o.k == oTable: o.tbl else: nil)
  s.exigeLecture(vers, t0, noms.mapIt(lc(it)).toHashSet)
  if s.dry > 0: return
  let lu = lireLucene(q, noms.mapIt(lc(it)))
  let n = noms.len
  var lignes: seq[tuple[note: float32, r: Row]]
  if t0 != nil:
    let x = s.inverse(t0, rangs)
    let ver0 = t0.ver
    let tr = x.evaluer(lu, types.mapIt(it.id in Strs), typeeSur(types, proc(l, c: int): Value = t0.data[rangs[c]].get(l), proc(): seq[int] = (for r in 0 ..< t0.alive.len: (if t0.alive[r]: result.add r))), lg)
    var notes: Table[int, float32]
    var ls: seq[int32]
    for k, dd in tr.d: (let l = x.ligneDe(dd); notes[l.int] = tr.s[k]; ls.add l)
    ls.sort
    let src = new string
    let lire = Select(items: (noms & @["$rid"]).mapIt(SelItem(e: Expr(k: ekCol, parts: @["$luc", it], src: src), alias: it)), frm: @[Src(k: tsName, parts: vers, alias: "$luc")], src: src)
    let rc = s.ridsCur
    s.ridsCur = @[(t0, "$luc")]
    s.candidats = (t0, ls, "Index Lucene [" & oi.name & "]")
    let r = (try: s.masquer(s.execSelect(lire, nil, newCtx(s))) finally: (s.ridsCur = rc; s.candidats.t = nil))
    # des lignes en cours de modification se sont ajoutées : elles sont jugées sur le contenu que cette session a le droit de voir
    let sur = not t0.enMouvement and t0.ver == ver0
    let vraies = (if sur: initTable[int, float32]() else: surLignes(lu, types, r.rows, r.rows.len, lg))
    for i in 0 ..< r.rows.len:
      if not sur and i notin vraies: continue
      let w = r.rows[i]
      lignes.add (notes.getOrDefault(w[n].i.int, vraies.getOrDefault(i, 0)), w[0 ..< n])
  else:
    let propre = o.st.sel != nil and not s.enCours(o.st.sel)
    let etat = o.text & "\1" & s.stampOf(o.st.sel) & rangs.join(",")
    var v = vuesLuc.getOrDefault(o.id)
    if propre and s.isolation notin ["SNAPSHOT"] and (v == nil or v.etat != etat): v = s.vueAJour(o, etat)
    if propre and s.isolation notin ["SNAPSHOT"]:
      let x = s.inverse(v.t, rangs)
      let tr = x.evaluer(lu, types.mapIt(it.id in Strs), typeeSur(types, proc(l, c: int): Value = v.t.data[rangs[c]].get(l), proc(): seq[int] = (for r in 0 ..< v.t.alive.len: (if v.t.alive[r]: result.add r))), lg)
      for k, dd in tr.d: (let l = x.ligneDe(dd).int; lignes.add (tr.s[k], rangs.mapIt(v.t.data[it].get(l))))
    else:
      let r = s.viewRel(o, initHashSet[string]())
      let p = Rel(rows: newRows())
      for i in 0 ..< r.rows.len: (let w = r.rows[i]; p.rows.add rangs.mapIt(w[it]))
      for i, k in surLignes(lu, types, p.rows, p.rows.len, lg): lignes.add (k, p.rows[i])
  lignes.sort(proc(a, b: tuple[note: float32, r: Row]): int = cmp(b.note, a.note))         # les plus pertinentes d'abord
  for x in lignes: result.rows.add (if note: x.r & @[fv(x.note.float)] else: x.r)

proc indexLucDe(d: Db, id: int): seq[Obj] = (for o in d.objs.values: (if o.k == oLuc and lireLuc(o).base == id: result.add o))
proc doLucene(s: Sess, st: Stmt) =
  ## CREATE | DROP LUCENE INDEX nom ON table_ou_vue (clé, champs…)
  let r = s.resolve(st.names[0])
  let o = s.findObj(st.names[0])
  if o == nil or o.k notin {oTable, oView}: raise err(1088, "Cannot find the object \"" & st.names[0].join(".") & "\" because it does not exist or you do not have permissions.")
  if o.k == oTable and (o.tbl.isTemp or r.db.name == "tempdb"): raise err(1934, "Un index Lucene ne porte pas sur une table temporaire.")
  s.exigeAlter(r.db, o, o.schema)
  let k = okey(SchLuc, st.name[^1])
  let vieux = r.db.objs.getOrDefault(k)
  if st.s == "DROP":
    if vieux == nil or lireLuc(vieux).base != o.id:
      if st.flag: return
      raise err(3701, "Cannot drop the lucene index '" & o.name & "." & st.name[^1] & "', because it does not exist or you do not have permission.", 11)
    s.atomic: s.delObj(r.db, k)
    if o.k == oTable: (let f = lireLuc(vieux); (try: (let cs = s.colonnesLuc(f, o).rangs; (for i in countdown(o.tbl.inv.high, 0): (if o.tbl.inv[i].cols == cs: o.tbl.inv.delete i))) except SqlErr: discard))
    return
  if vieux != nil: raise err(1913, "Un index Lucene nommé « " & st.name[^1] & " » existe déjà dans la base « " & r.db.name & " » : la fonction lucene() ne le désigne que par son nom.")
  if st.cols.len < 2: raise err(102, "CREATE LUCENE INDEX : donnez la clé, puis au moins un champ.", 15)
  if st.cols.len > 200: raise err(1904, "Un index Lucene compte au plus 200 champs.")
  var f = FicheLuc(nom: st.name[^1], base: o.id, cle: st.cols[0], champs: st.cols[1 .. ^1])
  for (k, v) in st.opts:
    if k.toUpperAscii notin ["ANALYSEUR", "ANALYZER", "LANGUAGE", "LANGUE"]: raise err(155, "'" & k & "' is not a recognized CREATE LUCENE INDEX option.", 15)
    let l = languesDe(v.strip(chars = {'\''}))
    if not l.ok and lc(v) notin ["standard", "classic", "classique"]: raise err(50000, "Analyseur Lucene inconnu : « " & v & " ». Choix : standard, français, anglais.")
    f.langue = (if l.l.len > 0: $l.l[0] else: "")
  for i, c in st.cols: (for j in 0 ..< i: (if ciEq(st.cols[j], c): raise err(1909, "Cannot use duplicate column names in index. Column name '" & c & "' listed more than once.")))
  let cs = (try: s.colonnesLuc(f, o) except SqlErr: raise err(1911, "Une des colonnes n'existe pas dans « " & o.name & " » : " & st.cols.join(", ") & "."))
  f.cle = cs.noms[0]; f.champs = cs.noms[1 .. ^1]
  for t in cs.types: (if t.id in {tBinary, tVarbinary, tImage, tTimestamp}: raise err(1919, "Une colonne binaire n'est pas indexable par Lucene."))
  s.atomic: s.addObj(r.db, Obj(id: newId(), k: oLuc, schema: SchLuc, name: f.nom, pf: ecrireLuc(f), created: nowTicks(), modified: nowTicks()))
  # bâti tout de suite, pour que la première recherche n'attende pas
  if o.k == oTable: discard s.inverse(o.tbl, cs.rangs)
  elif s.tran == 0 and o.st.sel != nil:
    try: discard s.inverse(s.vueAJour(o, o.text & "\1" & s.stampOf(o.st.sel) & cs.rangs.join(",")).t, cs.rangs)
    except SqlErr as e: (if e.num == 3621 or s.cancelReq: raise e)
