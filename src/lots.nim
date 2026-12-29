# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- calcul par lots ----
# Les grands parcours et les grands agrégats traitent les lignes par lots de 1 024 : chaque expression est calculée d'un
# coup sur tout le lot, dans des tableaux de nombres, et les sommes s'accumulent au fil de la lecture sans qu'aucune ligne
# ne soit gardée. Un décimal y est un entier à échelle fixe. Ce qui n'a pas de forme rapide (LIKE, SUBSTRING…) est calculé
# par la fermeture ordinaire, une fois par texte distinct du segment ou par valeur récemment vue.
# Dès qu'un cas sort du cadre (dépassement, division par zéro, décimal trop grand), le lot renonce : l'opérateur
# recommence ligne par ligne, et rend le même résultat ou la même erreur qu'avant.
const
  LotN = 1024
  MemoN = 4096
type
  VClasse = enum vcInt, vcDec, vcDT, vcFlt, vcBool, vcBoite
  VOpK = enum voCol, voKonst, voCmpI, voCmpF, voArI, voArF, voEch, voIF, voDF, voEt, voOu, voNon, voNul, voCas, voDans, voDico, voMemo, voBoite
  VOp = object
    ## l'opération numéro i remplit le registre i
    k: VOpK
    cl: VClasse
    o: char                     ## opérateur ; '{' : <=, '}' : >=, '!' : <>
    ech: int                    ## échelle, pour vcDec
    t: SqlType
    a, b, c, col: int
    lo, hi: int64
    f: Fn
    v: Value
    cols: seq[int]              ## registres des colonnes dont f a besoin
    j: ClesJ
    lf: LikeFixe                ## colonne LIKE 'modèle simple' : jugé sans passer par une valeur
    lneg: bool
    laux: int16
  VProg = ref object
    ops: seq[VOp]
    vus: Table[string, int]     ## une expression répétée n'est calculée qu'une fois
    level, nc: int
    sc: Scope
    c: Ctx                      ## pour les constantes : lignes des portées englobantes
  Rangs = ref object
    l: seq[int32]
  Vals = ref object
    l: seq[Value]
  Vec = ref object
    ## une colonne de lignes intermédiaires. Nombres et dates : i (les bits, pour un réel) et nul, vide s'il n'y en a aucun.
    ## Le reste : une valeur de vals, partagée, au rang donné par x (-1 : NULL ; x absent : son propre rang)
    cl: VClasse
    i: seq[int64]
    nul: seq[uint8]
    vals: Vals
    x: Rangs
  ColsObj = object of RootObj
    n, octets: int
    v: seq[Vec]
  Cols = ref ColsObj            ## lignes intermédiaires rangées en colonnes
  VReg = object
    i: ptr UncheckedArray[int64]
    f: ptr UncheckedArray[float]
    b: ptr UncheckedArray[uint8]        ## vcBool : 0 faux, 1 vrai, 2 inconnu
    n: ptr UncheckedArray[uint8]        ## 1 : NULL ; nil si aucun
    ver: int                    ## sélection pour laquelle le registre est à jour
    base: ptr seq[Value]        ## colonne de Cols : ses valeurs, au rang bc (-1 : NULL)
    d {.cursor.}: Seg           ## colonne de texte lue dans un segment : lui-même, pour ses textes ; leurs rangs dans bc
    bi: seq[int64]
    bf: seq[float]
    bb, bn: seq[uint8]
    bc: seq[int32]
    bv: seq[Value]
    # souvenirs de voDico et de voMemo
    mk, mi: seq[int64]
    me: seq[uint8]
    mv: seq[Value]
    seg: int
  VM = ref object
    ## machine propre à un fil
    p: VProg
    r: seq[VReg]
    c: Ctx
    ligne: Row
    n, ver: int
    sel: seq[int32]             ## rangs retenus dans le segment
    plein: bool                 ## ils se suivent
    un: Unit                    ## source : une table ; nil : les registres des colonnes sont remplis par l'appelant
    seg, base, ent: int         ## ent change à chaque entrée dans un segment : les codes d'un dictionnaire ne valent que jusque-là
    pins: seq[ColData]
    # source : une ou deux Cols, à la place d'une table
    cv: array[2, Cols]
    vq: seq[tuple[c, k: int]]   ## pour chaque colonne de la portée : laquelle des deux, et sa colonne
    ix: array[2, ptr UncheckedArray[int32]]     ## rangs des lignes du lot ; nil : elles se suivent à partir de base
    bx: array[2, seq[int32]]
when defined(linux):
  proc madvise(p: pointer, n: csize_t, a: cint): cint {.importc, header: "<sys/mman.h>".}
  let MADV_HUGEPAGE {.importc, header: "<sys/mman.h>", nodecl.}: cint
proc grandesPages(p: pointer, n: int) =
  ## un grand bloc touché de bout en bout : des pages de 2 Mo coûtent bien moins de défauts
  when defined(linux):
    if n >= 4 shl 20:
      let a = (cast[uint](p) + 4095) and not 4095'u
      discard madvise(cast[pointer](a), csize_t(cast[uint](p) + n.uint - a), MADV_HUGEPAGE)
proc grande[T](n: int): seq[T] =
  ## une suite sans valeurs initiales
  result = newSeqUninit[T](n)
  if n * sizeof(T) >= 4 shl 20: grandesPages(addr result[0], n * sizeof(T))
var groupesOctets = 0           ## octets pris par tous les groupes en cours, toutes sessions confondues
var vecsOctets = 0              ## octets pris par toutes les Cols vivantes
proc `=destroy`(z: ColsObj) =
  if z.octets > 0: (atomicDec(pool.used, z.octets); atomicDec(vecsOctets, z.octets))
  `=destroy`(z.v)
proc fois(a, b: clonglong, r: ptr clonglong): bool {.importc: "__builtin_smulll_overflow", nodecl.}
proc plus(a, b: clonglong, r: ptr clonglong): bool {.importc: "__builtin_saddll_overflow", nodecl.}
proc moins(a, b: clonglong, r: ptr clonglong): bool {.importc: "__builtin_ssubll_overflow", nodecl.}

# ---------------------------------------------------------------- compilation
proc classeDe(t: SqlType): VClasse =
  if t.id in Ints: vcInt elif t.id in Decs: vcDec elif t.id in Dates and t.id != tDTO: vcDT elif t.id in {tFloat, tReal}: vcFlt else: vcBoite
proc reg(p: VProg, cle: string, o: VOp): int =
  result = p.vus.getOrDefault(cle, -1)
  if result >= 0: return
  result = p.ops.len
  p.ops.add o
  p.vus[cle] = result
proc enLot(v: Value, cl: VClasse, ech: int, x: var int64): bool {.inline.} =
  ## valeur non nulle vers l'entier (ou les bits du réel) qui la représente
  case cl
  of vcInt: (if v.kind != vInt: return false); x = v.i
  of vcDT: (if v.kind != vDT: return false); x = v.i
  of vcFlt: (if v.kind != vFloat: return false); x = cast[int64](v.f)
  of vcBool: (if v.kind != vInt: return false); x = int64(v.i != 0)
  of vcDec:
    if v.kind == vDec:
      let d {.cursor.} = v.d
      if d.hi != 0 or d.lo > uint64(high(int64)): return false
      x = (if d.neg: -int64(d.lo) else: int64(d.lo))
      if d.scale != ech:
        if d.scale > ech or d.scale < ech - 18: return false
        for _ in d.scale ..< ech: (var y: clonglong; (if fois(x, 10, addr y): return false); x = y)
    elif v.kind == vInt:
      x = v.i
      if ech > 18: return false
      for _ in 0 ..< ech: (var y: clonglong; (if fois(x, 10, addr y): return false); x = y)
    else: return false
  of vcBoite: return false
  true
proc konst(p: VProg, v: Value, cl: VClasse, ech: int, t: SqlType): int =
  var o = VOp(k: voKonst, cl: cl, ech: ech, t: t, v: v)
  if v.kind != vNull and cl != vcBoite and not v.enLot(cl, ech, o.lo): return -1
  p.reg("k" & $ord(cl) & "," & $ech & "," & $ord(v.kind) & "," & $v.aux & "," & (if v.isNull: "" elif cl == vcBoite: toStr(v, t) else: $o.lo), o)
proc colonnes(p: VProg, e: Expr): seq[int] =
  var l: seq[int]
  deepExpr(e, proc(x: Expr) = (if x.k == ekCol: (let r = p.sc.resolveCol(x.parts, strict = false); (if r.lvl == p.level and r.idx >= 0 and r.idx notin l: l.add r.idx))))
  l
proc colonne(p: VProg, i: int): int =
  let t = p.sc.cols[i].typ
  p.reg("c" & $i, VOp(k: voCol, cl: classeDe(t), ech: t.scale, t: t, col: i))
proc echelle(p: VProg, r, ech: int): int =
  ## même valeur, à l'échelle ech
  let o = p.ops[r]
  let e0 = (if o.cl == vcDec: o.ech else: 0)
  if o.cl notin {vcInt, vcDec} or e0 > ech or ech - e0 > 18: return -1
  if o.cl == vcDec and e0 == ech: return r
  if o.k == voKonst: return p.konst(o.v, vcDec, ech, o.t)
  var m = 1'i64
  for _ in e0 ..< ech: m *= 10
  p.reg("e" & $r & "," & $ech, VOp(k: voEch, cl: vcDec, ech: ech, t: ty(tDec, 0, 38, ech), a: r, lo: m))
proc enReel(p: VProg, r: int): int =
  let o = p.ops[r]
  case o.cl
  of vcFlt: r
  of vcInt: p.reg("f" & $r, VOp(k: voIF, cl: vcFlt, t: ty(tFloat), a: r))
  of vcDec: p.reg("f" & $r, VOp(k: voDF, cl: vcFlt, t: ty(tFloat), a: r))
  else: -1
proc lotir(s: Sess, p: VProg, e: Expr): int
proc parLigne(s: Sess, p: VProg, e: Expr, cl: VClasse, ce: CE): int =
  ## la fermeture ordinaire, avec ce qu'il faut pour l'appeler le moins possible
  let cs = p.colonnes(e)
  var o = VOp(cl: cl, ech: (if cl == vcDec: ce.t.scale else: 0), t: ce.t, f: ce.f)
  for i in cs: o.cols.add p.colonne(i)
  o.k = voBoite
  if cs.len == 1:
    o.a = o.cols[0]; o.col = cs[0]
    if p.ops[o.a].cl == vcBoite: o.k = voDico
    elif p.ops[o.a].cl in {vcInt, vcDec, vcDT}: o.k = voMemo
  p.reg("l" & $ord(cl) & s.canon(e, p.sc), o)
