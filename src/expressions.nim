# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- expressions : résolution, typage, compilation en fermetures ----
const PrecT = [tGeog, tGeom, tVariant, tXml, tDTO, tDateTime2, tDateTime, tSmallDT, tDate, tTime, tFloat, tReal, tDec, tMoney, tSmallMoney, tBig, tInt, tSmall, tTiny, tBit,
  tNText, tText, tImage, tTimestamp, tGuid, tNVarchar, tNChar, tVarchar, tChar, tVarbinary, tBinary, tNull]
proc rk(t: Tid): int = (let i = PrecT.find(t); if i < 0: 99 else: i)
proc asDec(t: SqlType): SqlType =
  case t.id
  of tDec: ty(tDec, t.len, t.prec, t.scale)
  of tMoney, tSmallMoney: ty(tDec, 0, t.prec, t.scale)
  of tBig: ty(tDec, 1, 19, 0)
  of tInt, tNull: ty(tDec, 1, 10, 0)
  of tSmall: ty(tDec, 1, 5, 0)
  of tTiny: ty(tDec, 1, 3, 0)
  of tBit: ty(tDec, 1, 1, 0)
  else: ty(tDec, 0, 38, 6)
proc common*(a, b: SqlType): SqlType =
  if a.id == tNull: return b
  if b.id == tNull: return a
  if a == b: return a
  let w = if rk(a.id) <= rk(b.id): a else: b
  result = w
  if a.id in Strs and b.id in Strs:
    result = ty((if a.id in NStrs or b.id in NStrs: tNVarchar else: tVarchar), (if a.len < 0 or b.len < 0: -1 else: max(a.len, b.len)))
    if (a.coll or b.coll) != 0:
      result.coll = collChoix(a.coll, b.coll)
      result.collN = (if result.coll == a.coll: a.collN else: b.collN)
    if tXml in {a.id, b.id}: result = ty(tXml)
  elif w.id == tDec and (a.id in Strs) != (b.id in Strs): result = asDec(w)         # un texte prend la précision du décimal
  elif w.id == tDec:
    let (x, y) = (asDec(a), asDec(b))
    let s = max(x.scale, y.scale)
    result = ty(tDec, min(x.len, y.len), min(38, max(x.prec - x.scale, y.prec - y.scale) + s), s)       # numeric seulement si les deux le sont
  elif a.id in Bins and b.id in Bins: result.len = (if a.len < 0 or b.len < 0: -1 else: max(a.len, b.len))
  elif a.id in Dates and b.id in Dates: result.scale = max(a.scale, b.scale)
proc cls(t: Tid): int =
  if t == tNull: 0 elif t in Nums: 1 elif t in Strs: 2 elif t == tGuid: 5 elif t in Bins: 3 elif t in Dates: 4 else: 6

type Oper = object
  ## opérande lu sans copie quand c'est une colonne, une constante ou une variable : ni allocation, ni compteur de
  ## références partagé entre les cœurs
  k: uint8                      ## 0 : à calculer ; 1 : colonne ; 2 : constante ; 3 : variable
  l, i: int
  f: Fn
  v: Value
  b: VarBox
proc oper(a: CE): Oper =
  result = Oper(f: a.f, v: Null)
  if a.col > 0: (result.k = 1; result.l = a.niv; result.i = a.col - 1)
  elif a.bx != nil: (result.k = 3; result.b = a.bx)
  elif a.konst:
    try: (result.v = a.f(nil); result.k = 2)
    except SqlErr, NilAccessDefect: discard      # l'erreur viendra à l'exécution, comme pour toute expression
proc lireA(o: ptr Oper, c: Ctx, t: var Value): ptr Value {.inline.} =
  case o.k
  of 1: addr c.cur[o.l][][o.i]
  of 2: addr o.v
  of 3: addr o.b.v
  else: (t = o.f(c); addr t)
template lire(o: Oper, c: Ctx, t: var Value): ptr Value = lireA(unsafeAddr o, c, t)       ## l'adresse rendue peut être dans o : jamais de copie en chemin
type Cles = object
  ## clés d'un groupe ou d'une jointure, lues sans copie ; valables jusqu'à la ligne suivante
  o: seq[Oper]
  t: seq[Value]
  p: seq[ptr Value]
proc cles(o: seq[Oper]): Cles = Cles(o: o, t: newSeq[Value](o.len), p: newSeq[ptr Value](o.len))
proc lire(k: var Cles, c: Ctx): Hash {.inline.} =
  ## même hachage que hashRow
  for j in 0 ..< k.o.len:
    k.p[j] = k.o[j].lire(c, k.t[j])
    result = result !& hashV(k.p[j][])
  result = !$result
proc egales(k: Cles, r: Row): bool {.inline.} =
  for j in 0 ..< k.p.len: (if not eqV(r[j], k.p[j][]): return false)
  true
proc copie(k: Cles): Row =
  result = newSeqOfCap[Value](k.p.len)
  for x in k.p: result.add x[]
proc konstCE(v: Value, t: SqlType): CE = CE(f: (proc(c: Ctx): Value = v), t: t, nullable: v.isNull, konst: true)
proc marquer(a: CE, c: int16): CE =
  ## le même texte, muni de la collation c
  let f = a.f
  result = CE(t: a.t, nullable: a.nullable, konst: a.konst, cn: a.cn, f: proc(x: Ctx): Value =
    result = f(x)
    if result.kind == vStr: result.aux = c)
  result.t.coll = c
proc conflit(s: Sess, a, b: CE, op: string) =
  ## deux colonnes (ou deux clauses COLLATE) de règles différentes ne se comparent pas sans choix explicite
  if a.cn == b.cn and a.cn > 0 and a.t.id in Strs and b.t.id in Strs and ((a.t.coll xor b.t.coll) and CollTri) != 0:
    proc nom(x: CE): string = (if x.t.collN > 0: nomColl(x.t.collN) else: s.db.collation)
    raise err(468, "Cannot resolve the collation conflict between \"" & a.nom & "\" and \"" & b.nom & "\" in the " & (if op == "=": "equal to" else: op) & " operation.")
proc castCE0(s: Sess, a: CE, t: SqlType, style = 0, tryIt = false): CE
proc castCE*(s: Sess, a: CE, t: SqlType, style = 0, tryIt = false): CE =
  result = s.castCE0(a, t, style, tryIt)
  if t.id in Strs and a.t.id in Strs:
    result.cn = a.cn
    if a.t.coll != 0: result = result.marquer(a.t.coll); result.t.collN = a.t.collN
proc castCE0(s: Sess, a: CE, t: SqlType, style = 0, tryIt = false): CE =
  result = CE(t: t, nullable: true, konst: a.konst)          # une conversion est toujours annoncée annulable, comme SQL Server
  let (f, ft, oa) = (a.f, a.t, oper(a))
  if a.konst and not tryIt:
    try:
      result = konstCE(convertTo(f(nil), ft, t, style), t)
      result.nullable = true
      return
    except SqlErr, NilAccessDefect: discard
  let nd = s.node
  if tryIt:
    result.f = proc(c: Ctx): Value =
      var x: Value
      try: convertTo(oa.lire(c, x)[], ft, t, style)
      except SqlErr: Null
  elif nd != nil and s.statsOn:
    result.f = proc(c: Ctx): Value = (atomicInc nd.conv; var x: Value; convertTo(oa.lire(c, x)[], ft, t, style))
  else: result.f = proc(c: Ctx): Value = (var x: Value; convertTo(oa.lire(c, x)[], ft, t, style))
proc same(a, b: SqlType): bool = a.id == b.id and (a.len == b.len or a.id == tDec) and a.scale == b.scale and a.prec == b.prec
proc toT(s: Sess, a: CE, t: SqlType): CE =
  if t.id == tVariant and a.t.id notin {tNull, tVariant}: (let (f, t0) = (a.f, a.t); result = a; result.t = t; result.f = proc(c: Ctx): Value = f(c).marquer(t0))
  elif a.t.id == tNull or same(a.t, t) or t.id in {tNull, tVariant}: (result = a; result.t = t; (if a.t.id in Strs and t.id in Strs: (result.t.coll = a.t.coll; result.t.collN = a.t.collN))) else: result = s.castCE(a, t)

proc canon(s: Sess, e: Expr, sc: Scope): string
proc findIn(sc: Scope, p: seq[string]): int =
  ## -1 absent, -2 ambigu
  result = -1
  let n = p[^1]
  let q = if p.len > 1: p[^2] else: ""
  for i in 0 ..< sc.cols.len:
    if ciEq(sc.cols[i].name, n) and (q == "" or ciEq(sc.cols[i].alias, q)):
      if sc.cols[i].hidden and n[0] != '$': continue
      if result >= 0: return -2
      result = i
proc resolveCol*(sc: Scope, p: seq[string], strict = true): tuple[lvl, idx: int, c: RCol] =
  var x = sc
  while x != nil:
    let b = if x.grouped: x.base else: x
    let i = b.findIn(p)
    if i == -2: raise err(209, "Ambiguous column name '" & p[^1] & "'.")
    if i >= 0:
      if x.grouped:
        let k = "c" & $x.level & "." & $i
        if k in x.slots:
          var c = b.cols[i]
          if x.partiel: c.nullable = true
          return (x.level, x.slots[k].i, c)
        if strict: raise err(8120, "Column '" & p.join(".") & "' is invalid in the select list because it is not contained in either an aggregate function or the GROUP BY clause.")
        return (x.level, -1, b.cols[i])
      return (x.level, i, b.cols[i])
    x = x.parent
  (-1, -1, RCol())
proc canon(s: Sess, e: Expr, sc: Scope): string =
  if e == nil: return "~"
  case e.k
  of ekLit: result = "'" & toStr(e.val, e.typ) & "'" & $ord(e.val.kind)
  of ekCol:
    var x = sc
    while x != nil:
      let b = if x.grouped: x.base else: x
      let i = b.findIn(e.parts)
      if i >= 0: return "c" & $x.level & "." & $i
      x = x.parent
    result = "?" & lc(e.parts.join("."))
  of ekVar: result = e.s
  else:
    result = $e.k & "(" & lc(e.op) & lc(e.s) & (if e.neg: "!" else: "") & (if e.dist: "d" else: "")
    if e.k == ekCast: result.add e.typ.typeName
    for a in e.a: result.add "," & s.canon(a, sc)
    for o in e.ord: result.add ";" & s.canon(o.e, sc) & $o.desc
    if e.over != nil:
      result.add " over "
      for a in e.over.part: result.add "," & s.canon(a, sc)
      for o in e.over.ord: result.add ";" & s.canon(o.e, sc) & $o.desc
      result.add $e.over.rows & e.over.a.k & e.over.b.k & s.canon(e.over.a.n, sc) & s.canon(e.over.b.n, sc)
    if e.sel != nil: result.add $cast[int](e.sel)
    result.add ")"

const AggNames = toHashSet(["COUNT", "COUNT_BIG", "SUM", "AVG", "MIN", "MAX", "STRING_AGG", "STDEV", "STDEVP", "VAR", "VARP", "CHECKSUM_AGG", "GROUPING", "GROUPING_ID", "APPROX_COUNT_DISTINCT",
  "UNIONAGGREGATE", "COLLECTIONAGGREGATE", "CONVEXHULLAGGREGATE", "ENVELOPEAGGREGATE"])
proc isAgg*(e: Expr): bool = e.k == ekFunc and e.over == nil and e.parts.len == 1 and e.s in AggNames
proc walk(e: Expr, f: proc(e: Expr): bool) =
  ## parcours sans entrer dans les sous-requêtes ; f renvoie false pour ne pas descendre
  if e == nil or not f(e): return
  for a in e.a: walk(a, f)
  for o in e.ord: walk(o.e, f)
  if e.over != nil:
    for a in e.over.part: walk(a, f)
    for o in e.over.ord: walk(o.e, f)

proc ovf(t: SqlType) = raise err(8115, "Arithmetic overflow error converting expression to data type " & t.baseName & ".")
proc decEnt(k: CE): SqlType =
  ## une constante entière vaut numeric(nombre de chiffres, 0), comme SQL Server
  if k.konst and k.t.id == tInt:
    let v = (try: k.f(nil) except SqlErr, NilAccessDefect: Null)
    if v.kind == vInt: return ty(tDec, 1, max(1, ($abs(v.i)).len), 0)
  k.t
proc communs(a: openArray[CE]): SqlType =
  ## type commun de plusieurs expressions
  result = ty(tNull)
  for x in a: result = common(result, x.t)
  if result.id == tDec:
    result = ty(tNull)
    for x in a: result = common(result, (if x.t.id in Ints: x.decEnt else: x.t))
proc decSom(ent, sc: int): SqlType =
  ## somme et différence : la partie entière passe avant les décimales
  if ent + sc + 1 <= 38: ty(tDec, 0, ent + sc + 1, sc) else: ty(tDec, 0, 38, max(0, min(sc, 38 - ent)))
proc decCap(p, sc: int): SqlType =
  if p <= 38: ty(tDec, 0, p, sc) else: ty(tDec, 0, 38, max(min(sc, 6), sc - (p - 38)))
