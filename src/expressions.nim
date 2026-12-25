# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- expressions : résolution, typage, compilation en fermetures ----
const PrecT = [tVariant, tXml, tDTO, tDateTime2, tDateTime, tSmallDT, tDate, tTime, tFloat, tReal, tDec, tMoney, tSmallMoney, tBig, tInt, tSmall, tTiny, tBit,
  tNText, tText, tImage, tTimestamp, tGuid, tNVarchar, tNChar, tVarchar, tChar, tVarbinary, tBinary, tNull]
proc rk(t: Tid): int = (let i = PrecT.find(t); if i < 0: 99 else: i)
proc asDec(t: SqlType): SqlType =
  case t.id
  of tDec, tMoney, tSmallMoney: ty(tDec, 0, t.prec, t.scale)
  of tBig: ty(tDec, 0, 19, 0)
  of tInt, tNull: ty(tDec, 0, 10, 0)
  of tSmall: ty(tDec, 0, 5, 0)
  of tTiny: ty(tDec, 0, 3, 0)
  of tBit: ty(tDec, 0, 1, 0)
  else: ty(tDec, 0, 38, 6)
proc common*(a, b: SqlType): SqlType =
  if a.id == tNull: return b
  if b.id == tNull: return a
  if a == b: return a
  let w = if rk(a.id) <= rk(b.id): a else: b
  result = w
  if a.id in Strs and b.id in Strs:
    result = ty((if a.id in NStrs or b.id in NStrs: tNVarchar else: tVarchar), (if a.len < 0 or b.len < 0: -1 else: max(a.len, b.len)))
    if tXml in {a.id, b.id}: result = ty(tXml)
  elif w.id == tDec:
    let (x, y) = (asDec(a), asDec(b))
    let s = max(x.scale, y.scale)
    result = ty(tDec, 0, min(38, max(x.prec - x.scale, y.prec - y.scale) + s), s)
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
proc lire(o: Oper, c: Ctx, t: var Value): ptr Value {.inline.} =
  case o.k
  of 1: addr c.cur[o.l][][o.i]
  of 2: unsafeAddr o.v
  of 3: addr o.b.v
  else: (t = o.f(c); addr t)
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
proc castCE*(s: Sess, a: CE, t: SqlType, style = 0, tryIt = false): CE =
  result = CE(t: t, nullable: a.nullable or tryIt, konst: a.konst)
  let (f, ft, oa) = (a.f, a.t, oper(a))
  if a.konst and not tryIt:
    try: return konstCE(convertTo(f(nil), ft, t, style), t)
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
proc same(a, b: SqlType): bool = a.id == b.id and a.len == b.len and a.scale == b.scale and a.prec == b.prec
proc toT(s: Sess, a: CE, t: SqlType): CE =
  if a.t.id == tNull or same(a.t, t) or t.id in {tNull, tVariant}: (result = a; result.t = t) else: result = s.castCE(a, t)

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

const AggNames = toHashSet(["COUNT", "COUNT_BIG", "SUM", "AVG", "MIN", "MAX", "STRING_AGG", "STDEV", "STDEVP", "VAR", "VARP", "CHECKSUM_AGG", "GROUPING", "GROUPING_ID", "APPROX_COUNT_DISTINCT"])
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
proc decCap(p, sc: int): SqlType =
  if p <= 38: ty(tDec, 0, p, sc) else: ty(tDec, 0, 38, max(min(sc, 6), sc - (p - 38)))
