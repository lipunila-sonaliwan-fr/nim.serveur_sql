# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- index de vecteurs, de formes et de JSON ----
# Chacun répond à la même question : quelles lignes faut-il examiner ? Il peut en donner trop, jamais trop peu (sauf l'index de
# vecteurs, approché par nature) : la condition est toujours recontrôlée sur la ligne elle-même. Une ligne
# modifiée est notée, puis relue à la recherche suivante.
# Leur contenu, en mémoire et sur disque, est dans indexspe.nim.

# ---------------------------------------------------------------- vecteurs
proc chiffresDe(v: Value, d16, normer: bool, d: ptr UncheckedArray[float32], n: int) =
  if d16: (let l = vecteur(v.s[], true); (for i in 0 ..< n: d[i] = l[i])) else: copyMem(d, addr v.s[][0], 4 * n)
  if normer:
    var s = 0.0
    for i in 0 ..< n: s += d[i].float * d[i].float
    if s > 0: (let k = float32(1 / sqrt(s)); (for i in 0 ..< n: d[i] = d[i] * k))
proc ecart(a, b: ptr UncheckedArray[float32], n: int, produit: bool): float32 =
  ## carré de la distance, ou opposé du produit scalaire
  const L = 8
  var p: array[L, float32]
  {.push checks: off.}
  var i = 0
  while i + L <= n:
    if produit: (for j in 0 ..< L: p[j] += a[i + j] * b[i + j])
    else: (for j in 0 ..< L: (let u = a[i + j] - b[i + j]; p[j] += u * u))
    i += L
  while i < n:
    if produit: p[0] += a[i] * b[i] else: (let u = a[i] - b[i]; p[0] += u * u)
    inc i
  {.pop.}
  for x in p: result += x
  if produit: result = -result
template adr(l: seq[float32], i: int): ptr UncheckedArray[float32] = cast[ptr UncheckedArray[float32]](unsafeAddr l[i])
proc plusProche(x: SpeV, v: ptr UncheckedArray[float32]): int =
  var m = Inf.float32
  for k in 0 ..< x.centres.len div x.d: (let e = ecart(v, x.centres.adr(k * x.d), x.d, false); (if e < m: (m = e; result = k)))
proc batir(s: Sess, x: SpeV, t: Tbl) =
  ## centres : k-moyennes sur un échantillon, puis chaque vecteur rejoint le centre le plus proche
  var rs: seq[int32]
  let cd = t.data[x.col]
  for r in 0 ..< t.alive.len: (if t.alive[r] and not cd.get(r).isNull: rs.add r.int32)
  let n = rs.len
  let k = max(1, int(sqrt(n.float)))
  let (d, norm) = (x.d, x.mesure == 'c')
  var listes = newSeq[seq[int32]](if n == 0: 0 else: k)
  x.centres = newSeq[float32](if n == 0: 0 else: k * d)
  x.appris = n
  if n == 0: (x.batir listes; return)
  let ne = min(n, 40 * k)
  var ech = newSeq[float32](ne * d)
  var rnd = initRand(n * 31 + d)
  var ordre = rs
  for i in 0 ..< ne: (let j = rnd.rand(i .. n - 1); swap(ordre[i], ordre[j]))
  for i in 0 ..< ne: chiffresDe(cd.get(ordre[i]), x.d16, norm, ech.adr(i * d), d)
  for i in 0 ..< k: copyMem(addr x.centres[i * d], addr ech[i * d], 4 * d)
  let dop = max(1, (if n * k * d > 5_000_000: s.degre(high(int32)) else: 1))
  var a = newSeq[int32](ne)
  let pa = addr a
  let pe = addr ech
  let c = newCtx(s)
  for tour in 0 ..< 8:
    discard s.repartirLignes(c, dop, ne, (proc(w: Ouvrier, m, a, b: int) = (for i in a ..< b: (w.verifier; pa[][i] = x.plusProche(pe[].adr(i * d)).int32))), sansRetour = true)
    var nb = newSeq[int](k)
    var so = newSeq[float](k * d)
    for i in 0 ..< ne: (let q = a[i].int; inc nb[q]; (for j in 0 ..< d: so[q * d + j] += ech[i * d + j].float))
    for q in 0 ..< k:
      if nb[q] == 0: (let i = rnd.rand(ne - 1); copyMem(addr x.centres[q * d], addr ech[i * d], 4 * d))
      else:
        for j in 0 ..< d: x.centres[q * d + j] = float32(so[q * d + j] / nb[q].float)
        if norm:
          var l = 0.0
          for j in 0 ..< d: l += x.centres[q * d + j].float ^ 2
          if l > 0: (let f = float32(1 / sqrt(l)); (for j in 0 ..< d: x.centres[q * d + j] *= f))
  var z = newSeq[int32](n)
  let pz = addr z
  discard s.repartirLignes(c, dop, n, (proc(w: Ouvrier, m, a, b: int) =
    var v = newSeq[float32](d)
    for i in a ..< b:
      w.verifier
      chiffresDe(cd.get(rs[i]), x.d16, norm, v.adr(0), d)
      pz[][i] = x.plusProche(v.adr(0)).int32), sansRetour = true)
  for i in 0 ..< n: listes[z[i]].add rs[i]
  x.batir listes