proc decaler(s: Sess, gauche: bool, a0, n0: CE): CE =
  ## décalage logique : le bit de signe se déplace comme les autres, les bits sortis sont perdus
  let a = (if a0.t.id == tNull: s.toT(a0, ty(tInt)) else: a0)
  let t = a.t
  let nom = (if gauche: "left_shift" else: "right_shift")
  if t.id notin Ints + Bins: raise err(8116, "Argument data type " & t.baseName & " is invalid for argument 1 of " & nom & " function.")
  let nb = (case t.id
    of tBit: 1
    of tTiny: 8
    of tSmall: 16
    of tInt: 32
    of tBig: 64
    else: 0)
  let (f, g) = (a.f, s.castCE(n0, ty(tBig)).f)
  CE(t: t, nullable: true, konst: a.konst and n0.konst, f: proc(c: Ctx): Value =
    let x = f(c)
    if x.isNull: return Null
    let y = g(c)
    if y.isNull: return Null
    let d = clamp(y.i, -(1'i64 shl 40), 1'i64 shl 40) * (if gauche: 1 else: -1)      # positif : vers les poids forts
    if x.kind == vBin:
      let o = x.s[]
      var r = newString(o.len)
      let total = o.len.int64 * 8
      for k in 0 ..< total:
        let j = k - d
        if j >= 0 and j < total and ((o[int(o.len - 1 - j div 8)].ord shr (j mod 8)) and 1) != 0:
          let q = int(o.len - 1 - k div 8)
          r[q] = chr(r[q].ord or (1 shl (k mod 8)))
      return binv(r)
    let masque = (if nb == 64: high(uint64) else: (1'u64 shl nb) - 1)
    var u = cast[uint64](x.i) and masque
    u = (if abs(d) >= nb: 0'u64 elif d >= 0: (u shl d) and masque else: u shr (-d))
    if nb == 1: return bv(u != 0)
    iv(case nb
      of 8: u.int64
      of 16: cast[int16](u.uint16).int64
      of 32: cast[int32](u.uint32).int64
      else: cast[int64](u)))
proc arith(s: Sess, op: string, a0, b0: CE): CE =
  if op in ["<<", ">>"]: return s.decaler(op == "<<", a0, b0)
  for x in [a0, b0]: (if x.t.id in Opaques - {tJson}: raise err(8117, "Operand data type " & x.t.baseName & " is invalid for " & (case op
    of "+": "add"
    of "-": "subtract"
    of "*": "multiply"
    of "/": "divide"
    else: op) & " operator."))
  var (a, b) = (a0, b0)
  if op == "||":
    # concaténation de la norme : NULL l'emporte toujours, un nombre ou une date devient du texte
    if a.t.id in Bins and b.t.id in Bins + {tNull} or b.t.id in Bins and a.t.id == tNull: return s.arith("+", s.toT(a, (if a.t.id == tNull: b.t else: a.t)), s.toT(b, (if b.t.id == tNull: a.t else: b.t)))
    for x in [a, b]: (if x.t.id in {tXml, tText, tNText, tImage}: raise err(402, "The data types " & a.t.baseName & " and " & b.t.baseName & " are incompatible in the '||' operator."))
    if a.t.id notin Strs + {tNull} and b.t.id notin Strs + {tNull}: raise err(402, "The data types " & a.t.baseName & " and " & b.t.baseName & " are incompatible in the '||' operator.")
    for x in [addr a, addr b]: (if x[].t.id notin Strs: x[] = s.castCE(x[], ty(tVarchar, (if x[].t.id == tNull: 1 elif x[].t.id in Bins and (x[].t.len < 0 or x[].t.len > 60): x[].t.len else: 60))))
    let garde = s.concatNullOff
    s.concatNullOff = false
    try: return s.arith("+", a, b) finally: s.concatNullOff = garde
  let (ca, cb) = (cls(a.t.id), cls(b.t.id))
  if op == "+" and (ca == 2 or ca == 0) and (cb == 2 or cb == 0) and (ca == 2 or cb == 2):
    let u = a.t.id in NStrs or b.t.id in NStrs
    let l = if a.t.len < 0 or b.t.len < 0: -1 else: min((if ca == 0: 1 else: a.t.len) + (if cb == 0: 1 else: b.t.len), (if u: 4000 else: 8000))
    let (oa, ob) = (oper(a), oper(b))
    let cut = l > 0 and a.t.len + b.t.len > l
    let noNull = s.concatNullOff
    result = CE(t: ty((if u: tNVarchar else: tVarchar), l), nullable: a.nullable or b.nullable, konst: a.konst and b.konst)
    result.f = proc(c: Ctx): Value =
      var t1, t2: Value
      let x = oa.lire(c, t1)
      let y = ob.lire(c, t2)
      if x.kind == vNull or y.kind == vNull:
        if noNull: return (if x.kind == vNull: (if y.kind == vNull: sv("") else: y[]) else: x[])
        return Null
      var r = newStringOfCap(x.s[].len + y.s[].len)
      r.add x.s[]; r.add y.s[]
      if cut and r.len > l: return convertTo(sv(r), ty(tVarchar, -1), ty(tVarchar, l))
      sv(r)
    return
  if op == "+" and ca == 3 and cb == 3:
    let (f, g) = (a.f, b.f)
    return CE(t: ty(tVarbinary, (if a.t.len < 0 or b.t.len < 0: -1 else: a.t.len + b.t.len)), nullable: a.nullable or b.nullable, f: proc(c: Ctx): Value =
      let x = f(c)
      let y = g(c)
      if x.isNull or y.isNull: Null else: binv(x.s[] & y.s[]))
  if ca == 4 or cb == 4:
    let t = if ca == 4: a.t else: b.t
    if t.id notin {tDateTime, tSmallDT} or op notin ["+", "-"]:
      raise err(206, "Operand type clash: " & a.t.baseName & " is incompatible with " & b.t.baseName)
    let (f, g) = (s.toT(a, t).f, s.toT(b, t).f)
    let neg = op == "-"
    return CE(t: t, nullable: a.nullable or b.nullable, f: proc(c: Ctx): Value =
      let x = f(c)
      let y = g(c)
      if x.isNull or y.isNull: return Null
      let d = y.i - Day1900 * TicksDay
      dtv(if neg: x.i - d else: x.i + d))
  # numérique : une chaîne prend le type de l'autre opérande
  if ca == 2: a = s.castCE(a, (if cb == 1: b.t else: ty(tFloat)))
  if cb == 2: b = s.castCE(b, (if cls(a.t.id) == 1: a.t else: ty(tFloat)))
  if ca == 3: a = s.castCE(a, ty(tInt))
  if cb == 3: b = s.castCE(b, ty(tInt))
  if a.t.id == tNull and b.t.id == tNull: a.t = ty(tInt); b.t = ty(tInt)
  var t = common(a.t, b.t)
  if op in ["&", "|", "^", "%"] and t.id in {tFloat, tReal} : raise err(402, "The data types " & a.t.baseName & " and " & b.t.baseName & " are incompatible in the '" & op & "' operator.")
  let (f, g) = (a.f, b.f)
  let nul = a.nullable or b.nullable
  template bini(body: untyped): Fn =
    (proc(c: Ctx): Value =
      let xv = f(c)
      if xv.kind == vNull: return Null
      let yv = g(c)
      if yv.kind == vNull: return Null
      let x {.inject.} = xv.i
      let y {.inject.} = yv.i
      body)
  if t.id in Ints:
    if t.id == tBit and op in ["+", "-", "*", "/"]: raise err(8117, "Operand data type bit is invalid for " & (case op
      of "+": "add"
      of "-": "subtract"
      of "*": "multiply"
      else: "divide") & " operator.")
    let (lo, hi) = case t.id
      of tTiny: (0'i64, 255'i64)
      of tSmall: (-32768'i64, 32767'i64)
      of tInt, tBit: (-2147483648'i64, 2147483647'i64)
      else: (low(int64), high(int64))
    let isB = t.id == tBig
    let tt = t
    var fn: Fn
    template dz(y: int64) = (if y == 0: raise err(8134, "Divide by zero error encountered."))
    case op
    of "+": fn = bini((let r = x +% y; (if (isB and ((x xor r) and (y xor r)) < 0) or r < lo or r > hi: ovf(tt)); iv(r)))
    of "-": fn = bini((let r = x -% y; (if (isB and ((x xor y) and (x xor r)) < 0) or r < lo or r > hi: ovf(tt)); iv(r)))
    of "*": fn = bini((let r = x *% y; (if (isB and x != 0 and ((x == -1 and y == low(int64)) or r div x != y)) or r < lo or r > hi: ovf(tt)); iv(r)))
    of "/": fn = bini((dz(y); iv(if y == -1: -x else: x div y)))
    of "%": fn = bini((dz(y); iv(if y == -1: 0'i64 else: x mod y)))
    of "&": fn = bini(iv(x and y))
    of "|": fn = bini(iv(x or y))
    else: fn = bini(iv(x xor y))
    return CE(f: fn, t: t, nullable: nul or op notin ["&", "|", "^"], konst: a.konst and b.konst)
  if t.id in {tFloat, tReal}:
    let (cf, cg) = (a.t.id notin {tFloat, tReal}, b.t.id notin {tFloat, tReal})
    let (ta, tb) = (a.t, b.t)
    let rl = t.id == tReal
    let o = op[0]
    return CE(t: t, nullable: nul, konst: a.konst and b.konst, f: proc(c: Ctx): Value =
      var x = f(c)
      if x.kind == vNull: return Null
      var y = g(c)
      if y.kind == vNull: return Null
      if cf: x = convertTo(x, ta, ty(tFloat))
      if cg: y = convertTo(y, tb, ty(tFloat))
      var r: float
      case o
      of '+': r = x.f + y.f
      of '-': r = x.f - y.f
      of '*': r = x.f * y.f
      else:
        if y.f == 0: raise err(8134, "Divide by zero error encountered.")
        r = x.f / y.f
      if abs(r) == Inf: ovf(ty(tFloat))
      fv(if rl: float(float32(r)) else: r))
  if t.id in Decs:
    # une constante entière vaut decimal(nombre de chiffres, 0), comme SQL Server
    proc dt(e: CE): SqlType =
      asDec(e.decEnt)
    let (x, y) = (dt(a), dt(b))
    let money = t.id in {tMoney, tSmallMoney}
    var rt = if money: t else: (case op
      of "+", "-": decSom(max(x.prec - x.scale, y.prec - y.scale), max(x.scale, y.scale))
      of "*": decCap(x.prec + y.prec + 1, x.scale + y.scale)
      of "/": decCap(x.prec - x.scale + y.scale + max(6, x.scale + y.prec + 1), max(6, x.scale + y.prec + 1))
      else: ty(tDec, 0, min(x.prec - x.scale, y.prec - y.scale) + max(x.scale, y.scale), max(x.scale, y.scale)))
    if not money: rt.len = min(x.len, y.len)
    let sc = rt.scale
    let o = op[0]
    let pmax = rt.prec
    let (oa, ob) = (oper(a), oper(b))
    return CE(t: rt, nullable: true, konst: a.konst and b.konst, f: proc(c: Ctx): Value =
      var t1, t2: Value
      let p = oa.lire(c, t1)
      if p.kind == vNull: return Null
      let q = ob.lire(c, t2)
      if q.kind == vNull: return Null
      var d1, d2: Dec
      if p.kind == vInt: d1 = decOf(p.i)
      if q.kind == vInt: d2 = decOf(q.i)
      let u {.cursor.} = (if p.kind == vInt: d1 else: p.d)
      let v {.cursor.} = (if q.kind == vInt: d2 else: q.d)
      let r = case o
        of '+': addDec(u, v)
        of '-': addDec(u, v, true)
        of '*': mulDec(u, v, sc)
        of '/': divDec(u, v, sc)
        else: modDec(u, v)
      result = dv(r.rescale(sc))
      if result.d.hi != 0 and result.d.digits.len > pmax: raise err(8115, "Arithmetic overflow error converting expression to data type numeric."))
  raise err(402, "The data types " & a.t.baseName & " and " & b.t.baseName & " are incompatible in the '" & op & "' operator.")

proc hasCol(e: Expr): bool =
  var r = false
  walk(e, proc(x: Expr): bool = (if x.k == ekCol: r = true); true)
  r
proc unify(s: Sess, a, b: CE, ea, eb: Expr): (CE, CE) =
  let (ca, cb) = (cls(a.t.id), cls(b.t.id))
  if ca == cb or ca == 0 or cb == 0 or ca == 6 or cb == 6: return (a, b)
  let t = common(a.t, b.t)
  var w = t
  if t.id == tDec and tVarchar in {a.t.id, b.t.id}: discard
  let conA = cls(t.id) != ca
  if s.node != nil and ((conA and ea != nil and ea.k == ekCol) or (not conA and eb != nil and eb.k == ekCol)):
    let e = if conA: ea else: eb
    let tip = "CONV|" & e.text & "|" & (if conA: a.t else: b.t).typeName & "|" & t.typeName
    if tip notin s.node.tips: s.node.tips.add tip
  if conA: (s.castCE(a, w), b) else: (a, s.castCE(b, w))
proc comparable(t: SqlType) =
  if t.id in Opaques: raise err(305, "The " & t.baseName & " data type cannot be compared or sorted, except when using the IS NULL operator.")
proc cmpCE(s: Sess, op: string, a0, b0: CE, ea: Expr = nil, eb: Expr = nil): CE =
  comparable(a0.t); comparable(b0.t)
  let (a, b) = s.unify(a0, b0, ea, eb)
  s.conflit(a, b, op)
  let (oa, ob) = (oper(a), oper(b))
  result = CE(t: ty(tBit), nullable: a.nullable or b.nullable, konst: a.konst and b.konst)
  template mk(ii, gen: untyped): Fn =
    (proc(c: Ctx): Value =
      var t1, t2: Value
      let x = oa.lire(c, t1)
      if x.kind == vNull: return Null
      let y = ob.lire(c, t2)
      if y.kind == vNull: return Null
      if x.kind == y.kind and x.kind in {vInt, vDT}:
        let p {.inject.} = x.i
        let q {.inject.} = y.i
        return bv(ii)
      let r {.inject.} = compare(x[], y[])
      bv(gen))
  result.f = case op
    of "=": mk(p == q, r == 0)
    of "<>": mk(p != q, r != 0)
    of "<": mk(p < q, r < 0)
    of ">": mk(p > q, r > 0)
    of "<=": mk(p <= q, r <= 0)
    of ">=": mk(p >= q, r >= 0)
    of "<=>": (proc(c: Ctx): Value = (var t1, t2: Value; let x = oa.lire(c, t1); bv(eqV(x[], ob.lire(c, t2)[]))))
    else: (proc(c: Ctx): Value = (var t1, t2: Value; let x = oa.lire(c, t1); bv(not eqV(x[], ob.lire(c, t2)[]))))
proc hasSel(e: Expr): bool =
  var r = false
  walk(e, proc(x: Expr): bool = (if x.sel != nil: r = true); true)
  r
proc isTrue*(v: Value): bool {.inline.} = v.kind == vInt and v.i != 0

# ---- sous-requêtes, mémorisées selon les valeurs externes utilisées ----
proc deepCols(q: Select, f: proc(e: Expr), g: proc(q: Select) = nil) 
proc deepExpr(e: Expr, f: proc(e: Expr), g: proc(q: Select) = nil) =
  walk(e, proc(x: Expr): bool =
    if x.k == ekCol or x.k == ekStar: f(x)
    if x.sel != nil: deepCols(x.sel, f, g)
    true)
proc deepSrc(t: Src, f: proc(e: Expr), g: proc(q: Select) = nil) =
  if t == nil: return
  deepSrc(t.l, f, g); deepSrc(t.r, f, g)
  deepExpr(t.on, f, g); deepExpr(t.meth, f, g); deepExpr(t.agg, f, g)
  for a in t.args: deepExpr(a, f, g)
  for r in t.rows: (for x in r: deepExpr(x, f, g))
  if t.forCol != "": f(Expr(k: ekCol, parts: @[t.forCol]))
  if t.sel != nil: deepCols(t.sel, f, g)
proc deepCols(q: Select, f: proc(e: Expr), g: proc(q: Select) = nil) =
  ## f : chaque colonne nommée ; g : chaque SELECT, imbriqués compris
  if q == nil: return
  if g != nil: g(q)
  deepCols(q.l, f, g); deepCols(q.r, f, g)
  for c in q.ctes: deepCols(c.sel, f, g)
  for i in q.items: deepExpr(i.e, f, g)
  for t in q.frm: deepSrc(t, f, g)
  deepExpr(q.where, f, g); deepExpr(q.having, f, g); deepExpr(q.top, f, g); deepExpr(q.offset, f, g); deepExpr(q.fetch, f, g)
  for y in q.group: deepExpr(y, f, g)
  for y in q.groupSets: (for x in y: deepExpr(x, f, g))
  for o in q.ord: deepExpr(o.e, f, g)
type SubRes = ref object
  rel: Rel
  set: HashSet[Key]
  hasNull: bool
proc subPlan(s: Sess, q: Select, sc: Scope, wantSet: bool, coll = 0'i16): proc(c: Ctx): SubRes =
  var outs: seq[tuple[l, i: int]]
  # un nom simple connu des sources de la sous-requête lui appartient : elle n'est pas corrélée pour autant
  var siens: HashSet[string]
  if q.setop == "" and q.frm.len > 0:
    try: (for x in s.describe(Select(ctes: q.ctes, frm: q.frm, items: @[SelItem(e: Expr(k: ekStar))], src: q.src, pos: q.pos), sc): siens.incl lc(x.name))
    except SqlErr: discard
  deepCols(q, proc(e: Expr) =
    if e.k == ekCol and not (e.parts.len == 1 and lc(e.parts[0]) in siens):
      try:
        let r = sc.resolveCol(e.parts, strict = false)
        if r.lvl >= 0 and r.idx >= 0 and (r.lvl, r.idx) notin outs: outs.add (r.lvl, r.idx)
      except SqlErr: discard)
  var memo = newTable[Key, SubRes]()
  let ses = s
  let lim = srv.cfg.maxRowsMemo
  result = proc(c: Ctx): SubRes =
    var k = newSeqOfCap[Value](outs.len)
    for (l, i) in outs: k.add (if c.cur[l] == nil: Null else: c.cur[l][][i])
    let kk = key(k)
    let m = memo.getOrDefault(kk)
    if m != nil: return m
    let r = SubRes()
    ses.stat("sub" & $q.pos, "Sous-requête", ""):
      r.rel = ses.execSelect(q, sc, c)
      if n != nil and r.rel.nd != nil: n.ent = @[r.rel.nd]
      if n != nil: n.outp += r.rel.rows.len; n.detail = (if outs.len > 0: "corrélée, une exécution par combinaison de valeurs" else: "non corrélée")
    if wantSet:
      let k = (if r.rel.cols.len > 0: collChoix(coll, r.rel.cols[0].typ.coll) else: coll)
      for x in r.rel.rows:
        if x[0].isNull: r.hasNull = true
        else:
          var v = x[0]
          if v.kind == vStr: v.aux = k
          r.set.incl key(@[v])
    if memo.len < lim: memo[kk] = r
    r

proc sub(x: string, st, n: int): string
proc alea(): var Rand
proc clair(s: Sess, mq: string): bool =
  ## cette session voit-elle la valeur réelle (permission UNMASK dans la base de la table) ?
  if s.estSysadmin: return true
  let id = parseInt(mq.split('|', 1)[0])
  for d in srv.dbs.values: (if d.id == id: return s.aBase("UNMASK", d))
proc marque(s: Sess, t: Tbl, c: ColInfo): string =
  if c.masque == "": return ""
  s.masques = true
  $s.baseDe(t).id & "|" & c.masque
proc masqueVal(v: Value, t: SqlType, mq: string): Value =
  if v.isNull: return v
  let f = mq.split('|', 1)[1].strip
  let u = f.toLowerAscii
  let args = (if '(' in f: f[f.find('(') + 1 ..< f.rfind(')')] else: "")
  if v.kind == vStr:
    if u.startsWith("email"): return sv(sub(v.s[], 1, 1) & "XXX@XXXX.com")
    if u.startsWith("partial("):
      let (a, b) = (args.find(','), args.rfind(','))
      try:
        let (d, q, m) = (parseInt(args[0 ..< a].strip), parseInt(args[b + 1 .. ^1].strip), args[a + 1 ..< b].strip.strip(chars = {'"', '\''}))
        let n = charLen(v.s[])
        if n <= d + q: return sv(m)
        return sv(sub(v.s[], 1, d) & m & (if q > 0: sub(v.s[], n - q + 1, q) else: ""))
      except ValueError: return sv("xxxx")
    return sv(if t.len > 0 and t.len < 4: "xxxx"[0 ..< t.len] else: "xxxx")
  if u.startsWith("random(") and v.kind in {vInt, vFloat, vDec}:
    try:
      let p = args.split(',')
      let (a, b) = (parseFloat(p[0].strip), parseFloat(p[1].strip))
      let x = a + alea().rand(1.0) * (b - a)
      return convertTo(fv(if v.kind == vInt: floor(x) else: x), ty(tFloat), t)
    except ValueError, IndexDefect: discard
  case v.kind
  of vDT: (if t.id == tTime: dtv(0) else: dtv(Day1900 * TicksDay))
  of vBin: binv("0")
  else: convertTo(iv(0), ty(tInt), t)
proc masqueDe(s: Sess, e: Expr, sc: Scope): string =
  ## masque d'une expression : celui de la colonne seule, « default() » dès qu'une colonne masquée y entre
  if e == nil: return ""
  if e.k == ekCol:
    if sc == nil: return ""
    let r = sc.resolveCol(e.parts, strict = false)
    return r.c.mq
  if e.k == ekSub:
    let d = s.describe(e.sel, sc)
    return (if d.len > 0: d[0].mq else: "")
  var res = ""
  walk(e, proc(x: Expr): bool =
    if res == "" and x != e and (x.k == ekCol or x.k == ekSub):
      try:
        let m = s.masqueDe(x, sc)
        if m != "": res = m.split('|', 1)[0] & "|default()"
      except SqlErr: discard
    true)
  res
proc masqueCE(s: Sess, a: CE, mq: string): CE =
  if mq == "" or s.clair(mq): return a
  let (f, t) = (a.f, a.t)
  CE(t: a.t, nullable: a.nullable, cn: a.cn, f: proc(c: Ctx): Value = masqueVal(f(c), t, mq))
proc masquer(s: Sess, r: Rel): Rel =
  ## valeurs rendues à une session qui n'a pas UNMASK
  result = r
  if not s.masques or r == nil: return
  var js: seq[int]
  for j, c in r.cols: (if c.mq != "" and not s.clair(c.mq): js.add j)
  if js.len == 0: return
  var q = newRows()
  for i in 0 ..< r.rows.len:
    var x = r.rows[i]
    for j in js: x[j] = masqueVal(x[j], r.cols[j].typ, r.cols[j].mq)
    q.add x
  r.rows = q
  for j in js: r.cols[j].mq = ""
proc fraction(f, prec: int): int64 =
  ## fraction de seconde donnée avec prec chiffres, en unités de 100 ns
  if prec notin 0 .. 7 or f < 0 or f.float >= pow(10.0, prec.float) and f != 0: raise err(289, "Cannot construct data type, some of the arguments have values which are not valid.")
  result = f
  for _ in prec ..< 7: result *= 10
proc compFunc(s: Sess, e: Expr, sc: Scope): CE
proc nz(s: string): string = s
type CollVue = tuple[c, n: int16, lv: int8]
var collVue {.threadvar.}: CollVue      ## collation la plus forte des textes compilés à ce niveau
proc collDb(s: Sess): int16 =
  if s.db == nil or s.db.collPropre == "": return srv.collServeur
  let (c, _) = collDe(s.db.collPropre)
  if (c and CollTri) != 0: c else: 0
proc compile0(s: Sess, e: Expr, sc: Scope): CE
verifXml = proc(s: string, garder: bool, coll = 0, document = false): string {.nimcall, gcsafe.} = verifierXml(s, garder, coll, document)
proc requeteXml(s: Sess, e: Expr): Requete =
  ## premier argument d'une méthode XML : un littéral
  if e.a[1].k != ekLit or e.a[1].val.kind != vStr: raise err(8172, "The argument 1 of the XML data type method \"" & e.s & "\" must be a string literal.")
  var ns: seq[tuple[p, u: string]]
  for i in countup(0, e.parts.len - 2, 2): ns.add (e.parts[i], e.parts[i + 1])
  analyserXq(e.a[1].val.s[], ns, e.s == "modify")
proc versSuite(v: Value, t: SqlType): Suite =
  ## une valeur SQL vue par XQuery
  if v.isNull: return
  @[case v.kind
    of vInt: (if t.id == tBit: xBool(v.i != 0) else: xInt(v.i))
    of vFloat: xDbl(v.f)
    of vDec: xDec(v.d.toFloat)
    else: xStr(if t.id in Dates: dtStyle(v.i, t.id, t.scale, (if t.id == tDate: 23 else: 126), (if v.kind == vDto: v.aux.int else: 0)) else: toStr(v, t))]
proc externes(s: Sess, q: Requete, sc: Scope): proc(c: Ctx): seq[Suite] =
  ## valeurs de sql:variable() et sql:column()
  var fs: seq[tuple[f: Fn, t: SqlType]]
  for x in q.ext:
    let ce = s.compile((if x.col: Expr(k: ekCol, parts: x.nom.multiReplace(("[", ""), ("]", "")).split('.')) else: Expr(k: ekVar, s: x.nom.toLowerAscii)), sc)
    if ce.t.id == tXml: raise err(9303, "XQuery : une variable ou une colonne xml ne se lit pas par sql:variable() ni sql:column().")
    fs.add (ce.f, ce.t)
  (proc(c: Ctx): seq[Suite] = (for x in fs: result.add versSuite(x.f(c), x.t)))
proc compile*(s: Sess, e: Expr, sc: Scope): CE =
  gardePile()
  ## compile, et donne au texte obtenu la collation de ses opérandes : COLLATE d'abord, puis colonne
  let avant = collVue
  collVue = (0'i16, 0'i16, 0'i8)
  if s.devine != nil: s.deviner(e, sc)
  result = s.compile0(e, sc)
  if result.t.id notin Strs:
    collVue = avant
    return
  if e.k == ekCol: discard
  elif e.k in {ekLit, ekVar}:
    if (let k = s.collDb; k != 0): result = result.marquer(k or CollFaible)
  elif result.cn == 2: discard
  elif result.t.coll != 0 and collVue.lv == 0: result.cn = 1
  elif collVue.lv > 0:
    if collVue.c != 0: result = result.marquer(collVue.c); result.t.collN = collVue.n
    result.cn = collVue.lv
  collVue = (if result.cn > avant.lv or result.cn == avant.lv and avant.c == 0: (result.t.coll, result.t.collN, result.cn) else: avant)
proc compile0(s: Sess, e: Expr, sc: Scope): CE =
  if sc != nil and sc.slots.len > 0 and e.k notin {ekLit, ekVar, ekCol}:
    let k = s.canon(e, sc)
    if k in sc.slots:
      let (i, l) = (sc.slots[k].i, sc.level)
      return CE(t: sc.slots[k].t, nullable: k notin sc.sures, niv: l, col: i + 1, f: proc(c: Ctx): Value = c.cur[l][][i])
  case e.k
  of ekLit: return konstCE(e.val, e.typ)
  of ekVar:
    if e.s.startsWith("@@"): return s.compFunc(e, sc)
    if s.devine != nil and e.s notin s.frame.vars: return CE(t: s.devine.getOrDefault(e.s), nullable: true, f: proc(c: Ctx): Value = Null)
    let b = s.findVar(e.s)
    return CE(t: b.t, nullable: true, bx: b, f: proc(c: Ctx): Value = b.v)
  of ekCol:
    let r = (if sc == nil: (lvl: -1, idx: -1, c: RCol()) else: sc.resolveCol(e.parts))
    if r.lvl < 0:
      if e.parts.len > 1 and e.parts[^1].proprieteGeo:            # colonne.Lat : une propriété, non une colonne
        let k = Expr(k: ekCol, parts: e.parts[0 ..< ^1], pos: e.pos, src: e.src)
        if sc != nil and sc.resolveCol(k.parts, strict = false).lvl >= 0: return s.compile0(Expr(k: ekMethod, s: e.parts[^1], op: "\1g", a: @[k], pos: e.pos, src: e.src), sc)
      if e.parts.len == 1: raise err(207, "Invalid column name '" & e.parts[0] & "'.")
      raise err(4104, "The multi-part identifier \"" & e.parts.join(".") & "\" could not be bound.")
    let (l, i) = (r.lvl, r.idx)
    return CE(t: r.c.typ, nullable: r.c.nullable, cn: (if r.c.lit: 0 else: 1), niv: l, col: i + 1, f: proc(c: Ctx): Value = c.cur[l][][i])
  of ekStar: raise err(102, "Incorrect syntax near '*'.", 15)
  of ekSlot: raise err(156, "Incorrect syntax near the keyword 'DEFAULT'.", 15)
  of ekBin:
    let (a, b) = (s.compile(e.a[0], sc), s.compile(e.a[1], sc))
    if e.op in ["=", "<>", "<", ">", "<=", ">=", "<=>", "<!>"]: return s.cmpCE(e.op, a, b, e.a[0], e.a[1])
    return s.arith(e.op, a, b)
  of ekUn:
    let a = s.compile(e.a[0], sc)
    if e.op == "-":
      if a.konst and a.t.id == tDec and a.t.scale == 0 and a.t.prec == 10:
        let v = a.f(nil)
        if v.kind == vDec and $v.d == "2147483648": return konstCE(iv(-2147483648), ty(tInt))      # le plus petit int s'écrit ainsi
      result = s.arith("-", konstCE(iv(0), (if a.t.id in Ints: a.t else: ty(tInt))), a)
      result.nullable = a.nullable
      if a.t.id == tDec: result = s.toT(result, a.t)
      return
    let f = a.f
    if a.t.id == tBit: return CE(t: a.t, nullable: a.nullable, f: proc(c: Ctx): Value = (let x = f(c); if x.isNull: Null else: bv(x.i == 0)))
    return CE(t: a.t, nullable: a.nullable, f: proc(c: Ctx): Value = (let x = f(c); if x.isNull: Null else: iv(not x.i)))
  of ekAnd, ekOr:
    let (f, g) = (s.compile(e.a[0], sc).f, s.compile(e.a[1], sc).f)
    if e.k == ekAnd:
      return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
        let x = f(c)
        if x.kind != vNull and x.i == 0: return x
        let y = g(c)
        if y.kind != vNull and y.i == 0: return y
        if x.kind == vNull or y.kind == vNull: Null else: y)
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      let x = f(c)
      if x.isTrue: return x
      let y = g(c)
      if y.isTrue: return y
      if x.kind == vNull or y.kind == vNull: Null else: y)
  of ekNot:
    let f = s.compile(e.a[0], sc).f
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value = (let x = f(c); if x.isNull: Null else: bv(x.i == 0)))
  of ekIsNull:
    let o = oper(s.compile(e.a[0], sc))
    let n = e.neg
    return CE(t: ty(tBit), f: proc(c: Ctx): Value = (var t1: Value; bv((o.lire(c, t1).kind == vNull) != n)))
  of ekBetween:
    let x = s.compile(e.a[0], sc)
    let f = s.cmpCE(">=", x, s.compile(e.a[1], sc), e.a[0], e.a[1]).f
    let g = s.cmpCE("<=", x, s.compile(e.a[2], sc), e.a[0], e.a[2]).f
    let n = e.neg
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      let a = f(c)
      if a.kind != vNull and a.i == 0: return bv(n)
      let b = g(c)
      if b.kind != vNull and b.i == 0: return bv(n)
      if a.isNull or b.isNull: Null else: bv(not n))
  of ekLike:
    let vs = ty(tNVarchar, -1)
    let (ca, cb) = (s.compile(e.a[0], sc), s.compile(e.a[1], sc))
    # entre deux textes non Unicode, les blancs à la fin de la valeur ne comptent pas
    let court = ca.t.id notin NStrs and cb.t.id notin NStrs
    let oa = oper(s.toT(ca, vs))
    let ob = oper(s.toT(cb, vs))
    let h = if e.a.len > 2: s.compile(e.a[2], sc).f else: nil
    proc va(x, y: string, es: Rune, he: bool, k: int16): bool =
      result = likeMatch(x, y, es, he, k)
      if not result and court and x.len > 0 and x[^1] == ' ':
        var q = x
        while not result and q.len > 0 and q[^1] == ' ': (q.setLen q.len - 1; result = likeMatch(q, y, es, he, k))
    let n = e.neg
    if h == nil and e.a[1].k == ekLit and e.a[1].val.kind == vStr:
      let y = e.a[1].val
      let m = likeFixe(y.s[])
      if m != nil: return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
        var t1: Value
        let x = oa.lire(c, t1)
        if x[].isNull: return Null
        let k = collChoix(x.aux, y.aux)
        let r = (if (k and (CollCS or CollBin)) == 0: m.essai(x.s[]) else: -1)
        bv((if r == 1 or r == 0 and not (court and x.s[].len > 0 and x.s[][^1] == ' '): r == 1 else: va(x.s[], y.s[], Rune(0), false, k)) != n))
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      var t1, t2: Value
      let x = oa.lire(c, t1)
      let y = ob.lire(c, t2)
      if x[].isNull or y[].isNull: return Null
      var es = Rune(0)
      if h != nil: es = h(c).s[].runeAt(0)
      bv(va(x.s[], y.s[], es, h != nil, collChoix(x.aux, y.aux)) != n))
  of ekInList:
    let x = s.compile(e.a[0], sc)
    var t = x.t
    var items: seq[CE]
    for i in 1 ..< e.a.len: items.add s.compile(e.a[i], sc)
    let n = e.neg
    var allK = items.len > 3
    for i in items: (if not i.konst or cls(i.t.id) != cls(x.t.id) or i.t.coll != items[0].t.coll: allK = false)
    if allK:
      var hs: HashSet[Key]
      var hn = false
      let k = collChoix(x.t.coll, items[0].t.coll)
      for i in items:
        var v = i.f(nil)
        if v.kind == vStr: v.aux = k
        if v.isNull: hn = true else: hs.incl key(@[v])
      let f = x.f
      return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
        let v = f(c)
        if v.isNull: return Null
        if key(@[v]) in hs: bv(not n) elif hn: Null else: bv(n))
    var fs: seq[Fn]
    for k, i in items: fs.add s.cmpCE("=", x, i, e.a[0], e.a[k+1]).f
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      var hn = false
      for f in fs:
        let v = f(c)
        if v.isTrue: return bv(not n)
        if v.isNull: hn = true
      if hn: Null else: bv(n))
  of ekInSub:
    let x = s.compile(e.a[0], sc)
    let p = s.subPlan(e.sel, sc, true, x.t.coll)
    let n = e.neg
    let f = x.f
    let xt = x.t
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      let r = p(c)
      if r.rel.rows.len == 0: return bv(n)
      var v = f(c)
      if v.isNull: return Null
      let st = r.rel.cols[0].typ
      if cls(st.id) != cls(xt.id) and cls(st.id) != 0: v = convertTo(v, xt, st)
      if key(@[v]) in r.set: bv(not n) elif r.hasNull: Null else: bv(n))
  of ekExists:
    if not e.sel.existe:
      e.sel.existe = true
      let q = e.sel
      # exists(select * …) : aucune colonne n'est rendue, inutile de les lire
      if q.setop == "" and q.frm.len > 0 and q.items.len == 1 and q.items[0].e.k == ekStar and q.items[0].e.parts.len == 0 and q.group.len == 0 and q.groupSets.len == 0 and q.having == nil and not q.isDist:
        q.items[0] = SelItem(e: Expr(k: ekLit, val: iv(1), typ: ty(tInt)), alias: "")
    let p = s.subPlan(e.sel, sc, false)
    return CE(t: ty(tBit), f: proc(c: Ctx): Value = bv(p(c).rel.rows.len > 0))
  of ekSub:
    for z in s.precalc:
      if z.sel != e.sel: continue
      let y = z
      var fs: seq[Fn]
      for x in y.dehors: fs.add s.compile(x, sc).f
      return CE(t: y.t, nullable: true, f: proc(c: Ctx): Value =
        var k = newSeqOfCap[Value](fs.len)
        for f in fs: (k.add f(c); (if k[^1].isNull: return y.defaut))
        let i = y.ix.find(hashRow(k), q, eqRow(y.cles[q], k))
        if i < 0: y.defaut else: y.vals[i])
    let p = s.subPlan(e.sel, sc, false)
    # le type vient d'une exécution à vide si possible
    var t = ty(tVariant)
    let desc = s.describe(e.sel, sc)
    if desc.len > 0: t = desc[0].typ
    if desc.len > 1: raise err(116, "Only one expression can be specified in the select list when the subquery is not introduced with EXISTS.")
    if desc.len > 0 and desc[0].mq != "" and not s.clair(desc[0].mq):       # à la sortie d'une sous-requête scalaire, la valeur est déjà masquée
      let (mq, tt) = (desc[0].mq, t)
      return CE(t: t, nullable: true, f: proc(c: Ctx): Value =
        let r = p(c).rel
        if r.rows.len > 1: raise err(512, "Subquery returned more than 1 value. This is not permitted when the subquery follows =, !=, <, <= , >, >= or when the subquery is used as an expression.")
        if r.rows.len == 0: Null else: masqueVal(r.rows[0][0], tt, mq))
    return CE(t: t, nullable: true, f: proc(c: Ctx): Value =
      let r = p(c).rel
      if r.rows.len > 1: raise err(512, "Subquery returned more than 1 value. This is not permitted when the subquery follows =, !=, <, <= , >, >= or when the subquery is used as an expression.")
      if r.rows.len == 0: Null else: r.rows[0][0])
  of ekQuant:
    let x = s.compile(e.a[0], sc)
    let p = s.subPlan(e.sel, sc, false)
    let (f, op, all) = (x.f, e.op, e.neg)
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      let v = f(c)
      var hn = v.isNull
      for r in p(c).rel.rows:
        if v.isNull or r[0].isNull:
          hn = true
          continue
        let k = compare(v, r[0])
        let b = case op
          of "=": k == 0
          of "<>": k != 0
          of "<": k < 0
          of ">": k > 0
          of "<=": k <= 0
          else: k >= 0
        if b != all: return bv(b)
      if hn and p(c).rel.rows.len > 0: Null else: bv(all))
  of ekCase:
    var cs, vs: seq[CE]
    var t = ty(tNull)
    var i = 0
    while i + 1 < e.a.len:
      cs.add s.compile(e.a[i], sc)
      vs.add s.compile(e.a[i+1], sc); i += 2
    var el = konstCE(Null, ty(tNull))
    if i < e.a.len: el = s.compile(e.a[i], sc)
    t = communs(vs & el)
    var fc, fv0: seq[Fn]
    var nul = el.nullable
    for k in 0 ..< cs.len: fc.add cs[k].f; fv0.add s.toT(vs[k], t).f; nul = nul or vs[k].nullable
    let fe = s.toT(el, t).f
    return CE(t: t, nullable: nul, f: proc(c: Ctx): Value =
      for k in 0 ..< fc.len: (if fc[k](c).isTrue: return fv0[k](c))
      fe(c))
  of ekCast:
    var t = e.typ
    if e.parts.len > 0 and (t.id == tNull or e.parts[0] == "\1xml"): t = s.userType(e.parts)
    let a = s.compile(e.a[0], sc)
    var st = 0
    if e.a.len > 1: st = s.compile(e.a[1], sc).f(newCtx(s)).i.int
    return s.castCE(a, t, st, e.op.startsWith("TRY"))
  of ekMethod:
    let ses = s
    let a = s.compile(e.a[0], sc)
    if a.t.id in Geos or e.op == "\1g": return s.geoMethode(e, sc, a)
    if a.t.id == tJson and e.s == "modify": return s.compile(Expr(k: ekCast, typ: ty(tJson), a: @[Expr(k: ekFunc, s: "JSON_MODIFY", parts: @["JSON_MODIFY"], a: e.a, pos: e.pos, src: e.src)], pos: e.pos, src: e.src), sc)
    if a.t.id notin {tXml, tNull}: raise err(258, "Cannot call methods on " & a.t.baseName & ".", 15)
    let f = a.f
    let q = s.requeteXml(e)
    let ext = s.externes(q, sc)
    let coll = (if a.t.id == tXml: a.t.scale else: 0)
    case e.s
    of "value":
      if e.op != "3": raise err(174, "The value function requires 2 argument(s).", 15)
      let t = parseType(s.compile(e.a[2], sc).f(newCtx(s)).s[])
      return CE(t: t, nullable: true, f: proc(c: Ctx): Value =
        let x = f(c)
        if x.isNull: return Null
        var garde: seq[XN]
        let r = evaluer(q, x.s[], ext(c), garde, coll)
        if r.len == 0: Null else: convertTo(sv(enTexte(r[0])), ty(tNVarchar, -1), t))
    of "exist":
      return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
        let x = f(c)
        if x.isNull: return Null
        var garde: seq[XN]
        bv(evaluer(q, x.s[], ext(c), garde, coll).len > 0))
    of "query":
      return CE(t: ty(tXml), nullable: true, f: proc(c: Ctx): Value =
        let x = f(c)
        if x.isNull: return Null
        var garde: seq[XN]
        sv(ecrireSuite(evaluer(q, x.s[], ext(c), garde, coll))))
    of "modify":
      let nom = (if e.a[0].k == ekVar: e.a[0].s else: e.a[0].parts[^1])
      return CE(t: ty(tXml), nullable: true, f: proc(c: Ctx): Value =
        let x = f(c)
        if x.isNull: raise err(5302, "Mutator 'modify()' on '" & nom & "' cannot be called on a null value.")
        if ses.dry > 0: x else: sv(modifier(q, x.s[], ext(c), coll)))
    else: raise err(50000, "Méthode XML ." & e.s & "() : seulement dans FROM.")
  of ekFunc:
    if e.over != nil: raise err(4108, "Windowed functions can only appear in the SELECT or ORDER BY clauses.")
    if e.isAgg: raise err(147, "An aggregate may not appear in the WHERE clause unless it is in a subquery contained in a HAVING clause or a select list, and the column being aggregated is an outer reference.")
    return s.compFunc(e, sc)

