# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- jointures par lots ----
# Les lignes intermédiaires des grandes jointures sont rangées en colonnes : un tableau d'entiers par nombre ou par date,
# et pour les textes un rang parmi des valeurs partagées, qui ne sont jamais recopiées. Une jointure range les clés du petit
# côté dans une table de hachage d'entiers (ou un simple tableau si elles sont serrées), puis y cherche celles de l'autre par
# lots de 1 024. Elle ne produit d'abord que des paires de rangs ; les colonnes utiles sont recopiées à la fin, ou lues sur
# place par l'agrégat qui suit. Tout ce qui sort du cadre repasse par les lignes ordinaires.
const VecsMin = (when defined(petits): 1 else: 2048)             ## en deçà, les lignes ordinaires suffisent
proc compterOctets(z: Cols) =
  ## inscrit au cache la place que prennent ces colonnes
  var o = 200
  for v in z.v:
    o += v.i.len * 8 + v.nul.len + 100
    if v.x != nil: o += v.x.l.len * 4
    if v.vals != nil: o += v.vals.l.len * 24
  atomicInc(pool.used, o - z.octets); atomicInc(vecsOctets, o - z.octets)
  z.octets = o
  evict(0)
proc placeVecs(o: int): bool = pool.limit <= 0 or o < pool.limit div 4 and vecsOctets + o < pool.limit div 2
proc nb(r: Rel): int {.inline.} = (if r.cv != nil: Cols(r.cv).n else: r.rows.len)
proc valeurVec(z: Cols, k, i: int, t: SqlType): Value =
  let v {.cursor.} = z.v[k]
  if v.cl == vcBoite:
    let j = (if v.x == nil: i else: v.x.l[i].int)
    return (if j < 0: Null else: v.vals.l[j])
  if v.nul.len > 0 and v.nul[i] != 0: return Null
  case v.cl
  of vcInt: (if t.id == tBit: bv(v.i[i] != 0) else: iv(v.i[i]))
  of vcDec: decimal(v.i[i], t.scale)
  of vcDT: dtv(v.i[i])
  else: fv(cast[float](v.i[i]))
proc enLignes(s: Sess, r: Rel): Rel {.discardable.} =
  ## les lignes de r, sous leur forme ordinaire
  result = r
  if r.cv == nil: return
  let z = Cols(r.cv)
  let nc = r.cols.len
  let dop = max(1, s.degre(z.n))
  var sorties = newSeq[Rows](nbMorceaux(dop, z.n))
  let ps = addr sorties
  if z.n > 0:
    discard s.repartirLignes(newCtx(s), dop, z.n, proc(w: Ouvrier, m, a, b: int) =
      var o: Rows
      for i in a ..< b:
        w.verifier
        var x = newSeqOfCap[Value](nc)
        for k in 0 ..< nc: x.add z.valeurVec(k, i, r.cols[k].typ)
        o.add move x
      ps[][m] = o, sansRetour = true)
  r.cv = nil
  r.rows = s.reunir(sorties, dop)
proc enVecs(s: Sess, r: Rel): Cols =
  ## r rangé en colonnes ; nil si une valeur ne s'y prête pas ou si la place manque
  if r.cv != nil: return Cols(r.cv)
  let n = r.rows.len
  if n >= int32.high.int or not placeVecs(n * r.cols.len * 12): return nil
  let z = Cols(n: n)
  for x in r.cols:
    let v = Vec(cl: classeDe(x.typ))
    if v.cl == vcBoite: v.vals = Vals(l: newSeqOfCap[Value](n)) else: v.i = grande[int64](n)
    z.v.add v
  for i in 0 ..< n:
    s.check
    let x = r.rows.at(i)
    for k in 0 ..< z.v.len:
      let v {.cursor.} = z.v[k]
      if v.cl == vcBoite: v.vals.l.add x[][k]
      elif x[][k].kind == vNull:
        if v.nul.len == 0: v.nul = newSeq[uint8](n)
        v.nul[i] = 1; v.i[i] = 0
      elif not x[][k].enLot(v.cl, r.cols[k].typ.scale, v.i[i]): return nil
  z.compterOctets
  z

# ---------------------------------------------------------------- lecture d'une table
type Recolte = ref object
  ## colonnes d'un morceau du parcours
  n: int
  v: seq[Vec]
  dico: seq[tuple[ent: int, l: seq[int32]]]