proc chercher(x: SpeV, v: Value, k: int): seq[int32] =
  ## les lignes des groupes les plus proches : assez pour en trouver k, et de quoi ne pas trop se tromper
  let nl = x.groupes
  if nl == 0: return
  var q = newSeq[float32](x.d)
  chiffresDe(v, x.d16, x.mesure == 'c', q.adr(0), x.d)
  var l = newSeq[tuple[e: float32, i: int32]](nl)
  for i in 0 ..< nl: l[i] = (ecart(q.adr(0), x.centres.adr(i * x.d), x.d, x.mesure == 'd'), i.int32)
  l.sort
  let sondes = max(8, int(2.5 * sqrt(nl.float)) + k div max(1, x.nb div nl))
  for i in 0 ..< nl:
    if i >= sondes and result.len >= 4 * k: break
    x.groupe(l[i].i, result)

# ---------------------------------------------------------------- tenue à jour
proc boiteDe(v: Value, geog: bool): tuple[g: Geo, b: Boite] = (let g = lireSerie(v.s[], geog); (g, g.boite(geog)))
proc special(s: Sess, t: Tbl, x: Index): IxSpe =
  ## l'index, bâti s'il le faut et à jour
  prendreIndex()
  try:
    let cd = t.data[x.incl[0]]
    if x.spe == nil: x.spe = t.neufSpe(x)
    result = x.spe
    result.ouvrir
    let geog = t.cols[result.col].typ.id == tGeog
    if not result.tout:
      if result.sales.len > result.nb div 3 + 1000: result.tout = true
      # les centres ne disent plus rien de vecteurs trois fois plus nombreux
      elif result of SpeV and (result.nb + result.depuis.len > 4 * SpeV(result).appris + 1000 or SpeV(result).groupes == 0 and result.sales.len > 0): result.tout = true
    if result.tout:
      if result of SpeJ:
        var b = SpeJ(result).batisseur
        for r in 0 ..< t.alive.len: (if t.alive[r]: (s.check; b.ajouter(r.int32, cd.get(r))))
        b.clore
      elif result of SpeG:
        let z = SpeG(result)
        z.neuf; z.viderFormes
        var l: seq[Forme]
        for r in 0 ..< t.alive.len:
          if not t.alive[r]: continue
          s.check
          let v = cd.get(r)
          if v.isNull: (z.noterVide r.int32; continue)
          let (g, b) = boiteDe(v, geog)
          if g.vide: z.noterVide r.int32
          else:
            l.add (b, r.int32)
            z.srid = (if z.srid in [-2, g.srid]: g.srid else: -1)
        z.batir l
      else:
        result.neuf
        s.batir(SpeV(result), t)
      if result.nb >= 200 and not result.fugace: indexASauver = true
    elif result.sales.len > 0:
      for r in toSeq(result.sales):
        let v = (if r.int < t.alive.len and t.alive[r]: cd.get(r) else: Null)
        let vit = r.int < t.alive.len and t.alive[r]
        if result of SpeJ: SpeJ(result).relire(r, v)
        elif result of SpeG:
          if v.isNull: (SpeG(result).oublier r; (if vit: SpeG(result).noterVide r))
          else: (let (g, b) = boiteDe(v, geog); SpeG(result).relire(r, g, b, g.vide))
        else:
          let z = SpeV(result)
          if v.isNull: z.relire(r, -1)
          else:
            var q = newSeq[float32](z.d)
            chiffresDe(v, z.d16, z.mesure == 'c', q.adr(0), z.d)
            z.relire(r, z.plusProche(q.adr(0)))
        result.depuis.incl r
        result.sales.excl r
    atomicInc x.seeks
  finally: rendreIndex()