proc arith(s: Sess, op: string, a0, b0: CE): CE =
  var (a, b) = (a0, b0)
  let (ca, cb) = (cls(a.t.id), cls(b.t.id))
  if op == "+" and (ca == 2 or ca == 0) and (cb == 2 or cb == 0) and (ca == 2 or cb == 2):
    let u = a.t.id in NStrs or b.t.id in NStrs
    let l = if a.t.len < 0 or b.t.len < 0: -1 else: min(a.t.len + b.t.len, (if u: 4000 else: 8000))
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
    return CE(t: ty(tVarbinary, (if a.t.len < 0 or b.t.len < 0: -1 else: a.t.len + b.t.len)), nullable: true, f: proc(c: Ctx): Value =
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
    return CE(f: fn, t: t, nullable: nul or op in ["/", "%"], konst: a.konst and b.konst)
  if t.id in {tFloat, tReal}:
    let (cf, cg) = (a.t.id notin {tFloat, tReal}, b.t.id notin {tFloat, tReal})
    let (ta, tb) = (a.t, b.t)
    let rl = t.id == tReal
    let o = op[0]
    return CE(t: t, nullable: nul or op == "/", konst: a.konst and b.konst, f: proc(c: Ctx): Value =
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
      if e.konst and e.t.id == tInt:
        let v = e.f(nil)
        if v.kind == vInt: return ty(tDec, 0, max(1, ($abs(v.i)).len), 0)
      asDec(e.t)
    let (x, y) = (dt(a), dt(b))
    let money = t.id in {tMoney, tSmallMoney}
    let rt = if money: t else: (case op
      of "+", "-": decCap(max(x.prec - x.scale, y.prec - y.scale) + max(x.scale, y.scale) + 1, max(x.scale, y.scale))
      of "*": decCap(x.prec + y.prec + 1, x.scale + y.scale)
      of "/": decCap(x.prec - x.scale + y.scale + max(6, x.scale + y.prec + 1), max(6, x.scale + y.prec + 1))
      else: ty(tDec, 0, min(x.prec - x.scale, y.prec - y.scale) + max(x.scale, y.scale), max(x.scale, y.scale)))
    let sc = rt.scale
    let o = op[0]
    let pmax = rt.prec
    let (oa, ob) = (oper(a), oper(b))
    return CE(t: rt, nullable: nul or op == "/", konst: a.konst and b.konst, f: proc(c: Ctx): Value =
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
proc cmpCE(s: Sess, op: string, a0, b0: CE, ea: Expr = nil, eb: Expr = nil): CE =
  let (a, b) = s.unify(a0, b0, ea, eb)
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
proc isTrue*(v: Value): bool {.inline.} = v.kind == vInt and v.i != 0

# ---- sous-requêtes, mémorisées selon les valeurs externes utilisées ----
proc deepCols(q: Select, f: proc(e: Expr)) 
proc deepExpr(e: Expr, f: proc(e: Expr)) =
  walk(e, proc(x: Expr): bool =
    if x.k == ekCol or x.k == ekStar: f(x)
    if x.sel != nil: deepCols(x.sel, f)
    true)
proc deepSrc(t: Src, f: proc(e: Expr)) =
  if t == nil: return
  deepSrc(t.l, f); deepSrc(t.r, f)
  deepExpr(t.on, f); deepExpr(t.meth, f); deepExpr(t.agg, f)
  for a in t.args: deepExpr(a, f)
  for r in t.rows: (for x in r: deepExpr(x, f))
  if t.forCol != "": f(Expr(k: ekCol, parts: @[t.forCol]))
  if t.sel != nil: deepCols(t.sel, f)
proc deepCols(q: Select, f: proc(e: Expr)) =
  if q == nil: return
  deepCols(q.l, f); deepCols(q.r, f)
  for c in q.ctes: deepCols(c.sel, f)
  for i in q.items: deepExpr(i.e, f)
  for t in q.frm: deepSrc(t, f)
  deepExpr(q.where, f); deepExpr(q.having, f); deepExpr(q.top, f); deepExpr(q.offset, f); deepExpr(q.fetch, f)
  for g in q.group: deepExpr(g, f)
  for g in q.groupSets: (for x in g: deepExpr(x, f))
  for o in q.ord: deepExpr(o.e, f)
type SubRes = ref object
  rel: Rel
  set: HashSet[Key]
  hasNull: bool
proc subPlan(s: Sess, q: Select, sc: Scope, wantSet: bool): proc(c: Ctx): SubRes =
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
      if n != nil: n.outp += r.rel.rows.len; n.detail = (if outs.len > 0: "corrélée, une exécution par combinaison de valeurs" else: "non corrélée")
    if wantSet:
      for x in r.rel.rows: (if x[0].isNull: r.hasNull = true else: r.set.incl key(@[x[0]]))
    if memo.len < lim: memo[kk] = r
    r

proc compFunc(s: Sess, e: Expr, sc: Scope): CE
proc nz(s: string): string = s
proc compile*(s: Sess, e: Expr, sc: Scope): CE =
  if sc != nil and sc.slots.len > 0 and e.k notin {ekLit, ekVar, ekCol}:
    let k = s.canon(e, sc)
    if k in sc.slots:
      let (i, l) = (sc.slots[k].i, sc.level)
      return CE(t: sc.slots[k].t, nullable: true, niv: l, col: i + 1, f: proc(c: Ctx): Value = c.cur[l][][i])
  case e.k
  of ekLit: return konstCE(e.val, e.typ)
  of ekVar:
    if e.s.startsWith("@@"): return s.compFunc(e, sc)
    let b = s.findVar(e.s)
    return CE(t: b.t, nullable: true, bx: b, f: proc(c: Ctx): Value = b.v)
  of ekCol:
    let r = (if sc == nil: (lvl: -1, idx: -1, c: RCol()) else: sc.resolveCol(e.parts))
    if r.lvl < 0:
      if e.parts.len == 1: raise err(207, "Invalid column name '" & e.parts[0] & "'.")
      raise err(4104, "The multi-part identifier \"" & e.parts.join(".") & "\" could not be bound.")
    let (l, i) = (r.lvl, r.idx)
    return CE(t: r.c.typ, nullable: r.c.nullable, niv: l, col: i + 1, f: proc(c: Ctx): Value = c.cur[l][][i])
  of ekStar: raise err(102, "Incorrect syntax near '*'.", 15)
  of ekSlot: raise err(156, "Incorrect syntax near the keyword 'DEFAULT'.", 15)
  of ekBin:
    let (a, b) = (s.compile(e.a[0], sc), s.compile(e.a[1], sc))
    if e.op in ["=", "<>", "<", ">", "<=", ">=", "<=>", "<!>"]: return s.cmpCE(e.op, a, b, e.a[0], e.a[1])
    return s.arith(e.op, a, b)
  of ekUn:
    let a = s.compile(e.a[0], sc)
    if e.op == "-": return s.arith("-", konstCE(iv(0), (if a.t.id in Ints: a.t else: ty(tInt))), a)
    let f = a.f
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
    let oa = oper(s.toT(s.compile(e.a[0], sc), vs))
    let ob = oper(s.toT(s.compile(e.a[1], sc), vs))
    let h = if e.a.len > 2: s.compile(e.a[2], sc).f else: nil
    let n = e.neg
    return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value =
      var t1, t2: Value
      let x = oa.lire(c, t1)
      let y = ob.lire(c, t2)
      if x[].isNull or y[].isNull: return Null
      var es = Rune(0)
      if h != nil: es = h(c).s[].runeAt(0)
      bv(likeMatch(x.s[], y.s[], es, h != nil) != n))
  of ekInList:
    let x = s.compile(e.a[0], sc)
    var t = x.t
    var items: seq[CE]
    for i in 1 ..< e.a.len: items.add s.compile(e.a[i], sc)
    let n = e.neg
    var allK = items.len > 3
    for i in items: (if not i.konst or cls(i.t.id) != cls(x.t.id): allK = false)
    if allK:
      var hs: HashSet[Key]
      var hn = false
      for i in items: (let v = i.f(nil); (if v.isNull: hn = true else: hs.incl key(@[v])))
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
    let p = s.subPlan(e.sel, sc, true)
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
    if not e.sel.existe: e.sel.existe = true
    let p = s.subPlan(e.sel, sc, false)
    return CE(t: ty(tBit), f: proc(c: Ctx): Value = bv(p(c).rel.rows.len > 0))
  of ekSub:
    let p = s.subPlan(e.sel, sc, false)
    # le type vient d'une exécution à vide si possible
    var t = ty(tVariant)
    let desc = s.describe(e.sel, sc)
    if desc.len > 0: t = desc[0].typ
    if desc.len > 1: raise err(116, "Only one expression can be specified in the select list when the subquery is not introduced with EXISTS.")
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
      vs.add s.compile(e.a[i+1], sc); t = common(t, vs[^1].t); i += 2
    var el = konstCE(Null, ty(tNull))
    if i < e.a.len: el = s.compile(e.a[i], sc); t = common(t, el.t)
    var fc, fv0: seq[Fn]
    var nul = el.nullable
    for k in 0 ..< cs.len: fc.add cs[k].f; fv0.add s.toT(vs[k], t).f; nul = nul or vs[k].nullable
    let fe = s.toT(el, t).f
    return CE(t: t, nullable: nul, f: proc(c: Ctx): Value =
      for k in 0 ..< fc.len: (if fc[k](c).isTrue: return fv0[k](c))
      fe(c))
  of ekCast:
    var t = e.typ
    if t.id == tNull and e.parts.len > 0: t = s.userType(e.parts)
    let a = s.compile(e.a[0], sc)
    var st = 0
    if e.a.len > 1: st = s.compile(e.a[1], sc).f(newCtx(s)).i.int
    return s.castCE(a, t, st, e.op.startsWith("TRY"))
  of ekMethod:
    let a = s.compile(e.a[0], sc)
    let f = a.f
    let arg = s.compile(e.a[1], sc).f(newCtx(s)).s[]
    case e.s
    of "value":
      let t = parseType(s.compile(e.a[2], sc).f(newCtx(s)).s[])
      return CE(t: t, nullable: true, f: proc(c: Ctx): Value =
        let x = f(c)
        if x.isNull: return Null
        let r = xsel(@[xparse(x.s[])], arg)
        if r.len == 0: Null else: convertTo(sv(if r[0].attr: r[0].s else: xtext(r[0].n)), ty(tNVarchar, -1), t))
    of "exist":
      return CE(t: ty(tBit), nullable: true, f: proc(c: Ctx): Value = (let x = f(c); if x.isNull: Null else: bv(xsel(@[xparse(x.s[])], arg).len > 0)))
    of "query":
      return CE(t: ty(tXml), nullable: true, f: proc(c: Ctx): Value =
        let x = f(c)
        if x.isNull: return Null
        var o = ""
        for r in xsel(@[xparse(x.s[])], arg): o.add (if r.attr: xesc(r.s) else: xmlOut(r.n))
        sv(o))
    else: raise err(50000, "Méthode XML ." & e.s & "() non prise en charge ici.")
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
proc serverProp(s: Sess, p: string): Value =
  case p.toLowerAscii
  of "productversion": sv(srv.cfg.version)
  of "productlevel": sv("RTM")
  of "edition": sv("AGPL-3.0-only (64-bit)")
  of "engineedition": iv(4)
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
proc compFunc(s: Sess, e: Expr, sc: Scope): CE =
  let ses = s
  let n = e.s.toUpperAscii
  let nv = ty(tNVarchar, 4000)
  let vm = ty(tNVarchar, -1)
  proc k0(t: SqlType, f: proc(): Value): CE = CE(t: t, nullable: true, f: proc(c: Ctx): Value = f())
  if e.k == ekVar:
    case n
    of "@@ROWCOUNT": return k0(ty(tInt), proc(): Value = iv(ses.rowcount))
    of "@@ERROR": return k0(ty(tInt), proc(): Value = iv(ses.lastErr))
    of "@@TRANCOUNT": return k0(ty(tInt), proc(): Value = iv(ses.tran))
    of "@@IDENTITY": return k0(ty(tDec, 0, 38, 0), proc(): Value = (if ses.derniereId.isNull: Null else: dv(decOf(ses.derniereId.i))))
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
    return k0(o.typ, proc(): Value =
      if o.used: o.cur += o.inc
      else:
        o.cur = o.start
        o.used = true
      if o.cur > o.mx or o.cur < o.mn:
        if not o.cycle: raise err(11728, "The sequence object '" & o.name & "' has reached its minimum or maximum value. Restart the sequence object to allow new values to be generated.")
        o.cur = (if o.inc > 0: o.mn else: o.mx)
      ses.wal.wObj(ses.resolve(e.parts).db, o)
      iv(o.cur))
  if e.parts.len == 2 and e.parts[0].toUpperAscii == "$PARTITION":
    let o = s.findObj(@[e.parts[1]])
    let ko = if o == nil: s.db.objs.getOrDefault("$pf." & lc(e.parts[1])) else: o
    if ko == nil or ko.k != oPF: raise err(208, "Invalid object name '" & e.parts[1] & "'.")
    let f = s.toT(s.compile(e.a[0], sc), ko.typ).f
    return CE(t: ty(tInt), f: proc(c: Ctx): Value = iv(partNo(ko, f(c))))
  if e.parts.len > 1:
    let o = s.findObj(e.parts)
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
    return CE(t: o.st.ret, nullable: true, f: proc(c: Ctx): Value =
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
    var t = ty(tNull)
    for x in a: t = common(t, x.t)
    var fs: seq[Fn]
    for x in a: fs.add s.toT(x, t).f
    return CE(t: t, nullable: true, f: proc(c: Ctx): Value =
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
    let t = common(a[1].t, a[2].t)
    let (f, g, h) = (a[0].f, s.toT(a[1], t).f, s.toT(a[2], t).f)
    return CE(t: t, nullable: true, f: proc(c: Ctx): Value = (if f(c).isTrue: g(c) else: h(c)))
  of "CHOOSE":
    var t = ty(tNull)
    for i in 1 ..< a.len: t = common(t, a[i].t)
    var fs: seq[Fn]
    for i in 1 ..< a.len: fs.add s.toT(a[i], t).f
    let f = int1(0)
    return CE(t: t, nullable: true, f: proc(c: Ctx): Value = (let x = f(c); if x.isNull or x.i < 1 or x.i > fs.len: Null else: fs[x.i-1](c)))
  of "LEN": need 1; return f1(ty(if a[0].t.len < 0: tBig else: tInt), str(0), iv(charLen(trimEnd(x.s[]))))
  of "DATALENGTH":
    need 1
    let t = a[0].t
    return f1(ty(tInt), a[0].f, (if x.kind == vStr: iv(if t.id in NStrs: x.s[].runeLen * 2 else: charLen(x.s[])) elif x.kind == vBin: iv(x.s[].len) else: iv(t.maxLen)))
  of "LEFT": need 2; return f2(st(0), str(0), int1(1), (if y.i < 0: raise err(536, "Invalid length parameter passed to the left function."); sv(sub(x.s[], 1, y.i.int))))
  of "RIGHT": need 2; return f2(st(0), str(0), int1(1), (if y.i < 0: raise err(536, "Invalid length parameter passed to the right function."); (let l = charLen(x.s[]); sv(sub(x.s[], max(1, l - y.i.int + 1), y.i.int)))))
  of "SUBSTRING":
    need 3
    if a[0].t.id in Bins: return f3(a[0].t, a[0].f, int1(1), int1(2), (let p = max(0, y.i.int - 1); binv(if p >= x.s[].len: "" else: x.s[][p ..< min(x.s[].len, p + z.i.int)])))
    return f3(st(0), str(0), int1(1), int1(2), (if z.i < 0: raise err(537, "Invalid length parameter passed to the LEFT or SUBSTRING function."); sv(sub(x.s[], y.i.int, min(z.i, 1 shl 40).int))))
  of "CHARINDEX":
    need 2, 3
    let g = if a.len > 2: int1(2) else: konstCE(iv(1), ty(tInt)).f
    return f3(ty(if a[1].t.len < 0: tBig else: tInt), str(0), str(1), g, (
      let hay = unicode.toLower(y.s[])
      let ndl = unicode.toLower(x.s[])
      let p0 = max(1, z.i.int)
      let bst = (if p0 == 1: 0 elif p0 > charLen(hay): hay.len else: runeOffset(hay, p0 - 1))
      let p = (if ndl == "": -1 else: hay.find(ndl, bst))
      iv(if p < 0: 0 else: charLen(hay[0 ..< p]) + 1)))
  of "PATINDEX":
    need 2
    return f2(ty(tInt), str(0), str(1), (
      var pt = x.s[]
      let lead = pt.startsWith("%")
      if lead: pt = pt[1..^1]
      let r = y.s[].toRunes
      var res = 0
      for i in 0 .. (if lead: r.len else: 0):
        if likeMatch($r[i .. ^1], pt, Rune(0), false): (res = i + 1; break)
      iv(res)))
  of "REPLACE":
    need 3
    return f3(ty((if a[0].t.id in NStrs or a[1].t.id in NStrs or a[2].t.id in NStrs: tNVarchar else: tVarchar), (if a[0].t.len < 0: -1 elif a[0].t.id in NStrs: 4000 else: 8000)), str(0), str(1), str(2), (
      if y.s[] == "": return x
      let low = unicode.toLower(x.s[])
      let nd = unicode.toLower(y.s[])
      if low.len != x.s[].len: return sv(x.s[].replace(y.s[], z.s[]))
      var o = ""
      var i = 0
      while true:
        let p = low.find(nd, i)
        if p < 0: break
        o.add x.s[][i ..< p]; o.add z.s[]; i = p + nd.len
      o.add x.s[][i .. ^1]
      sv(o)))
  of "REPLICATE": need 2; return f2(ty(st(0).id, (if a[0].t.len < 0: -1 else: 8000)), str(0), int1(1), (if y.i < 0: Null else: sv(x.s[].repeat(y.i.int))))
  of "REVERSE": need 1; return f1(st(0), str(0), sv(unicode.reversed(x.s[])))
  of "LTRIM": need 1; return f1(st(0), str(0), sv(x.s[].strip(trailing = false, chars = {' '})))
  of "RTRIM": need 1; return f1(st(0), str(0), sv(trimEnd(x.s[])))
  of "TRIM":
    if a.len == 2: return f2(st(0), str(0), str(1), (var cs: seq[Rune]; (for r in runes(y.s[]): cs.add r); sv(unicode.strip(x.s[], runes = cs))))
    return f1(st(0), str(0), sv(x.s[].strip(chars = {' '})))
  of "UPPER": need 1; return f1(st(0), str(0), sv(unicode.toUpper(x.s[])))
  of "LOWER": need 1; return f1(st(0), str(0), sv(unicode.toLower(x.s[])))
  of "STUFF":
    need 4
    let g = str(3)
    let (f, h, k) = (str(0), int1(1), int1(2))
    return CE(t: ty(st(0).id, (if a[0].t.len < 0: -1 else: 8000)), nullable: true, f: proc(c: Ctx): Value =
      let (x, y, z) = (f(c), h(c), k(c))
      if x.isNull or y.isNull or z.isNull: return Null
      let w = g(c)
      let l = charLen(x.s[])
      if y.i < 1 or y.i > l or z.i < 0: return Null
      sv(sub(x.s[], 1, y.i.int - 1) & (if w.isNull: "" else: w.s[]) & sub(x.s[], y.i.int + z.i.int, l + 1)))
  of "SPACE": need 1; return f1(ty(tVarchar, 8000), int1(0), (if x.i < 0: Null else: sv(repeat(' ', x.i.int))))
  of "CHAR": need 1; return f1(ty(tChar, 1), int1(0), (if x.i < 0 or x.i > 255: Null else: sv($Rune(x.i.int))))
  of "NCHAR": need 1; return f1(ty(tNChar, 1), int1(0), (if x.i < 0 or x.i > 1114111: Null else: sv($Rune(x.i.int))))
  of "ASCII", "UNICODE": need 1; return f1(ty(tInt), str(0), (if x.s[] == "": Null else: iv(x.s[].runeAt(0).int)))
  of "STR":
    need 1, 3
    let (g, h) = ((if a.len > 1: int1(1) else: konstCE(iv(10), ty(tInt)).f), (if a.len > 2: int1(2) else: konstCE(iv(0), ty(tInt)).f))
    return f3(ty(tVarchar, 8000), num(0), g, h, (let r = $convertTo(x, ty(tFloat), ty(tDec, 0, 38, min(16, z.i.int))).d; sv(if r.len > y.i.int: (let q = r.split('.')[0]; if q.len <= y.i.int: r[0 ..< y.i.int] else: repeat('*', y.i.int)) else: align(r, y.i.int))))
  of "CONCAT", "CONCAT_WS":
    var fs: seq[Fn]
    var u = false
    for i in 0 ..< a.len: fs.add str(i); (if a[i].t.id in NStrs: u = true)
    let ws = n == "CONCAT_WS"
    return CE(t: ty((if u: tNVarchar else: tVarchar), (if u: 4000 else: 8000)), f: proc(c: Ctx): Value =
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
    return f3(st(0), str(0), str(1), str(2), (let p = y.s[].toRunes; let q = z.s[].toRunes; var o = ""; (for r in runes(x.s[]): (let i = p.find(r); o.add $(if i >= 0 and i < q.len: q[i] else: r))); sv(o)))
  of "STRING_ESCAPE": need 2; return f1(st(0), str(0), sv(jstr(x.s[])))
  of "FORMAT":
    need 2, 3
    let t = a[0].t
    let g = if a.len > 2: str(2) else: konstCE(sv(""), vm).f
    return f3(ty(tNVarchar, 4000), a[0].f, str(1), g, sv(ses.formatV(x, t, y.s[], z.s[])))
  of "ABS":
    need 1
    if a[0].t.id in Strs: a[0] = s.castCE(a[0], ty(tFloat))
    return f1(a[0].t, a[0].f, (case x.kind
      of vInt: iv(abs(x.i))
      of vFloat: fv(abs(x.f))
      of vDec: dv(Dec(hi: x.d.hi, lo: x.d.lo, scale: x.d.scale))
      else: x))
  of "SIGN": need 1; return f1(a[0].t, a[0].f, (let r = compare(x, iv(0)); convertTo(iv(r), ty(tInt), a[0].t)))
  of "CEILING", "FLOOR":
    need 1
    let up = n == "CEILING"
    let t = if a[0].t.id in Strs: ty(tFloat) else: a[0].t
    let rt = if t.id == tDec: ty(tDec, 0, t.prec, 0) else: t
    return f1(rt, s.toT(a[0], t).f, (case x.kind
      of vInt: x
      of vFloat: fv(if up: ceil(x.f) else: floor(x.f))
      of vDec:
        let r = x.d.rescale(0, trunc = true)
        let c0 = cmpDec(r, x.d)
        let q = if up and c0 < 0: addDec(r, decOf(1)) elif not up and c0 > 0: addDec(r, decOf(-1)) else: r
        dv(q.rescale(rt.scale))
      else: x))
  of "ROUND":
    need 2, 3
    let t = if a[0].t.id in Strs: ty(tFloat) elif a[0].t.id in {tTiny, tSmall}: ty(tInt) else: a[0].t
    let g = if a.len > 2: int1(2) else: konstCE(iv(0), ty(tInt)).f
    return f3(t, s.toT(a[0], t).f, int1(1), g, (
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
        elif p >= 0: (let r = dv(d.rescale(p, tr).rescale(d.scale)); if x.kind == vInt: iv(r.d.toInt) else: r)
        else:
          var sh = Dec(neg: d.neg, hi: d.hi, lo: d.lo, scale: d.scale - p)
          sh = sh.rescale(0, tr)
          var r = sh
          for _ in 1 .. -p: r = mulDec(r, decOf(10), 0)
          if x.kind == vInt: iv(r.toInt) else: dv(r.rescale(d.scale))
      else: x))
  of "POWER":
    need 2
    let t = if a[0].t.id in Strs: ty(tFloat) elif a[0].t.id in {tTiny, tSmall, tBit}: ty(tInt) else: a[0].t
    return f2(t, num(0), num(1), convertTo(fv(pow(x.f, y.f)), ty(tFloat), t))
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
  of "ACOS": need 1; return f1(ty(tFloat), num(0), fv(arccos(x.f)))
  of "ATAN": need 1; return f1(ty(tFloat), num(0), fv(arctan(x.f)))
  of "ATN2": need 2; return f2(ty(tFloat), num(0), num(1), fv(arctan2(x.f, y.f)))
  of "COT": need 1; return f1(ty(tFloat), num(0), fv(cot(x.f)))
  of "DEGREES": need 1; return f1(ty(tFloat), num(0), fv(radToDeg(x.f)))
  of "RADIANS": need 1; return f1(ty(tFloat), num(0), fv(degToRad(x.f)))
  of "PI": return konstCE(fv(PI), ty(tFloat))
  of "RAND":
    if a.len > 0: (let f = int1(0); return f1(ty(tFloat), f, (var r = initRand(x.i xor 0x5DEECE66D); fv(r.rand(1.0)))))
    let v = alea().rand(1.0)
    return CE(t: ty(tFloat), f: proc(c: Ctx): Value = fv(v))
  of "GETDATE", "CURRENT_TIMESTAMP": (let v = dtv(roundDatetime(nowTicks())); return CE(t: ty(tDateTime), f: proc(c: Ctx): Value = v))
  of "GETUTCDATE": (let v = dtv(roundDatetime(nowUtcTicks())); return CE(t: ty(tDateTime), f: proc(c: Ctx): Value = v))
  of "SYSDATETIME": (let v = dtv(nowTicks()); return CE(t: ty(tDateTime2, 0, 0, 7), f: proc(c: Ctx): Value = v))
  of "SYSUTCDATETIME": (let v = dtv(nowUtcTicks()); return CE(t: ty(tDateTime2, 0, 0, 7), f: proc(c: Ctx): Value = v))
  of "SYSDATETIMEOFFSET": (let v = Value(kind: vDto, i: nowUtcTicks(), aux: tzMinutes().int16); return CE(t: ty(tDTO, 0, 0, 7), f: proc(c: Ctx): Value = v))
  of "DATEADD", "DATEDIFF", "DATEDIFF_BIG", "DATEPART", "DATENAME", "DATETRUNC":
    let p = partOf(e.op)
    proc dt(i: int): CE = (if a[i].t.id in Dates: a[i] elif a[i].t.id in Strs: s.castCE(a[i], ty(tDateTime2, 0, 0, 7)) else: s.castCE(a[i], ty(tDateTime)))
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
        else: sv($ses.datePart(p, x.i))))
    return f1(dt(0).t, dt(0).f, (let (yy, mm, dd) = civil(x.i div TicksDay); dtv(case p
      of "year": mkTicks(yy, 1, 1)
      of "quarter": mkTicks(yy, (mm - 1) div 3 * 3 + 1, 1)
      of "month": mkTicks(yy, mm, 1)
      of "day": x.i div TicksDay * TicksDay
      of "hour": x.i div (3600 * TicksSec) * (3600 * TicksSec)
      else: x.i div (60 * TicksSec) * (60 * TicksSec))))
  of "YEAR", "MONTH", "DAY":
    need 1
    let p = n.toLowerAscii
    return f1(ty(tInt), (if a[0].t.id in Dates: a[0] else: s.castCE(a[0], ty(tDateTime))).f, iv(ses.datePart(p, x.i)))
  of "EOMONTH":
    need 1, 2
    let g = if a.len > 1: int1(1) else: konstCE(iv(0), ty(tInt)).f
    return f2(ty(tDate), s.toT(a[0], ty(tDate)).f, g, (let t = dateAdd(x.i, "month", y.i); let (yy, mm, dd) = civil(t div TicksDay); dtv(mkTicks(yy, mm, daysInMonth(yy, mm)))))
  of "DATEFROMPARTS": need 3; return f3(ty(tDate), int1(0), int1(1), int1(2), (if x.i < 1 or x.i > 9999 or y.i < 1 or y.i > 12 or z.i < 1 or z.i > daysInMonth(x.i.int, y.i.int): raise err(289, "Cannot construct data type date, some of the arguments have values which are not valid."); dtv(mkTicks(x.i.int, y.i.int, z.i.int))))
  of "DATETIMEFROMPARTS", "DATETIME2FROMPARTS", "SMALLDATETIMEFROMPARTS", "TIMEFROMPARTS":
    var fs: seq[Fn]
    for i in 0 ..< a.len: fs.add int1(i)
    let t = (case n
      of "DATETIMEFROMPARTS": ty(tDateTime)
      of "SMALLDATETIMEFROMPARTS": ty(tSmallDT)
      of "TIMEFROMPARTS": ty(tTime, 0, 0, 7)
      else: ty(tDateTime2, 0, 0, 7))
    return CE(t: t, nullable: true, f: proc(c: Ctx): Value =
      var v: seq[int]
      for f in fs: (let x = f(c); (if x.isNull: return Null); v.add x.i.int)
      if t.id == tTime: return dtv((v[0] * 3600 + v[1] * 60 + v[2]) * TicksSec)
      while v.len < 8: v.add 0
      if v[1] notin 1..12 or v[2] < 1 or v[2] > daysInMonth(v[0], v[1]): raise err(289, "Cannot construct data type " & t.baseName & ", some of the arguments have values which are not valid.")
      dtv(mkTicks(v[0], v[1], v[2], v[3], v[4], v[5], (if t.id == tDateTime: v[6].int64 * 10000 else: 0))))
  of "AT_TIME_ZONE", "SWITCHOFFSET", "TODATETIMEOFFSET":
    let t0 = a[0].t
    let g = str(1)
    return f2(ty(tDTO, 0, 0, 7), a[0].f, g, (
      var off = 0
      if y.s[].len > 0 and y.s[][0] in {'+', '-'}: discard parseDT("2000-01-01 00:00 " & y.s[], off)
      elif not y.s[].toUpperAscii.contains("UTC"):
        let ut = if x.kind == vDto: x.i else: x.i
        off = now().utcOffset div -60
        let z = fromUnix((ut - epochTicksP()) div TicksSec).local
        off = -(z.utcOffset div 60)
      if x.kind == vDto: Value(kind: vDto, i: x.i, aux: off.int16) else: Value(kind: vDto, i: x.i - off.int64 * 60 * TicksSec, aux: off.int16)))
  of "ISDATE": need 1; return f1(ty(tInt), str(0), (var o = 0; iv(int(parseDT(x.s[], o) >= 639905 * TicksDay))))
  of "ISNUMERIC":
    need 1
    let nu = a[0].t.id in Nums
    let f = a[0].f
    return CE(t: ty(tInt), f: proc(c: Ctx): Value =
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
    return CE(t: ty(tInt), f: proc(c: Ctx): Value =
      var r: Row
      for f in fs: r.add f(c)
      iv(cast[int32](uint32(hashRow(r) and 0xffffffff))))
  of "OBJECT_ID":
    need 1, 2
    return f1(ty(tInt), str(0), (
      var p = initParser(x.s[])
      let nm = try: p.qname except SqlErr: return Null
      if nm[^1].startsWith("#"): (let t = ses.findTemp(nm[^1]); return (if t == nil: Null else: iv(-t.id)))
      let o = ses.findObj(nm)
      if o == nil: Null else: iv(o.id)))
  of "OBJECT_NAME", "OBJECT_SCHEMA_NAME", "OBJECT_DEFINITION":
    return f1(ty(tNVarchar, (if n == "OBJECT_DEFINITION": -1 else: 128)), int1(0), (
      if x.i < 0: (for f in ses.tempsOf: (if f.id == -x.i: return sv(if n == "OBJECT_NAME": f.name elif n == "OBJECT_SCHEMA_NAME": "dbo" else: "")))
      for o in ses.db.objs.values:
        if o.id == x.i: return sv(if n == "OBJECT_NAME": o.name elif n == "OBJECT_SCHEMA_NAME": o.schema else: o.text)
      Null))
  of "DB_NAME": (if a.len == 0: return k0(ty(tNVarchar, 128), proc(): Value = sv(ses.db.name))); return f1(ty(tNVarchar, 128), int1(0), ((for d in srv.dbs.values: (if d.id == x.i: return sv(d.name))); Null))
  of "ORIGINAL_DB_NAME": return k0(ty(tNVarchar, 128), proc(): Value = sv(ses.db.name))
  of "DB_ID": (if a.len == 0: return k0(ty(tSmall), proc(): Value = iv(ses.db.id))); return f1(ty(tSmall), str(0), (let d = findDb(x.s[]); if d == nil: Null else: iv(d.id)))
  of "SCHEMA_NAME": (if a.len == 0: return konstCE(sv("dbo"), ty(tNVarchar, 128))); return f1(ty(tNVarchar, 128), int1(0), (if x.i < 1 or x.i > ses.db.schemas.len: Null else: sv(ses.db.schemas[x.i-1])))
  of "SCHEMA_ID": (if a.len == 0: return konstCE(iv(1), ty(tInt))); return f1(ty(tInt), str(0), ((for i, q in ses.db.schemas: (if ciEq(q, x.s[]): return iv(i + 1))); Null))
  of "USER_NAME", "CURRENT_USER", "USER", "SESSION_USER": return konstCE(sv("dbo"), ty(tNVarchar, 128))
  of "USER_ID", "DATABASE_PRINCIPAL_ID": return konstCE(iv(1), ty(tInt))
  of "SUSER_SNAME", "SUSER_NAME", "SYSTEM_USER", "ORIGINAL_LOGIN": (let u = s.user; return konstCE(sv(u), ty(tNVarchar, 128)))
  of "SUSER_ID", "SUSER_SID": return konstCE(iv(1), ty(tInt))
  of "HOST_NAME": (let u = s.host; return konstCE(sv(u), ty(tNVarchar, 128)))
  of "APP_NAME", "PROGRAM_NAME": (let u = s.app; return konstCE(sv(u), ty(tNVarchar, 128)))
  of "HOST_ID": return konstCE(sv($getCurrentProcessId()), ty(tChar, 10))
  of "IS_SRVROLEMEMBER", "IS_MEMBER", "IS_ROLEMEMBER", "HAS_PERMS_BY_NAME", "HAS_DBACCESS": return konstCE(iv(1), ty(tInt))
  of "SERVERPROPERTY": need 1; return f1(ty(tVariant), str(0), ses.serverProp(x.s[]))
  of "FULLTEXTSERVICEPROPERTY": return konstCE(iv(1), ty(tInt))
  of "DATABASEPROPERTYEX":
    return f2(ty(tVariant), str(0), str(1), (case y.s[].toLowerAscii
      of "status": sv("ONLINE")
      of "collation": sv(srv.cfg.collation)
      of "recovery": sv("SIMPLE")
      of "updateability": sv("READ_WRITE")
      of "useraccess": sv("MULTI_USER")
      of "version": iv(904)
      of "edition": sv("Express")
      else: iv(0)))
  of "CONNECTIONPROPERTY": return f1(ty(tVariant), str(0), (case x.s[].toLowerAscii
      of "net_transport": sv("TCP")
      of "protocol_type": sv("TSQL")
      of "auth_scheme": sv("SQL")
      else: Null))
  of "COL_NAME": need 2; return f2(ty(tNVarchar, 128), int1(0), int1(1), ((for o in ses.db.objs.values: (if o.id == x.i and o.tbl != nil and y.i >= 1 and y.i <= o.tbl.cols.len: return sv(o.tbl.cols[y.i-1].name))); Null))
  of "COL_LENGTH":
    need 2
    return f2(ty(tSmall), str(0), str(1), (var p = initParser(x.s[]); let t = ses.findTbl(p.qname); (if t == nil: return Null); let i = t.colIdx(y.s[]); if i < 0: Null else: iv(t.cols[i].typ.maxLen)))
  of "OBJECTPROPERTY", "OBJECTPROPERTYEX":
    return f2(ty(tInt), int1(0), str(1), ((for o in ses.db.objs.values: (if o.id == x.i: return iv(int(case y.s[].toLowerAscii
      of "istable", "isusertable": o.k == oTable
      of "isview": o.k == oView
      of "isprocedure": o.k == oProc
      of "istrigger": o.k == oTrig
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
  of "TYPE_NAME": return f1(ty(tNVarchar, 128), int1(0), ((for t in Tid: (if sysTypeId(t) == x.i: return sv(ty(t).baseName))); Null))
  of "TYPE_ID": return f1(ty(tInt), str(0), ((for t in Tid: (if ty(t).baseName.ciEq(x.s[]): return iv(sysTypeId(t)))); (let o = ses.findObj(@["$type", x.s[]]); if o != nil: iv(o.id) else: Null)))
  of "SCOPE_IDENTITY": return k0(ty(tDec, 0, 38, 0), proc(): Value = (if ses.frame.identity.isNull: Null else: dv(decOf(ses.frame.identity.i))))
  of "IDENT_CURRENT", "IDENT_SEED", "IDENT_INCR":
    return f1(ty(tDec, 0, 38, 0), str(0), (var p = initParser(x.s[]); let t = ses.findTbl(p.qname); (if t == nil: return Null); (for c in t.cols: (if c.identity: return dv(decOf(if n == "IDENT_SEED": c.seed elif n == "IDENT_INCR": c.incr elif t.idUsed: t.lastId else: c.seed)))); Null))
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
  of "PARSENAME": need 2; return f2(ty(tNVarchar, 128), str(0), int1(1), (let p = x.s[].multiReplace(("[", ""), ("]", "")).split('.'); if y.i < 1 or y.i > p.len: Null else: sv(p[p.len - y.i.int])))
  of "ISJSON": need 1; return f1(ty(tInt), str(0), (try: (let j = parseJson(x.s[]); iv(int(j.kind in {JObject, JArray}))) except CatchableError: iv(0)))
  of "JSON_VALUE":
    need 1, 2
    let g = if a.len > 1: str(1) else: konstCE(sv("$"), vm).f
    return f2(ty(tNVarchar, 4000), str(0), g, (let j = jget(jparse(x.s[]), y.s[]); if j == nil or j.kind in {JNull, JObject, JArray}: Null else: sv(jscalar(j))))
  of "JSON_QUERY":
    need 1, 2
    let g = if a.len > 1: str(1) else: konstCE(sv("$"), vm).f
    return f2(vm, str(0), g, (if y.s[] == "$": x else: (let j = jget(jparse(x.s[]), y.s[]); if j == nil or j.kind notin {JObject, JArray}: Null else: sv(jraw(j)))))
  of "JSON_MODIFY":
    need 3
    let g = a[2].f
    let t = a[2].t
    let isJ = e.a[2].k == ekFunc and e.a[2].s in ["JSON_QUERY", "JSON_MODIFY"]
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
    return CE(t: ty(tBit), f: proc(c: Ctx): Value =
      var t: seq[string]
      for f in fs: (let x = f(c); (if not x.isNull: t.add x.s[]))
      bv(ftMatch(t, g(c).s[], free)))
  of "CURSOR_STATUS": return konstCE(iv(-3), ty(tSmall))
  of "FORMATMESSAGE":
    var fs: seq[Fn]
    for i in 0 ..< a.len: fs.add a[i].f
    return CE(t: ty(tNVarchar, 2047), nullable: true, f: proc(c: Ctx): Value =
      var v: seq[Value]
      for f in fs: v.add f(c)
      if v[0].isNull: Null else: sv(fmtMsg(v[0].s[], v[1..^1])))
  of "SESSION_CONTEXT", "CONTEXT_INFO", "PERMISSIONS", "STATS_DATE", "INDEXPROPERTY", "FILE_NAME": return konstCE(Null, ty(tVariant))
  else: raise err(195, "'" & e.parts.join(".") & "' is not a recognized built-in function name.", 15)