proc predicat(s: Sess, p: VProg, e: Expr): int =
  ## registre vcBool
  case e.k
  of ekAnd, ekOr:
    let (a, b) = (s.predicat(p, e.a[0]), s.predicat(p, e.a[1]))
    p.reg((if e.k == ekAnd: "&" else: "|") & $a & "," & $b, VOp(k: (if e.k == ekAnd: voEt else: voOu), cl: vcBool, a: a, b: b))
  of ekNot: (let a = s.predicat(p, e.a[0]); p.reg("!" & $a, VOp(k: voNon, cl: vcBool, a: a)))
  of ekIsNull:
    let a = s.lotir(p, e.a[0])
    p.reg("n" & $a & $e.neg, VOp(k: voNul, cl: vcBool, a: a, o: (if e.neg: '!' else: '=')))
  of ekBetween:
    let x = s.predicat(p, Expr(k: ekBin, op: ">=", a: @[e.a[0], e.a[1]], src: e.src, pos: e.pos, fin: e.fin))
    let y = s.predicat(p, Expr(k: ekBin, op: "<=", a: @[e.a[0], e.a[2]], src: e.src, pos: e.pos, fin: e.fin))
    let a = p.reg("&" & $x & "," & $y, VOp(k: voEt, cl: vcBool, a: x, b: y))
    if e.neg: p.reg("!" & $a, VOp(k: voNon, cl: vcBool, a: a)) else: a
  of ekFunc:
    if e.s == "\1dans":
      let a = s.lotir(p, e.a[0])
      if p.ops[a].cl == vcInt: return p.reg("d" & $a & "," & $e.slot, VOp(k: voDans, cl: vcBool, a: a, j: s.filtres[e.slot]))
    let ce = s.compile(e, p.sc)
    if e.s == "\1parmi":
      let k = s.ensembles[e.slot]
      let a = s.lotir(p, e.a[0])
      if p.ops[a].cl == vcInt and k.j != nil and not (e.neg and k.nul):
        result = p.reg("p" & $a & "," & $e.slot, VOp(k: voDans, cl: vcBool, a: a, j: k.j))
        if e.neg:
          let (x, y) = (p.reg("!" & $result, VOp(k: voNon, cl: vcBool, a: result)), p.reg("n" & $a & "true", VOp(k: voNul, cl: vcBool, a: a, o: '!')))
          result = p.reg("&" & $x & "," & $y, VOp(k: voEt, cl: vcBool, a: x, b: y))
        return
    s.parLigne(p, e, vcBool, ce)
  of ekBin:
    if e.op in ["=", "<>", "<", ">", "<=", ">="]:
      let (a, b) = (s.compile(e.a[0], p.sc), s.compile(e.a[1], p.sc))
      let (x, y) = s.unify(a, b, nil, nil)
      if x.t.id in Nums + Dates - {tDTO} and y.t.id in Nums + Dates - {tDTO} and (x.t.id in Nums) == (y.t.id in Nums):
        proc cote(ce, brut: CE, e: Expr): int =
          if p.colonnes(e).len == 0:
            let v = (try: ce.f(p.c) except SqlErr: return -1)
            return p.konst(v, classeDe(ce.t), ce.t.scale, ce.t)
          if not same(ce.t, brut.t): return -1
          s.lotir(p, e)
        var (r, q) = (cote(x, a, e.a[0]), cote(y, b, e.a[1]))
        if r >= 0 and q >= 0 and vcBoite notin {p.ops[r].cl, p.ops[q].cl}:
          let op = (case e.op
            of "<>": '!'
            of "<=": '{'
            of ">=": '}'
            else: e.op[0])
          if vcFlt in {p.ops[r].cl, p.ops[q].cl}:
            (r, q) = (p.enReel(r), p.enReel(q))
            if r >= 0 and q >= 0: return p.reg("F" & op & $r & "," & $q, VOp(k: voCmpF, cl: vcBool, o: op, a: r, b: q))
          else:
            if vcDec in {p.ops[r].cl, p.ops[q].cl}:
              let m = max((if p.ops[r].cl == vcDec: p.ops[r].ech else: 0), (if p.ops[q].cl == vcDec: p.ops[q].ech else: 0))
              (r, q) = (p.echelle(r, m), p.echelle(q, m))
            if r >= 0 and q >= 0: return p.reg("I" & op & $r & "," & $q, VOp(k: voCmpI, cl: vcBool, o: op, a: r, b: q))
    s.parLigne(p, e, vcBool, s.compile(e, p.sc))
  of ekLike:
    let r = s.parLigne(p, e, vcBool, s.compile(e, p.sc))
    if p.ops[r].k == voDico and e.a.len == 2 and e.a[0].k == ekCol and e.a[1].k == ekLit and e.a[1].val.kind == vStr and p.ops[p.ops[r].a].t.id in Strs - {tText, tNText}:
      p.ops[r].lf = likeFixe(e.a[1].val.s[]); p.ops[r].lneg = e.neg; p.ops[r].laux = e.a[1].val.aux
    r
  else: s.parLigne(p, e, vcBool, s.compile(e, p.sc))
proc bornesInt(t: SqlType): (int64, int64) =
  case t.id
  of tTiny: (0'i64, 255'i64)
  of tSmall: (-32768'i64, 32767'i64)
  of tInt, tBit: (-2147483648'i64, 2147483647'i64)
  else: (low(int64), high(int64))
proc lotir(s: Sess, p: VProg, e: Expr): int =
  ## registre qui portera la valeur de e ; il y en a toujours un, au pire calculé ligne par ligne
  let ce = s.compile(e, p.sc)
  let cl = classeDe(ce.t)
  if e.k == ekCol:
    let r = p.sc.resolveCol(e.parts)
    if r.lvl == p.level: return p.colonne(r.idx)
  if p.colonnes(e).len == 0:
    try:
      result = p.konst(ce.f(p.c), cl, ce.t.scale, ce.t)
      if result >= 0: return
    except SqlErr: discard                # l'erreur doit attendre une ligne
    return s.parLigne(p, e, cl, ce)
  var (x, y) = (-1, -1)
  if e.k == ekBin and e.op in ["+", "-", "*", "/", "%"] and cl in {vcInt, vcDec, vcFlt} and ce.t.id != tReal:
    let (a, b) = (s.compile(e.a[0], p.sc), s.compile(e.a[1], p.sc))
    if a.t.id in Nums and b.t.id in Nums: (x = s.lotir(p, e.a[0]); y = s.lotir(p, e.a[1]))
  elif e.k == ekUn and e.op == "-" and cl in {vcInt, vcDec, vcFlt} and ce.t.id != tReal and s.compile(e.a[0], p.sc).t.id in Nums:
    y = s.lotir(p, e.a[0])
    x = p.konst((if cl == vcFlt: fv(0) else: iv(0)), (if cl == vcFlt: vcFlt else: vcInt), 0, ty(tInt))
  if x >= 0 and y >= 0:
    let op = (if e.k == ekUn: '-' else: e.op[0])
    let cle = $op & $x & "," & $y & "," & $ord(ce.t.id) & "," & $ce.t.scale
    case cl
    of vcInt:
      if p.ops[x].cl == vcInt and p.ops[y].cl == vcInt:
        let (lo, hi) = bornesInt(ce.t)
        return p.reg("a" & cle, VOp(k: voArI, cl: vcInt, o: op, t: ce.t, a: x, b: y, lo: lo, hi: hi))
    of vcFlt:
      if op != '%':
        (x, y) = (p.enReel(x), p.enReel(y))
        if x >= 0 and y >= 0: return p.reg("b" & cle, VOp(k: voArF, cl: vcFlt, o: op, t: ce.t, a: x, b: y))
    of vcDec:
      let (u, v) = ((if p.ops[x].cl == vcDec: p.ops[x].ech else: 0), (if p.ops[y].cl == vcDec: p.ops[y].ech else: 0))
      if p.ops[x].cl in {vcInt, vcDec} and p.ops[y].cl in {vcInt, vcDec}:
        if op in {'+', '-'} and ce.t.scale == max(u, v):
          (x, y) = (p.echelle(x, ce.t.scale), p.echelle(y, ce.t.scale))
          if x >= 0 and y >= 0: return p.reg("a" & cle, VOp(k: voArI, cl: vcDec, ech: ce.t.scale, o: op, t: ce.t, a: x, b: y, lo: low(int64), hi: high(int64)))
        elif op == '*' and ce.t.scale == u + v:
          return p.reg("a" & cle, VOp(k: voArI, cl: vcDec, ech: ce.t.scale, o: op, t: ce.t, a: x, b: y, lo: low(int64), hi: high(int64)))
    else: discard
  if e.k == ekCase and cl in {vcInt, vcDec, vcDT, vcFlt}:
    proc branche(x: Expr): int =
      let b = s.compile(x, p.sc)
      if p.colonnes(x).len == 0:
        let v = (try: s.toT(b, ce.t).f(p.c) except SqlErr: return -1)
        return p.konst(v, cl, ce.t.scale, ce.t)
      result = s.lotir(p, x)
      if cl == vcDec: result = p.echelle(result, ce.t.scale)
      elif cl == vcFlt: result = p.enReel(result)
      elif p.ops[result].cl != cl or cl == vcDT and not same(b.t, ce.t): result = -1
    var cs, vs: seq[int]
    var i = 0
    while i + 1 < e.a.len: (cs.add s.predicat(p, e.a[i]); vs.add branche(e.a[i + 1]); i += 2)
    var r = (if i < e.a.len: branche(e.a[i]) else: p.konst(Null, cl, ce.t.scale, ce.t))
    if r >= 0 and -1 notin vs:
      for i in countdown(cs.high, 0):
        r = p.reg("s" & $cs[i] & "," & $vs[i] & "," & $r, VOp(k: voCas, cl: cl, ech: ce.t.scale, t: ce.t, a: cs[i], b: vs[i], c: r))
      return r
  s.parLigne(p, e, cl, ce)

# ---------------------------------------------------------------- exécution
proc newVM(p: VProg, c: Ctx, un: Unit): VM =
  result = VM(p: p, c: c, un: un, seg: -1, ver: 1, r: newSeq[VReg](p.ops.len), ligne: newSeq[Value](p.nc), sel: newSeq[int32](LotN))
  for i, o in p.ops:
    let r = addr result.r[i]
    r.ver = 0; r.seg = -1
    case o.cl
    of vcBool: r.bb = newSeq[uint8](LotN); r.b = cast[ptr UncheckedArray[uint8]](addr r.bb[0])
    of vcFlt: r.bf = newSeq[float](LotN); r.f = cast[ptr UncheckedArray[float]](addr r.bf[0])
    of vcBoite: r.bv = newSeq[Value](LotN); r.bc = newSeq[int32](LotN)
    else: r.bi = newSeq[int64](LotN); r.i = cast[ptr UncheckedArray[int64]](addr r.bi[0])
    r.bn = newSeq[uint8](LotN)
    if o.k == voKonst:
      r.ver = -1
      let nul = o.v.kind == vNull
      if nul: (for x in r.bn.mitems: x = 1)
      r.n = (if nul: cast[ptr UncheckedArray[uint8]](addr r.bn[0]) else: nil)
      for k in 0 ..< LotN:
        case o.cl
        of vcFlt: r.bf[k] = cast[float](o.lo)
        of vcBoite: r.bv[k] = o.v
        of vcBool: discard
        else: r.bi[k] = o.lo
    elif o.k == voMemo:
      r.mk = newSeq[int64](MemoN); r.mi = newSeq[int64](MemoN); r.me = newSeq[uint8](MemoN)
      if o.cl == vcBoite: r.mv = newSeq[Value](MemoN)