proc communes(a, b: seq[int32]): seq[int32] =
  var i, j = 0
  while i < a.len and j < b.len:
    if a[i] == b[j]: (result.add a[i]; inc i; inc j) elif a[i] < b[j]: inc i else: inc j

# ---------------------------------------------------------------- conditions reconnues
type Piste = object
  ## une condition du WHERE à laquelle un index particulier répond
  ix: Index
  lignes: proc(c: Ctx): seq[int32]
type Etendue = tuple[a, b: Cle]
const Nombres = Ints + {tDec, tFloat} - {tBit}
const FormesOui = ["stintersects", "stcontains", "stwithin", "stoverlaps", "sttouches", "stequals", "stcrosses", "filter"]
proc pistes(s: Sess, t: Tbl, sc: Scope, p: Expr, own: proc(e: Expr): int, libre: proc(e: Expr): bool): seq[Piste] =
  proc index(g: char, col: int): Index = (for x in t.ixs: (if x.genre == g and x.incl == @[col] and not x.disabled: return x))
  proc json(col: int, chemin: Expr, gen: proc(ch: string, c: Ctx): seq[Etendue]): seq[Piste] =
    if col < 0 or chemin != nil and not libre(chemin): return
    let ix = index('J', col)
    if ix == nil: return
    let f = (if chemin == nil: nil else: s.toT(s.compile(chemin, sc), ty(tNVarchar, -1)).f)
    result.add Piste(ix: ix, lignes: proc(c: Ctx): seq[int32] =
      let v = (if f == nil: sv("$") else: f(c))
      if v.isNull: return
      let ch = cheminNet(v.s[])
      let x = SpeJ(s.special(t, ix))
      if ch == "" or not x.couvre(ch): raise newException(Interrompu, "")
      result = x.partout
      for h in gen(ch, c):
        x.lignes(h.a, h.b, result)
        if result.len > t.live + 1000: raise newException(Interrompu, "")      # autant tout lire
      nettes(result))
  proc marge(t: SqlType): float = (if t.id == tDec: pow(10.0, -t.scale.float) else: 0.0)
  proc nombres(ch: string, lo, hi, m: float): Etendue =
    ## les nombres de lo à hi, avec de quoi couvrir les arrondis d'une conversion
    let (a, b) = (lo - m - abs(lo) * 1e-14, hi + m + abs(hi) * 1e-14)
    (cleN(ch, a), cleN(ch, b))
  proc valeurs(l: seq[Expr], direct: bool, large = -1.0): proc(ch: string, c: Ctx): seq[Etendue] =
    ## clés des constantes cherchées ; nil si leur type ne s'y prête pas. large >= 0 : la colonne est lue comme un nombre, à large près
    var fs: seq[tuple[f: Fn, nb: bool, m: float]]
    for e in l:
      if not libre(e): return nil
      let ce = s.compile(e, sc)
      if ce.t.id in Strs and large < 0: fs.add (ce.f, false, 0.0)
      elif ce.t.id in Nombres: fs.add (s.toT(ce, ty(tFloat)).f, true, (if direct: 0.0 else: max(large, ce.t.marge)))
      else: return nil
    result = proc(ch: string, c: Ctx): seq[Etendue] =
      for (f, nb, m) in fs:
        let v = f(c)
        if v.isNull: continue
        for q in (if direct: @[ch, ch & "[*]"] else: @[ch]):
          if nb: result.add nombres(q, v.f, v.f, m) else: (let k = cleS(q, v); result.add (k, k))
  proc intervalle(lo, hi: Expr, large: float): proc(ch: string, c: Ctx): seq[Etendue] =
    ## lo, hi : bornes comprises ; nil : aucune
    var fs: array[2, Fn]
    var m = large
    for i, e in [lo, hi]:
      if e == nil: continue
      if not libre(e): return nil
      let ce = s.compile(e, sc)
      if ce.t.id notin Nombres: return nil
      m = max(m, ce.t.marge)
      fs[i] = s.toT(ce, ty(tFloat)).f
    result = proc(ch: string, c: Ctx): seq[Etendue] =
      var b = [-Inf, Inf]
      for i in 0 .. 1:
        if fs[i] != nil: (let v = fs[i](c); (if v.isNull: return); b[i] = v.f)
      if b[0] <= b[1]:
        var r = nombres(ch, b[0], b[1], m)
        if b[0] == -Inf: r.a = cleN(ch, -Inf)
        if b[1] == Inf: r.b = cleN(ch, Inf)
        result.add r
  proc valeurJson(e: Expr): tuple[col: int, chemin: Expr, large: float] =
    ## large : -1 si la valeur reste un texte, sinon la précision du nombre qui en est tiré
    result = (-1, nil, -1.0)
    var x = e
    if x.k == ekCast and x.a.len == 1 and x.typ.id in Nombres:
      let t = (try: s.compile(x, sc).t except SqlErr: return)
      if t.id notin Nombres: return
      result.large = t.marge
      x = x.a[0]
    if x.k != ekFunc or x.s != "JSON_VALUE" or x.a.len notin 1 .. 2: return
    let t = (try: s.compile(x, sc).t except SqlErr: return)
    if t.id notin Strs:
      if t.id notin Nombres: return
      result.large = max(result.large, t.marge)
    result.col = own(x.a[0]); result.chemin = (if x.a.len > 1: x.a[1] else: nil)
  proc vaut1(e: Expr): bool = e.k == ekLit and e.val.kind == vInt and e.val.i == 1
  if p.k == ekInList and not p.neg:
    let j = valeurJson(p.a[0])
    if j.col >= 0:
      let v = valeurs(p.a[1 .. ^1], false, j.large)
      if v != nil: return json(j.col, j.chemin, v)
  if p.k == ekBetween and not p.neg:
    let j = valeurJson(p.a[0])
    if j.col >= 0:
      let v = intervalle(p.a[1], p.a[2], max(0.0, j.large))
      if v != nil: return json(j.col, j.chemin, v)
  if p.k != ekBin or p.op notin ["=", "<", "<=", ">", ">="]: return
  for (x, y, o) in [(p.a[0], p.a[1], p.op), (p.a[1], p.a[0], (case p.op
      of "<": ">"
      of "<=": ">="
      of ">": "<"
      of ">=": "<="
      else: "="))]:
    if x.k in {ekFunc, ekCast}:
      let j = valeurJson(x)
      if j.col >= 0:
        let v = (if o == "=": valeurs(@[y], false, j.large) elif o[0] == '<': intervalle(nil, y, max(0.0, j.large)) else: intervalle(y, nil, max(0.0, j.large)))
        if v != nil: return json(j.col, j.chemin, v)
    if o == "=" and x.k == ekFunc:
      if x.s == "JSON_PATH_EXISTS" and x.a.len == 2 and y.vaut1:
        return json(own(x.a[0]), x.a[1], proc(ch: string, c: Ctx): seq[Etendue] = @[(a: cleE(ch), b: cleE(ch))])
      if x.s == "JSON_CONTAINS" and x.a.len in 2 .. 3 and y.vaut1:
        let v = valeurs(@[x.a[1]], true)
        if v != nil: return json(own(x.a[0]), (if x.a.len > 2: x.a[2] else: nil), v)
    if x.k == ekMethod and x.op == "\1g" and x.a.len == 2:
      let m = lc(x.s)
      let pres = m == "stdistance" and o in ["<", "<="] and libre(y)
      if not pres and not (m in FormesOui and o == "=" and y.vaut1): continue
      for (g, q) in [(x.a[0], x.a[1]), (x.a[1], x.a[0])]:
        let col = own(g)
        if col < 0 or not libre(q): continue
        let ix = index('G', col)
        if ix == nil: continue
        let geog = t.cols[col].typ.id == tGeog
        let f = s.toT(s.compile(q, sc), t.cols[col].typ).f
        let d = (if pres: s.toT(s.compile(y, sc), ty(tFloat)).f else: nil)
        return @[Piste(ix: ix, lignes: proc(c: Ctx): seq[int32] =
          let v = f(c)
          let r = (if d == nil: fv(0) else: d(c))
          if v.isNull or r.isNull or r.f < 0: return
          let z = SpeG(s.special(t, ix))
          result = z.chercher(objet(v, geog).boite(geog, r.f)))]