proc evalK*(s: Sess, e: Expr): Value = s.compile(e, nil).f(newCtx(s))

# ---- dates ----
proc partOf(p: string): string =
  case p
  of "year", "yy", "yyyy": "year"
  of "quarter", "qq", "q": "quarter"
  of "month", "mm", "m": "month"
  of "dayofyear", "dy", "y": "dayofyear"
  of "day", "dd", "d": "day"
  of "week", "wk", "ww": "week"
  of "weekday", "dw", "w": "weekday"
  of "hour", "hh": "hour"
  of "minute", "mi", "n": "minute"
  of "second", "ss", "s": "second"
  of "millisecond", "ms": "millisecond"
  of "microsecond", "mcs": "microsecond"
  of "nanosecond", "ns": "nanosecond"
  of "iso_week", "isowk", "isoww": "iso_week"
  of "tzoffset", "tz": "tzoffset"
  else: raise err(155, "'" & p & "' is not a recognized datepart option.", 15)
proc dateAdd(t: int64, p: string, n: int64): int64 =
  proc months(t: int64, k: int64): int64 =
    let (y, m, d) = civil(t div TicksDay)
    let z = int64(y) * 12 + int64(m) - 1 + k
    let (ny, nm) = (int(z div 12), int(z mod 12) + 1)
    if ny < 1 or ny > 9999: raise err(517, "Adding a value to a 'datetime' column caused an overflow.")
    daysFromCivil(ny, nm, min(d, daysInMonth(ny, nm))) * TicksDay + t mod TicksDay
  result = case p
    of "year": months(t, n * 12)
    of "quarter": months(t, n * 3)
    of "month": months(t, n)
    of "day", "dayofyear", "weekday": t + n * TicksDay
    of "week": t + n * 7 * TicksDay
    of "hour": t + n * 3600 * TicksSec
    of "minute": t + n * 60 * TicksSec
    of "second": t + n * TicksSec
    of "millisecond": t + n * 10000
    of "microsecond": t + n * 10
    of "nanosecond": t + n div 100
    else: raise err(9810, "The datepart " & p & " is not supported by date function dateadd.")
  if result < 0 or result >= 3652059 * TicksDay: raise err(517, "Adding a value to a 'datetime' column caused an overflow.")
proc dateDiff(p: string, a, b: int64): int64 =
  let (x, y) = (civil(a div TicksDay), civil(b div TicksDay))
  case p
  of "year": y.y - x.y
  of "quarter": (y.y * 4 + (y.m - 1) div 3) - (x.y * 4 + (x.m - 1) div 3)
  of "month": (y.y * 12 + y.m) - (x.y * 12 + x.m)
  of "day", "dayofyear", "weekday": b div TicksDay - a div TicksDay
  of "week": (b div TicksDay + 1) div 7 - (a div TicksDay + 1) div 7
  of "hour": b div (3600 * TicksSec) - a div (3600 * TicksSec)
  of "minute": b div (60 * TicksSec) - a div (60 * TicksSec)
  of "second": b div TicksSec - a div TicksSec
  of "millisecond": b div 10000 - a div 10000
  of "microsecond": b div 10 - a div 10
  of "nanosecond": (b - a) * 100
  else: raise err(9810, "The datepart " & p & " is not supported by date function datediff.")
proc isoWeek(days: int64): int =
  let wd = days mod 7        # 0 = lundi (0001-01-01 est un lundi)
  let th = days - wd + 3
  let y = civil(th).y
  int((th - daysFromCivil(y, 1, 1)) div 7) + 1
proc datePart(s: Sess, p: string, t: int64, off = 0): int64 =
  let d = t div TicksDay
  let tod = t mod TicksDay
  let (y, m, dd) = civil(d)
  case p
  of "year": y
  of "quarter": (m - 1) div 3 + 1
  of "month": m
  of "day": dd
  of "dayofyear": d - daysFromCivil(y, 1, 1) + 1
  of "weekday": (d - (s.datefirst - 1) + 7) mod 7 + 1
  of "week":
    let j = daysFromCivil(y, 1, 1)
    (d - j + (j - (s.datefirst - 1) + 7) mod 7) div 7 + 1
  of "iso_week": isoWeek(d)
  of "hour": tod div (3600 * TicksSec)
  of "minute": tod div (60 * TicksSec) mod 60
  of "second": tod div TicksSec mod 60
  of "millisecond": tod mod TicksSec div 10000
  of "microsecond": tod mod TicksSec div 10
  of "nanosecond": tod mod TicksSec * 100
  else: off
const Jours = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
const JoursFr = ["lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche"]
const MoisFr = ["janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août", "septembre", "octobre", "novembre", "décembre"]
proc fr(s: Sess): bool = s.lang.toLowerAscii.startsWith("fr")
proc grp(x: string, sep: string): string =
  let neg = x.startsWith("-")
  let y = if neg: x[1..^1] else: x
  let k = y.find('.')
  let a = if k >= 0: y[0 ..< k] else: y
  for i, c in a: (if i > 0 and (a.len - i) mod 3 == 0: result.add sep); result.add c
  if k >= 0: result.add y[k .. ^1]
  if neg: result = "-" & result