proc quitter(m: VM) =
  for x in m.pins: x.liberer(m.seg)
  m.pins.setLen 0
  m.seg = -1
proc entrerSeg(m: VM, sg: int) =
  ## le segment sg devient le segment courant ; ses colonnes seront épinglées au premier usage
  if m.seg == sg: return
  m.quitter
  m.seg = sg; m.base = sg shl SegBits
  inc m.ent
template nuls(r: ptr VReg): ptr UncheckedArray[uint8] = cast[ptr UncheckedArray[uint8]](addr r.bn[0])
proc valeur(m: VM, q, i: int): Value {.inline.} =
  ## ligne i du registre q, en valeur ordinaire
  let r = addr m.r[q]
  let o {.cursor.} = m.p.ops[q]
  if o.cl == vcBoite:
    if r.base != nil: return (if r.bc[i] < 0: Null else: r.base[][r.bc[i]])
    if r.d == nil: return r.bv[i]
    if r.n != nil and r.n[i] != 0: return Null
    let c {.cursor.} = m.un.tbl.data[m.un.map[o.col]]
    return (if c.bin: Value(kind: vBin, s: r.d.texte(r.bc[i])) else: Value(kind: vStr, aux: c.coll, s: r.d.texte(r.bc[i])))
  if o.cl == vcBool: return (if r.b[i] == 2: Null else: bv(r.b[i] == 1))
  if r.n != nil and r.n[i] != 0: return Null
  case o.cl
  of vcInt: (if o.t.id == tBit: bv(r.i[i] != 0) else: iv(r.i[i]))
  of vcDec: decimal(r.i[i], o.ech)
  of vcDT: dtv(r.i[i])
  else: fv(r.f[i])
{.push checks: off.}
proc `+!`(p: cstring, k: int): pointer {.inline.} = cast[pointer](cast[int](p) + k)
proc lireColonne(m: VM, q: int) =
  ## la colonne, aux rangs retenus du segment courant
  let r = addr m.r[q]
  let o {.cursor.} = m.p.ops[q]
  let n = m.n
  if o.col >= m.un.map.len:               # numéro de ligne
    for i in 0 ..< n: r.bi[i] = m.base + m.sel[i]
    r.i = cast[ptr UncheckedArray[int64]](addr r.bi[0]); r.n = nil
    return
  let cd {.cursor.} = m.un.tbl.data[m.un.map[o.col]]
  if r.seg != m.ent:
    cd.epingler(m.seg)
    m.pins.add cd
    r.seg = m.ent
    let g {.cursor.} = cd.ch[m.seg]
    var x = 0'u8
    for i in 0 ..< g.nul.len: x = x or g.nul[i]
    r.me.setLen 1
    r.me[0] = x
  let g {.cursor.} = cd.ch[m.seg]
  let sel = cast[ptr UncheckedArray[int32]](addr m.sel[0])
  let nul = r.me[0] != 0
  if nul:
    let z = nuls(r)
    for i in 0 ..< n: z[i] = g.nul[sel[i]]
    r.n = z
  else: r.n = nil
  if o.cl == vcBoite:
    if cd.k == kDict:
      r.d = g
      if not g.serre: (for i in 0 ..< n: r.bc[i] = g.codes[sel[i]])
      elif m.plein: g.paq.deplier(sel[0].int, n, cast[ptr UncheckedArray[int32]](addr r.bc[0]))
      else: g.paq.choisir(sel, n, cast[ptr UncheckedArray[int32]](addr r.bc[0]))
    else:
      r.d = nil
      for i in 0 ..< n: r.bv[i] = cd.get(m.base + sel[i])
    return
  if o.cl == vcFlt:
    if m.plein and not nul: r.f = cast[ptr UncheckedArray[float]](addr g.flts[sel[0]])
    else:
      r.f = cast[ptr UncheckedArray[float]](addr r.bf[0])
      for i in 0 ..< n: r.f[i] = g.flts[sel[i]]
      if nul: (for i in 0 ..< n: (if r.n[i] != 0: r.f[i] = 0))
    return
  if cd.k == kVal and (not g.dense or g.ech != o.ech):
    r.i = cast[ptr UncheckedArray[int64]](addr r.bi[0])
    for i in 0 ..< n:
      if nul and r.n[i] != 0: r.i[i] = 0
      elif not cd.get(m.base + sel[i]).enLot(o.cl, o.ech, r.i[i]): abandonner()
    return
  if m.plein and not nul and not g.serre: r.i = cast[ptr UncheckedArray[int64]](addr g.ints[sel[0]])
  else:
    r.i = cast[ptr UncheckedArray[int64]](addr r.bi[0])
    if not g.serre: (for i in 0 ..< n: r.i[i] = g.ints[sel[i]])
    elif m.plein: g.paq.deplier(sel[0].int, n, r.i)
    else: g.paq.choisir(sel, n, r.i)
    if nul: (for i in 0 ..< n: (if r.n[i] != 0: r.i[i] = 0))