proc findCte(sc: Scope, n: string): CteDef
proc seuleTable(s: Sess, q: Select, parent: Scope): Tbl =
  ## la table que lit ce SELECT, s'il n'en lit qu'une et rend ses lignes une à une
  if q.frm.len != 1 or q.frm[0].k != tsName or q.frm[0].asOf != nil or q.frm[0].asOfAll or q.isDist or q.group.len > 0 or q.groupSets.len > 0 or q.having != nil: return
  let nm = q.frm[0].parts
  if nm.len == 1:
    if parent.findCte(lc(nm[0])) != nil or q.ctes.anyIt(ciEq(it.name, nm[0])): return
    if s.frame != nil and (s.frame.ins != nil or s.frame.del != nil) and lc(nm[0]) in ["inserted", "deleted"]: return
  try: s.findTbl(nm) except SqlErr: nil
proc parVoisines(s: Sess, q: Select, parent: Scope, k: int, c: Ctx): tuple[t: Tbl, l: seq[int32], acces: string] =
  ## TOP (k) … ORDER BY colonne.STDistance(constante) : de quoi contenir les k plus proches, sans rien lire d'autre
  if q.ord.len != 1 or q.ord[0].desc or k < 1 or k > 10_000 or q.ctes.len > 0: return
  var e = q.ord[0].e
  if e.k == ekCol and e.parts.len == 1: (for it in q.items: (if ciEq(it.alias, e.parts[0]): e = it.e))
  if e.k != ekMethod or e.op != "\1g" or e.a.len != 2 or lc(e.s) != "stdistance": return
  let t = s.seuleTable(q, parent)
  if t == nil or not t.ixs.anyIt(it.genre == 'G') or t.live < 200 or k > t.live div 8: return
  # une modification en cours, ou une ancienne version encore lisible, pourrait cacher l'une des plus proches
  if t.chg.len > 0 or t.vers.len > 0 or t.anc.len > 0 or t.mass != nil: return
  var fen = false
  for it in q.items: walk(it.e, proc(x: Expr): bool = ((if x.isAgg or x.over != nil: fen = true); true))
  if fen: return
  let al = (if q.frm[0].alias != "": q.frm[0].alias else: t.name)
  proc col(x: Expr): int = (if x.k == ekCol and (x.parts.len == 1 or ciEq(x.parts[^2], al)): t.colIdx(x.parts[^1]) else: -1)
  for (g, v) in [(e.a[0], e.a[1]), (e.a[1], e.a[0])]:
    let i = col(g)
    if i < 0 or v.hasSel or t.cols[i].typ.id notin Geos: continue
    var deLigne = false
    walk(v, proc(x: Expr): bool = ((if x.k == ekCol and col(x) >= 0: deLigne = true); true))
    if deLigne: continue
    if q.where != nil:
      if q.where.k != ekIsNull or not q.where.neg: return
      let w = q.where.a[0]
      if col(w) != i and w.text != e.text: return
    for ix in t.ixs:
      if ix.genre != 'G' or ix.incl != @[i] or ix.disabled: continue
      let geog = t.cols[i].typ.id == tGeog
      let x = (try: s.toT(s.compile(v, parent), t.cols[i].typ).f(c) except SqlErr: return)
      if x.isNull: return
      let o = (try: objet(x, geog) except SqlErr: return)
      if o.vide: return
      let z = SpeG(s.special(t, ix))
      if z.srid != o.srid: return               # des distances seraient NULL
      return (t, z.voisines(o.boite(geog), k, geog, 6_378_137.0), "Spatial Index Seek [" & ix.name & "]")