proc recolter(z: var Recolte, m: VM, regs: seq[int]) =
  if m.n == 0: return
  if z == nil:
    z = Recolte(dico: newSeq[tuple[ent: int, l: seq[int32]]](regs.len))
    for q in regs:
      let v = Vec(cl: m.p.ops[q].cl)
      if v.cl == vcBoite: (v.vals = Vals(); v.x = Rangs())
      z.v.add v
    for x in z.dico.mitems: x.ent = -1
  let (a, n) = (z.n, m.n)
  for j, q in regs:
    m.calculer(q)
    let r = addr m.r[q]
    let v {.cursor.} = z.v[j]
    if v.cl == vcBoite:
      v.x.l.setLen a + n
      if r.d != nil:
        let d = addr z.dico[j]
        if d.ent != m.ent: (d.ent = m.ent; d.l.setLen 0; d.l.setLen r.d.nbTextes)
        for i in 0 ..< n:
          if r.n != nil and r.n[i] != 0: v.x.l[a + i] = -1
          else:
            let c = r.bc[i]
            if d.l[c] == 0: (v.vals.l.add m.valeur(q, i); d.l[c] = v.vals.l.len.int32)
            v.x.l[a + i] = d.l[c] - 1
      else:
        for i in 0 ..< n:
          let x = m.valeur(q, i)
          if x.kind == vNull: v.x.l[a + i] = -1 else: (v.vals.l.add x; v.x.l[a + i] = v.vals.l.len.int32 - 1)
    else:
      v.i.setLen a + n
      copyMem(addr v.i[a], (if v.cl == vcFlt: cast[pointer](r.f) else: cast[pointer](r.i)), 8 * n)
      if r.n != nil: (v.nul.setLen a + n; copyMem(addr v.nul[a], r.n, n))
  z.n += n