proc formatV(s: Sess, v: Value, t: SqlType, f: string, cult: string): string =
  let frc = cult.toLowerAscii.startsWith("fr") or (cult == "" and s.fr)
  if v.kind in {vDT, vDto}:
    let (y, m, d) = civil(v.i div TicksDay)
    let tod = v.i mod TicksDay
    let h = int(tod div (3600 * TicksSec))
    var fm = f
    if f == "d": fm = (if frc: "dd/MM/yyyy" else: "M/d/yyyy")
    elif f == "D": fm = (if frc: "dddd d MMMM yyyy" else: "dddd, MMMM d, yyyy")
    var i = 0
    while i < fm.len:
      let c = fm[i]
      var n = 1
      while i + n < fm.len and fm[i+n] == c: inc n
      case c
      of 'y': result.add (if n <= 2: align($(y mod 100), 2, '0') else: align($y, 4, '0'))
      of 'M': result.add (case n
        of 1: $m
        of 2: align($m, 2, '0')
        of 3: (if frc: MoisFr[m-1][0..2] else: Mois[m-1])
        else: (if frc: MoisFr[m-1] else: MoisL[m-1]))
      of 'd': result.add (case n
        of 1: $d
        of 2: align($d, 2, '0')
        else: (let j = (if frc: JoursFr else: Jours)[int(v.i div TicksDay mod 7)]; if n == 3: j[0..2] else: j))
      of 'H': result.add align($h, n, '0')
      of 'h': result.add align($(if h mod 12 == 0: 12 else: h mod 12), n, '0')
      of 'm': result.add align($(tod div (60 * TicksSec) mod 60), n, '0')
      of 's': result.add align($(tod div TicksSec mod 60), n, '0')
      of 'f', 'F': result.add align($(tod mod TicksSec), 7, '0')[0 ..< min(n, 7)]
      of 't': result.add (if h < 12: "AM" else: "PM")
      of '\'', '"':
        let k = fm.find(c, i + 1)
        if k > 0: result.add fm[i+1 ..< k]; i = k + 1; continue
      of '\\': (if i + 1 < fm.len: result.add fm[i+1]); i += 2; continue
      else: result.add repeat(c, n)
      i += n
    return
  let d = convertTo(v, t, ty(tDec, 0, 38, (if v.kind == vFloat: 10 else: max(t.scale, 0)))).d
  let sep = if frc: "\u202F" else: ","
  let pt = if frc: "," else: "."
  proc fx(x: Dec, n: int, g: bool): string =
    let r = $x.rescale(n)
    let q = if g: grp(r, "\1") else: r
    q.replace(".", pt).replace("\1", sep)
  let n = (if f.len > 1 and f[1..^1].allCharsInSet(Digits): parseInt(f[1..^1]) else: -1)
  if f.len >= 1 and (f.len == 1 or n >= 0):
    case f[0]
    of 'N', 'n': return fx(d, (if n < 0: 2 else: n), true)
    of 'F', 'f': return fx(d, (if n < 0: 2 else: n), false)
    of 'P', 'p': return fx(mulDec(d, decOf(100), d.scale), (if n < 0: 2 else: n), true) & (if frc: " %" else: "%")
    of 'C', 'c': return (if frc: fx(d, (if n < 0: 2 else: n), true) & " €" else: "$" & fx(d, (if n < 0: 2 else: n), true))
    of 'D', 'd': return align($d.rescale(0), max(n, 1), '0')
    of 'X': return toHex(v.i).strip(trailing = false, chars = {'0'})
    else: discard
  # modèle personnalisé : # 0 . , %
  let k = f.find('.')
  let ip = if k >= 0: f[0 ..< k] else: f
  let dp = if k >= 0: f[k+1 .. ^1] else: ""
  let nd = dp.count('0') + dp.count('#')
  let mz = ip.count('0')
  var x = d
  if '%' in f: x = mulDec(d, decOf(100), d.scale)
  var r = ($x.rescale(nd)).split('.')
  let neg = r[0].startsWith("-")
  if neg: r[0] = r[0][1..^1]
  if r[0] == "0" and mz == 0: r[0] = ""
  r[0] = align(r[0], mz, '0')
  if ',' in ip: r[0] = grp(r[0], sep)
  var fr0 = if r.len > 1: r[1] else: ""
  while fr0.len > dp.count('0') and fr0.endsWith("0"): fr0.setLen fr0.len - 1
  let pre = ip[0 ..< max(0, ip.find({'#', '0', ','}))]
  result = (if neg: "-" else: "") & pre & r[0] & (if fr0 != "": pt & fr0 else: "")
  let q = (if k >= 0: dp else: ip)
  let e = q.rfind({'#', '0'})
  if e >= 0 and e < q.high: result.add q[e+1 .. ^1]

proc sub(x: string, st, n: int): string =
  ## sous-chaîne en caractères, position 1
  var a = st
  var l = n
  if a < 1: l += a - 1; a = 1
  if l <= 0: return ""
  var ascii = true
  for c in x: (if c.ord >= 128: (ascii = false; break))
  if ascii: return (if a > x.len: "" else: x[a-1 ..< min(x.len, a - 1 + l)])
  unicode.runeSubStr(x, min(a - 1, x.runeLen), l)
proc trimEnd(x: string): string = x.strip(leading = false, chars = {' '})
proc errOr(s: Sess, f: proc(e: SqlErr): Value): Value = (if s.errs.len == 0: Null else: f(s.errs[^1]))
proc precSys(t: SqlType): int =
  case t.id
  of tInt: 10
  of tBig: 19
  of tSmall: 5
  of tTiny: 3
  of tBit: 1
  of tFloat: 53
  of tReal: 24
  of tDateTime: 23
  of tSmallDT: 16
  of tDate: 10
  of tDateTime2: 19 + (if t.scale > 0: t.scale + 1 else: 0)
  of tTime: 8 + (if t.scale > 0: t.scale + 1 else: 0)
  of tDTO: 26 + (if t.scale > 0: t.scale + 1 else: 0)
  of tDec, tMoney, tSmallMoney: t.prec
  else: 0
proc echSys(t: SqlType): int = (if t.id == tDateTime: 3 elif t.id in {tDec, tMoney, tSmallMoney, tTime, tDateTime2, tDTO}: t.scale else: 0)
proc serverProp(s: Sess, p: string): Value =
  case p.toLowerAscii
  of "productversion": sv(srv.cfg.version)
  of "productlevel": sv("RTM")
  of "edition": sv("AGPL-3.0-only (64-bit)")
  of "engineedition": iv(3)
  of "editionid": iv(1804890536)                       # Enterprise, comme engineedition = 3 ; SSMS refuse NULL
  of "servername", "machinename", "computernamephysicalnetbios": sv(srv.cfg.serverName)
  of "instancename": Null
  of "collation": sv(srv.cfg.collation)
  of "productmajorversion": sv("15")
  of "productminorversion": sv("0")
  of "productbuild": sv(srv.cfg.version.split('.')[2])
  of "isintegratedsecurityonly", "isclustered", "issingleuser", "ishadrenabled", "filestreamconfiguredlevel", "ispolybaseinstalled", "islocaldb": iv(0)
  of "isfulltextinstalled", "isxtpsupported": iv(1)
  of "resourceversion": sv(srv.cfg.version)
  of "lcid": iv(1036)
  of "processid": iv(getCurrentProcessId())
  of "instance": sv(InstanceId)
  of "deuxtemps": iv(1)
  of "buildclrversion": sv("v4.0.30319")
  of "pathseparator": sv($DirSep)
  of "productupdatelevel": Null                         # aucune mise à jour cumulative, comme une version RTM
  of "resourcelastupdatedatetime": dtv(roundDatetime(srv.started))
  of "sqlcharset": iv(1)
  of "sqlcharsetname": sv("iso_1")
  of "collationid": (let t = decrireColl(srv.cfg.collation).tds; iv(t[0].ord or (t[1].ord shl 8) or (t[2].ord shl 16) or (t[3].ord shl 24)))
  of "comparisonstyle": iv((decrireColl(srv.cfg.collation).tds[2].ord shr 4) or (decrireColl(srv.cfg.collation).tds[3].ord shl 4))
  of "sqlsortorder": iv(decrireColl(srv.cfg.collation).tds[4].ord)
  of "sqlsortordername":
    let o = decrireColl(srv.cfg.collation).tds[4].ord
    sv(case o
       of 0: "bin_ascii_8"
       of 51: "dictionary_iso"
       of 52: "nocase_iso"
       of 54: "noaccents_iso"
       else: "sort_" & $o)
  of "hadrmanagerstatus": iv(2)                         # groupes de disponibilité : non démarré
  of "errorlogfilename": sv(srv.cfg.dir / "ERRORLOG")
  of "instancedefaultdatapath", "instancedefaultlogpath": sv(srv.cfg.dir & $DirSep)
  of "instancedefaultbackuppath": sv(if srv.cfg.sauveDir != "": srv.cfg.sauveDir else: srv.cfg.dir)
  of "istempdbmetadatamemoryoptimized", "isadvancedanalyticsinstalled", "isbigdatacluster", "isexternalauthenticationonly", "isexternalgovernanceenabled", "isserversuspendedforsnapshotbackup", "suspendeddatabasecount": iv(0)
  of "filestreamsharename", "filestreameffectivelevel": (if p.toLowerAscii.endsWith("level"): iv(0) else: Null)
  of "moteur": sv("AtlasSQL compatible (Nim)")       ## identification honnête du produit
  else: Null
proc versionText*(): string =
  ## @@version : le texte choisi dans serveur.ini, sinon celui du produit
  if srv.cfg.texteVersion != "": srv.cfg.texteVersion else: produit("Server", srv.cfg.version)

var aleaRng {.threadvar.}: Rand
var aleaPret {.threadvar.}: bool
proc alea(): var Rand =
  ## générateur propre à chaque fil, amorcé par le système
  if not aleaPret:
    var g: array[8, byte]
    aleaRng = (if urandom(g): initRand(cast[int64](g)) else: initRand())
    aleaPret = true
  aleaRng
proc morceauxNom(s: string): seq[string] =
  ## les parties d'un nom à points ; entre crochets ou guillemets, un point fait partie du nom
  var (o, i) = ("", 0)
  while i < s.len:
    if s[i] in {'[', '"'} and o == "":
      let f = (if s[i] == '[': ']' else: '"')
      inc i
      while i < s.len:
        if s[i] == f: (if i + 1 < s.len and s[i + 1] == f: inc i else: break)
        o.add s[i]; inc i
    elif s[i] == '.': (result.add o; o = "")
    else: o.add s[i]
    inc i
  result.add o