proc parVecteurs(s: Sess, q: Select, parent: Scope, k: int, c: Ctx): tuple[t: Tbl, l: seq[int32], acces: string] =
  ## TOP (k) WITH APPROXIMATE … ORDER BY VECTOR_DISTANCE(mesure, constante, colonne) : les candidats que donne l'index
  if q.ord.len != 1 or q.ord[0].desc or q.offset != nil: return
  var e = q.ord[0].e
  if e.k == ekCol and e.parts.len == 1: (for it in q.items: (if ciEq(it.alias, e.parts[0]): e = it.e))
  if e.k != ekFunc or e.s != "VECTOR_DISTANCE" or e.a.len != 3: return
  let t = s.seuleTable(q, parent)
  if t == nil: return
  let al = (if q.frm[0].alias != "": q.frm[0].alias else: t.name)
  proc col(x: Expr): int = (if x.k == ekCol and (x.parts.len == 1 or ciEq(x.parts[^2], al)): t.colIdx(x.parts[^1]) else: -1)
  for (g, v) in [(e.a[1], e.a[2]), (e.a[2], e.a[1])]:
    let i = col(g)
    if i < 0 or v.hasSel or v.k == ekCol and col(v) >= 0: continue
    for ix in t.ixs:
      if ix.genre != 'V' or ix.incl != @[i] or ix.disabled: continue
      let m = s.toT(s.compile(e.a[0], parent), ty(tNVarchar, 20)).f(c)
      if m.isNull or lc(m.s[]) != (case ix.reglages.mesureDe
        of 'e': "euclidean"
        of 'd': "dot"
        else: "cosine"): continue
      let x = (try: s.toT(s.compile(v, parent), t.cols[i].typ).f(c) except SqlErr: return)
      if x.isNull: return
      var l = SpeV(s.special(t, ix)).chercher(x, k)
      nettes(l)
      if q.where == nil or q.where.k == ekIsNull and q.where.neg and col(q.where.a[0]) == i:
        # aucun autre filtre : autant ne garder que les meilleurs
        let z = SpeV(ix.spe)
        let cd = t.data[i]
        var (u, w) = (newSeq[float32](z.d), newSeq[float32](z.d))
        chiffresDe(x, z.d16, z.mesure == 'c', u.adr(0), z.d)
        var m: seq[tuple[e: float32, r: int32]]
        for r in l:
          if not t.alive[r]: continue
          let y = cd.get(r)
          if y.isNull: continue
          if z.d16 or z.mesure == 'c':
            chiffresDe(y, z.d16, z.mesure == 'c', w.adr(0), z.d)
            m.add (ecart(u.adr(0), w.adr(0), z.d, z.mesure == 'd'), r)
          else: m.add (ecart(u.adr(0), cast[ptr UncheckedArray[float32]](addr y.s[][0]), z.d, z.mesure == 'd'), r)
        m.sort
        m.setLen min(m.len, k + 8)
        l = m.mapIt(it.r)
        nettes(l)
      return (t, l, "Vector Index Seek [" & ix.name & "]")