proc assembler(s: Sess, l: var seq[Recolte], cols: seq[RCol], dop: int): Cols =
  ## les morceaux, bout à bout
  result = Cols()
  var off = newSeq[int](l.len)
  var nuls = newSeq[bool](cols.len)
  var dv = newSeq[seq[int32]](cols.len)
  for i, x in l:
    off[i] = result.n
    if x == nil: continue
    result.n += x.n
    for k in 0 ..< cols.len: (if x.v[k].nul.len > 0: nuls[k] = true)
  let n = result.n
  for k, x in cols:
    let v = Vec(cl: classeDe(x.typ))
    if v.cl == vcBoite:
      v.vals = Vals(); v.x = Rangs(l: grande[int32](n))
      dv[k] = newSeq[int32](l.len)
      for i, y in l:
        dv[k][i] = v.vals.l.len.int32
        if y != nil: (for u in y.v[k].vals.l.mitems: v.vals.l.add move u)
    else:
      v.i = grande[int64](n)
      if nuls[k]: v.nul = newSeq[uint8](n)
    result.v.add v
  let z = result
  let (pl, po, pd) = (addr l, addr off, addr dv)
  if n > 0:
    discard s.repartirLignes(newCtx(s), (if n > 100_000: dop else: 1), l.len, proc(w: Ouvrier, m, a, b: int) =
      for i in a ..< b:
        let x {.cursor.} = pl[][i]
        if x == nil: continue
        let o = po[][i]
        for k in 0 ..< z.v.len:
          let (v {.cursor.}, u {.cursor.}) = (z.v[k], x.v[k])
          if v.cl == vcBoite:
            let d = pd[][k][i]
            for j in 0 ..< x.n: v.x.l[o + j] = (if u.x.l[j] < 0: -1'i32 else: u.x.l[j] + d)
          else:
            copyMem(addr v.i[o], addr u.i[0], 8 * x.n)
            if u.nul.len > 0: copyMem(addr v.nul[o], addr u.nul[0], u.nul.len)
        pl[][i] = nil, sansRetour = true)
  z.compterOctets

# ---------------------------------------------------------------- filtre et recopie
proc vecVM(p: VProg, c: Ctx, z: Cols): VM =
  result = newVM(p, c, nil)
  result.cv[0] = z
  for k in 0 ..< z.v.len: result.vq.add (0, k)
proc cueillir(s: Sess, c: Ctx, src: array[2, Cols], rangs: array[2, ptr seq[int32]], ks: seq[tuple[c, k: int]], n, dop: int): Cols =
  ## les colonnes ks des lignes désignées par leur rang (-1 : NULL)
  result = Cols(n: n)
  for (cote, k) in ks:
    let u = src[cote].v[k]
    let v = Vec(cl: u.cl)
    if u.cl == vcBoite: (v.vals = u.vals; v.x = Rangs(l: grande[int32](n)))
    else:
      v.i = grande[int64](n)
    result.v.add v
  let z = result
  var nuls = newSeq[bool](ks.len)
  var trous: array[2, bool]
  for q in 0 .. 1: (if rangs[q] != nil: (for x in rangs[q][]: (if x < 0: (trous[q] = true; break))))
  for j, x in ks:
    if z.v[j].cl != vcBoite and (trous[x.c] or src[x.c].v[x.k].nul.len > 0): z.v[j].nul = newSeq[uint8](n)
  if n > 0:
    discard s.repartirLignes(c, dop, n, proc(w: Ouvrier, m, a, b: int) =
      for j in 0 ..< ks.len:
        let u {.cursor.} = src[ks[j].c].v[ks[j].k]
        let v {.cursor.} = z.v[j]
        let r = cast[ptr UncheckedArray[int32]](addr rangs[ks[j].c][][0])
        {.push checks: off.}
        if v.cl == vcBoite:
          if u.x == nil: (for i in a ..< b: v.x.l[i] = r[i])
          else: (for i in a ..< b: v.x.l[i] = (if r[i] < 0: -1'i32 else: u.x.l[r[i]]))
        elif v.nul.len == 0: (for i in a ..< b: v.i[i] = u.i[r[i]])
        else:
          for i in a ..< b:
            if r[i] < 0: (v.i[i] = 0; v.nul[i] = 1)
            else: (v.i[i] = u.i[r[i]]; (if u.nul.len > 0: v.nul[i] = u.nul[r[i]]))
        {.pop.}
        w.souffle, sansRetour = true)
  z.compterOctets
proc filtrerVecs(s: Sess, r: Rel, preds: seq[Expr], sc: Scope, level: int, c: Ctx): tuple[ok: bool, z: Cols, par: int] =
  let z = Cols(r.cv)
  let p = newProg(sc, level, c)
  var fs: seq[int]
  for x in preds: fs.add s.predicat(p, x)
  let dop = max(1, s.degre(z.n))
  var morceaux = newSeq[seq[int32]](nbMorceaux(dop, max(1, z.n)))
  var vms = newSeq[VM](dop)
  let (pm, pv) = (addr morceaux, addr vms)
  if z.n > 0:
    result.par = s.repartirLignes(c, dop, z.n, proc(w: Ouvrier, m, a, b: int) =
      if pv[][w.k] == nil: pv[][w.k] = vecVM(p, w.c, z)
      let vm {.cursor.} = pv[][w.k]
      var i = a
      while i < b:
        w.souffle
        vm.placer(i, min(LotN, b - i))
        i += vm.n
        for f in fs:
          if vm.n == 0: break
          vm.calculer(f)
          let v = vm.r[f].b
          vm.garderSi(nil, v[i] == 1)
        for j in 0 ..< vm.n: pm[][m].add (if vm.ix[0] == nil: int32(vm.base + j) else: vm.ix[0][j]))
    if result.par == 0: return
  var l: seq[int32]
  for x in morceaux: l.add x
  var ks: seq[tuple[c, k: int]]
  for k in 0 ..< z.v.len: ks.add (0, k)
  result.z = s.cueillir(c, [z, nil], [addr l, nil], ks, l.len, dop)
  result.ok = true

proc projeterVecs(s: Sess, r: Rel, items: seq[SelItem], cols: seq[RCol], sc: Scope, level: int, c: Ctx): tuple[z: Cols, par: int] =
  ## les expressions du SELECT, calculées par lots ; z nil : à faire ligne par ligne
  let z = Cols(r.cv)
  let p = newProg(sc, level, c)
  var regs = newSeq[int](items.len)
  let o = Cols(n: z.n)
  var calc = false
  for i, it in items:
    regs[i] = (if it.e.k == ekSlot: p.colonne(it.e.slot) else: s.lotir(p, it.e))
    let x {.cursor.} = p.ops[regs[i]]
    let t = cols[i].typ
    if x.cl != classeDe(t) or x.cl == vcDec and x.ech != t.scale or x.cl == vcDT and x.k != voCol: return
    if x.k == voCol: o.v.add z.v[x.col]                     # la colonne telle quelle, sans copie
    else:
      calc = true
      let v = Vec(cl: x.cl)
      if x.cl == vcBoite: v.vals = Vals(l: newSeq[Value](z.n)) else: (v.i = grande[int64](z.n); v.nul = newSeq[uint8](z.n))
      o.v.add v
  if calc and z.n > 0:
    if not placeVecs(z.n * 9 * items.len): return
    let dop = max(1, s.degre(z.n))
    var vms = newSeq[VM](dop)
    let pv = addr vms
    let k = s.repartirLignes(c, dop, z.n, proc(w: Ouvrier, m, a, b: int) =
      if pv[][w.k] == nil: pv[][w.k] = vecVM(p, w.c, z)
      let vm {.cursor.} = pv[][w.k]
      var i = a
      while i < b:
        w.souffle
        vm.placer(i, min(LotN, b - i))
        for j, q in regs:
          if p.ops[q].k == voCol: continue
          vm.calculer(q)
          let g = addr vm.r[q]
          let v {.cursor.} = o.v[j]
          if v.cl == vcBoite: (for u in 0 ..< vm.n: v.vals.l[i + u] = vm.valeur(q, u))
          else:
            copyMem(addr v.i[i], (if v.cl == vcFlt: cast[pointer](g.f) else: cast[pointer](g.i)), 8 * vm.n)
            if g.n != nil: copyMem(addr v.nul[i], g.n, vm.n)
        i += vm.n)
    if k == 0: return
    result.par = k
  o.compterOctets
  result.z = o

proc meilleures(s: Sess, r: Rel, ord: seq[tuple[e: Expr, t: SqlType, desc: bool]], sc: Scope, level: int, c: Ctx, k: int): bool =
  ## ORDER BY suivi d'un TOP : ne garde que les k lignes qui seront rendues, dans leur ordre d'origine. Le tri qui suit donne le même
  ## résultat que sur toutes. Faux : une clé ne se calcule pas par lots
  let z = Cols(r.cv)
  let (o, par) = s.projeterVecs(r, ord.mapIt(SelItem(e: it.e)), ord.mapIt(RCol(typ: it.t)), sc, level, c)
  if o == nil: return false
  discard par
  proc nul(v: Vec, i: int): bool {.inline.} = (if v.cl == vcBoite: v.x != nil and v.x.l[i] < 0 or v.vals.l[if v.x == nil: i else: v.x.l[i].int].kind == vNull else: v.nul.len > 0 and v.nul[i] != 0)
  proc avant(a, b: int32): bool =
    ## a passe-t-elle devant b ?
    for j in 0 ..< ord.len:
      let v {.cursor.} = o.v[j]
      let (na, nb) = (v.nul(a), v.nul(b))
      var x = 0
      if na or nb: x = int(nb) - int(na)
      else: (case v.cl
        of vcFlt: x = cmp(cast[float](v.i[a]), cast[float](v.i[b]))
        of vcBoite: x = compare(v.vals.l[if v.x == nil: a else: v.x.l[a]], v.vals.l[if v.x == nil: b else: v.x.l[b]])
        else: x = cmp(v.i[a], v.i[b]))
      if x != 0: return (x < 0) != ord[j].desc
    a < b
  # un tas dont la racine est la moins bonne des k retenues
  var t = newSeqOfCap[int32](k)
  proc descendre(i0: int) =
    var i = i0
    while true:
      var j = 2 * i + 1
      if j >= t.len: break
      if j + 1 < t.len and avant(t[j], t[j + 1]): inc j
      if not avant(t[i], t[j]): break
      swap(t[i], t[j]); i = j
  for i in 0'i32 ..< z.n.int32:
    if (i and 65535) == 0: s.check
    if t.len < k:
      t.add i
      if t.len == k: (for q in countdown(k div 2, 0): descendre(q))
    elif k > 0 and avant(i, t[0]): (t[0] = i; descendre(0))
  t.sort
  r.cv = s.cueillir(c, [z, Cols(nil)], [addr t, nil], (0 ..< z.v.len).mapIt((c: 0, k: it)), t.len, 1)
  true

# ---------------------------------------------------------------- jointure
type
  CleV = tuple[a, b: int, cl: VClasse, ns: bool]        ## registres de la clé, de chaque côté
  TableV = ref object
    ## clés du côté construit
    nk: int                     ## mots par clé, y compris celui des NULL
    k: seq[seq[int64]]
    direct: bool
    mn, mx: int64
    tete, suiv: seq[int32]      ## rang + 1 ; 0 : rien
    noms: seq[Table[VKey, int32]]
proc clesVecs(s: Sess, eq: seq[tuple[a, b: Expr, ns: bool]], pa, pb: VProg): seq[CleV] =
  ## vide : ces clés ne se réduisent pas à des entiers
  for e in eq:
    let (a, b) = (s.compile(e.a, pa.sc), s.compile(e.b, pb.sc))
    let (x, y) = s.unify(a, b, nil, nil)
    if x.t.coll != y.t.coll or not same(x.t, a.t) or not same(y.t, b.t): return @[]
    var (r, q) = (s.lotir(pa, e.a), s.lotir(pb, e.b))
    let (u, v) = (pa.ops[r].cl, pb.ops[q].cl)
    if vcBoite in {u, v}:
      if u != v or cls(x.t.id) != cls(y.t.id): return @[]
    elif (u == vcDT) != (v == vcDT): return @[]
    elif vcFlt in {u, v}: (r = pa.enReel(r); q = pb.enReel(q))
    elif vcDec in {u, v}:
      let m = max((if u == vcDec: pa.ops[r].ech else: 0), (if v == vcDec: pb.ops[q].ech else: 0))
      r = pa.echelle(r, m); q = pb.echelle(q, m)
    if r < 0 or q < 0: return @[]
    result.add (r, q, pa.ops[r].cl, e.ns)
type LecteurV = object
  ## mots des clés d'un lot
  m: seq[seq[int64]]
  p: seq[ptr UncheckedArray[int64]]
  rien: seq[uint8]              ## clé nulle : aucune égalité possible
  connus: seq[seq[int32]]       ## par texte partagé : numéro + 2, 1 : absent de l'autre côté
  h: seq[uint32]
proc preparer(nk, n: int): LecteurV =
  result = LecteurV(p: newSeq[ptr UncheckedArray[int64]](nk), rien: newSeq[uint8](LotN), connus: newSeq[seq[int32]](n), h: newSeq[uint32](LotN))
  for _ in 0 ..< nk: result.m.add newSeq[int64](LotN)
proc lireCles(x: var LecteurV, t: TableV, m: VM, cles: seq[CleV], construit: bool) =
  let n = m.n
  zeroMem(addr x.rien[0], n)
  let nuls = t.nk > cles.len
  if nuls: (zeroMem(addr x.m[cles.len][0], 8 * n); x.p[cles.len] = cast[ptr UncheckedArray[int64]](addr x.m[cles.len][0]))
  for j, c in cles:
    let q = (if construit: c.b else: c.a)
    m.calculer(q)
    let r = addr m.r[q]
    let d = cast[ptr UncheckedArray[int64]](addr x.m[j][0])
    template nulle(i: int) = (if c.ns: x.p[cles.len][i] = x.p[cles.len][i] or (1'i64 shl j) else: x.rien[i] = 1)
    {.push checks: off.}
    case c.cl
    of vcBoite:
      x.p[j] = d
      let partage = r.base != nil and r.base[].len <= 4_000_000
      if partage and x.connus[j].len != r.base[].len: (x.connus[j].setLen 0; x.connus[j].setLen r.base[].len)
      proc numero(t: TableV, j: int, v: Value, construit: bool): int32 =
        let k = VKey(v: v)
        result = t.noms[j].getOrDefault(k, -1)
        if result < 0 and construit: (result = t.noms[j].len.int32; t.noms[j][k] = result)
      for i in 0 ..< n:
        var e = 0'i32
        if partage:
          let y = r.bc[i]
          if y < 0 or r.base[][y].kind == vNull: (d[i] = 0; nulle(i); continue)
          e = x.connus[j][y]
          if e == 0: (e = t.numero(j, r.base[][y], construit) + 2; x.connus[j][y] = e)
        else:
          let v = m.valeur(q, i)
          if v.kind == vNull: (d[i] = 0; nulle(i); continue)
          e = t.numero(j, v, construit) + 2
        d[i] = e
        if e == 1: x.rien[i] = 1
      continue
    of vcFlt: (x.p[j] = d; (for i in 0 ..< n: d[i] = cast[int64](r.f[i] + 0.0)))
    else: x.p[j] = r.i
    if r.n != nil: (for i in 0 ..< n: (if r.n[i] != 0: nulle(i)))
    {.pop.}
proc hacher(x: var LecteurV, nk, n: int, masque: int) =
  {.push checks: off.}
  if nk == 1: (let p = x.p[0]; (for i in 0 ..< n: x.h[i] = uint32((melange(0, cast[uint64](p[i])) shr 7) and masque.uint64)))
  else:
    for i in 0 ..< n:
      var h = 0'u64
      for j in 0 ..< nk: h = melange(h, cast[uint64](x.p[j][i]))
      x.h[i] = uint32((h shr 7) and masque.uint64)
  {.pop.}
proc construire(s: Sess, c: Ctx, z: Cols, p: VProg, cles: seq[CleV], dop: int): TableV =
  let t = TableV(nk: cles.len + int(cles.anyIt(it.ns)), noms: newSeq[Table[VKey, int32]](cles.len))
  let n = z.n
  for _ in 0 ..< t.nk: t.k.add grande[int64](n)
  var rien = grande[uint8](n)
  let pr = addr rien
  var vms = newSeq[VM](max(1, dop))
  let pv = addr vms
  # les textes reçoivent leur numéro sur un seul fil
  if n > 0 and s.repartirLignes(c, (if cles.anyIt(it.cl == vcBoite): 1 else: max(1, dop)), n, (proc(w: Ouvrier, m, a, b: int) =
      if pv[][w.k] == nil: pv[][w.k] = vecVM(p, w.c, z)
      let vm {.cursor.} = pv[][w.k]
      var x = preparer(t.nk, cles.len)
      var i = a
      while i < b:
        w.souffle
        vm.placer(i, min(LotN, b - i))
        x.lireCles(t, vm, cles, true)
        for j in 0 ..< t.nk: copyMem(addr t.k[j][i], x.p[j], 8 * vm.n)
        copyMem(addr pr[][i], addr x.rien[0], vm.n)
        i += vm.n), (if cles.anyIt(it.cl == vcBoite): max(1024, n) else: 1024)) == 0: return nil
  t.suiv = grande[int32](n)
  {.push checks: off.}
  if t.nk == 1 and cles[0].cl != vcFlt:
    t.mn = high(int64); t.mx = low(int64)
    let k = cast[ptr UncheckedArray[int64]](if n > 0: addr t.k[0][0] else: nil)
    for i in 0 ..< n: (if rien[i] == 0: (t.mn = min(t.mn, k[i]); t.mx = max(t.mx, k[i])))
    let e = cast[uint64](t.mx) - cast[uint64](t.mn)
    t.direct = t.mx >= t.mn and e < uint64(8 * n + 65536)
    if t.direct:
      t.tete = newSeq[int32](int(e) + 1)
      for i in 0 ..< n:
        if rien[i] != 0: continue
        let q = k[i] - t.mn
        t.suiv[i] = t.tete[q]; t.tete[q] = int32(i + 1)
  if not t.direct:
    var m = 1024
    while m < 2 * n: m *= 2
    t.tete = newSeq[int32](m)
    var x = LecteurV(p: newSeq[ptr UncheckedArray[int64]](t.nk), h: newSeq[uint32](LotN))
    var a = 0
    while a < n:
      s.check
      let e = min(LotN, n - a)
      for j in 0 ..< t.nk: x.p[j] = cast[ptr UncheckedArray[int64]](addr t.k[j][a])
      x.hacher(t.nk, e, m - 1)
      for i in 0 ..< e:
        if rien[a + i] != 0: continue
        let q = x.h[i]
        t.suiv[a + i] = t.tete[q]; t.tete[q] = int32(a + i + 1)
      a += e
  {.pop.}
  t
proc anticiper(p: pointer) {.importc: "__builtin_prefetch", nodecl.}

type RenduV = tuple[ok: bool, z: Cols, testees, par: int]
proc joindreVecs(s: Sess, c: Ctx, l, r: Rel, eq: seq[tuple[a, b: Expr, ns: bool]], rest: seq[Expr], jk: JoinK, sl, sr, sa: Scope, ks: seq[int], level: int, puits: Puits, semi = 0): RenduV =
  ## semi : 1 garde les lignes de gauche qui ont une correspondance, 2 celles qui n'en ont pas
  ## ok : faux si la jointure doit se faire sur des lignes ordinaires. z : le résultat, nil si le puits l'a pris
  let (zl, zr) = (s.enVecs(l), (if s.dry > 0: nil else: s.enVecs(r)))
  if zl == nil or zr == nil: return
  let echange = semi == 0 and zl.n < zr.n                     # la table de hachage porte sur le petit côté
  let (zb, zp) = (if echange: (zl, zr) else: (zr, zl))
  let (cb, cp) = (if echange: (0, 1) else: (1, 0))              # leur place dans les paires : 0 à gauche, 1 à droite
  let (pb, pp) = (newProg((if echange: sl else: sr), level, c), newProg((if echange: sr else: sl), level, c))
  var eq2: seq[tuple[a, b: Expr, ns: bool]]
  for e in eq: eq2.add (if echange: (e.b, e.a, e.ns) else: e)
  let cles = s.clesVecs(eq2, pp, pb)
  if cles.len == 0: return
  if not placeVecs(zb.n * (8 * (cles.len + 1) + 16)): return
  let gardeP = jk == jFull or jk == (if echange: jRight else: jLeft)
  let gardeB = jk == jFull or jk == (if echange: jLeft else: jRight)
  let nl = sl.cols.len
  var tout: seq[tuple[c, k: int]]
  for k in 0 ..< sa.cols.len: tout.add (if k < nl: (0, k) else: (1, k - nl))
  let garde = ks.mapIt(tout[it])
  # la condition qui n'est pas une égalité se juge sur la paire
  let pf = newProg(sa, level, c)
  var fs: seq[int]
  for e in rest: fs.add s.predicat(pf, e)
  let dop = (if puits != nil and puits.serie: 1 else: max(1, s.degre(zp.n)))
  enReserve(zb.n * (8 * cles.len + 12)):
    let t = s.construire(c, zb, pb, cles, dop)
    if t == nil: return
    var vuB = newSeq[uint8](if gardeB: zb.n else: 0)
    var vmp, vmf, vmz = newSeq[VM](dop)
    var pieces = newSeq[array[2, seq[int32]]](if puits == nil: nbMorceaux(dop, max(1, zp.n)) + nbMorceaux(dop, max(1, zb.n)) else: 0)
    let (pvp, pvf, pvz, ppi, pvu) = (addr vmp, addr vmf, addr vmz, addr pieces, addr vuB)
    var testees, produites = 0
    let (pte, ppr) = (addr testees, addr produites)
    var pris = 0                    # place des paires, comptée dans le cache
    let ppris = addr pris
    defer: atomicDec(pool.used, pris)
    let plafond = (if pool.limit <= 0: high(int) else: pool.limit div 32)
    let paire = [zl, zr]
    proc emettre(w: Ouvrier, m: int, ip, ib: ptr UncheckedArray[int32], n: int, rg: var int64, controle: bool, vuP: ptr UncheckedArray[uint8], a0: int) =
      ## n paires trouvées ; ib : -1 si la ligne reste seule
      if n == 0: return
      var x: array[2, ptr UncheckedArray[int32]]
      x[cp] = ip; x[cb] = ib
      var n = n
      if controle and fs.len > 0:
        if pvf[][w.k] == nil:
          pvf[][w.k] = newVM(pf, w.c, nil)
          pvf[][w.k].cv = paire; pvf[][w.k].vq = tout
        let vm {.cursor.} = pvf[][w.k]
        vm.placer(0, n)
        vm.ix = x
        for f in fs:
          if vm.n == 0: break
          vm.calculer(f)
          let v = vm.r[f].b
          vm.garderSi(nil, v[i] == 1)
        n = vm.n
        x = vm.ix
      if n == 0: return
      if controle:
        if semi > 0:
          for i in 0 ..< n: vuP[x[cp][i] - a0] = 1
          return
        if vuP != nil: (for i in 0 ..< n: vuP[x[cp][i] - a0] = 1)
        if gardeB: (for i in 0 ..< n: (if x[cb][i] >= 0: pvu[][x[cb][i]] = 1))
      if puits != nil:
        if pvz[][w.k] == nil:
          pvz[][w.k] = newVM(puits.p, Ctx(s: w.c.s, cur: w.c.cur), nil)
          pvz[][w.k].cv = paire; pvz[][w.k].vq = garde
        let vm {.cursor.} = pvz[][w.k]
        vm.placer(0, n)
        vm.ix = x
        var rangs {.noinit.}: array[LotN, int64]
        for i in 0 ..< n: rangs[i] = rg + i
        rg += n
        puits.absorber(vm, w.k, cast[ptr UncheckedArray[int64]](addr rangs[0]))
      else:
        if atomicInc(ppr[], n) > plafond: abandonner()
        atomicInc(pool.used, 8 * n); atomicInc(ppris[], 8 * n)
        for q in 0 .. 1:
          let d = addr ppi[][m][q]
          let o = d[].len
          d[].setLen o + n
          if x[q] == nil: (for i in 0 ..< n: d[][o + i] = -1) else: copyMem(addr d[][o], x[q], 4 * n)
    proc sonder(w: Ouvrier, m, a, b: int) =
      if pvp[][w.k] == nil: pvp[][w.k] = vecVM(pp, w.c, zp)
      let vm {.cursor.} = pvp[][w.k]
      var x = preparer(t.nk, cles.len)
      var ip, ib {.noinit.}: array[LotN, int32]
      let (pip, pib) = (cast[ptr UncheckedArray[int32]](addr ip[0]), cast[ptr UncheckedArray[int32]](addr ib[0]))
      var vu: array[LotN, uint8]
      let pvul = (if gardeP or semi > 0: cast[ptr UncheckedArray[uint8]](addr vu[0]) else: nil)
      let tete = cast[ptr UncheckedArray[int32]](if t.tete.len > 0: addr t.tete[0] else: nil)
      let suiv = cast[ptr UncheckedArray[int32]](if t.suiv.len > 0: addr t.suiv[0] else: nil)
      var kb = newSeq[ptr UncheckedArray[int64]](t.nk)
      for j in 0 ..< t.nk: kb[j] = cast[ptr UncheckedArray[int64]](if t.k[j].len > 0: addr t.k[j][0] else: nil)
      var rg = m.int64 shl 32
      var np, essais = 0
      let court = semi > 0 and fs.len == 0        # la première correspondance suffit
      let aSuivre = gardeP and fs.len == 0        # une ligne seule sort à sa place, sinon à la fin du lot
      var i0 = a
      while i0 < b:
        w.souffle
        let n = min(LotN, b - i0)
        vm.placer(i0, n)
        x.lireCles(t, vm, cles, false)
        if gardeP or semi > 0: zeroMem(addr vu[0], n)
        template vider() =
          essais += np
          if (essais shr 14) != ((essais - np) shr 14): w.souffle
          w.emettre(m, pip, pib, np, rg, true, pvul, i0)
          np = 0
        template seul(i: int) =
          ip[np] = int32(i0 + i); ib[np] = -1
          inc np
          if np == LotN: vider()
        {.push checks: off.}
        if t.direct:
          let p = x.p[0]
          let (mn, etendue) = (t.mn, cast[uint64](t.mx) - cast[uint64](t.mn))
          for i in 0 ..< n:
            let d = cast[uint64](p[i]) - cast[uint64](mn)
            x.h[i] = (if d > etendue or x.rien[i] != 0: high(uint32) else: uint32(d))
          if t.tete.len > 100_000: (for i in 0 ..< n: (if x.h[i] != high(uint32): anticiper(addr tete[x.h[i]])))
          for i in 0 ..< n:
            if x.h[i] == high(uint32): (if aSuivre: seul(i)); continue
            var j = tete[x.h[i]]
            if j == 0 and aSuivre: seul(i)
            if court: (vu[i] = uint8(j != 0); continue)
            while j != 0:
              ip[np] = int32(i0 + i); ib[np] = j - 1
              inc np
              if np == LotN: vider()
              j = suiv[j - 1]
        else:
          x.hacher(t.nk, n, t.tete.len - 1)
          if t.tete.len > 100_000: (for i in 0 ..< n: anticiper(addr tete[x.h[i]]))
          for i in 0 ..< n:
            if x.rien[i] != 0: (if aSuivre: seul(i)); continue
            var j = tete[x.h[i]]
            var isole = aSuivre
            while j != 0:
              var egal = true
              for q in 0 ..< t.nk: (if kb[q][j - 1] != x.p[q][i]: egal = false)
              if egal and court: (vu[i] = 1; break)
              if egal:
                isole = false
                ip[np] = int32(i0 + i); ib[np] = j - 1
                inc np
                if np == LotN: vider()
              j = suiv[j - 1]
            if isole: seul(i)
        vider()
        if gardeP and not aSuivre or semi > 0:
          let voulu = uint8(semi == 1)
          for i in 0 ..< n: (if vu[i] == voulu: (ip[np] = int32(i0 + i); ib[np] = -1; inc np))
          w.emettre(m, pip, pib, np, rg, false, nil, i0)
          np = 0
        {.pop.}
        i0 += n
      atomicInc pte[], essais
    proc seules(w: Ouvrier, m, a, b: int) =
      ## lignes du côté construit restées sans correspondance
      var ip, ib {.noinit.}: array[LotN, int32]
      let (pip, pib) = (cast[ptr UncheckedArray[int32]](addr ip[0]), cast[ptr UncheckedArray[int32]](addr ib[0]))
      var rg = (m.int64 + (1 shl 24)) shl 32
      let m2 = m + (if puits == nil: nbMorceaux(dop, max(1, zp.n)) else: 0)
      var np = 0
      for j in a ..< b:
        if pvu[][j] == 0: (ip[np] = -1; ib[np] = j.int32; inc np)
        if np == LotN or j == b - 1:
          w.souffle
          w.emettre(m2, pip, pib, np, rg, false, nil, 0)
          np = 0
    proc tour(): int =
      pte[] = 0; ppr[] = 0
      for x in pvu[].mitems: x = 0
      result = (if zp.n > 0: s.repartirLignes(c, dop, zp.n, sonder) else: 1)
      if result > 0 and gardeB and zb.n > 0:
        let k = s.repartirLignes(c, dop, zb.n, seules)
        result = (if k == 0: 0 else: max(k, result))
    if puits != nil:
      if not puits.executer(dop, tour): return
      return (true, Cols(nil), testees, puits.par)
    let k = tour()
    if k == 0: return
    var paires: array[2, seq[int32]]
    var n = 0
    for x in pieces: n += x[0].len
    evict(0)
    for q in 0 .. 1:
      paires[q] = grande[int32](n)
      var o = 0
      for x in pieces.mitems:
        if x[q].len > 0: copyMem(addr paires[q][o], addr x[q][0], 4 * x[q].len)
        o += x[q].len
        x[q] = @[]
    if n >= int32.high.int or not placeVecs(n * 8 * max(1, garde.len)): return
    result = (true, s.cueillir(c, paire, [addr paires[0], addr paires[1]], garde, n, max(1, s.degre(n))), testees, k)