proc compFunc(s: Sess, e: Expr, sc: Scope): CE =
  let ses = s
  let n = e.s.toUpperAscii
  let nv = ty(tNVarchar, 4000)
  let vm = ty(tNVarchar, -1)
  proc k0(t: SqlType, f: proc(): Value): CE = CE(t: t, nullable: true, f: proc(c: Ctx): Value = f())
  proc sur(k: CE): CE = (result = k; result.nullable = false)            # jamais nul
  if e.s == "\1dans":
    let k = s.filtres[e.slot]
    let f = s.compile(e.a[0], sc).f
    return CE(t: ty(tBit), nullable: false, f: proc(c: Ctx): Value =
      let v = f(c)
      if v.kind != vInt or v.i < k.mn or v.i > k.mx: return bv(false)
      if k.bits.len > 0: (let d = v.i - k.mn; bv((k.bits[d shr 6] shr (d and 63) and 1) != 0)) else: bv(v.i in k.h))
  if e.s.startsWith("GEO::"): return s.geoStatique(e, sc)
  if e.s == "\1parmi":
    # x IN (sous-requête déjà exécutée)
    let k = s.ensembles[e.slot]
    let x = s.compile(e.a[0], sc)
    let (f, xt, n) = (x.f, x.t, e.neg)
    if k.rel != nil:
      let coll = collChoix(xt.coll, k.t.coll)
      for r in k.rel.rows:
        if r[0].isNull: k.nul = true
        else:
          var v = r[0]
          if v.kind == vStr: v.aux = coll
          k.h.incl key(@[v])
      k.rel = nil
    let conv = cls(k.t.id) != cls(xt.id) and cls(k.t.id) != 0
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      if k.vide: return bv(n)
      var v = f(c)
      if v.isNull: return Null
      if conv: v = convertTo(v, xt, k.t)
      if key(@[v]) in k.h: bv(not n) elif k.nul: Null else: bv(n))
  if e.k == ekVar:
    case n
    of "@@ROWCOUNT": return sur(k0(ty(tInt), proc(): Value = iv(ses.rowcount)))
    of "@@ERROR": return sur(k0(ty(tInt), proc(): Value = iv(ses.lastErr)))
    of "@@TRANCOUNT": return sur(k0(ty(tInt), proc(): Value = iv(ses.tran)))
    of "@@IDENTITY": return k0(ty(tDec, 1, 38, 0), proc(): Value = (if ses.derniereId.isNull: Null else: dv(decOf(ses.derniereId.i))))
    of "@@VERSION": return k0(nv, proc(): Value = sv(versionText()))
    of "@@SERVERNAME", "@@SERVICENAME": return k0(ty(tNVarchar, 128), proc(): Value = sv(if n == "@@SERVERNAME": srv.cfg.serverName else: "MSSQLSERVER"))
    of "@@SPID": return k0(ty(tSmall), proc(): Value = iv(ses.id))
    of "@@CURSOR_ROWS": return k0(ty(tInt), proc(): Value = iv(ses.cursorRows))
    of "@@FETCH_STATUS": return k0(ty(tInt), proc(): Value = iv(ses.fetchStatus))
    of "@@NESTLEVEL": return k0(ty(tInt), proc(): Value = iv(ses.nest))
    of "@@LANGUAGE": return k0(ty(tNVarchar, 128), proc(): Value = sv(ses.lang))
    of "@@LANGID": return k0(ty(tSmall), proc(): Value = iv(if ses.fr: 2 else: 0))
    of "@@DATEFIRST": return k0(ty(tTiny), proc(): Value = iv(ses.datefirst))
    of "@@LOCK_TIMEOUT": return k0(ty(tInt), proc(): Value = iv(ses.lockTimeout))
    of "@@MAX_PRECISION": return k0(ty(tTiny), proc(): Value = iv(38))
    of "@@TEXTSIZE": return k0(ty(tInt), proc(): Value = iv(ses.textsize))
    of "@@OPTIONS": return k0(ty(tInt), proc(): Value = iv(5496 + (if ses.nocount: 512 else: 0)))
    of "@@PROCID": return k0(ty(tInt), proc(): Value = iv(if ses.frame.obj != nil: ses.frame.obj.id else: 0))
    of "@@CONNECTIONS", "@@CPU_BUSY", "@@IO_BUSY", "@@IDLE", "@@PACK_SENT", "@@PACK_RECEIVED", "@@TOTAL_READ", "@@TOTAL_WRITE", "@@REMSERVER", "@@MAX_CONNECTIONS", "@@MICROSOFTVERSION", "@@DBTS":
      return k0(ty(tInt), proc(): Value = iv(if n == "@@MICROSOFTVERSION": 0x0F0007D0 else: 0))
    else: raise err(137, "Must declare the scalar variable \"" & e.s & "\".", 15, 2)
  if n == "NEXT_VALUE":
    let o = s.findObj(e.parts)
    if o == nil or o.k != oSeq: raise err(208, "Invalid object name '" & e.parts.join(".") & "'.")
    s.exige("UPDATE", s.resolve(e.parts).db, o)
    return sur(k0(o.typ, proc(): Value =
      if o.used: o.cur += o.inc
      else:
        o.cur = o.start
        o.used = true
      if o.cur > o.mx or o.cur < o.mn:
        if not o.cycle: raise err(11728, "The sequence object '" & o.name & "' has reached its minimum or maximum value. Restart the sequence object to allow new values to be generated.")
        o.cur = (if o.inc > 0: o.mn else: o.mx)
      if ses.tran > 0 and ses.ddl: ses.wal.wObj(ses.resolve(e.parts).db, o)        # elle vient peut-être d'être créée par cette transaction
      elif not ses.seqs.anyIt(it.o == o): ses.seqs.add (ses.resolve(e.parts).db, o)
      iv(o.cur)))
  if e.parts.len == 2 and e.parts[0].toUpperAscii == "$PARTITION":
    let o = s.findObj(@[e.parts[1]])
    let ko = if o == nil: s.db.objs.getOrDefault("$pf." & lc(e.parts[1])) else: o
    if ko == nil or ko.k != oPF: raise err(208, "Invalid object name '" & e.parts[1] & "'.")
    let f = s.toT(s.compile(e.a[0], sc), ko.typ).f
    return CE(t: ty(tInt), f: proc(c: Ctx): Value = iv(partNo(ko, f(c))))
  let sysFn = e.parts.len > 1 and ciEq(e.parts[^2], "sys") and n.startsWith("FN_")
  if n == "FN_SYSPOLICY_IS_AUTOMATION_ENABLED": return konstCE(bv(false), ty(tBit))
  if e.parts.len > 1 and not sysFn:
    let o = s.findObj(e.parts)
    if o != nil and o.k == oFunc: s.exige("EXECUTE", s.resolve(e.parts).db, o)
    if o == nil or o.k != oFunc or o.st.s != "FN": raise err(4121, "Cannot find either column \"" & e.parts[0] & "\" or the user-defined function or aggregate \"" & e.parts.join(".") & "\", or the name is ambiguous.")
    var fs: seq[Fn]
    let ps = o.st.params
    for i, a in e.a:
      if i >= ps.len: raise err(8144, "Procedure or function " & e.parts.join(".") & " has too many arguments specified.")
      if a.k == ekLit and false or a.k == ekSlot or (a.k == ekCol and a.parts[^1].ciEq("default")): (let v = (if ps[i].def == nil: Null else: s.evalK(ps[i].def)); fs.add konstCE(v, ps[i].typ).f)
      else: fs.add s.toT(s.compile(a, sc), ps[i].typ).f
    if fs.len < ps.len: raise err(313, "An insufficient number of arguments were supplied for the procedure or function " & e.parts.join(".") & ".")
    let nd = s.node
    if nd != nil:
      let tip = "UDF|" & o.schema & "." & o.name
      if tip notin nd.tips: nd.tips.add tip
    return CE(t: (if o.st.retNom.len > 0: s.userType(o.st.retNom) else: o.st.ret), nullable: true, f: proc(c: Ctx): Value =
      var a: seq[Value]
      for f in fs: a.add f(c)
      if nd != nil: nd.calls.inc o.schema & "." & o.name
      ses.callScalar(o, a))
  # arguments
  var a: seq[CE]
  if n notin ["UPDATE", "CONTAINS", "FREETEXT"]: (for x in e.a: a.add s.compile(x, sc))
  proc need(k: int, m = -1) =
    let mx = if m < 0: k else: m
    if a.len < k or a.len > mx: raise err(174, "The " & n.toLowerAscii & " function requires " & $k & " argument(s).", 15)
  if s.statsOn and s.node != nil and n notin ["ISNULL", "COALESCE"]:
    let nd = s.node
    discard nd   # le décompte des fonctions natives est fait par nœud, à la compilation
    nd.calls.inc n.toLowerAscii, 0
  proc str(i: int): Fn = s.toT(a[i], (if a[i].t.id in Strs: a[i].t else: vm)).f
  proc num(i: int): Fn = s.toT(a[i], ty(tFloat)).f
  proc int1(i: int): Fn = s.toT(a[i], ty(tBig)).f
  proc st(i: int): SqlType = (if a[i].t.id in NStrs: ty(tNVarchar, a[i].t.len) elif a[i].t.id in Strs: ty(tVarchar, a[i].t.len) else: ty(tVarchar, 8000))
  proc court(i, k: int): SqlType =
    ## type d'un morceau de l'argument i : si l'argument k est une longueur constante, elle borne le résultat
    result = (if a[i].t.id in Bins: ty(tVarchar, a[i].t.len) else: st(i))
    if a[k].konst and a[k].t.id in Ints:
      let v = (try: a[k].f(nil) except SqlErr, NilAccessDefect: Null)
      if v.kind == vInt and v.i > 0 and result.len > 0 and v.i < result.len: result.len = v.i.int
  const Inconnu = low(int)
  proc fixe(i: int): int =
    ## valeur d'un argument entier constant
    if not a[i].konst: return Inconnu
    let v = (try: a[i].f(nil) except SqlErr, NilAccessDefect: Null)
    if v.kind == vInt and abs(v.i) < 1 shl 40: v.i.int else: Inconnu
  proc prec7(i: int): int = (let k = (if i < a.len: fixe(i) else: Inconnu); if k in 0 .. 7: k else: 7)
  template f1(tt: SqlType, ff: Fn, body: untyped): CE =
    (block:
      let g = ff
      CE(t: tt, nullable: true, konst: false, f: (proc(cc: Ctx): Value =
        let c {.inject.} = cc
        let x {.inject.} = g(c)
        if x.kind == vNull: return Null
        body)))
  template f2(tt: SqlType, ff, gg: Fn, body: untyped): CE =
    (block:
      let g = ff
      let h = gg
      CE(t: tt, nullable: true, f: (proc(cc: Ctx): Value =
        let c {.inject.} = cc
        let x {.inject.} = g(c)
        let y {.inject.} = h(c)
        if x.kind == vNull or y.kind == vNull: return Null
        body)))
  template f3(tt: SqlType, ff, gg, hh: Fn, body: untyped): CE =
    (block:
      let g = ff
      let h = gg
      let k = hh
      CE(t: tt, nullable: true, f: (proc(cc: Ctx): Value =
        let c {.inject.} = cc
        let x {.inject.} = g(c)
        let y {.inject.} = h(c)
        let z {.inject.} = k(c)
        if x.kind == vNull or y.kind == vNull or z.kind == vNull: return Null
        body)))
  case n
  of "ISNULL":
    need 2
    let t = if a[0].t.id == tNull: a[1].t else: a[0].t
    let (f, g) = (a[0].f, s.toT(a[1], t).f)
    return CE(t: t, nullable: a[1].nullable, f: proc(c: Ctx): Value = (let x = f(c); if x.kind == vNull: g(c) else: x))
  of "COALESCE":
    let t = communs(a)
    var fs: seq[Fn]
    for x in a: fs.add s.toT(x, t).f
    # la première valeur sûre décide ; s'il faut la convertir, SQL Server ne garantit plus rien
    var nul = true
    for x in a: (if not x.nullable: (nul = x.t.id != t.id or t.id == tDec and not same(x.t, t); break))
    return CE(t: t, nullable: nul, f: proc(c: Ctx): Value =
      for f in fs:
        result = f(c)
        if result.kind != vNull: return)
  of "NULLIF":
    need 2
    let g = s.cmpCE("=", a[0], a[1]).f
    let f = a[0].f
    return CE(t: a[0].t, nullable: true, f: proc(c: Ctx): Value = (if g(c).isTrue: Null else: f(c)))
  of "IIF":
    need 3
    let t = communs(a[1 .. 2])
    let (f, g, h) = (a[0].f, s.toT(a[1], t).f, s.toT(a[2], t).f)
    return CE(t: t, nullable: a[1].nullable or a[2].nullable, f: proc(c: Ctx): Value = (if f(c).isTrue: g(c) else: h(c)))
  of "CHOOSE":
    let t = communs(a[1 .. ^1])
    var fs: seq[Fn]
    for i in 1 ..< a.len: fs.add s.toT(a[i], t).f
    let f = int1(0)
    return CE(t: t, nullable: true, f: proc(c: Ctx): Value = (let x = f(c); if x.isNull or x.i < 1 or x.i > fs.len: Null else: fs[x.i-1](c)))
  of "LEN":
    need 1
    if a[0].t.id in Bins - {tVector}: return f1(ty(if a[0].t.len < 0: tBig else: tInt), a[0].f, (let b = x.s[]; var n = b.len; (while n > 0 and b[n - 1] == ' ': dec n); iv(n)))
    return f1(ty(if a[0].t.len < 0: tBig else: tInt), str(0), iv(charLen(trimEnd(x.s[]))))
  of "DATALENGTH":
    need 1
    let t0 = a[0].t
    return f1(ty(if t0.len < 0: tBig else: tInt), a[0].f, (let t = (if t0.id == tVariant: x.typeVariant else: t0); if x.kind == vStr: iv(if t.id in NStrs: octetsN(x.s[]).len elif t.enUtf8: x.s[].len elif t.pageDe.double: toCp(x.s[], t.pageDe).len else: charLen(x.s[])) elif x.kind == vBin: iv(x.s[].len) else: iv(t.maxLen)))
  of "LEFT": need 2; return f2(court(0, 1), str(0), int1(1), (if y.i < 0: raise err(536, "Invalid length parameter passed to the left function."); sv(sub(x.s[], 1, y.i.int))))
  of "RIGHT": need 2; return f2(court(0, 1), str(0), int1(1), (if y.i < 0: raise err(536, "Invalid length parameter passed to the right function."); (let l = charLen(x.s[]); sv(sub(x.s[], max(1, l - y.i.int + 1), y.i.int)))))
  of "SUBSTRING":
    need 3
    if a[0].t.id in Bins: return f3((var tb = a[0].t; (if tb.id != tImage: tb = ty(tVarbinary, court(0, 2).len)); tb), a[0].f, int1(1), int1(2), (let p = max(0, y.i.int - 1); binv(if p >= x.s[].len: "" else: x.s[][p ..< min(x.s[].len, p + z.i.int)])))
    return f3(court(0, 2), str(0), int1(1), int1(2), (if z.i < 0: raise err(536, "Invalid length parameter passed to the substring function."); sv(sub(x.s[], y.i.int, min(z.i, 1 shl 40).int))))
  of "CHARINDEX":
    need 2, 3
    let g = if a.len > 2: int1(2) else: konstCE(iv(1), ty(tInt)).f
    return f3(ty(if a[1].t.len < 0: tBig else: tInt), str(0), str(1), g, (
      let co = collChoix(x.aux, y.aux)
      let hay = plier(y.s[], co)
      let ndl = plier(x.s[], co)
      let p0 = max(1, z.i.int)
      let bst = (if p0 == 1: 0 elif p0 > charLen(hay): hay.len else: runeOffset(hay, p0 - 1))
      let p = (if ndl == "": -1 else: hay.find(ndl, bst))
      iv(if p < 0: 0 else: charLen(hay[0 ..< p]) + 1)))
  of "COLLATE":
    if a[0].t.id notin Strs: raise err(447, "Expression type " & a[0].t.baseName & " is invalid for COLLATE clause.")
    let nom = e.a[1].val.s[]
    let (k, r) = collDe(if nom.toUpperAscii in ["DATABASE_DEFAULT", "CATALOG_DEFAULT"]: s.db.collation else: nom)
    if k < 0: raise err(448, "Invalid collation '" & nom & "'.")
    result = a[0].marquer(k or CollExp)
    result.t.collN = r; result.cn = 2
    return
  of "PATINDEX":
    need 2
    return f2(ty(tInt), str(0), str(1), (
      var pt = x.s[]
      let lead = pt.startsWith("%")
      if lead: pt = pt[1..^1]
      let r = y.s[].toRunes
      var res = 0
      for i in 0 .. (if lead: r.len else: 0):
        if likeMatch($r[i .. ^1], pt, Rune(0), false, collChoix(x.aux, y.aux)): (res = i + 1; break)
      iv(res)))
  of "REPLACE":
    need 3
    return f3(ty((if a[0].t.id in NStrs or a[1].t.id in NStrs or a[2].t.id in NStrs: tNVarchar else: tVarchar), (if a[0].t.len < 0: -1 elif a[0].t.id in NStrs: 4000 else: 8000)), str(0), str(1), str(2), (
      if y.s[] == "": return x
      let co = collChoix(x.aux, y.aux)
      let low = plier(x.s[], co)
      let nd = plier(y.s[], co)
      if low.len != x.s[].len:                   # les repères en octets ne valent plus : caractère par caractère
        let (r, l, q) = (x.s[].toRunes, low.toRunes, nd.toRunes)
        if r.len != l.len: return sv(x.s[].replace(y.s[], z.s[]))
        var o = ""
        var i = 0
        while i < r.len:
          if i + q.len <= l.len and l[i ..< i + q.len] == q: (o.add z.s[]; i += q.len) else: (o.add $r[i]; inc i)
        return sv(o)
      var o = ""
      var i = 0
      while true:
        let p = low.find(nd, i)
        if p < 0: break
        o.add x.s[][i ..< p]; o.add z.s[]; i = p + nd.len
      o.add x.s[][i .. ^1]
      sv(o)))
  of "REPLICATE": need 2; return f2(ty(st(0).id, (if a[0].t.len < 0: -1 else: (let (m, k) = ((if a[0].t.id in NStrs: 4000 else: 8000), fixe(1)); if k == Inconnu: m else: clamp(max(k, 1) * st(0).len, 1, m)))), str(0), int1(1), (if y.i < 0: Null else: sv(if a[0].t.len < 0: x.s[].repeat(y.i.int) else: (let m = (if a[0].t.id in NStrs: 4000 else: 8000); cutU(x.s[].repeat(min(y.i.int, m div max(1, charLen(x.s[])) + 1)), m)))))
  of "REVERSE": need 1; return f1(st(0), str(0), sv(unicode.reversed(x.s[])))
  of "LTRIM", "RTRIM":
    need 1, 2
    let g = n == "LTRIM"
    if a.len == 2: return f2(st(0), str(0), str(1), sv(unicode.strip(x.s[], leading = g, trailing = not g, runes = y.s[].toRunes)))
    if g: return f1(st(0), str(0), sv(x.s[].strip(trailing = false, chars = {' '})))
    return f1(st(0), str(0), sv(trimEnd(x.s[])))
  of "TRIM":
    let (g, d) = (e.op != "TRAILING", e.op != "LEADING")
    if a.len == 2: return f2(st(0), str(0), str(1), sv(unicode.strip(x.s[], leading = g, trailing = d, runes = y.s[].toRunes)))
    return f1(st(0), str(0), sv(x.s[].strip(chars = {' '})))
  of "UPPER": need 1; return f1(st(0), str(0), sv(unicode.toUpper(x.s[])))
  of "LOWER": need 1; return f1(st(0), str(0), sv(unicode.toLower(x.s[])))
  of "STUFF":
    need 4
    let g = str(3)
    let (f, h, k) = (str(0), int1(1), int1(2))
    let lt = (block:
      let (d, r, m) = (fixe(1), fixe(2), (if st(0).id == tNVarchar: 4000 else: 8000))
      let l0 = st(0).len
      if a[0].t.len < 0: -1
      elif d == Inconnu or r == Inconnu or d > l0 or r < 0 or a[3].t.len < 0: m
      else: clamp(l0 - min(r, l0 - max(d, 1) + 1) + (if a[3].t.id in Strs: a[3].t.len else: 1), 1, m))
    return CE(t: ty(st(0).id, lt), nullable: true, f: proc(c: Ctx): Value =
      let (x, y, z) = (f(c), h(c), k(c))
      if x.isNull or y.isNull or z.isNull: return Null
      let w = g(c)
      let l = charLen(x.s[])
      if y.i < 1 or y.i > l or z.i < 0: return Null
      sv(sub(x.s[], 1, y.i.int - 1) & (if w.isNull: "" else: w.s[]) & sub(x.s[], y.i.int + z.i.int, l + 1)))
  of "SPACE": need 1; return f1(ty(tVarchar, (let k = fixe(0); if k == Inconnu: 8000 else: clamp(k, 1, 8000))), int1(0), (if x.i < 0: Null else: sv(repeat(' ', x.i.int))))
  of "CHAR":
    need 1
    let pc = ty(tChar, 1).pageDe
    return f1(ty(tChar, 1), int1(0), (if x.i < 0 or x.i > 255: Null else: (let u = $chr(x.i.int); if x.i > 127 and pc.double: Null elif pc == 65001 and x.i > 127: Null else: sv(deCp(u, pc)))))
  of "NCHAR": need 1; return f1(ty(tNChar, 1), int1(0), (if x.i < 0 or x.i > 1114111: Null else: sv($Rune(x.i.int))))
  of "ASCII": need 1; (let pa = a[0].t.pageDe; return f1(ty(tInt), str(0), (if x.s[] == "": Null else: iv(toCp($x.s[].runeAt(0), pa)[0].ord))))
  of "UNICODE": need 1; return f1(ty(tInt), str(0), (if x.s[] == "": Null else: iv(x.s[].runeAt(0).int)))
  of "STR":
    need 1, 3
    let (g, h) = ((if a.len > 1: int1(1) else: konstCE(iv(10), ty(tInt)).f), (if a.len > 2: int1(2) else: konstCE(iv(0), ty(tInt)).f))
    return f3(ty(tVarchar, (if a.len < 2: 10 elif a[1].konst: (let v = int1(1)(newCtx(s)); if v.isNull: 1 else: clamp(v.i.int, 1, 8000)) else: 8000)), num(0), g, h, (let r = $convertTo(x, ty(tFloat), ty(tDec, 0, 38, min(16, z.i.int))).d; sv(if r.len > y.i.int: (let q = r.split('.')[0]; if q.len <= y.i.int: r[0 ..< y.i.int] else: repeat('*', y.i.int)) else: align(r, y.i.int))))
  of "CONCAT", "CONCAT_WS":
    var fs: seq[Fn]
    var u = false
    for i in 0 ..< a.len: fs.add str(i); (if a[i].t.id in NStrs: u = true)
    let ws = n == "CONCAT_WS"
    # longueur annoncée : la somme de celles des arguments, quand elles sont connues
    var lc = 0
    for i, x in a:
      let l = (if x.t.id == tNull: 0 elif x.t.id in Strs and x.t.id notin {tXml, tText, tNText}: x.t.len elif x.t.id == tInt: 12 elif x.t.id == tDec: 41 else: Inconnu)
      if l == Inconnu: (lc = Inconnu; break)
      if l < 0: (lc = -1; break)
      lc += (if ws and i == 0: l * max(0, a.len - 2) else: l)
    let mx = (if u: 4000 else: 8000)
    return CE(t: ty((if u: tNVarchar else: tVarchar), (if lc == Inconnu: mx elif lc < 0: -1 else: clamp(lc, 1, mx))), f: proc(c: Ctx): Value =
      var r = ""
      var sep = ""
      var first = true
      for i, f in fs:
        let x = f(c)
        if ws and i == 0: (sep = (if x.isNull: "" else: x.s[])); continue
        if x.isNull: continue
        if ws and not first: r.add sep
        r.add x.s[]; first = false
      sv(r))
  of "QUOTENAME":
    need 1, 2
    let g = if a.len > 1: str(1) else: konstCE(sv("["), vm).f
    return f2(ty(tNVarchar, 258), str(0), g, (case (if y.s[] == "": '[' else: y.s[][0])
      of '[', ']': sv("[" & x.s[].replace("]", "]]") & "]")
      of '\'': sv("'" & x.s[].replace("'", "''") & "'")
      of '"': sv("\"" & x.s[].replace("\"", "\"\"") & "\"")
      of '(', ')': sv("(" & x.s[] & ")")
      else: Null))
  of "TRANSLATE":
    need 3
    return f3(ty(st(0).id, (if a[0].t.len < 0: -1 elif st(0).id == tNVarchar: 4000 else: 8000)), str(0), str(1), str(2), (let p = y.s[].toRunes; let q = z.s[].toRunes; (if p.len != q.len: raise err(9828, "The second and third arguments of the TRANSLATE built-in function must contain an equal number of characters.")); var o = ""; (for r in runes(x.s[]): (let i = p.find(r); o.add $(if i >= 0 and i < q.len: q[i] else: r))); sv(o)))
  of "STRING_ESCAPE": need 2; return f1(vm, str(0), sv(jstr(x.s[])))
  of "FORMAT":
    need 2, 3
    let t = a[0].t
    let g = if a.len > 2: str(2) else: konstCE(sv(""), vm).f
    return f3(ty(tNVarchar, 4000), a[0].f, str(1), g, sv(ses.formatV(x, t, y.s[], z.s[])))
  of "ABS":
    need 1
    if a[0].t.id in Strs: a[0] = s.castCE(a[0], ty(tFloat))
    let entier = a[0].t.id == tInt
    return f1(a[0].t, a[0].f, (case x.kind
      of vInt:
        if x.i == (if entier: -2147483648'i64 else: low(int64)): raise err(8115, "Arithmetic overflow error converting expression to data type " & (if entier: "int." else: "bigint."))
        iv(abs(x.i))
      of vFloat: fv(abs(x.f))
      of vDec: dv(Dec(hi: x.d.hi, lo: x.d.lo, scale: x.d.scale))
      else: x))
  of "SIGN":
    need 1
    let nul0 = a[0].nullable
    var r0 = f1(a[0].t, a[0].f, (let r = compare(x, iv(0)); convertTo(iv(r), ty(tInt), a[0].t)))
    r0.nullable = nul0
    return r0
  of "CEILING", "FLOOR":
    need 1
    let up = n == "CEILING"
    let t = if a[0].t.id in Strs: ty(tFloat) else: a[0].t
    let rt = if t.id == tDec: ty(tDec, t.len, t.prec, 0) else: t
    let nul0 = a[0].nullable
    var r0 = f1(rt, s.toT(a[0], t).f, (case x.kind
      of vInt: x
      of vFloat: fv(if up: ceil(x.f) else: floor(x.f))
      of vDec:
        let r = x.d.rescale(0, trunc = true)
        let c0 = cmpDec(r, x.d)
        let q = if up and c0 < 0: addDec(r, decOf(1)) elif not up and c0 > 0: addDec(r, decOf(-1)) else: r
        dv(q.rescale(rt.scale))
      else: x))
    r0.nullable = nul0
    return r0
  of "ROUND":
    need 2, 3
    let t = if a[0].t.id in Strs: ty(tFloat) elif a[0].t.id in {tTiny, tSmall}: ty(tInt) else: a[0].t
    let g = if a.len > 2: int1(2) else: konstCE(iv(0), ty(tInt)).f
    let nul0 = a.anyIt(it.nullable)
    var r0 = f3(t, s.toT(a[0], t).f, int1(1), g, (
      let p = y.i.int
      let tr = z.i != 0
      case x.kind
      of vFloat:
        let m = pow(10.0, p.float)
        let q = x.f * m
        fv(if abs(q) > 1e17: x.f elif tr: trunc(q) / m else: (if q < 0: -floor(-q + 0.5) else: floor(q + 0.5)) / m)
      of vDec, vInt:
        let d = if x.kind == vInt: decOf(x.i) else: x.d
        if p >= d.scale: x
        elif p >= 0: (let r = dv(d.rescale(p, tr).rescale(d.scale)); (if t.id == tDec and r.d.digits.len > t.prec: raise err(8115, "Arithmetic overflow error converting expression to data type numeric.")); (if x.kind == vInt: iv(r.d.toInt) else: r))
        else:
          var sh = Dec(neg: d.neg, hi: d.hi, lo: d.lo, scale: d.scale - p)
          sh = sh.rescale(0, tr)
          var r = sh
          for _ in 1 .. -p: r = mulDec(r, decOf(10), 0)
          let q = (if x.kind == vInt: iv(r.toInt) else: dv(r.rescale(d.scale)))
          if t.id == tDec and q.d.digits.len > t.prec: raise err(8115, "Arithmetic overflow error converting expression to data type numeric.")
          q
      else: x))
    r0.nullable = nul0
    return r0
  of "POWER":
    need 2
    let t = if a[0].t.id in Strs: ty(tFloat) elif a[0].t.id in {tTiny, tSmall, tBit}: ty(tInt) else: a[0].t
    return f2((if t.id == tDec: ty(tDec, t.len, 38, t.scale) else: t), num(0), num(1), (let r = pow(x.f, y.f); (if r != r: raise err(3623, "An invalid floating point operation occurred.")); (if abs(r) == Inf: raise err(8115, "Arithmetic overflow error converting expression to data type float.")); convertTo(fv(r), ty(tFloat), t)))
  of "SQRT": need 1; return f1(ty(tFloat), num(0), (if x.f < 0: raise err(3623, "An invalid floating point operation occurred."); fv(sqrt(x.f))))
  of "SQUARE": need 1; return f1(ty(tFloat), num(0), fv(x.f * x.f))
  of "EXP": need 1; return f1(ty(tFloat), num(0), fv(exp(x.f)))
  of "LOG":
    need 1, 2
    if a.len == 2: return f2(ty(tFloat), num(0), num(1), fv(ln(x.f) / ln(y.f)))
    return f1(ty(tFloat), num(0), (if x.f <= 0: raise err(3623, "An invalid floating point operation occurred."); fv(ln(x.f))))
  of "LOG10": need 1; return f1(ty(tFloat), num(0), fv(log10(x.f)))
  of "SIN": need 1; return f1(ty(tFloat), num(0), fv(sin(x.f)))
  of "COS": need 1; return f1(ty(tFloat), num(0), fv(cos(x.f)))
  of "TAN": need 1; return f1(ty(tFloat), num(0), fv(tan(x.f)))
  of "ASIN": need 1; return f1(ty(tFloat), num(0), fv(arcsin(x.f)))
  of "ACOS": need 1; return f1(ty(tFloat), num(0), (if abs(x.f) > 1: raise err(3623, "An invalid floating point operation occurred."); fv(arccos(x.f))))
  of "ATAN": need 1; return f1(ty(tFloat), num(0), fv(arctan(x.f)))
  of "ATN2": need 2; return f2(ty(tFloat), num(0), num(1), fv(arctan2(x.f, y.f)))
  of "COT": need 1; return f1(ty(tFloat), num(0), fv(cot(x.f)))
  of "DEGREES", "RADIANS":
    # comme SQL Server : un entier donne un entier, un décimal garde 18 décimales
    need 1
    let deg = n == "DEGREES"
    let t = (case a[0].t.id
      of tBit, tTiny, tSmall, tInt: ty(tInt)
      of tBig, tMoney: a[0].t
      of tSmallMoney: ty(tMoney)
      of tDec: ty(tDec, a[0].t.len, 38, max(18, a[0].t.scale))
      else: ty(tFloat))
    let nul0 = deg or a[0].nullable                 # les degrés peuvent déborder, les radians jamais
    var r0 = (if t.id == tDec: f1(t, num(0), dv(parseDec(formatFloat((if deg: radToDeg(x.f) else: degToRad(x.f)), ffDecimal, min(t.scale, 30))).rescale(t.scale)))
              else: f1(t, num(0), convertTo(fv(if deg: radToDeg(x.f) else: degToRad(x.f)), ty(tFloat), t)))
    r0.nullable = nul0
    return r0
  of "PI": return konstCE(fv(PI), ty(tFloat))
  of "RAND":
    # générateur de L'Ecuyer, celui de SQL Server : RAND(1) = 0.713591993212924 ; la graine vaut pour la suite de la session
    proc suivant(s: Sess): float =
      s.graine.a = 40014 * s.graine.a mod 2147483563
      s.graine.b = 40692 * s.graine.b mod 2147483399
      var z = s.graine.a - s.graine.b
      if z < 1: z += 2147483562
      z.float * 4.656613e-10
    if a.len > 0: (let f = int1(0); return f1(ty(tFloat), f, (ses.graine = ((x.i mod 2147483563 + 2147483563) mod 2147483563, 67890'i64); fv(ses.suivant))))
    if s.graine.b == 0: s.graine = (int64(alea().rand(1 .. 2147483562)), int64(alea().rand(1 .. 2147483398)))
    let v = s.suivant
    return CE(t: ty(tFloat), f: proc(c: Ctx): Value = fv(v))
  of "GETDATE", "CURRENT_TIMESTAMP": (let v = dtv(roundDatetime(nowTicks())); return CE(t: ty(tDateTime), f: proc(c: Ctx): Value = v))
  of "GETUTCDATE": (let v = dtv(roundDatetime(nowUtcTicks())); return CE(t: ty(tDateTime), f: proc(c: Ctx): Value = v))
  of "SYSDATETIME": (let v = dtv(nowTicks()); return CE(t: ty(tDateTime2, 0, 0, 7), f: proc(c: Ctx): Value = v))
  of "SYSUTCDATETIME": (let v = dtv(nowUtcTicks()); return CE(t: ty(tDateTime2, 0, 0, 7), f: proc(c: Ctx): Value = v))
  of "SYSDATETIMEOFFSET": (let v = Value(kind: vDto, i: nowUtcTicks(), aux: tzMinutes().int16); return CE(t: ty(tDTO, 0, 0, 7), f: proc(c: Ctx): Value = v))
  of "DATEADD", "DATEDIFF", "DATEDIFF_BIG", "DATEPART", "DATENAME", "DATETRUNC":
    let p = partOf(e.op)
    proc dt(i: int): CE = (if a[i].t.id in Dates: a[i] elif a[i].t.id in Strs: s.castCE(a[i], ty(tDateTime2, 0, 0, 7)) else: s.castCE(a[i], ty(tDateTime)))
    let heure = p in ["hour", "minute", "second", "millisecond", "microsecond", "nanosecond"]
    if n in ["DATEADD", "DATEPART", "DATENAME", "DATETRUNC"]:
      let td = a[(if n == "DATEADD": 1 else: 0)].t.id
      if td == tDate and (heure or p == "tzoffset") or td == tTime and not heure:
        raise err(9810, "The datepart " & p & " is not supported by date function " & lc(n) & " for data type " & (if td == tDate: "date" else: "time") & ".")
    if n == "DATEADD":
      let d = dt(1)
      let t = if a[1].t.id in Strs or a[1].t.id == tNull: ty(tDateTime) else: d.t
      return f2(t, int1(0), d.f, (if y.kind == vDto: Value(kind: vDto, i: dateAdd(y.i, p, x.i), aux: y.aux) else: (let r = dateAdd(y.i, p, x.i); dtv(if t.id == tDateTime: roundDatetime(r) elif t.id == tTime: r mod TicksDay else: r))))
    if n in ["DATEDIFF", "DATEDIFF_BIG"]:
      let b = n == "DATEDIFF_BIG"
      return f2(ty(if b: tBig else: tInt), dt(0).f, dt(1).f, (let r = dateDiff(p, x.i, y.i); (if not b and abs(r) > 2147483647: raise err(535, "The datediff function resulted in an overflow. The number of dateparts separating two date/time instances is too large. Try to use datediff with a less precise datepart.")); iv(r)))
    if n == "DATEPART": return f1(ty(tInt), dt(0).f, iv(ses.datePart(p, x.i + (if x.kind == vDto: x.aux.int64 * 60 * TicksSec else: 0), (if x.kind == vDto: x.aux.int else: 0))))
    if n == "DATENAME":
      return f1(ty(tNVarchar, 30), dt(0).f, (case p
        of "month": sv(if ses.fr: MoisFr[ses.datePart(p, x.i)-1] else: MoisL[ses.datePart(p, x.i)-1])
        of "weekday": sv((if ses.fr: JoursFr else: Jours)[x.i div TicksDay mod 7])
        of "tzoffset":
          let o = (if x.kind == vDto: x.aux.int else: 0)
          sv((if o < 0: "-" else: "+") & align($(abs(o) div 60), 2, '0') & ":" & align($(abs(o) mod 60), 2, '0'))
        else: sv($ses.datePart(p, x.i + (if x.kind == vDto: x.aux.int64 * 60 * TicksSec else: 0)))))
    return f1(dt(0).t, dt(0).f, (let (yy, mm, dd) = civil(x.i div TicksDay); dtv(case p
      of "year": mkTicks(yy, 1, 1)
      of "quarter": mkTicks(yy, (mm - 1) div 3 * 3 + 1, 1)
      of "month": mkTicks(yy, mm, 1)
      of "day": x.i div TicksDay * TicksDay
      of "dayofyear": x.i div TicksDay * TicksDay
      of "week": (let j = x.i div TicksDay; (j - (ses.datePart("weekday", x.i) - 1)) * TicksDay)
      of "iso_week": (let j = x.i div TicksDay; (j - j mod 7) * TicksDay)
      of "hour": x.i div (3600 * TicksSec) * (3600 * TicksSec)
      of "minute": x.i div (60 * TicksSec) * (60 * TicksSec)
      of "second": x.i div TicksSec * TicksSec
      of "millisecond": x.i div 10000 * 10000
      of "microsecond": x.i div 10 * 10
      else: raise err(9810, "The datepart " & p & " is not supported by date function datetrunc."))))
  of "YEAR", "MONTH", "DAY":
    need 1
    let p = n.toLowerAscii
    return f1(ty(tInt), (if a[0].t.id in Dates: a[0] else: s.castCE(a[0], ty(tDateTime))).f, iv(ses.datePart(p, x.i)))
  of "EOMONTH":
    need 1, 2
    let g = if a.len > 1: int1(1) else: konstCE(iv(0), ty(tInt)).f
    return f2(ty(tDate), s.toT(a[0], ty(tDate)).f, g, (let t = dateAdd(x.i, "month", y.i); let (yy, mm, dd) = civil(t div TicksDay); dtv(mkTicks(yy, mm, daysInMonth(yy, mm)))))
  of "CURRENT_DATE": (let v = dtv(nowTicks() div TicksDay * TicksDay); return CE(t: ty(tDate), f: proc(c: Ctx): Value = v))
  of "GREATEST", "LEAST":
    if a.len notin 1 .. 254: raise err(174, "The " & n.toLowerAscii & " function requires 1 to 254 arguments.", 15)
    let t = communs(a)
    var fs: seq[Fn]
    for x in a: fs.add s.toT(x, t).f
    let sens = (if n == "GREATEST": 1 else: -1)
    return CE(t: t, nullable: a.anyIt(it.nullable or it.t.id != t.id), f: proc(c: Ctx): Value =
      for f in fs:
        let x = f(c)
        if x.kind != vNull and (result.kind == vNull or compare(x, result) * sens > 0): result = x)
  of "DATE_BUCKET":
    need 2, 3
    let p = partOf(e.op)
    if p notin ["year", "quarter", "month", "week", "day", "hour", "minute", "second", "millisecond"]: raise err(9810, "The datepart " & p & " is not supported by date function date_bucket.")
    proc dt(i: int): CE = (if a[i].t.id in Dates: a[i] else: s.castCE(a[i], ty(tDateTime2, 0, 0, 7)))
    let t = dt(1).t
    let g = (if a.len > 2: dt(2).f else: konstCE(dtv(if t.id == tTime: 0'i64 else: Day1900 * TicksDay), ty(tDateTime2, 0, 0, 7)).f)
    return f3(t, int1(0), dt(1).f, g, (block:
      if x.i <= 0: raise err(9834, "Invalid bucket width value passed to date_bucket function. Only positive values are allowed.")
      var r: int64
      let mois = (case p
        of "year": 12
        of "quarter": 3
        of "month": 1
        else: 0)
      if mois > 0:
        let (u, v) = (civil(z.i div TicksDay), civil(y.i div TicksDay))
        var k = floorDiv((v.y.int64 * 12 + v.m) - (u.y.int64 * 12 + u.m), x.i * mois)
        r = dateAdd(z.i, "month", k * x.i * mois)
        if r > y.i: r = dateAdd(z.i, "month", (k - 1) * x.i * mois)
      else:
        let u = x.i * (case p
          of "week": 7 * TicksDay
          of "day": TicksDay
          of "hour": 3600 * TicksSec
          of "minute": 60 * TicksSec
          of "second": TicksSec
          else: 10000)
        r = z.i + floorDiv(y.i - z.i, u) * u
      (if y.kind == vDto: Value(kind: vDto, i: r, aux: y.aux) else: (var w = y; w.i = r; w))))
  of "DATETIMEOFFSETFROMPARTS":
    need 10
    var fs: seq[Fn]
    for i in 0 ..< a.len: fs.add int1(i)
    return CE(t: ty(tDTO, 0, 0, prec7(9)), nullable: a.anyIt(it.nullable), f: proc(c: Ctx): Value =
      var v: seq[int]
      for f in fs: (let x = f(c); (if x.isNull: return Null); v.add x.i.int)
      if v[0] notin 1 .. 9999 or v[1] notin 1 .. 12 or v[2] < 1 or v[2] > daysInMonth(v[0], v[1]) or v[3] notin 0 .. 23 or v[4] notin 0 .. 59 or v[5] notin 0 .. 59 or v[9] notin 0 .. 7: raise err(289, "Cannot construct data type datetimeoffset, some of the arguments have values which are not valid.")
      let z = v[7] * 60 + v[8]
      Value(kind: vDto, i: mkTicks(v[0], v[1], v[2], v[3], v[4], v[5], fraction(v[6], v[9])) - z.int64 * 60 * TicksSec, aux: z.int16))
  of "PARSE", "TRY_PARSE":
    need 1, 2
    let (t, essai) = (e.typ, n == "TRY_PARSE")
    if t.id notin Nums + Dates: raise err(10761, "Invalid data type " & t.baseName & " in function " & n & ".")
    let g = if a.len > 1: str(1) else: konstCE(sv(if s.fr: "fr-FR" else: "en-US"), vm).f
    return f2((if t.id == tDec: ty(tDec, 1, t.prec, t.scale) else: t), str(0), g, (block:
      discard culture(y.s[])
      try:
        if t.id in Dates:
          let r = lireDate(x.s[], y.s[])
          if r < 0: raise err(9819, "")
          if t.id == tTime: convertTo(dtv(r mod TicksDay), ty(tTime, 0, 0, 7), t) else: convertTo(dtv(r), ty(tDateTime2, 0, 0, 7), t)
        else:
          let r = lireNombre(x.s[], y.s[])
          if r == "" or t.id in Ints and '.' in r and r.split('.')[1].strip(chars = {'0'}) != "": raise err(9819, "")
          convertTo(sv(if t.id in Ints: r.split('.')[0] else: r), ty(tVarchar, 50), t)
      except SqlErr:
        if essai: Null else: raise err(9819, "Error converting string value '" & x.s[] & "' into data type " & t.baseName & " using culture '" & y.s[] & "'.")))
  of "COMPRESS": need 1; return f1(ty(tVarbinary, -1), s.castCE(a[0], ty(tVarbinary, -1)).f, binv(gzip(x.s[])))
  of "DECOMPRESS": need 1; return f1(ty(tVarbinary, -1), s.castCE(a[0], ty(tVarbinary, -1)).f, binv(degzip(x.s[])))
  of "BASE64_ENCODE":
    need 1, 2
    return f2(ty(tVarchar, -1), s.castCE(a[0], ty(tVarbinary, -1)).f, (if a.len > 1: int1(1) else: konstCE(iv(0), ty(tInt)).f), (let r = encode(x.s[], safe = y.i != 0); sv(if y.i != 0: r.strip(leading = false, chars = {'='}) else: r)))
  of "BASE64_DECODE":
    need 1
    return f1(ty(tVarbinary, -1), str(0), (block:
      var q = x.s[].multiReplace(("-", "+"), ("_", "/"), ("\n", ""), ("\r", ""), (" ", "")).strip(leading = false, chars = {'='})
      if q.len mod 4 == 1 or not q.allCharsInSet(Letters + Digits + {'+', '/'}): raise err(9803, "Invalid data for type \"Base64Decode\".")
      while q.len mod 4 != 0: q.add '='
      binv(decode(q))))
  of "UNISTR":
    need 1, 2
    return f2(ty(tNVarchar, (if a[0].t.len < 0: -1 else: 4000)), str(0), (if a.len > 1: str(1) else: konstCE(sv("\\"), vm).f), (block:
      let (q, z) = (x.s[], y.s[])
      var (r, i) = ("", 0)
      var haut = 0
      if z.len != 1: raise err(9849, "UNISTR : le caractère d'échappement doit être unique.")
      while i < q.len:
        if q[i] != z[0]: (r.add q[i]; inc i; continue)
        if i + 1 < q.len and q[i + 1] == z[0]: (r.add z[0]; i += 2; continue)
        let six = i + 1 < q.len and q[i + 1] == '+'
        let h = (if six: q.substr(i + 2, i + 7) else: q.substr(i + 1, i + 4))
        if h.len != (if six: 6 else: 4) or not h.allCharsInSet(HexDigits): raise err(9849, "UNISTR : séquence d'échappement incorrecte.")
        i += (if six: 8 else: 5)
        let u = parseHexInt(h)
        if u in 0xD800 .. 0xDBFF: haut = u
        elif u in 0xDC00 .. 0xDFFF and haut > 0: (r.add $Rune(0x10000 + ((haut - 0xD800) shl 10) + (u - 0xDC00)); haut = 0)
        else: r.add $Rune(u)
      sv(r)))
  of "ENCRYPTBYPASSPHRASE", "DECRYPTBYPASSPHRASE":
    # (phrase, texte [, 1, authentificateur]) ; la phrase compte pour ses octets UTF-16
    need 2, 4
    let vb = ty(tVarbinary, 8000)
    let fp = s.castCE(a[0], ty(tNVarchar, 4000)).f
    let ft = s.castCE(a[1], ty(tVarbinary, -1)).f
    let fd = (if a.len > 2: int1(2) else: konstCE(iv(0), ty(tInt)).f)
    let fa = (if a.len > 3: s.castCE(a[3], ty(tVarbinary, 8000)).f else: konstCE(Null, vb).f)
    let chiffrer = n == "ENCRYPTBYPASSPHRASE"
    return CE(t: vb, nullable: true, f: proc(c: Ctx): Value =
      let (p, x, d, u) = (fp(c), ft(c), fd(c), fa(c))
      if p.isNull or x.isNull: return Null
      let auth = (if d.isNull or d.i == 0 or u.isNull: "" else: u.s[])
      if chiffrer:
        if x.s[].len > 7943: return Null            # le résultat dépasserait 8 000 octets
        return binv(chiffrerPhrase(octetsN(p.s[]), x.s[], auth))
      let r = dechiffrerPhrase(octetsN(p.s[]), x.s[], auth)
      if r.ok: binv(r.s) else: Null)
  of "SOUNDEX": need 1; return f1(ty(tVarchar, 5), str(0), sv(soundex(x.s[])))
  of "DIFFERENCE": need 2; return f2(ty(tInt), str(0), str(1), (let (p, q) = (soundex(x.s[]), soundex(y.s[])); var k = 0; (for i in 0 .. 3: (if p[i] == q[i]: inc k)); iv(k)))
  of "EDIT_DISTANCE", "EDIT_DISTANCE_SIMILARITY":
    need 2
    if n == "EDIT_DISTANCE": return f2(ty(tInt), str(0), str(1), iv(distanceEdition(x.s[], y.s[])))
    return f2(ty(tInt), str(0), str(1), (let m = max(charLen(x.s[]), charLen(y.s[])); iv(if m == 0: 100 else: int((1.0 - distanceEdition(x.s[], y.s[]) / m) * 100 + 0.5))))
  of "LEFT_SHIFT", "RIGHT_SHIFT": need 2; return s.decaler(n == "LEFT_SHIFT", a[0], a[1])
  of "BIT_COUNT", "GET_BIT", "SET_BIT":
    if n == "BIT_COUNT": need 1 elif n == "SET_BIT": need 2, 3 else: need 2
    if a[0].t.id == tNull: a[0] = s.toT(a[0], ty(tInt))
    let t = a[0].t
    if t.id notin Ints + Bins + {tNull}: raise err(8116, "Argument data type " & t.baseName & " is invalid for argument 1 of " & n.toLowerAscii & " function.")
    let nb = (if t.id in Bins: 0 else: (case t.id
      of tBit: 1
      of tTiny: 8
      of tSmall: 16
      of tInt: 32
      else: 64))
    if n == "BIT_COUNT": return f1(ty(tBig), a[0].f, (block:
      var k = 0
      if x.kind == vBin: (for ch in x.s[]: k += countSetBits(ch.uint8)) else: k = countSetBits(cast[uint64](x.i) and (if nb == 64: high(uint64) else: (1'u64 shl nb) - 1))
      iv(k)))
    let v3 = (if a.len > 2: int1(2) else: konstCE(iv(1), ty(tInt)).f)
    return f3((if n == "GET_BIT": ty(tBit) else: t), a[0].f, int1(1), v3, (block:
      # les entiers se traitent comme des suites d'octets, bit 0 le plus faible
      var o = ""
      if x.kind == vBin: o = x.s[] else: (for k in countdown(max(nb, 8) div 8 - 1, 0): o.add chr(int((x.i shr (8 * k)) and 255)))
      let total = (if x.kind == vBin: o.len * 8 else: nb)
      template bit(k: int): bool = ((o[o.len - 1 - k div 8].ord shr (k mod 8)) and 1) != 0
      template pose(k: int, b: bool) = (let j = o.len - 1 - k div 8; (if b: o[j] = chr(o[j].ord or (1 shl (k mod 8))) else: o[j] = chr(o[j].ord and not (1 shl (k mod 8)))))
      if n in ["GET_BIT", "SET_BIT"] and (y.i < 0 or y.i >= total): raise err(9837, "An invalid value was specified for argument 2 of " & n.toLowerAscii & " function.")
      if n == "GET_BIT": return bv(bit(y.i.int))
      if z.i notin 0'i64 .. 1'i64: raise err(9837, "An invalid value was specified for argument 3 of set_bit function.")
      pose(y.i.int, z.i == 1)
      if x.kind == vBin: return binv(o)
      var r = 0'u64
      for ch in o: r = (r shl 8) or ch.uint64
      iv(case nb
        of 1, 8: r.int64
        of 16: cast[int16](r.uint16).int64
        of 32: cast[int32](r.uint32).int64
        else: cast[int64](r))))
  of "REGEXP_LIKE", "REGEXP_COUNT", "REGEXP_REPLACE", "REGEXP_SUBSTR", "REGEXP_INSTR":
    # (texte, motif, …) ; NULL dans le texte ou le motif rend NULL
    let maxi = (case n
      of "REGEXP_LIKE": 3
      of "REGEXP_COUNT": 4
      of "REGEXP_INSTR": 7
      else: 6)
    need 2, maxi
    var fs: seq[Fn]
    let textes = (case n
      of "REGEXP_LIKE": {0, 1, 2}
      of "REGEXP_COUNT": {0, 1, 3}
      of "REGEXP_REPLACE": {0, 1, 2, 5}
      of "REGEXP_SUBSTR": {0, 1, 4}
      else: {0, 1, 5})
    for i in 0 ..< a.len: fs.add (if i in textes: str(i) else: int1(i))
    let t = (case n
      of "REGEXP_LIKE": ty(tBit)
      of "REGEXP_COUNT", "REGEXP_INSTR": ty(tInt)
      else: (if a[0].t.id in Strs: ty((if a[0].t.id in NStrs: tNVarchar else: tVarchar), a[0].t.len) else: vm))
    let tt = (if n == "REGEXP_REPLACE" and t.len > 0: ty(t.id, (if t.id == tNVarchar: 4000 else: 8000)) else: t)
    return CE(t: tt, nullable: true, f: proc(c: Ctx): Value =
      var v: seq[Value]
      for f in fs: (let x = f(c); (if x.isNull: return Null); v.add x)
      proc te(i: int): string = (if i < v.len: v[i].s[] else: "")
      proc en(i: int, d: int64): int = (if i < v.len: v[i].i else: d).int
      let r = v[0].s[].toRunes
      let (iDrap, iDep, iOcc) = (case n
        of "REGEXP_LIKE": (2, 99, 99)
        of "REGEXP_COUNT": (3, 2, 99)
        of "REGEXP_REPLACE": (5, 3, 4)
        of "REGEXP_SUBSTR": (4, 2, 3)
        else: (5, 2, 3))
      let m = motif(v[1].s[], te(iDrap))
      let dep = en(iDep, 1) - 1
      if dep < 0: raise err(19302, "An invalid value was specified for argument start of " & n.toLowerAscii & " function.")
      case n
      of "REGEXP_LIKE": bv(m.trouver(r, 0).len > 0)
      of "REGEXP_COUNT":
        var k = 0
        for _ in m.correspondances(r, dep): inc k
        iv(k)
      of "REGEXP_REPLACE": (if dep > r.len: v[0] else: sv(m.remplacer(r, te(2), dep, en(4, 0))))
      else:
        let sub1 = n == "REGEXP_SUBSTR"
        let (occ, gr) = (en(iOcc, 1), en((if sub1: 5 else: 6), 0))
        let fin = not sub1 and en(4, 0) == 1
        if occ < 1 or gr < 0: raise err(19302, "An invalid value was specified for an argument of " & n.toLowerAscii & " function.")
        var k = 0
        for q in m.correspondances(r, dep):
          inc k
          if k < occ: continue
          if gr > m.groupes or q[2 * gr] < 0: break
          if sub1: return sv($r[q[2 * gr] ..< q[2 * gr + 1]])
          return iv((if fin: q[2 * gr + 1] else: q[2 * gr]) + 1)
        if sub1: Null else: iv(0))
  of "JSON_OBJECT", "JSON_ARRAY", "$JSONFRAG":
    # un objet, un tableau, ou un morceau de l'un pour les agrégats
    let objet = n == "JSON_OBJECT" or n == "$JSONFRAG" and a.len == 2
    let absent = e.op == "ABSENT"
    let morceau = n == "$JSONFRAG"
    var ts: seq[SqlType]
    var js: seq[bool]
    var fs: seq[Fn]
    for i, x in a:
      let q = e.a[i]
      js.add q.k == ekFunc and q.parts.len == 1 and q.s in ["JSON_QUERY", "JSON_MODIFY", "JSON_OBJECT", "JSON_ARRAY", "$JSONAGG"] or q.k == ekSub and q.sel.forKind == "JSON" or x.t.id in {tJson, tVector}
      ts.add x.t; fs.add (if objet and i mod 2 == 0: str(i) else: x.f)
    return CE(t: vm, nullable: true, f: proc(c: Ctx): Value =
      var r = ""
      var i = 0
      while i < fs.len:
        var cle = ""
        if objet:
          let k = fs[i](c)
          if k.isNull: raise err(13619, "Unsupported argument for JSON_OBJECT: the key cannot be NULL.")
          cle = "\"" & jstr(k.s[]) & "\":"
          inc i
        let v = fs[i](c)
        let (t, brut) = (ts[i], js[i])
        inc i
        if v.isNull and absent: (if morceau: return Null; continue)
        if r != "": r.add ","
        r.add cle
        if v.isNull: r.add "null"
        elif t.id == tVector: r.add texteVecteur(v.s[], t.scale == 1, true)
        elif brut: r.add v.s[]
        elif t.id == tBit: r.add (if v.i != 0: "true" else: "false")
        elif t.id in Nums: r.add toStr(v, t)
        else: r.add "\"" & jstr(if t.id in Dates: toStr(v, t).replace(" ", "T") else: toStr(v, t)) & "\""
      sv(if morceau: r elif objet: "{" & r & "}" else: "[" & r & "]"))
  of "$JSONAGG": (let (o, z) = (e.op, (if e.op == "{": "}" else: "]")); let (f, g) = (str(0), a[1].f); return CE(t: vm, nullable: true, f: proc(c: Ctx): Value =
    let x = f(c)
    if not x.isNull: sv(o & x.s[] & z) elif g(c).i > 0: sv(o & z) else: Null))
  of "JSON_CONTAINS":
    # la valeur cherchée garde son type : 5 n'est pas "5"
    need 2, 4
    let g = (if a.len > 2: str(2) else: konstCE(sv("$"), vm).f)
    let h = (if a.len > 3: int1(3) else: konstCE(iv(0), ty(tInt)).f)
    let (w, t) = (a[1].f, a[1].t)
    return f2(ty(tInt), str(0), g, (block:
      let v = w(c)
      if v.isNull: return Null
      let motif = h(c).i == 1
      let l = jtous(jparse(x.s[]), y.s[])
      if l.len == 0: return Null
      var oui = false
      for k in l: (for j in (if k.kind == JArray: k.elems else: @[k]):      # une valeur est contenue dans un tableau si elle égale un de ses éléments
        case j.kind
        of JString: (if t.id in Strs and (if motif: likeMatch(j.str, v.s[], Rune(0), false, CollBin) else: j.str == v.s[]): oui = true)
        of JBool: (if t.id == tBit and j.getBool == (v.i != 0): oui = true)
        of JInt, JFloat: (if t.id in Nums - {tBit} and compare(v, convertTo(sv($j), vm, ty(tFloat))) == 0: oui = true)
        else: discard)
      iv(oui.int)))
  of "VECTOR_DISTANCE", "VECTOR_NORM", "VECTOR_NORMALIZE", "VECTORPROPERTY": return s.fonctionVecteur(n, a)
  of "JSON_PATH_EXISTS": need 2; return f2(ty(tInt), str(0), str(1), (try: iv(ord(jget(jparse(x.s[]), y.s[]) != nil)) except SqlErr: iv(0)))
  of "DATEFROMPARTS":
    need 3
    let nul0 = a.anyIt(it.nullable)
    var r0 = f3(ty(tDate), int1(0), int1(1), int1(2), (if x.i < 1 or x.i > 9999 or y.i < 1 or y.i > 12 or z.i < 1 or z.i > daysInMonth(x.i.int, y.i.int): raise err(289, "Cannot construct data type date, some of the arguments have values which are not valid."); dtv(mkTicks(x.i.int, y.i.int, z.i.int))))
    r0.nullable = nul0
    return r0
  of "DATETIMEFROMPARTS", "DATETIME2FROMPARTS", "SMALLDATETIMEFROMPARTS", "TIMEFROMPARTS":
    var fs: seq[Fn]
    for i in 0 ..< a.len: fs.add int1(i)
    let t = (case n
      of "DATETIMEFROMPARTS": ty(tDateTime)
      of "SMALLDATETIMEFROMPARTS": ty(tSmallDT)
      of "TIMEFROMPARTS": ty(tTime, 0, 0, prec7(4))
      else: ty(tDateTime2, 0, 0, prec7(7)))
    return CE(t: t, nullable: a.anyIt(it.nullable), f: proc(c: Ctx): Value =
      var v: seq[int]
      for f in fs: (let x = f(c); (if x.isNull: return Null); v.add x.i.int)
      if t.id == tTime:
        while v.len < 5: v.add 0
        if v[0] notin 0 .. 23 or v[1] notin 0 .. 59 or v[2] notin 0 .. 59: raise err(289, "Cannot construct data type time, some of the arguments have values which are not valid.")
        return dtv((v[0] * 3600 + v[1] * 60 + v[2]) * TicksSec + fraction(v[3], v[4]))
      while v.len < 8: v.add 0
      if v[1] notin 1..12 or v[2] < 1 or v[2] > daysInMonth(v[0], v[1]): raise err(289, "Cannot construct data type " & t.baseName & ", some of the arguments have values which are not valid.")
      dtv(mkTicks(v[0], v[1], v[2], v[3], v[4], v[5], (if t.id == tDateTime: v[6].int64 * 10000 elif t.id == tDateTime2: fraction(v[6], v[7]) else: 0))))
  of "AT_TIME_ZONE", "SWITCHOFFSET", "TODATETIMEOFFSET":
    let t0 = a[0].t
    if t0.id notin {tDateTime, tDateTime2, tSmallDT, tDTO, tNull} and (n == "AT_TIME_ZONE" or t0.id notin Strs + {tDate}):
      raise err(8116, "Argument data type " & t0.baseName & " is invalid for argument 1 of " & (if n == "AT_TIME_ZONE": "AT TIME ZONE" else: n.toLowerAscii) & " function.")
    let ech = (case t0.id
      of tDTO, tDateTime2: t0.scale
      of tDateTime: 3
      of tSmallDT, tDate: 0
      else: 7)
    if t0.id in Strs: a[0] = s.castCE(a[0], (if n == "SWITCHOFFSET": ty(tDTO, 0, 0, 7) else: ty(tDateTime2, 0, 0, 7)))
    let zone = n == "AT_TIME_ZONE"
    let g = (if a[1].t.id in Ints: a[1].f else: str(1))
    return f2(ty(tDTO, 0, 0, ech), a[0].f, g, (
      var off = 0
      if y.kind == vInt: off = y.i.int
      elif zone:
        let z = zoneDe(y.s[])
        if z < 0: raise err(9820, "The time zone parameter '" & y.s[] & "' provided to AT TIME ZONE clause is invalid.")
        if x.kind == vDto: off = z.decalage((x.i - epochTicksP()) div TicksSec)
        else:
          let (d, saut) = z.decalageLocal((x.i - epochTicksP()) div TicksSec)
          return Value(kind: vDto, i: x.i - (d - saut).int64 * 60 * TicksSec, aux: d.int16)
      elif y.s[].len == 6 and y.s[][0] in {'+', '-'} and y.s[][3] == ':': discard parseDT("2000-01-01 00:00 " & y.s[], off)
      else: raise err(9812, "The timezone provided to builtin function " & n.toLowerAscii & " is invalid.")
      if abs(off) > 840: raise err(9812, "The timezone provided to builtin function " & n.toLowerAscii & " is invalid.")
      if x.kind == vDto: Value(kind: vDto, i: x.i, aux: off.int16) else: Value(kind: vDto, i: x.i - off.int64 * 60 * TicksSec, aux: off.int16)))
  of "ISDATE": need 1; return f1(ty(tInt), str(0), (var o = 0; iv(int(parseDT(x.s[], o) >= 639905 * TicksDay))))
  of "ISNUMERIC":
    need 1
    let nu = a[0].t.id in Nums
    let f = a[0].f
    return CE(t: ty(tInt), nullable: true, f: proc(c: Ctx): Value =
      let x = f(c)
      if x.isNull: return iv(0)
      if nu: return iv(1)
      if x.kind != vStr: return iv(0)
      let t0 = x.s[].strip
      let t = t0.multiReplace(("$", ""), (",", ""), ("€", ""))
      if t == "" and t0 != "": return iv(1)       # comme SQL Server : « $ » seul est accepté
      if t in ["+", "-", ".", "$"]: return iv(1)
      if t.len > 0 and t[0] notin Digits + {'+', '-', '.'}: return iv(0)
      try: (discard parseFloat(t); iv(1)) except ValueError: iv(0))
  of "NEWID", "NEWSEQUENTIALID":
    return CE(t: ty(tGuid), f: proc(c: Ctx): Value =
      var b = newString(16)
      for i in 0..15: b[i] = chr(alea().rand(255))
      b[7] = chr((b[7].ord and 0x0f) or 0x40); b[8] = chr((b[8].ord and 0x3f) or 0x80)
      binv(b))
  of "HASHBYTES":
    need 2
    let t = a[1].t
    return f2(ty(tVarbinary, 8000), str(0), a[1].f, (
      let d = if x.kind == vStr and y.kind == vStr: convertTo(y, t, ty(tVarbinary, -1)).s[] elif y.kind == vBin: y.s[] else: toStr(y, t)
      case x.s[].toUpperAscii
      of "MD5": binv(md5(d))
      of "SHA", "SHA1": binv(sha1(d))
      of "SHA2_256": binv(sha256(d))
      of "SHA2_512": binv(sha512(d))
      else: Null))
  of "CHECKSUM", "BINARY_CHECKSUM":
    var fs: seq[Fn]
    for x in a: fs.add x.f
    # entiers, et textes de BINARY_CHECKSUM : le calcul de SQL Server (rotation de 4 bits puis ou exclusif)
    if a.len > 0 and a.allIt(it.t.id in {tTiny, tSmall, tInt} or n[0] == 'B' and it.t.id in {tChar, tVarchar}):
      let pcs = a.mapIt(it.t.pageDe)
      return CE(t: ty(tInt), nullable: true, f: proc(c: Ctx): Value =
        var h = 0'u32
        for q, f in fs:
          let v = f(c)
          var k = 0'u32
          if v.kind == vInt: k = cast[uint32](v.i.int32)
          elif v.kind == vStr: (for c in toCp(v.s[].strip(leading = false, chars = {' '}), pcs[q]): k = rotateLeftBits(k, 4) xor c.uint32)
          else: k = 0x7FFFFFFF'u32
          h = rotateLeftBits(h, 4) xor k
        iv(cast[int32](h)))
    return CE(t: ty(tInt), f: proc(c: Ctx): Value =
      var r: Row
      for f in fs: r.add f(c)
      iv(cast[int32](uint32(hashRow(r) and 0xffffffff))))
  of "OBJECT_ID":
    need 1, 2
    return f1(ty(tInt), str(0), (
      let nm = try: nomDe(x.s[]) except SqlErr: return Null
      if nm[^1].startsWith("#"): (let p = srv.dbs["tempdb"].objs.getOrDefault(okey("dbo", ses.nomTemp(nm[^1]))); if p != nil and p.k == oProc: return iv(p.id))
      if nm[^1].startsWith("#"): (let t = ses.findTemp(nm[^1]); return (if t == nil: Null else: iv(-t.id)))
      let o = ses.findObjBrut(nm)
      if o == nil: Null else: iv(o.id)))
  of "OBJECT_NAME", "OBJECT_SCHEMA_NAME", "OBJECT_DEFINITION":
    return f1(ty(tNVarchar, (if n == "OBJECT_DEFINITION": -1 else: 128)), int1(0), (
      if x.i < 0: (for f in ses.tempsOf: (if f.id == -x.i: return sv(if n == "OBJECT_NAME": f.name elif n == "OBJECT_SCHEMA_NAME": "dbo" else: "")))
      for o in ses.db.objs.values:
        if o.id == x.i: return sv(if n == "OBJECT_NAME": o.name elif n == "OBJECT_SCHEMA_NAME": o.schema elif o.text != "" and ses.texteVisible(ses.db, o): o.text else: return Null)
      Null))
  of "DB_NAME": (if a.len == 0: return k0(ty(tNVarchar, 128), proc(): Value = sv(ses.db.name))); return f1(ty(tNVarchar, 128), int1(0), ((for d in srv.dbs.values: (if d.id == x.i: return sv(d.name))); Null))
  of "ORIGINAL_DB_NAME": return k0(ty(tNVarchar, 128), proc(): Value = sv(ses.db.name))
  of "DB_ID": (if a.len == 0: return k0(ty(tSmall), proc(): Value = iv(ses.db.id))); return f1(ty(tSmall), str(0), (let d = findDb(x.s[]); if d == nil: Null else: iv(d.id)))
  of "SCHEMA_NAME": (if a.len == 0: return konstCE(sv("dbo"), ty(tNVarchar, 128))); return f1(ty(tNVarchar, 128), int1(0), (if x.i < 1 or x.i > ses.db.schemas.len: Null else: sv(ses.db.schemas[x.i-1])))
  of "SCHEMA_ID": (if a.len == 0: return konstCE(iv(1), ty(tInt))); return f1(ty(tInt), str(0), ((for i, q in ses.db.schemas: (if ciEq(q, x.s[]): return iv(i + 1))); Null))
  of "USER_NAME", "CURRENT_USER", "USER", "SESSION_USER":
    if a.len > 0: return f1(ty(tNVarchar, 128), int1(0), (let p = ses.db.secu.princ(x.i.int); if p == nil: Null else: sv(p.name)))
    let u = s.nomUtil(s.db)
    return konstCE(sv(u), ty(tNVarchar, 128))
  of "DATABASE_PRINCIPAL_ID", "USER_ID":
    if a.len > 0: return f1(ty(tInt), str(0), (let p = ses.db.secu.princ(x.s[]); if p == nil: Null else: iv(p.id)))
    return konstCE(iv(s.contexte(s.db).uid), ty(tInt))
  of "SUSER_SNAME", "SUSER_NAME", "SYSTEM_USER", "ORIGINAL_LOGIN":
    if a.len > 0: return f1(ty(tNVarchar, 128), a[0].f, (let q = srv.secu.princ(if x.kind == vBin: (var k = 0; (for ch in x.s[]: k = k * 256 + ch.ord); k) else: toInt(convertTo(x, a[0].t, ty(tDec, 0, 38, 0)).d).int); if q == nil: Null elif q.id == 1: sv(srv.cfg.user) else: sv(q.name)))
    let u = (if n == "ORIGINAL_LOGIN": s.user else: s.nomCompte)
    return konstCE(sv(u), ty(tNVarchar, 128))
  of "FN_VARBINTOHEXSTR", "FN_VARBINTOHEXSUBSTRING":
    if n == "FN_VARBINTOHEXSTR": (need 1; return f1(vm, a[0].f, sv("0x" & toHex(x.s[]).toLowerAscii)))
    need 4
    let (fp, fd, fn2) = (int1(0), int1(2), int1(3))
    let fb = a[1].f
    return CE(t: vm, nullable: true, f: proc(c: Ctx): Value =
      let b = fb(c)
      if b.isNull: return Null
      let d = max(0, fd(c).i.int - 1)
      let k = fn2(c).i.int
      let t = b.s[]
      sv((if fp(c).i != 0: "0x" else: "") & toHex(if d >= t.len: "" elif k <= 0: t[d .. ^1] else: t[d ..< min(t.len, d + k)]).toLowerAscii))
  of "SID_BINARY": need 1; return f1(ty(tVarbinary, 85), str(0), Null)
  of "SUSER_ID", "SUSER_SID":
    let sid = n == "SUSER_SID"
    proc val(nom: string): Value = (let c = compteDe(nom); if c == nil: Null elif sid: binv(sidDe(c)) else: iv(c.id))
    if a.len > 0: return f1((if sid: ty(tVarbinary, 85) else: ty(tInt)), str(0), val(x.s[]))
    return konstCE(val(s.nomCompte), (if sid: ty(tVarbinary, 85) else: ty(tInt)))
  of "HOST_NAME": (let u = s.host; return konstCE(sv(u), ty(tNVarchar, 128)))
  of "APP_NAME", "PROGRAM_NAME": (let u = s.app; return konstCE(sv(u), ty(tNVarchar, 128)))
  of "HOST_ID": return konstCE(sv($getCurrentProcessId()), ty(tChar, 10))
  of "IS_SRVROLEMEMBER", "IS_MEMBER", "IS_ROLEMEMBER":
    need 1, 2
    proc va(r, q: string): Value = (let v = (if n == "IS_SRVROLEMEMBER": ses.estMembreServeur(r, q) else: ses.estMembre(r, q)); if v.isNull: Null else: iv(v.i))
    if a.len == 1: return f1(ty(tInt), str(0), va(x.s[], ""))
    return f2(ty(tInt), str(0), str(1), va(x.s[], y.s[]))
  of "LOGINPROPERTY":
    need 2
    return f2((case (if a[1].konst: (let v = a[1].f(newCtx(s)); (if v.kind == vStr: v.s[].toLowerAscii else: "")) else: "")
      of "islocked", "badpasswordcount", "isexpired", "ismustchange", "historylength", "daysuntilexpiration": ty(tInt)
      of "badpasswordtime", "lockouttime", "passwordlastsettime": ty(tDateTime)
      else: ty(tNVarchar, 128)), str(0), str(1), ses.proprieteCompte(x.s[], y.s[]))
  of "HAS_DBACCESS": need 1; return f1(ty(tInt), str(0), (let d = findDb(x.s[]); if d == nil: Null else: iv(ord(ses.contexte(d).ok))))
  of "HAS_PERMS_BY_NAME":
    need 3, 5
    var fs: seq[Fn]
    for x in a: fs.add s.toT(x, ty(tNVarchar, 400)).f
    return CE(t: ty(tInt), nullable: true, f: proc(c: Ctx): Value =
      var v: seq[string]
      for f in fs: (let x = f(c); v.add (if x.isNull: "" else: x.s[]))
      let r = ses.aPermNom(v[0], v[1], v[2], (if v.len > 3: v[3] else: ""))
      if r.isNull: Null else: iv(r.i))
  of "XML_SCHEMA_NAMESPACE":
    need 2, 3
    let sel = (if e.a.len > 2: str(2) else: nil)
    let (f, g) = (str(0), str(1))
    return CE(t: ty(tXml), nullable: true, f: proc(c: Ctx): Value =
      let (x, y) = (f(c), g(c))
      if x.isNull or y.isNull: return Null
      let o = ses.db.objs.getOrDefault(SchColl & "." & lc(x.s[]) & "." & lc(y.s[]))
      if o == nil: raise err(6314, "Collection specified does not exist in metadata : '" & y.s[] & "'")
      if sel == nil: return sv(o.pf)
      let u = sel(c)
      var r = ""
      for n in lireXml(o.pf).ch:
        if n.k == xEl and n.at.anyIt(it.nom == "targetNamespace" and it.v == (if u.isNull: "" else: u.s[])): r.add ecrireXml(n)
      sv(r))
  of "COLLATIONPROPERTY":
    need 2
    # « tdscollation » : les cinq octets annoncés sur le réseau, que bcp demande pour écrire un fichier de format
    return f2((if a[1].konst and (let v = a[1].f(newCtx(s)); v.kind == vStr and ciEq(v.s[], "tdscollation")): ty(tVarbinary, 5) else: ty(tInt)), str(0), str(1), (block:
      let c = collDe(x.s[]).c
      let u = x.s[].toUpperAscii
      if c < 0: Null
      else:
        case y.s[].toLowerAscii
        of "tdscollation": binv(octetsColl(collDe(x.s[]).n))
        of "codepage": iv(decrireColl(x.s[]).page)
        of "lcid": (let b = decrireColl(x.s[]).tds; iv(b[0].ord or (b[1].ord shl 8) or ((b[2].ord and 15) shl 16)))
        of "comparisonstyle": iv(if (c and CollBin) != 0: 0 else: 196608 + (if (c and CollCS) != 0: 0 else: 1) + (if (c and CollAI) != 0: 2 else: 0))
        of "version": iv(if "_140_" in u: 3 elif "_100_" in u: 2 elif "_90_" in u: 1 else: 0)
        else: Null))
  of "CONVERT_ODBC_DATE": return k0(ty(tVarchar, 10), proc(): Value = sv(dtStyle(nowTicks(), tDate, 0, 23, 0)))
  of "CONVERT_ODBC_TIME": return k0(ty(tVarchar, 15), proc(): Value = sv(toStr(dtv(nowTicks()), ty(tDateTime2, 0, 0, 7), 121)[11 .. ^1][0 .. min(14, 15)]))
  of "ASSEMBLYPROPERTY": need 2; return konstCE(Null, ty(tVariant))
  of "SESSIONPROPERTY": need 1; return f1(ty(tVariant), str(0), (case x.s[].toUpperAscii
      of "ANSI_NULLS", "ANSI_PADDING", "ANSI_WARNINGS", "ARITHABORT": iv(1)
      of "QUOTED_IDENTIFIER": iv(ord(not ses.guillemets))
      of "CONCAT_NULL_YIELDS_NULL": iv(ord(not ses.concatNullOff))
      of "NUMERIC_ROUNDABORT": iv(0)
      else: Null))
  of "SQL_VARIANT_PROPERTY":
    need 2
    let src = a[0].t
    return f2(ty(tVariant), a[0].f, str(1), (block:
      let t = (if src.id == tVariant: x.typeVariant else: src)
      case y.s[].toLowerAscii
      of "basetype": sv(t.baseName)
      of "precision": iv(case t.id
        of tBit: 1
        of tTiny: 3
        of tSmall: 5
        of tInt: 10
        of tBig: 19
        of tReal: 24
        of tFloat: 53
        of tDateTime: 23
        of tSmallDT: 16
        of tDate: 10
        else: t.prec)
      of "scale": iv(if t.id == tDateTime: 3 else: t.scale)
      of "maxlength": iv(t.maxLen)
      of "totalbytes": iv(t.maxLen + 2)
      of "collation": (if t.id in Strs: sv(ses.db.collation) else: Null)
      else: Null))
  of "SERVERPROPERTY": need 1; return f1(ty(tVariant), str(0), ses.serverProp(x.s[]))
  of "FULLTEXTSERVICEPROPERTY": return konstCE(iv(1), ty(tInt))
  of "DATABASEPROPERTYEX":
    return f2(ty(tVariant), str(0), str(1), (case y.s[].toLowerAscii
      of "status": (let q = findDb(x.s[]); (if q == nil: Null else: sv(if q.restaure == "": "ONLINE" elif q.restaure == "!": "SUSPECT" else: "RESTORING")))
      of "collation": sv(ses.db.collation)
      of "recovery": (let q = findDb(x.s[]); (if q == nil: Null else: sv(["SIMPLE", "FULL", "BULK_LOGGED"][q.modele])))
      of "updateability": sv("READ_WRITE")
      of "useraccess": sv("MULTI_USER")
      of "version": iv(904)
      of "edition": sv("Express")
      else: iv(0)))
  of "CONNECTIONPROPERTY": return f1(ty(tVariant), str(0), (case x.s[].toLowerAscii
      of "net_transport": sv("TCP")
      of "protocol_type": sv("TSQL")
      of "auth_scheme": sv("SQL")
      of "client_net_address": sv(if ses.adresse == "": "127.0.0.1" else: ses.adresse)
      of "local_tcp_port": iv(srv.cfg.port)
      of "physical_net_transport": sv("TCP")
      else: Null))
  of "COL_NAME": need 2; return f2(ty(tNVarchar, 128), int1(0), int1(1), ((for o in ses.db.objs.values: (if o.id == x.i and o.tbl != nil and y.i >= 1 and y.i <= o.tbl.cols.len: return sv(o.tbl.cols[y.i-1].name))); Null))
  of "COL_LENGTH":
    need 2
    return f2(ty(tSmall), str(0), str(1), (let t = ses.findTbl(nomDe(x.s[])); (if t == nil: return Null); let i = t.colIdx(y.s[]); if i < 0: Null else: iv(t.cols[i].typ.maxLen)))
  of "OBJECTPROPERTY", "OBJECTPROPERTYEX":
    if n == "OBJECTPROPERTYEX" and e.a.len == 2 and e.a[1].k == ekLit and ciEq(e.a[1].val.s[], "BaseType"):
      return f1(ty(tVariant), int1(0), (block:
        for o in ses.db.objs.values:
          if o.id == x.i:
            var b = o
            if o.k == oSyn: b = (try: ses.findObj(@[o.schema, o.name]) except SqlErr: nil)
            return (if b == nil: Null else: sv(objType(b)[0]).marquer(ty(tChar, 2)))
        Null))
    return f2(ty(tInt), int1(0), str(1), ((for o in ses.db.objs.values: (if o.id == x.i: return iv(int(case y.s[].toLowerAscii
      of "istable", "isusertable": o.k == oTable
      of "isencrypted": o.chiffre
      of "isview": o.k == oView
      of "isprocedure": o.k == oProc
      of "istrigger": o.k == oTrig
      of "isinlinefunction": o.k == oFunc and o.st.s == "IF"
      of "istablefunction": o.k == oFunc and o.st.s notin ["FN", "IF"]
      of "isansinullson", "isquotedidenton", "execisansinullson", "execisquotedidenton": o.k in {oProc, oFunc, oTrig, oView, oTable}
      of "execisaftertrigger": o.k == oTrig and o.st.s == "AFTER"
      of "execisinsteadoftrigger": o.k == oTrig and o.st.s == "INSTEAD"
      of "execistriggerdisabled": o.disabled
      of "tablehasprimarykey": o.k == oTable and o.tbl.ixs.anyIt(it.pk)
      of "tablehasindex": o.k == oTable and o.tbl.ixs.len > 0
      of "tablehasclustindex": o.k == oTable and o.tbl.ixs.anyIt(it.clustered)
      of "tablehasforeignkey": o.k == oTable and o.tbl.fks.len > 0
      of "tablehascheckcnst": o.k == oTable and o.tbl.checks.len > 0
      of "tablehasdefaultcnst": o.k == oTable and o.tbl.cols.anyIt(it.def != nil and not it.computed)
      of "tablehastimestamp": o.k == oTable and o.tbl.cols.anyIt(it.typ.id == tTimestamp)
      of "tablehasactivefulltextindex": o.k == oTable and o.tbl.ftCols.len > 0
      of "istabletype": o.k == oType and o.tbl != nil
      of "isscalarfunction": o.k == oFunc and o.st.s == "FN"
      of "tablehasidentity": (o.k == oTable and (block:
        var r = false
        for c in o.tbl.cols: (if c.identity: r = true)
        r))
      else: false)))); Null))
  of "COLUMNPROPERTY":
    need 3
    return f3(ty(tInt), int1(0), str(1), str(2), ((for o in ses.db.objs.values: (if o.id == x.i and o.tbl != nil: (let i = o.tbl.colIdx(y.s[]); (if i >= 0: (let q = o.tbl.cols[i]; return iv(case z.s[].toLowerAscii
      of "isidentity": q.identity.int
      of "iscomputed": q.computed.int
      of "allowsnull": q.nullable.int
      of "columnid": i + 1
      of "precision": q.typ.prec
      of "scale": q.typ.scale
      else: 0)))))); Null))
  of "TYPE_NAME": return f1(ty(tNVarchar, 128), int1(0), ((if x.i == 108: return sv("numeric")); (for t in Tid: (if sysTypeId(t) == x.i: return sv(ty(t).baseName))); Null))
  of "TYPE_ID": return f1(ty(tInt), str(0), ((for t in Tid: (if ty(t).baseName.ciEq(x.s[]): return iv(sysTypeId(t)))); (let o = ses.findObj(@["$type", x.s[]]); if o != nil: iv(o.id) else: Null)))
  of "SCOPE_IDENTITY": return k0(ty(tDec, 1, 38, 0), proc(): Value = (if ses.frame.identity.isNull: Null else: dv(decOf(ses.frame.identity.i))))
  of "IDENT_CURRENT", "IDENT_SEED", "IDENT_INCR":
    return f1(ty(tDec, 1, 38, 0), str(0), (let t = ses.findTbl(nomDe(x.s[])); (if t == nil: return Null); (for c in t.cols: (if c.identity: return dv(decOf(if n == "IDENT_SEED": c.seed elif n == "IDENT_INCR": c.incr elif t.idUsed: t.lastId else: c.seed)))); Null))
  of "ERROR_NUMBER": return k0(ty(tInt), proc(): Value = ses.errOr(proc(e: SqlErr): Value = iv(e.num)))
  of "ERROR_MESSAGE": return k0(ty(tNVarchar, 4000), proc(): Value = ses.errOr(proc(e: SqlErr): Value = sv(e.msg)))
  of "ERROR_SEVERITY": return k0(ty(tInt), proc(): Value = ses.errOr(proc(e: SqlErr): Value = iv(e.sev)))
  of "ERROR_STATE": return k0(ty(tInt), proc(): Value = ses.errOr(proc(e: SqlErr): Value = iv(e.state)))
  of "ERROR_LINE": return k0(ty(tInt), proc(): Value = ses.errOr(proc(e: SqlErr): Value = iv(e.line)))
  of "ERROR_PROCEDURE": return k0(ty(tNVarchar, 128), proc(): Value = ses.errOr(proc(e: SqlErr): Value = (if e.procName == "": Null else: sv(e.procName))))
  of "XACT_STATE": return k0(ty(tSmall), proc(): Value = iv(if ses.tran == 0: 0 elif ses.doomed: -1 else: 1))
  of "TRIGGER_NESTLEVEL": return k0(ty(tInt), proc(): Value = (var k = 0; var f = ses.frame; (while f != nil: ((if f.trig: inc k); f = f.parent)); iv(k)))
  of "UPDATE":
    let c0 = lc(e.a[0].parts[^1])
    return k0(ty(tBit), proc(): Value = bv(c0 in ses.frame.updCols))
  of "PARSENAME": need 2; return f2(ty(tNVarchar, 128), str(0), int1(1), (let p = x.s[].morceauxNom; if y.i < 1 or y.i > p.len or p.len > 4 or p[p.len - y.i.int] == "": Null else: sv(p[p.len - y.i.int])))
  of "ISJSON":
    let g = e.op
    if g notin ["", "VALUE", "ARRAY", "OBJECT", "SCALAR"]: raise err(102, "Incorrect syntax near '" & g & "'.", 15)
    return f1(ty(tInt), str(0), (try: (let j = parseJson(x.s[]); iv(int(case g
      of "": j.kind in {JObject, JArray}
      of "VALUE": true
      of "ARRAY": j.kind == JArray
      of "OBJECT": j.kind == JObject
      else: j.kind in {JInt, JFloat, JString}))) except CatchableError: iv(0)))
  of "JSON_VALUE":
    need 1, 2
    let g = if a.len > 1: str(1) else: konstCE(sv("$"), vm).f
    return f2(ty(tNVarchar, 4000), str(0), g, (let j = jget(jparse(x.s[]), y.s[]); if j == nil or j.kind in {JNull, JObject, JArray}: Null else: sv(jscalar(j))))
  of "JSON_QUERY":
    need 1, 2
    let g = if a.len > 1: str(1) else: konstCE(sv("$"), vm).f
    if e.op == "\1enveloppe": return f2(vm, str(0), g, (block:
      let l = jtous(jparse(x.s[]), y.s[])
      if l.len == 0: Null else: sv("[" & l.mapIt(jraw(it)).join(",") & "]")))
    return f2((if a[0].t.id == tJson: ty(tJson) else: vm), str(0), g, (if y.s[] == "$": x else: (let j = jget(jparse(x.s[]), y.s[]); if j == nil or j.kind notin {JObject, JArray}: Null else: sv(jraw(j)))))
  of "JSON_MODIFY":
    need 3
    let g = a[2].f
    let t = a[2].t
    let isJ = e.a[2].k == ekFunc and e.a[2].s in ["JSON_QUERY", "JSON_MODIFY", "JSON_OBJECT", "JSON_ARRAY", "$JSONAGG"] or t.id == tJson
    return f2(vm, str(0), str(1), (
      let j = jparse(x.s[])
      let v = g(c)
      let nv = if v.isNull: newJNull() elif isJ: jparse(v.s[]) elif t.id == tBit: %(v.i != 0) elif t.id in Ints: %v.i elif t.id in Nums: parseJson(toStr(v, t)) else: %toStr(v, t)
      let strictP = y.s[].toLowerAscii.startsWith("strict ")
      jset(j, y.s[], nv, y.s[].toLowerAscii.startsWith("append "), v.isNull and not strictP)
      sv(jraw(j))))
  of "CONTAINS", "FREETEXT":
    var fs: seq[Fn]
    for i in 0 ..< e.a.len - 1:
      if e.a[i].k == ekStar or (e.a[i].k == ekCol and e.a[i].parts[^1] == "*"):
        for c in sc.cols:
          if c.typ.id in Strs and not c.hidden and c.tbl != nil and lc(c.name) in c.tbl.ftCols: fs.add s.compile(Expr(k: ekCol, parts: @[c.alias, c.name]), sc).f
      else:
        let r = sc.resolveCol(e.a[i].parts)
        if r.lvl >= 0 and r.c.tbl != nil and lc(r.c.name) notin r.c.tbl.ftCols: raise err(7601, "Cannot use a CONTAINS or FREETEXT predicate on column '" & r.c.name & "' because it is not full-text indexed.")
        fs.add s.compile(e.a[i], sc).f
    let g = s.compile(e.a[^1], sc).f
    let free = n == "FREETEXT"
    var (tb, cs) = (Tbl(nil), newSeq[int]())
    for x in e.a[0 ..< ^1]:
      if x.k == ekCol and x.parts[^1] != "*": (let r = sc.resolveCol(x.parts, strict = false); (if r.c.tbl != nil: (tb = r.c.tbl; cs.add tb.colIdx(r.c.name))))
      else: (for y in sc.cols: (if y.tbl != nil and y.tbl.ftCols.len > 0: tb = y.tbl))
    let lg = languesFt(tb, cs, e.op)
    return CE(t: ty(tBit), f: proc(c: Ctx): Value =
      var t: seq[string]
      for f in fs: (let x = f(c); (if not x.isNull: t.add x.s[]))
      bv(ftMatch(t, g(c).s[], free, lg)))
  of "CURSOR_STATUS": return konstCE(iv(-3), ty(tSmall))
  of "FORMATMESSAGE":
    var fs: seq[Fn]
    for i in 0 ..< a.len: fs.add a[i].f
    return CE(t: ty(tNVarchar, 4000), nullable: true, f: proc(c: Ctx): Value =
      var v: seq[Value]
      for f in fs: v.add f(c)
      if v[0].isNull: Null else: sv(fmtMsg(v[0].s[], v[1..^1])))
  of "SESSION_CONTEXT": need 1; return f1(ty(tVariant), str(0), (if x.s[] in ses.ctxSess: ses.ctxSess[x.s[]].v else: Null))
  of "EVENTDATA": return k0(ty(tXml), proc(): Value = (if ses.frame != nil and ses.frame.evenement != "": sv(ses.frame.evenement) else: Null))
  of "CONTEXT_INFO": return k0(ty(tVarbinary, 128), proc(): Value = (if "\0context_info" in ses.ctxSess: ses.ctxSess["\0context_info"].v else: Null))
  of "PERMISSIONS": return konstCE(iv(-1), ty(tInt))
  of "STATS_DATE": return konstCE(Null, ty(tDateTime))
  of "FILEPROPERTY":
    need 2
    let quoi = str(1)
    return f1(ty(tInt), str(0), (block:
      let p = quoi(c)
      let journal = ciEq(x.s[], ses.db.name & "_log")
      if p.isNull or not journal and not ciEq(x.s[], ses.db.name): Null
      else:
        case p.s[].toUpperAscii
        of "ISREADONLY": iv(0)
        of "ISPRIMARYFILE": iv(int(not journal))
        of "ISLOGFILE": iv(int(journal))
        of "SPACEUSED":
          var n = 0
          if not journal: (for o in ses.db.objs.values: (if o.k == oTable and o.tbl != nil: n += o.tbl.pages(o.tbl.live)))
          iv(n)
        else: Null))
  of "FILE_NAME", "FILEGROUP_NAME": (if n == "FILEGROUP_NAME": return f1(ty(tNVarchar, 128), int1(0), (if x.i == 1: sv("PRIMARY") else: Null))); return f1(ty(tNVarchar, 128), int1(0), (if x.i == 1: sv(ses.db.name) elif x.i == 2: sv(ses.db.name & "_log") else: Null))
  of "INDEXPROPERTY":
    need 3
    return f3(ty(tInt), int1(0), str(1), str(2), (block:
      for o in ses.db.objs.values:
        if o.id == x.i and o.tbl != nil:
          for i in o.tbl.ixs:
            if ciEq(i.name, y.s[]):
              return iv(case z.s[].toLowerAscii
                of "isclustered": i.clustered.int
                of "isunique": i.unique.int
                of "indexid": i.id
                of "isdisabled": i.disabled.int
                of "iscolumnstore": i.column.int
                of "indexdepth": 1
                of "indexfillfactor", "ispadindex", "isautostatistics", "isstatistics", "ishypothetical", "isfulltextkey", "ispagelockdisallowed", "isrowlockdisallowed": 0
                else: return Null)
      Null))
  of "TYPEPROPERTY":
    need 2
    return f2(ty(tInt), str(0), str(1), (block:
      let nt = nomDe(x.s[])[^1]
      var t = ty(tNull)
      for q in Tid: (if q notin {tNull, tTable, tCursor} and ty(q, ord(q != tDec)).baseName.ciEq(nt): t = ty(q, (if q in {tNVarchar, tNChar}: 4000 elif q in {tVarchar, tChar, tVarbinary, tBinary}: 8000 else: 0)))
      if t.id == tNull:
        let o = ses.db.objs.getOrDefault("$type." & lc(nt))
        if o != nil: t = o.typ elif nt.ciEq("sysname"): t = ty(tNVarchar, 128) elif nt.ciEq("numeric"): t = ty(tDec, 0, 38, 38) else: return Null
      case y.s[].toLowerAscii
      of "precision": iv(if t.id in Strs + Bins: t.len elif t.id == tDec: 38 else: precSys(t))
      of "scale": (if t.id in Strs + Bins: Null else: iv(echSys(t)))
      of "allowsnull": iv(ord(not nt.ciEq("sysname")))
      of "ownerid": iv(1)
      of "usesansitrim": (if t.id in Strs + Bins: iv(1) else: Null)
      else: Null))
  else: raise err(195, "'" & e.parts.join(".") & "' is not a recognized built-in function name.", 15)