proc lireVec(m: VM, q: int) =
  ## la colonne, prise dans des lignes intermédiaires en colonnes
  let r = addr m.r[q]
  let (c, k) = m.vq[m.p.ops[q].col]
  let v {.cursor.} = m.cv[c].v[k]
  let n = m.n
  let ix = m.ix[c]
  if v.cl == vcBoite:
    r.base = addr v.vals.l
    r.n = nil
    let x = (if v.x == nil or v.x.l.len == 0: nil else: cast[ptr UncheckedArray[int32]](addr v.x.l[0]))
    for i in 0 ..< n:
      let j = (if ix == nil: int32(m.base + i) else: ix[i])
      r.bc[i] = (if x == nil or j < 0: j else: x[j])
    return
  let src = (if v.i.len == 0: nil else: cast[ptr UncheckedArray[int64]](addr v.i[0]))
  let nul = (if v.nul.len == 0: nil else: cast[ptr UncheckedArray[uint8]](addr v.nul[0]))
  if ix == nil:
    r.i = cast[ptr UncheckedArray[int64]](addr src[m.base])
    r.n = (if nul == nil: nil else: cast[ptr UncheckedArray[uint8]](addr nul[m.base]))
  else:
    r.i = cast[ptr UncheckedArray[int64]](if v.cl == vcFlt: cast[pointer](addr r.bf[0]) else: cast[pointer](addr r.bi[0]))
    let z = nuls(r)
    var un = 0'u8
    for i in 0 ..< n:
      let j = ix[i]
      if j < 0: (r.i[i] = 0; z[i] = 1; un = 1)
      else: (r.i[i] = src[j]; z[i] = (if nul == nil: 0'u8 else: nul[j]); un = un or z[i])
    r.n = (if un == 0: nil else: z)
  if v.cl == vcFlt: r.f = cast[ptr UncheckedArray[float]](r.i)
proc placer(m: VM, a, n: int) =
  ## le lot est fait des lignes a ..< a + n
  m.base = a; m.n = n; m.ix = [nil, nil]
  inc m.ver
template garderSi(m: VM, rangs: ptr UncheckedArray[int64], cond: untyped) =
  ## ne garde que les lignes i du lot qui vérifient cond (source en colonnes)
  let lr: ptr UncheckedArray[int64] = rangs
  var bons = 0
  for c in 0 .. 1: (if m.cv[c] != nil and m.bx[c].len == 0: m.bx[c] = newSeq[int32](LotN))
  for i {.inject.} in 0 ..< m.n:
    if cond:
      for c in 0 .. 1: (if m.cv[c] != nil: m.bx[c][bons] = (if m.ix[c] == nil: int32(m.base + i) else: m.ix[c][i]))
      if lr != nil: lr[bons] = lr[i]
      inc bons
  if bons < m.n:
    m.n = bons
    for c in 0 .. 1: (if m.cv[c] != nil: m.ix[c] = cast[ptr UncheckedArray[int32]](addr m.bx[c][0]))
    inc m.ver
proc ranger(o: VOp, r: ptr VReg, i: int, v: Value) {.inline.} =
  ## résultat d'une fermeture vers la ligne i du registre
  if o.cl == vcBool: (r.b[i] = (if v.kind == vNull: 2'u8 else: uint8(v.isTrue)); return)
  if o.cl == vcBoite: (r.bv[i] = v; return)
  var x = 0'i64
  if v.kind == vNull: (r.bn[i] = 1; r.n = nuls(r))
  else:
    r.bn[i] = 0
    if not v.enLot(o.cl, o.ech, x): abandonner()
  if o.cl == vcFlt: r.f[i] = cast[float](x) else: r.i[i] = x
proc calculer(m: VM, q: int) =
  let r = addr m.r[q]
  if r.ver == m.ver or r.ver == -1: return
  let o {.cursor.} = m.p.ops[q]
  let n = m.n
  template unir(x, y: ptr VReg) =
    ## NULL si l'un ou l'autre l'est ; la valeur devient alors 0
    if x.n == nil and y.n == nil: r.n = nil
    else:
      r.n = nuls(r)
      for i in 0 ..< n: r.n[i] = (if x.n != nil: x.n[i] else: 0'u8) or (if y.n != nil: y.n[i] else: 0'u8)
  case o.k
  of voKonst: discard
  of voCol: (if m.un != nil: m.lireColonne(q) elif m.vq.len > 0: m.lireVec(q))
  of voCmpI, voCmpF:
    m.calculer(o.a); m.calculer(o.b)
    let (x, y) = (addr m.r[o.a], addr m.r[o.b])
    template boucle(f: untyped) =
      case o.o
      of '=': (for i in 0 ..< n: r.b[i] = uint8(x.f[i] == y.f[i]))
      of '!': (for i in 0 ..< n: r.b[i] = uint8(x.f[i] != y.f[i]))
      of '<': (for i in 0 ..< n: r.b[i] = uint8(x.f[i] < y.f[i]))
      of '>': (for i in 0 ..< n: r.b[i] = uint8(x.f[i] > y.f[i]))
      of '{': (for i in 0 ..< n: r.b[i] = uint8(x.f[i] <= y.f[i]))
      else: (for i in 0 ..< n: r.b[i] = uint8(x.f[i] >= y.f[i]))
    if o.k == voCmpI: boucle(i) else: boucle(f)
    if x.n != nil: (for i in 0 ..< n: (if x.n[i] != 0: r.b[i] = 2))
    if y.n != nil: (for i in 0 ..< n: (if y.n[i] != 0: r.b[i] = 2))
  of voArI:
    m.calculer(o.a); m.calculer(o.b)
    let (x, y) = (addr m.r[o.a], addr m.r[o.b])
    unir(x, y)
    var faux = false
    template chaque(f: untyped) = (for i in 0 ..< n: (var z: clonglong; faux = faux or f(x.i[i], y.i[i], addr z); r.i[i] = z))
    case o.o
    of '+': chaque(plus)
    of '-': chaque(moins)
    of '*': chaque(fois)
    else:
      let reste = o.o == '%'
      for i in 0 ..< n:
        if r.n != nil and r.n[i] != 0: continue
        if y.i[i] == 0: abandonner()
        r.i[i] = (if y.i[i] == -1: (if reste: 0'i64 else: 0'i64 -% x.i[i]) elif reste: x.i[i] mod y.i[i] else: x.i[i] div y.i[i])
    if r.n != nil: (for i in 0 ..< n: (if r.n[i] != 0: r.i[i] = 0))
    if o.lo != low(int64): (for i in 0 ..< n: faux = faux or r.i[i] < o.lo or r.i[i] > o.hi)
    if faux: abandonner()
  of voArF:
    m.calculer(o.a); m.calculer(o.b)
    let (x, y) = (addr m.r[o.a], addr m.r[o.b])
    unir(x, y)
    case o.o
    of '+': (for i in 0 ..< n: r.f[i] = x.f[i] + y.f[i])
    of '-': (for i in 0 ..< n: r.f[i] = x.f[i] - y.f[i])
    of '*': (for i in 0 ..< n: r.f[i] = x.f[i] * y.f[i])
    else:
      for i in 0 ..< n:
        if r.n != nil and r.n[i] != 0: continue
        if y.f[i] == 0: abandonner()
        r.f[i] = x.f[i] / y.f[i]
    if r.n != nil: (for i in 0 ..< n: (if r.n[i] != 0: r.f[i] = 0))
    for i in 0 ..< n: (if abs(r.f[i]) == Inf: abandonner())
  of voEch:
    m.calculer(o.a)
    let x = addr m.r[o.a]
    r.n = x.n
    var faux = false
    let k = o.lo.clonglong
    for i in 0 ..< n: (var z: clonglong; faux = faux or fois(x.i[i], k, addr z); r.i[i] = z)
    if faux: abandonner()
  of voIF:
    m.calculer(o.a)
    let x = addr m.r[o.a]
    r.n = x.n
    for i in 0 ..< n: r.f[i] = x.i[i].float
  of voDF:
    m.calculer(o.a)
    let x = addr m.r[o.a]
    r.n = x.n
    let e = m.p.ops[o.a].ech
    let d = pow(10.0, e.float)
    for i in 0 ..< n:
      r.f[i] = (if abs(x.i[i]) < 1'i64 shl 53 and e <= 22: x.i[i].float / d else: decimal(x.i[i], e).d.toFloat)
  of voEt:
    m.calculer(o.a); m.calculer(o.b)
    let (x, y) = (m.r[o.a].b, m.r[o.b].b)
    for i in 0 ..< n: r.b[i] = (if x[i] == 0 or y[i] == 0: 0'u8 elif (x[i] or y[i]) > 1: 2'u8 else: 1'u8)
  of voOu:
    m.calculer(o.a); m.calculer(o.b)
    let (x, y) = (m.r[o.a].b, m.r[o.b].b)
    for i in 0 ..< n: r.b[i] = (if x[i] == 1 or y[i] == 1: 1'u8 elif (x[i] or y[i]) > 1: 2'u8 else: 0'u8)
  of voNon:
    m.calculer(o.a)
    let x = m.r[o.a].b
    for i in 0 ..< n: r.b[i] = (if x[i] == 2: 2'u8 else: 1'u8 - x[i])
  of voNul:
    m.calculer(o.a)
    let x = addr m.r[o.a]
    let non = uint8(o.o == '!')
    if x.base != nil: (for i in 0 ..< n: r.b[i] = uint8(x.bc[i] < 0 or x.base[][x.bc[i]].kind == vNull) xor non)
    elif m.p.ops[o.a].cl == vcBoite and x.d == nil: (for i in 0 ..< n: r.b[i] = uint8(x.bv[i].kind == vNull) xor non)
    else: (for i in 0 ..< n: r.b[i] = (if x.n != nil: x.n[i] else: 0'u8) xor non)
  of voCas:
    m.calculer(o.a); m.calculer(o.b); m.calculer(o.c)
    let t = m.r[o.a].b
    let (x, y) = (addr m.r[o.b], addr m.r[o.c])
    if o.cl == vcFlt: (for i in 0 ..< n: r.f[i] = (if t[i] == 1: x.f[i] else: y.f[i]))
    else: (for i in 0 ..< n: r.i[i] = (if t[i] == 1: x.i[i] else: y.i[i]))
    if x.n == nil and y.n == nil: r.n = nil
    else:
      r.n = nuls(r)
      for i in 0 ..< n: r.n[i] = (if t[i] == 1: (if x.n != nil: x.n[i] else: 0'u8) else: (if y.n != nil: y.n[i] else: 0'u8))
  of voDans:
    m.calculer(o.a)
    let x = addr m.r[o.a]
    let k {.cursor.} = o.j
    let (mn, mx) = (k.mn, k.mx)
    if k.bits.len > 0:
      let w = cast[ptr UncheckedArray[uint64]](unsafeAddr k.bits[0])
      for i in 0 ..< n:
        let v = x.i[i]
        r.b[i] = (if v < mn or v > mx: 0'u8 else: (let d = v - mn; uint8((w[d shr 6] shr (d and 63)) and 1)))
    elif k.tamis.len > 0:
      let w = cast[ptr UncheckedArray[uint64]](unsafeAddr k.tamis[0])
      let mk = uint64(k.tamis.len * 64 - 1)
      for i in 0 ..< n:
        let q = (cast[uint64](x.i[i]) * 0x9E3779B97F4A7C15'u64) shr 20 and mk
        r.b[i] = uint8((w[q shr 6] shr (q and 63)) and 1)
      for i in 0 ..< n: (if r.b[i] != 0: r.b[i] = uint8(x.i[i] >= mn and x.i[i] <= mx and x.i[i] in k.h))
    else: (for i in 0 ..< n: r.b[i] = 0)
    if x.n != nil: (for i in 0 ..< n: (if x.n[i] != 0: r.b[i] = 0))
  of voDico:
    m.calculer(o.a)
    let x = addr m.r[o.a]
    m.c.cur[m.p.level] = addr m.ligne
    r.n = nil
    let nt = (if x.base != nil: x.base[].len elif x.d != nil: x.d.nbTextes else: 0)
    if nt == 0 or x.base != nil and nt > 200_000:
      for i in 0 ..< n: (m.ligne[o.col] = m.valeur(o.a, i); o.ranger(r, i, o.f(m.c)))
    else:
      if r.seg != m.ent:                    # un souvenir par texte du dictionnaire ; le dernier est celui de NULL
        r.seg = m.ent
        r.me.setLen 0
        r.me.setLen nt + 1
        r.mi.setLen r.me.len
        if o.cl == vcBoite: r.mv.setLen r.me.len
      let dernier = r.me.len - 1
      for i in 0 ..< n:
        let k = (if x.n != nil and x.n[i] != 0 or x.bc[i] < 0: dernier else: x.bc[i].int)
        if r.me[k] == 0:
          if o.lf != nil and k != dernier:
            let coll = (if x.d != nil: m.un.tbl.data[m.un.map[m.p.ops[o.a].col]].coll.int16 elif x.base[][k].kind == vStr: x.base[][k].aux else: CollCS.int16)
            let u = (if (collChoix(coll, o.laux) and (CollCS or CollBin)) != 0: -1 elif x.d != nil and x.d.pos.len > 0: o.lf.essai(x.d.txt.cstring +! x.d.pos[k].int, int(x.d.pos[k + 1] - x.d.pos[k])) elif x.d != nil: o.lf.essai(x.d.dict[k][]) else: o.lf.essai(x.base[][k].s[]))
            if u >= 0:
              r.me[k] = 1; r.mi[k] = int64((u == 1) != o.lneg)
              r.b[i] = uint8(r.mi[k])
              continue
          m.ligne[o.col] = m.valeur(o.a, i)
          let v = o.f(m.c)
          if v.kind == vNull: r.me[k] = 2
          else:
            if o.cl != vcBoite and not v.enLot(o.cl, o.ech, r.mi[k]): abandonner()
            r.me[k] = 1
          if o.cl == vcBoite: r.mv[k] = v
        case o.cl
        of vcBool: r.b[i] = (if r.me[k] == 2: 2'u8 else: uint8(r.mi[k]))
        of vcBoite: r.bv[i] = r.mv[k]
        else:
          if r.me[k] == 2: (r.bn[i] = 1; r.n = nuls(r)) else: r.bn[i] = 0
          if o.cl == vcFlt: r.f[i] = (if r.me[k] == 2: 0.0 else: cast[float](r.mi[k])) else: r.i[i] = (if r.me[k] == 2: 0'i64 else: r.mi[k])
  of voMemo:
    m.calculer(o.a)
    let x = addr m.r[o.a]
    m.c.cur[m.p.level] = addr m.ligne
    r.n = nil
    for i in 0 ..< n:
      if x.n != nil and x.n[i] != 0:
        m.ligne[o.col] = Null
        o.ranger(r, i, o.f(m.c))
        continue
      let v0 = x.i[i]
      let k = int((cast[uint64](v0) * 0x9E3779B97F4A7C15'u64) shr 52)
      if r.me[k] == 0 or r.mk[k] != v0:
        m.ligne[o.col] = m.valeur(o.a, i)
        let v = o.f(m.c)
        r.me[k] = 0
        if o.cl == vcBoite: r.mv[k] = v
        elif v.kind != vNull and not v.enLot(o.cl, o.ech, r.mi[k]): abandonner()
        r.mk[k] = v0
        r.me[k] = (if v.kind == vNull: 2 else: 1)
      case o.cl
      of vcBool: r.b[i] = (if r.me[k] == 2: 2'u8 else: uint8(r.mi[k]))
      of vcBoite: r.bv[i] = r.mv[k]
      else:
        if r.me[k] == 2: (r.bn[i] = 1; r.n = nuls(r)) else: r.bn[i] = 0
        if o.cl == vcFlt: r.f[i] = (if r.me[k] == 2: 0.0 else: cast[float](r.mi[k])) else: r.i[i] = (if r.me[k] == 2: 0'i64 else: r.mi[k])
  of voBoite:
    for x in o.cols: m.calculer(x)
    m.c.cur[m.p.level] = addr m.ligne
    r.n = nil
    for i in 0 ..< n:
      for x in o.cols: m.ligne[m.p.ops[x].col] = m.valeur(x, i)
      o.ranger(r, i, o.f(m.c))
  r.ver = m.ver
proc retenir(m: VM, q: int) =
  ## ne garde que les lignes où le registre q est vrai
  m.calculer(q)
  let b = m.r[q].b
  var k = 0
  for i in 0 ..< m.n:
    m.sel[k] = m.sel[i]
    k += int(b[i] == 1)
  if k < m.n: (m.n = k; inc m.ver; m.plein = false)

# ---------------------------------------------------------------- agrégats
type
  Acc = object
    n: int
    i: int64
    f, f2: float
    d: Dec
    v: Value
    set: HashSet[VKey]
    strs: seq[tuple[k: Row, s: ref string]]
    ov: Rows                    ## valeurs DISTINCT qui n'ont pas tenu en mémoire
  VAgg = object
    k: char                     ## 'd' nombre de valeurs distinctes, 'n' nombre, 's' somme exacte, 'f' somme de réels, 'm' MIN, 'M' MAX, 'b' MIN, 'B' MAX de textes
    r, pos, bo: int             ## registre ; premier mot dans le groupe ; rang parmi les valeurs gardées à part
  Mots = object
    ## mots de 64 bits hors du ramasse-miettes : grandir ne recopie ni ne met à zéro, le système déplace les pages
    p: ptr UncheckedArray[int64]
    len: int
  Distincts = object
    ## couples (groupe + 1, valeur) déjà vus ; groupe 0 : place libre
    n: int
    g: seq[int32]
    v: seq[int64]
  VGroupes = ref object
    ## groupes d'un fil, chacun sur w mots de 64 bits : rang de la première ligne, nombre de lignes, clés, clés nulles, cumuls
    n: int
    m: Mots
    t: seq[uint64]              ## table de hachage : empreinte sur 32 bits, numéro + 1
    cles: seq[Value]            ## clés qui ne sont pas des nombres, telles que la première ligne les porte
    vals: seq[Value]            ## MIN et MAX qui ne sont pas des nombres
    noms: seq[Table[VKey, int32]]
    codes: seq[tuple[seg: int, l: seq[int32]]]
    kb: seq[seq[int64]]
    gid, nk: seq[int32]
    charge: int
    compte: int                 ## octets déjà pris sur le cache
    dir: Mots                   ## une seule clé entière, assez serrée : numéro + 1 du groupe de la clé dmin + rang, sans hachage (nd cases de 32 bits)
    nd: int
    dmin: int64
    hache: bool                 ## la table de hachage sert
    neufs: seq[int32]           ## lignes du lot qui ouvrent un groupe
    ens: seq[Distincts]         ## valeurs vues de chaque COUNT(DISTINCT …)
    deb: int                    ## au fil : premier groupe du morceau en cours
    bornes: seq[tuple[m: int, a, b: int64]]      ## au fil : première et dernière clé de chaque morceau
  Puits = ref object of RootObj
    ## agrégat qui consomme les lignes à mesure qu'elles sont trouvées
    p: VProg
    cles: seq[int]
    dures: seq[int]             ## rangs des clés qui suffisent à distinguer les groupes ; les autres en découlent
    masque: int64               ## leurs bits dans le mot des clés nulles
    attendu: int                ## lignes à venir, à peu près
    aggs: seq[VAgg]
    w, nb, nbo, nbd: int        ## mots par groupe ; clés et valeurs gardées à part, par groupe ; COUNT(DISTINCT …)
    un, serie, fait, deborde, vain: bool     ## vain : essayé, sans succès
    filable, suite, desordre: bool           ## suite : la table paraît rangée par clé, les groupes se terminent au fil de la lecture
    trier: proc(w: Ouvrier, g: VGroupes, a, b: int, bons: var seq[int32])      ## au fil : ceux des groupes a ..< b que HAVING garde
    ecartes: int                ## au fil : groupes que HAVING a déjà écartés
    passes, passe, lim: int
    large: int                 ## octets par fil si le cache a la place ; lim : ce qui est toujours permis
    g: seq[VGroupes]
    clore: proc(k: int)         ## fin d'une passe ; k : nombre de fils
    refaire: proc()             ## tout recommence, avec plus de passes
    lignes, par, compte: int
const (GPrem, GNb, GCle) = (0, 1, 2)
proc c_realloc(p: pointer, n: csize_t): pointer {.importc: "realloc", header: "<stdlib.h>".}
proc c_free(p: pointer) {.importc: "free", header: "<stdlib.h>".}
proc `=destroy`(m: Mots) = (if m.p != nil: c_free(m.p))
proc `=copy`(a: var Mots, b: Mots) {.error.}
proc `[]`(m: Mots, i: int): var int64 {.inline.} = m.p[i]
proc `[]=`(m: Mots, i: int, v: int64) {.inline.} = m.p[i] = v
proc agrandir(m: var Mots, n: int) =
  ## les mots ajoutés n'ont pas de valeur
  let q = c_realloc(m.p, csize_t(8 * max(1, n)))
  if q == nil: raise newException(OutOfMemDefect, "")
  m.p = cast[ptr UncheckedArray[int64]](q)
  m.len = n
  grandesPages(q, 8 * n)
proc zeros(n: int): Mots = (result.agrandir n; zeroMem(result.p, 8 * n))
proc melange(h, x: uint64): uint64 {.inline.} = (result = (h xor x) * 0x9E3779B97F4A7C15'u64; result = result xor (result shr 32))
proc empreinteDe(z: Puits, g: VGroupes, i: int): uint64 {.inline.} =
  let s = i * z.w + GCle
  for j in z.dures: result = melange(result, cast[uint64](g.m[s + j]))
  if z.masque != 0: result = melange(result, cast[uint64](g.m[s + z.cles.len] and z.masque))
proc grossir(z: Puits, g: VGroupes) =
  let n = max(64, max(g.t.len * 2, nextPowerOfTwo(g.n * 2 + 2)))
  g.t = newSeq[uint64](n)
  for i in 0 ..< g.n:
    let h = z.empreinteDe(g, i)
    var q = int(h and uint64(n - 1))
    while g.t[q] != 0: q = (q + 1) and (n - 1)
    g.t[q] = (h and 0xffffffff00000000'u64) or uint64(i + 1)
proc serrer(g: VGroupes, lo, hi: int64, attendu: int): bool =
  ## la table directe couvre-t-elle lo .. hi, au besoin agrandie ?
  if g.nd > 0 and lo >= g.dmin and hi - g.dmin < g.nd: return true
  let a = (if g.nd > 0: min(lo, g.dmin) else: lo)
  let b = (if g.nd > 0: max(hi, g.dmin + g.nd - 1) else: hi)
  if b < 0 and a > 0 or cast[uint64](b) - cast[uint64](a) > uint64(min(max(262_144, 32 * (g.n + LotN)), max(65_536, 4 * min(attendu, high(int) div 8)))): return false
  # de la marge du côté où les clés avancent
  let marge = int(b - a) + 1024
  let deb = (if g.nd > 0 and lo < g.dmin and a > low(int64) + marge: a - marge else: a)
  let n = int(b - deb) + 1 + (if g.nd == 0 or hi - g.dmin >= g.nd: marge else: 0)
  let avant = (if g.nd > 0: int(g.dmin - deb) else: 0)
  g.dir.agrandir((n + 1) div 2)
  let d = cast[ptr UncheckedArray[int32]](g.dir.p)
  if avant > 0: (moveMem(addr d[avant], addr d[0], 4 * g.nd); zeroMem(addr d[0], 4 * avant))
  zeroMem(addr d[avant + g.nd], 4 * (n - avant - g.nd))
  g.nd = n; g.dmin = deb
  true
proc nommer(g: VGroupes, m: VM, q, j: int, b: ptr UncheckedArray[int64]) =
  ## les textes du registre q reçoivent un numéro, le même pour deux textes égaux ; 0 : NULL. j : répertoire employé
  let r = addr m.r[q]
  let n = m.n
  proc nom(v: Value): int32 =
    result = g.noms[j].getOrDefault(VKey(v: v), -1)
    if result < 0:
      result = g.noms[j].len.int32
      g.noms[j][VKey(v: v)] = result
      g.charge += 80
  if r.base != nil:
    let c = addr g.codes[j]
    let bons = r.base[].len <= 1_000_000
    if bons and c.seg != cast[int](r.base): (c.seg = cast[int](r.base); c.l.setLen 0; c.l.setLen r.base[].len; g.charge += 4 * c.l.len)
    for i in 0 ..< n:
      let x = r.bc[i]
      if x < 0 or r.base[][x].kind == vNull: b[i] = 0
      elif not bons: b[i] = nom(r.base[][x]) + 1
      else:
        if c.l[x] == 0: c.l[x] = nom(r.base[][x]) + 1
        b[i] = c.l[x]
  elif r.d != nil:
    let c = addr g.codes[j]
    if c.seg != m.ent: (c.seg = m.ent; c.l.setLen 0; c.l.setLen r.d.nbTextes)
    for i in 0 ..< n:
      if r.n != nil and r.n[i] != 0: (b[i] = 0; continue)
      let x = r.bc[i]
      if c.l[x] == 0: c.l[x] = nom(m.valeur(q, i)) + 1
      b[i] = c.l[x]
  else: (for i in 0 ..< n: b[i] = (if r.bv[i].kind == vNull: 0'i64 else: nom(r.bv[i]) + 1))
proc noter(e: var Distincts, g: int32, v: int64): bool =
  ## la valeur v est-elle nouvelle pour le groupe g ?
  if (e.n + 1) * 2 > e.g.len:
    let (g0, v0) = (move e.g, move e.v)
    e.g = newSeq[int32](max(1024, 2 * g0.len)); e.v = newSeqUninit[int64](e.g.len)
    let mk = e.g.len - 1
    for i in 0 ..< g0.len:
      if g0[i] == 0: continue
      var q = int(melange(cast[uint64](v0[i]), g0[i].uint64)) and mk
      while e.g[q] != 0: q = (q + 1) and mk
      e.g[q] = g0[i]; e.v[q] = v0[i]
  let mk = e.g.len - 1
  var q = int(melange(cast[uint64](v), uint64(g + 1))) and mk
  while e.g[q] != 0:
    if e.v[q] == v and e.g[q] == g + 1: return false
    q = (q + 1) and mk
  e.g[q] = g + 1; e.v[q] = v
  inc e.n
  true
proc absorber(z: Puits, m: VM, k: int, rangs: ptr UncheckedArray[int64]) =
  ## le lot courant rejoint les groupes du fil k
  ## rangs : l'ordre des lignes ; nil : celui de la table
  if m.n == 0: return
  if z.passe == 0: atomicInc z.lignes, m.n
  template rang(i: int): int64 = (if rangs == nil: int64(m.base + m.sel[i]) else: rangs[i])
  if z.g[k] == nil:
    let g = VGroupes(kb: newSeq[seq[int64]](z.cles.len + 1), gid: newSeq[int32](LotN), noms: newSeq[Table[VKey, int32]](z.cles.len + z.nbd), codes: newSeq[tuple[seg: int, l: seq[int32]]](z.cles.len + z.nbd), ens: newSeq[Distincts](z.nbd))
    for x in g.kb.mitems: x = newSeq[int64](LotN)
    for x in g.codes.mitems: x.seg = -1
    z.g[k] = g
  let g {.cursor.} = z.g[k]
  let (w, nc) = (z.w, z.cles.len)
  if z.passes > 1:
    # cette passe ne prend que sa part des groupes
    let h = cast[ptr UncheckedArray[uint64]](addr g.kb[nc][0])
    for i in 0 ..< m.n: h[i] = 0
    for j in z.dures:
      let q = z.cles[j]
      m.calculer(q)
      let r = addr m.r[q]
      case m.p.ops[q].cl
      of vcBoite: (for i in 0 ..< m.n: h[i] = melange(h[i], cast[uint64](hashV(m.valeur(q, i)))))
      of vcFlt: (for i in 0 ..< m.n: h[i] = melange(h[i], cast[uint64](r.f[i] + 0.0)))
      else: (for i in 0 ..< m.n: h[i] = melange(h[i], cast[uint64](r.i[i])))
    if m.vq.len > 0:
      m.garderSi(rangs, int((h[i] * 0xff51afd7ed558ccd'u64) shr 40) mod z.passes == z.passe)
      if m.n == 0: return
    var c = 0
    for i in 0 ..< (if m.vq.len > 0: 0 else: m.n):
      if int((h[i] * 0xff51afd7ed558ccd'u64) shr 40) mod z.passes == z.passe:
        if m.un == nil:
          for q in 0 ..< m.p.ops.len:
            if m.p.ops[q].k == voCol:
              let r = addr m.r[q]
              case m.p.ops[q].cl
              of vcBoite: r.bv[c] = r.bv[i]
              of vcFlt: r.bf[c] = r.bf[i]
              else: r.bi[c] = r.bi[i]
              r.bn[c] = r.bn[i]
          rangs[c] = rangs[i]
        else: m.sel[c] = m.sel[i]
        inc c
    if m.vq.len == 0:
     if c < m.n: (m.n = c; m.plein = false)
     inc m.ver
     if m.un == nil: (for q in 0 ..< m.p.ops.len: (if m.p.ops[q].k == voCol: m.r[q].ver = m.ver))
    if m.n == 0: return
  let n = m.n
  let gid = cast[ptr UncheckedArray[int32]](addr g.gid[0])
  if z.un:
    if g.n == 0:
      g.n = 1; g.m = zeros(w); g.m[GPrem] = rang(0); g.vals.setLen z.nbo
    g.m[GNb] += n
  else:
    # clés du lot : un mot chacune, plus un mot pour celles qui sont nulles
    var kp: array[17, ptr UncheckedArray[int64]]
    let nm = cast[ptr UncheckedArray[int64]](addr g.kb[nc][0])
    for i in 0 ..< n: nm[i] = 0
    for u, j in z.dures:
      let q = z.cles[j]
      m.calculer(q)
      let r = addr m.r[q]
      let b = cast[ptr UncheckedArray[int64]](addr g.kb[j][0])
      if r.n != nil: (for i in 0 ..< n: nm[i] = nm[i] or (r.n[i].int64 shl j))
      case m.p.ops[q].cl
      of vcFlt: (for i in 0 ..< n: b[i] = cast[int64](r.f[i] + 0.0)); kp[u] = b
      of vcBoite:
        kp[u] = b
        g.nommer(m, q, j, b)
        for i in 0 ..< n: (if b[i] == 0: nm[i] = nm[i] or (1'i64 shl j))
      else: kp[u] = r.i
    let nd = z.dures.len
    kp[nd] = nm
    g.neufs.setLen 0
    var gm = cast[ptr UncheckedArray[int64]](if g.m.len > 0: addr g.m[0] else: nil)
    template ouvrir(i: int): int =
      ## un groupe de plus, pour la ligne i ; ses cumuls partent de zéro
      let x = g.n
      inc g.n
      if g.n * w > g.m.len:
        g.m.agrandir max(64, g.m.len div w * 2) * w
        gm = cast[ptr UncheckedArray[int64]](addr g.m[0])
      let o = x * w
      for y in 0 ..< w: gm[o + y] = 0
      gm[o + GPrem] = rang(i)
      for u in 0 ..< nd: gm[o + GCle + z.dures[u]] = kp[u][i]
      gm[o + GCle + nc] = nm[i]
      g.neufs.add i.int32
      x
    template chercher(nk: int) =
      for i in 0 ..< n:
        if i > 0:
          # lignes déjà rangées par clé : souvent le même groupe que la précédente
          var pareil = nm[i] == nm[i - 1]
          for j in 0 ..< nk: (if kp[j][i] != kp[j][i - 1]: pareil = false)
          if pareil:
            gid[i] = gid[i - 1]
            inc gm[gid[i].int * w + GNb]
            continue
        var h = 0'u64
        for j in 0 ..< nk: h = melange(h, cast[uint64](kp[j][i]))
        if z.masque != 0: h = melange(h, cast[uint64](nm[i]))
        if (g.n + 1) * 2 > g.t.len: z.grossir(g)
        let mk = g.t.len - 1
        var q = int(h) and mk
        var x = -1
        while true:
          let e = g.t[q]
          if e == 0: break
          if (e xor h) shr 32 == 0:
            let c = int(e and 0xffffffff'u64) - 1
            var ok = (gm[c * w + GCle + nc] and z.masque) == nm[i]
            for j in 0 ..< nk: (if gm[c * w + GCle + z.dures[j]] != kp[j][i]: ok = false)
            if ok: (x = c; break)
          q = (q + 1) and mk
        if x < 0:
          x = ouvrir(i)
          g.t[q] = (h and 0xffffffff00000000'u64) or uint64(x + 1)
        gid[i] = x.int32
        inc gm[x * w + GNb]
    var direct = false
    if z.suite:
      # clés croissantes : une ligne continue le dernier groupe ou en ouvre un autre
      let p = kp[0]
      if m.r[z.cles[z.dures[0]]].n != nil: (z.desordre = true; abandonner())
      var x = g.n - 1
      var c = (if x >= g.deb: gm[x * w + GCle + z.dures[0]] else: low(int64))
      for i in 0 ..< n:
        if p[i] != c or x < g.deb:
          if p[i] < c: (z.desordre = true; abandonner())
          c = p[i]
          x = ouvrir(i)
        gid[i] = x.int32
        inc gm[x * w + GNb]
      direct = true
    elif nd == 1 and not g.hache and m.p.ops[z.cles[z.dures[0]]].cl in {vcInt, vcDec, vcDT} and m.r[z.cles[z.dures[0]]].n == nil:
      let p = kp[0]
      var (lo, hi) = (p[0], p[0])
      for i in 1 ..< n: (lo = min(lo, p[i]); hi = max(hi, p[i]))
      direct = g.serrer(lo, hi, z.attendu)
      if direct:
        let d = cast[ptr UncheckedArray[int32]](g.dir.p)
        for i in 0 ..< n:
          let k = int(p[i] - g.dmin)
          var x = d[k].int - 1
          if x < 0: (x = ouvrir(i); d[k] = int32(x + 1))
          gid[i] = x.int32
          inc gm[x * w + GNb]
    if not direct:
      if not g.hache:
        g.hache = true
        g.dir = default(Mots); g.nd = 0
        if g.n > 0: z.grossir(g)
      if nd == 1: chercher(1) else: chercher(nd)
    if g.neufs.len > 0:
      # les autres clés ne sont lues que pour les groupes qui s'ouvrent
      let x0 = g.n - g.neufs.len
      if nd < nc:
        for j, q in z.cles:
          if j in z.dures: continue
          m.calculer(q)
          let r = addr m.r[q]
          for y, i in g.neufs:
            let o = (x0 + y) * w + GCle
            if m.p.ops[q].cl == vcBoite: (if m.valeur(q, i).kind == vNull: gm[o + nc] = gm[o + nc] or (1'i64 shl j))
            elif r.n != nil and r.n[i] != 0: gm[o + nc] = gm[o + nc] or (1'i64 shl j)
            elif m.p.ops[q].cl == vcFlt: gm[o + j] = cast[int64](r.f[i] + 0.0)
            else: gm[o + j] = r.i[i]
      if z.nb > 0: (for i in g.neufs: (for q in z.cles: (if m.p.ops[q].cl == vcBoite: g.cles.add m.valeur(q, i))))
      if z.nbo > 0: g.vals.setLen g.n * z.nbo
    let taille = g.m.len * 8 + g.t.len * 8 + g.dir.len * 8 + g.vals.len * 48 + g.cles.len * 48
    if taille + g.charge > g.compte + 4_000_000:
      # le cache laisse la place aux groupes : ensemble, ils restent dans la mémoire permise
      let d = taille + g.charge - g.compte
      g.compte += d
      atomicInc pool.used, d
      atomicInc z.compte, d
      atomicInc groupesOctets, d
      evict(0)
    if z.lim > 0 and taille + g.charge > z.lim and (taille + g.charge > z.large or atomicLoadN(addr groupesOctets, ATOMIC_RELAXED) > pool.limit div 2): (z.deborde = true; abandonner())
  let gm = cast[ptr UncheckedArray[int64]](addr g.m[0])
  for a in z.aggs:
    if a.k == '\0': continue               # COUNT(*), GROUPING
    m.calculer(a.r)
    let r = addr m.r[a.r]
    let pos = a.pos
    template groupe(i: int): int = (if z.un: 0 else: gid[i].int * w)
    template chaque(corps: untyped) =
      if r.n == nil:
        if z.un: (for i {.inject.} in 0 ..< n: (const b {.inject.} = 0; corps))
        else: (for i {.inject.} in 0 ..< n: (let b {.inject.} = gid[i].int * w; corps))
      else: (for i {.inject.} in 0 ..< n: (if r.n[i] == 0: (let b {.inject.} = groupe(i); corps)))
    case a.k
    of 'd':
      let b = cast[ptr UncheckedArray[int64]](addr g.kb[nc][0])
      let e = addr g.ens[a.bo]
      let (n0, box) = (e.n, m.p.ops[a.r].cl == vcBoite)
      if box: g.nommer(m, a.r, nc + a.bo, b)
      elif m.p.ops[a.r].cl == vcFlt: (for i in 0 ..< n: b[i] = cast[int64](r.f[i] + 0.0))
      for i in 0 ..< n:
        let v = (if box or m.p.ops[a.r].cl == vcFlt: b[i] else: r.i[i])
        if (if box: v == 0 else: r.n != nil and r.n[i] != 0): continue
        let x = (if z.un: 0'i32 else: gid[i])
        if e[].noter(x, v): inc gm[x.int * w + pos]
      g.charge += 24 * (e.n - n0)
      if z.un and z.lim > 0 and g.charge > z.lim: (z.vain = true; abandonner())
    of 'n':
      if r.base != nil: (for i in 0 ..< n: (if r.bc[i] >= 0 and r.base[][r.bc[i]].kind != vNull: inc gm[groupe(i) + pos]))
      elif m.p.ops[a.r].cl == vcBoite and r.d == nil: (for i in 0 ..< n: (if r.bv[i].kind != vNull: inc gm[groupe(i) + pos]))
      else: chaque: inc gm[b + pos]
    of 's':
      if z.un and r.n == nil:
        # un seul groupe : parties basse et haute cumulées à part, sans retenue à propager
        var lo, hi = 0'i64
        for i in 0 ..< n: (lo += r.i[i] and 0xffffffff'i64; hi += ashr(r.i[i], 32))
        for (x, dec) in [(lo, 0), (hi, 32)]:
          let bas = cast[uint64](x) shl dec
          let haut = (if dec == 0: 0'i64 else: ashr(x, 32))
          let y = cast[uint64](gm[pos + 1]) + bas
          gm[pos + 2] += haut + int64(y < bas)
          gm[pos + 1] = cast[int64](y)
        gm[pos] += n
      else:
        chaque:
          let v = r.i[i]
          let y = cast[uint64](gm[b + pos + 1]) + cast[uint64](v)
          gm[b + pos + 2] += ashr(v, 63) + int64(y < cast[uint64](v))
          gm[b + pos + 1] = cast[int64](y)
          inc gm[b + pos]
    of 'f':
      chaque:
        gm[b + pos + 1] = cast[int64](cast[float](gm[b + pos + 1]) + r.f[i])
        inc gm[b + pos]
    of 'm', 'M':
      let flt = m.p.ops[a.r].cl == vcFlt
      template mieux(x, y: untyped): bool = (if a.k == 'm': x < y else: x > y)
      chaque:
        if flt:
          if gm[b + pos] == 0 or mieux(r.f[i], cast[float](gm[b + pos + 1])): gm[b + pos + 1] = cast[int64](r.f[i])
        elif gm[b + pos] == 0 or mieux(r.i[i], gm[b + pos + 1]): gm[b + pos + 1] = r.i[i]
        inc gm[b + pos]
    else:
      for i in 0 ..< n:
        let v = m.valeur(a.r, i)
        if v.kind == vNull: continue
        let b = groupe(i)
        let x = addr g.vals[(if z.un: 0 else: gid[i].int) * z.nbo + a.bo]
        let c = (if gm[b + pos] == 0: 1 elif x.kind == vStr and v.kind == vStr and x.s == v.s: 0 else: compare(v, x[]) * (if a.k == 'B': 1 else: -1))
        if c > 0: (x[] = v; gm[b + pos + 1] = rang(i))
        inc gm[b + pos]
proc reunir(z: Puits, a, b: VGroupes, i: int, h: uint64, la: int, ou: var int): bool =
  ## le groupe i de b rejoint a, au rang ou ; h : son empreinte ; la : le groupe de a, s'il est connu
  let w = z.w
  let s = i * w
  var x = max(0, la)
  if not z.un and la < 0:
    if (a.n + 1) * 2 > a.t.len: z.grossir(a)
    let mk = a.t.len - 1
    var q = int(h) and mk
    x = -1
    while a.t[q] != 0:
      if (a.t[q] xor h) shr 32 == 0:
        let c = int(a.t[q] and 0xffffffff'u64) - 1
        let o = c * w + GCle
        var ok = ((a.m[o + z.cles.len] xor b.m[s + GCle + z.cles.len]) and z.masque) == 0
        for j in z.dures: (if a.m[o + j] != b.m[s + GCle + j]: ok = false)
        if ok: (x = c; break)
      q = (q + 1) and mk
    if x < 0:
      x = a.n
      inc a.n
      if a.n * w > a.m.len: a.m.agrandir max(64, a.m.len div w * 2) * w
      a.t[q] = (h and 0xffffffff00000000'u64) or uint64(x + 1)
      copyMem(addr a.m[x * w], addr b.m[s], 8 * w)
      for y in 0 ..< z.nb: a.cles.add move b.cles[i * z.nb + y]
      for y in 0 ..< z.nbo: a.vals.add move b.vals[i * z.nbo + y]
      ou = x
      return true
  let d = x * w
  ou = x
  if b.m[s + GPrem] < a.m[d + GPrem]:
    a.m[d + GPrem] = b.m[s + GPrem]
    for y in 0 ..< z.nb: a.cles[x * z.nb + y] = move b.cles[i * z.nb + y]
  a.m[d + GNb] += b.m[s + GNb]
  for g in z.aggs:
    if g.k == '\0': continue
    let (p, q) = (addr a.m[d + g.pos], addr b.m[s + g.pos])
    if q[] == 0: continue
    let (p1, q1) = (addr a.m[d + g.pos + (if g.k in {'n', 'd'}: 0 else: 1)], addr b.m[s + g.pos + (if g.k in {'n', 'd'}: 0 else: 1)])
    case g.k
    of 'n', 'd': discard
    of 's':
      let y = cast[uint64](p1[]) + cast[uint64](q1[])
      a.m[d + g.pos + 2] += b.m[s + g.pos + 2] + int64(y < cast[uint64](q1[]))
      p1[] = cast[int64](y)
    of 'f': return false              # l'ordre des additions compte : un seul fil
    of 'm', 'M':
      if z.p.ops[g.r].cl == vcFlt:
        if p[] == 0 or (if g.k == 'm': cast[float](q1[]) < cast[float](p1[]) else: cast[float](q1[]) > cast[float](p1[])): p1[] = q1[]
      elif p[] == 0 or (if g.k == 'm': q1[] < p1[] else: q1[] > p1[]): p1[] = q1[]
    else:
      let (u, v) = (addr a.vals[x * z.nbo + g.bo], addr b.vals[i * z.nbo + g.bo])
      let c = (if p[] == 0: 1 else: compare(v[], u[]) * (if g.k == 'B': 1 else: -1))
      if c > 0 or c == 0 and q1[] < p1[]: (u[] = v[]; p1[] = q1[])
    p[] += q[]
  true
proc aTour(dop, n: int, corps: proc(i: int)) =
  ## corps(0 ..< n), répartis entre les fils libres ; corps ne lève rien
  var suivant = 0
  let p = addr suivant
  equipe(dop, proc(k: int) =
    while true:
      let i = atomicInc(p[]) - 1
      if i >= n: break
      corps(i))
proc finMorceau(z: Puits, w: Ouvrier, m: int) =
  ## au fil : sauf le premier et le dernier, que le morceau voisin peut compléter, les groupes du morceau sont terminés
  if not z.suite or z.g[w.k] == nil: return
  let g {.cursor.} = z.g[w.k]
  let (a, b, cle) = (g.deb, g.n, GCle + z.dures[0])
  if b == a: return
  g.bornes.add (m, g.m[a * z.w + cle], g.m[(b - 1) * z.w + cle])
  if b - a > 2:
    var bons: seq[int32]
    z.trier(w, g, a + 1, b - 1, bons)
    var o = a + 1
    for i in bons:
      if i.int != o: copyMem(addr g.m[o * z.w], addr g.m[i.int * z.w], 8 * z.w)
      inc o
    copyMem(addr g.m[o * z.w], addr g.m[(b - 1) * z.w], 8 * z.w)
    g.n = o + 1
    atomicInc z.ecartes, b - g.n
  g.deb = g.n
proc recoudre(z: Puits): bool =
  ## au fil : les morceaux se suivent-ils bien ? Si oui, les groupes à cheval sur deux morceaux se réunissent
  var l: seq[tuple[m: int, a, b: int64]]
  for g in z.g: (if g != nil: l.add g.bornes)
  l.sort
  for i in 1 ..< l.len: (if l[i].a < l[i - 1].b: return false)
  let r = VGroupes(hache: true)
  var rg = 0
  for g in z.g:
    if g != nil: (for i in 0 ..< g.n: discard z.reunir(r, g, i, z.empreinteDe(g, i), -1, rg))
  for g in z.g.mitems: g = nil
  z.g[0] = r
  true
proc fondre(z: Puits, k: int): bool =
  ## réunit les groupes de tous les fils dans ceux du premier
  let (w, nc) = (z.w, z.cles.len)
  var l: seq[VGroupes]
  var total = 0
  for q in 0 ..< k: (if z.g[q] != nil: (l.add z.g[q]; total += z.g[q].n; z.g[q] = nil))
  if l.len == 0:
    let a = VGroupes()
    if z.un: (a.n = 1; a.m = zeros(w); a.vals.setLen z.nbo)
    z.g[0] = a
    return true
  let a = l[0]
  z.g[0] = a
  var rg = 0
  if l.len == 1: return true
  # les numéros donnés aux textes sont propres à chaque fil
  for b in l[1 .. ^1]:
    for j in z.dures:
      if z.p.ops[z.cles[j]].cl != vcBoite: continue
      var tr = newSeq[int64](b.noms[j].len + 1)
      for v, i in b.noms[j]:
        var x = a.noms[j].getOrDefault(v, -1)
        if x < 0: (x = a.noms[j].len.int32; a.noms[j][v] = x)
        tr[i + 1] = x + 1
      for i in 0 ..< b.n: (let q = i * w + GCle + j; b.m[q] = tr[b.m[q]])
  if not z.un and l.allIt(not it.hache) and z.nb == 0 and z.nbo == 0 and z.nbd == 0:
    # tables directes : la clé donne la place. Les groupes nouveaux reçoivent leur numéro, puis sont recopiés à plusieurs
    var (lo, hi) = (a.dmin, a.dmin + a.nd - 1)
    for b in l: (lo = min(lo, b.dmin); hi = max(hi, b.dmin + b.nd - 1))
    a.n += total
    let tient = a.serrer(lo, hi, high(int) div 8)
    a.n -= total
    if tient:
      let c = GCle + z.dures[0]
      let d = cast[ptr UncheckedArray[int32]](a.dir.p)
      for b in l[1 .. ^1]:
        let n0 = a.n
        var nouveaux: seq[int32]
        var fusions: seq[(int32, int32)]
        for i in 0 ..< b.n:
          let k = int(b.m[i * w + c] - a.dmin)
          if d[k] == 0: (inc a.n; d[k] = a.n.int32; nouveaux.add i.int32) else: fusions.add (d[k] - 1, i.int32)
        if a.n * w > a.m.len: a.m.agrandir(a.n * w)
        let pn = addr nouveaux
        let source = b.m.p
        let but = a.m.p
        let m = (nouveaux.len + 8191) div 8192
        aTour((if m > 4: k else: 1), m, proc(t: int) =
          for y in t * 8192 ..< min(pn[].len, (t + 1) * 8192): copyMem(addr but[(n0 + y) * w], addr source[pn[][y].int * w], 8 * w))
        for (x, i) in fusions: (if not z.reunir(a, b, i, 0, x, rg): return false)
      return true
  if z.un or z.nbd > 0 or total < (when defined(petits): 50 else: 40_000) or z.aggs.anyIt(it.k == 'f'):
    if not z.un and not a.hache: (a.hache = true; a.dir = default(Mots); a.nd = 0; z.grossir(a))
    for b in l[1 .. ^1]:
      # les valeurs distinctes sont recomptées à mesure qu'elles rejoignent celles de a
      var rangs = newSeq[int32](if z.nbd > 0: b.n else: 0)
      for x in z.aggs: (if x.k == 'd': (for i in 0 ..< b.n: b.m[i * w + x.pos] = 0))
      for i in 0 ..< b.n:
        if not z.reunir(a, b, i, (if z.un: 0'u64 else: z.empreinteDe(b, i)), (if z.un: 0 else: -1), rg): return false
        if z.nbd > 0: rangs[i] = rg.int32
      for x in z.aggs:
        if x.k != 'd': continue
        let j = nc + x.bo
        var tr = newSeq[int64](b.noms[j].len + 1)
        for v, i in b.noms[j]:
          var y = a.noms[j].getOrDefault(v, -1)
          if y < 0: (y = a.noms[j].len.int32; a.noms[j][v] = y)
          tr[i + 1] = y + 1
        let e {.cursor.} = b.ens[x.bo]
        for i in 0 ..< e.g.len:
          if e.g[i] == 0: continue
          let g = rangs[e.g[i] - 1]
          if a.ens[x.bo].noter(g, (if tr.len > 1: tr[e.v[i]] else: e.v[i])): inc a.m[g.int * w + x.pos]
    return true
  # beaucoup de groupes : chaque fil réunit la part des clés qui lui revient, puis les parts sont mises bout à bout
  let parts = min(64, 4 * k)
  let pl = addr l
  var hs = newSeq[seq[uint64]](l.len)
  let ph = addr hs
  for b in l: (b.t = @[]; b.dir = default(Mots); b.nd = 0)
  aTour(k, l.len, proc(q: int) =
    let b {.cursor.} = pl[][q]
    ph[][q] = grande[uint64](b.n)
    for i in 0 ..< b.n: ph[][q][i] = z.empreinteDe(b, i))
  var o = newSeq[VGroupes](parts)
  let po = addr o
  let ntot = total
  aTour(k, parts, proc(p: int) =
    let r = VGroupes(hache: true)
    var rg = 0
    r.m.agrandir((ntot div parts + 64) * w)
    for q in 0 ..< pl[].len:
      let b {.cursor.} = pl[][q]
      let h = cast[ptr UncheckedArray[uint64]](if b.n > 0: addr ph[][q][0] else: nil)
      for i in 0 ..< b.n: (if int(((h[i] * 0x9E3779B97F4A7C15'u64) shr 32) * parts.uint64 shr 32) == p: discard z.reunir(r, b, i, h[i], -1, rg))
    po[][p] = r)
  var deb = newSeq[int](parts + 1)
  for p in 0 ..< parts: deb[p + 1] = deb[p] + o[p].n
  a.n = deb[parts]
  var tout: Mots
  tout.agrandir(a.n * w)
  a.m = move tout
  a.cles = newSeq[Value](a.n * z.nb); a.vals = newSeq[Value](a.n * z.nbo)
  let pd = addr deb
  aTour(k, parts, proc(p: int) =
    let r {.cursor.} = po[][p]
    let d = pd[][p]
    if r.n > 0: copyMem(addr a.m[d * w], addr r.m[0], 8 * w * r.n)
    for i in 0 ..< r.n * z.nb: a.cles[d * z.nb + i] = move r.cles[i]
    for i in 0 ..< r.n * z.nbo: a.vals[d * z.nbo + i] = move r.vals[i]
    po[][p] = nil)
  true
proc parRang(z: Puits): seq[int32] =
  ## les groupes, dans l'ordre de leur première ligne
  let g {.cursor.} = z.g[0]
  result = newSeq[int32](g.n)
  var trie = true
  var mx = 0'u64
  for i in 0 ..< g.n:
    result[i] = i.int32
    let v = cast[uint64](g.m[i * z.w + GPrem])
    if i > 0 and v < cast[uint64](g.m[(i - 1) * z.w + GPrem]): trie = false
    mx = max(mx, v)
  if trie: return
  var t = newSeq[int32](g.n)
  var dec = 0
  while dec < 64 and (mx shr dec) != 0:
    var c: array[2049, int]
    for i in result: inc c[int((cast[uint64](g.m[i.int * z.w + GPrem]) shr dec) and 2047) + 1]
    for i in 1 .. 2048: c[i] += c[i - 1]
    for i in result:
      let q = int((cast[uint64](g.m[i.int * z.w + GPrem]) shr dec) and 2047)
      t[c[q]] = i
      inc c[q]
    swap(t, result)
    dec += 11
{.pop.}
proc cumul(z: Puits, g: VGroupes, i, a: int, rt: SqlType): Acc =
  ## l'état final de l'agrégat a du groupe i, sous la forme que connaît accEnd
  let x = z.aggs[a]
  let q = i * z.w + x.pos
  result.n = g.m[q].int
  if result.n == 0: return
  case x.k
  of 's':
    let (lo, hi) = (cast[uint64](g.m[q + 1]), g.m[q + 2])
    let o {.cursor.} = z.p.ops[x.r]
    if o.cl == vcDec:
      let neg = hi < 0
      var (l, h) = (lo, cast[uint64](hi))
      if neg: (l = not l + 1; h = not h + uint64(l == 0))
      result.d = Dec(neg: neg, hi: h, lo: l, scale: o.ech)
    else:
      if hi != ashr(cast[int64](lo), 63): ovf(ty(tBig))
      result.i = cast[int64](lo)
  of 'f': result.f = cast[float](g.m[q + 1])
  of 'm', 'M':
    let o {.cursor.} = z.p.ops[x.r]
    result.v = (case o.cl
      of vcInt: (if o.t.id == tBit: bv(g.m[q + 1] != 0) else: iv(g.m[q + 1]))
      of vcDec: decimal(g.m[q + 1], o.ech)
      of vcDT: dtv(g.m[q + 1])
      else: fv(cast[float](g.m[q + 1])))
  of 'b', 'B': result.v = g.vals[i * z.nbo + x.bo]
  else: discard
proc clesDe(z: Puits, i: int): Row =
  let g {.cursor.} = z.g[0]
  var b = 0
  for j, q in z.cles:
    let o {.cursor.} = z.p.ops[q]
    let v = g.m[i * z.w + GCle + j]
    if o.cl == vcBoite: (result.add g.cles[i * z.nb + b]; inc b)
    elif (g.m[i * z.w + GCle + z.cles.len] shr j and 1) != 0: result.add Null
    else: result.add (case o.cl
      of vcInt: (if o.t.id == tBit: bv(v != 0) else: iv(v))
      of vcDec: decimal(v, o.ech)
      of vcDT: dtv(v)
      else: fv(cast[float](v)))
proc executer(z: Puits, k0: int, tour: proc(): int): bool =
  ## une passe, ou plusieurs si les groupes ne tiennent pas tous en mémoire
  z.vain = true
  defer:
    atomicDec(pool.used, z.compte); atomicDec(groupesOctets, z.compte)
    z.compte = 0
    if not z.fait: z.refaire()          # renoncer après une ou plusieurs passes : leurs groupes ne doivent pas rester dans la réponse
  while true:
    var recommence = false
    z.lignes = 0
    z.refaire()
    for p in 0 ..< z.passes:
      z.passe = p; z.deborde = false
      z.g = newSeq[VGroupes](k0)
      if z.compte > 0: (atomicDec(pool.used, z.compte); atomicDec(groupesOctets, z.compte); z.compte = 0)
      z.desordre = false; z.ecartes = 0
      let k = tour()
      if k == 0:
        if z.desordre: (z.suite = false; recommence = true; break)
        if not z.deborde or z.un or z.passes > 4096: return false
        z.passes *= 4
        recommence = true
        break
      z.par = max(z.par, k)
      try:
        if z.suite:
          if not z.recoudre: (z.suite = false; recommence = true; break)
        elif not z.fondre(k0): return false
        z.clore(k)
      except SqlErr: return false         # la voie ordinaire rendra la même erreur
    if not recommence: break
  z.fait = true; z.vain = false
  true
proc lotDeLignes(m: VM, v: Rows, a, b: int) =
  ## remplit les registres des colonnes avec les lignes a ..< b
  m.n = b - a
  inc m.ver
  for q in 0 ..< m.p.ops.len:
    let o {.cursor.} = m.p.ops[q]
    if o.k != voCol: continue
    let r = addr m.r[q]
    r.ver = m.ver
    r.n = nil
    for i in a ..< b: o.ranger(r, i - a, v.at(i)[][o.col])

type Tampon = ref object
  ## lignes produites une à une par un fil (jointure), remises au puits par lots
  z: Puits
  m: VM
  k: int
  rangs: seq[int64]
  cols: seq[tuple[q, col: int]]
proc tampon(z: Puits, w: Ouvrier): Tampon =
  result = Tampon(z: z, k: w.k, m: newVM(z.p, Ctx(s: w.c.s, cur: w.c.cur), nil), rangs: newSeq[int64](LotN))
  for q, o in z.p.ops: (if o.k == voCol: result.cols.add (q, o.col))
proc vider(t: Tampon) =
  if t.m.n == 0: return
  inc t.m.ver
  for x in t.cols: t.m.r[x.q].ver = t.m.ver
  t.z.absorber(t.m, t.k, cast[ptr UncheckedArray[int64]](addr t.rangs[0]))
  t.m.n = 0
  for x in t.cols: t.m.r[x.q].n = nil
template verser(t: Tampon, rg: int64, valeurDe: untyped) =
  ## une ligne de plus ; valeurDe(col) : adresse de sa colonne col
  block:
    let i = t.m.n
    for x in t.cols: ranger(t.m.p.ops[x.q], addr t.m.r[x.q], i, valeurDe(x.col)[])
    t.rangs[i] = rg
    inc t.m.n
    if t.m.n == LotN: t.vider
proc newProg(sc: Scope, level: int, c: Ctx): VProg = VProg(sc: sc, level: level, nc: sc.cols.len, c: c)
proc souffle(w: Ouvrier) {.inline.} =
  ## une fois par lot
  if w.k == 0: w.ch.s.tick = w.ch.s.tick or (LotN - 1)      # le contrôle suivant tombe juste : KILL est vu tous les quatre lots
  w.verifier
