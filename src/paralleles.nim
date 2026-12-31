# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- une requête sur plusieurs cœurs ----
# Un opérateur qui traite beaucoup de lignes les découpe en morceaux, que les fils de l'équipe se partagent. Les
# résultats sont remis dans l'ordre des morceaux : ils sont donc identiques, ordre compris, à ceux d'un seul cœur.
# Si quoi que ce soit échoue dans un morceau (division par zéro, conversion, mémoire), tout est abandonné et
# l'opérateur recommence sur un seul cœur : l'erreur rendue au client est exactement la même.
type
  Chantier = ref object
    s: Sess
    prochain, lus: int
    arret: bool
    causes: seq[ref Exception]  ## erreur rencontrée par chaque fil
    faute: ref Exception        ## annulation ou arrêt de la session : à relancer tel quel
  Ouvrier = ref object
    k, tic: int
    c: Ctx                      ## copie du contexte : lignes courantes propres à ce fil
    ch: Chantier
  Interrompu = object of CatchableError

const Sures = toHashSet(["ISNULL", "COALESCE", "NULLIF", "IIF", "CHOOSE", "LEN", "DATALENGTH", "LEFT", "RIGHT", "SUBSTRING", "CHARINDEX", "PATINDEX", "REPLACE",
  "REPLICATE", "REVERSE", "LTRIM", "RTRIM", "TRIM", "UPPER", "LOWER", "STUFF", "SPACE", "CHAR", "NCHAR", "ASCII", "UNICODE", "STR", "CONCAT", "CONCAT_WS",
  "QUOTENAME", "TRANSLATE", "STRING_ESCAPE", "FORMAT", "ABS", "SIGN", "CEILING", "FLOOR", "ROUND", "POWER", "SQRT", "SQUARE", "EXP", "LOG", "LOG10", "SIN",
  "COS", "TAN", "ASIN", "ACOS", "ATAN", "ATN2", "COT", "DEGREES", "RADIANS", "PI", "GETDATE", "CURRENT_TIMESTAMP", "GETUTCDATE", "SYSDATETIME",
  "SYSUTCDATETIME", "DATEADD", "DATEDIFF", "DATEDIFF_BIG", "DATEPART", "DATENAME", "DATETRUNC", "YEAR", "MONTH", "DAY", "EOMONTH", "DATEFROMPARTS",
  "DATETIMEFROMPARTS", "DATETIME2FROMPARTS", "SMALLDATETIMEFROMPARTS", "TIMEFROMPARTS", "ISDATE", "ISNUMERIC", "HASHBYTES",
  "ISJSON", "JSON_VALUE", "JSON_QUERY", "JSON_MODIFY", "JSON_PATH_EXISTS", "JSON_CONTAINS", "VECTOR_DISTANCE", "VECTOR_NORM", "VECTOR_NORMALIZE", "VECTORPROPERTY"])
proc sure(e: Expr): bool =
  ## calcul pur : ni sous-requête, ni fonction utilisateur, ni état de la session
  if e == nil: return true
  result = case e.k
    of ekLit, ekCol, ekSlot: true
    of ekVar: not e.s.startsWith("@@")
    of ekBin, ekUn, ekAnd, ekOr, ekNot, ekIsNull, ekBetween, ekLike, ekInList, ekCase: true
    of ekCast: e.parts.len == 0
    of ekMethod: e.op == "\1g"
    of ekFunc: e.s in ["\1dans", "\1parmi"] or e.s.startsWith("GEO::") or e.over == nil and e.parts.len == 1 and e.s.toUpperAscii in Sures
    else: false
  if e.sel != nil: return false
  if result: (for x in e.a: (if not x.sure: return false))
proc sures(l: seq[Expr]): bool = (for x in l: (if not x.sure: return false)); true
proc degre(s: Sess, n: int): int =
  ## nombre de cœurs pour traiter n lignes
  if n < srv.cfg.seuilPar or coeursMax <= 1 or s.dop == 1 or s.dry > 0: return 1
  result = disponibles()
  if s.dop > 0: result = min(result, s.dop)
proc verifier(w: Ouvrier) {.inline.} =
  if w.k == 0: w.ch.s.check
  else:
    souffler()
    inc w.tic
  if w.ch.arret: raise newException(Interrompu, "")
proc abandonner() = raise newException(Interrompu, "")
proc repartirLignes(s: Sess, c: Ctx, dop, n: int, corps: proc(w: Ouvrier, m, a, b: int), pas = 1024, sansRetour = false): int =
  ## exécute corps sur 0 ..< n, morceau par morceau (m : son rang). Renvoie le nombre de fils ; 0 si tout est à refaire.
  let taille = (block:
    let v = n div (dop * 4)
    if v < pas: max(1, v) else: min(16384, v div pas * pas))
  let ch = Chantier(s: s, causes: newSeq[ref Exception](dop))
  let (esp, jd, pb, ctx) = (espace, jourDabord, pageBase, c)
  result = equipe(dop, proc(k: int) =
    if k > 0: (espace = esp; jourDabord = jd; pageBase = pb; lus = 0)
    try:
      let w = Ouvrier(k: k, c: Ctx(s: s, cur: ctx.cur), ch: ch)
      while not ch.arret:
        let m = atomicInc(ch.prochain) - 1
        let a = m * taille
        if a >= n: break
        corps(w, m, a, min(n, a + taille))
    except CatchableError, Defect:
      if k == 0 and (s.cancel or s.halted): ch.faute = getCurrentException()
      if not (getCurrentException() of Interrompu): ch.causes[k] = getCurrentException()
      ch.arret = true
    if k > 0:
      atomicInc ch.lus, lus
      espace = nil)
  lus += ch.lus
  if ch.faute != nil: raise ch.faute
  if ch.arret:
    if sansRetour: (for e in ch.causes: (if e != nil: raise e))         # rien à refaire : l'erreur est définitive
    return 0
  atomicInc mesures.morceaux, ch.prochain
template enReserve(octets: int, body: untyped) =
  ## une table de hachage de cette taille vit hors du cache : il lui cède la place
  let r = (if pool.limit > 0: min(octets, pool.limit div 4) else: octets)
  atomicInc(pool.used, r)
  try:
    evict(0)
    body
  finally: atomicDec(pool.used, r)
proc nbMorceaux(dop, n: int, pas = 1024): int =
  ## borne du nombre de morceaux, pour réserver la place des résultats
  let v = n div (dop * 4)
  let t = if v < pas: max(1, v) else: min(16384, v div pas * pas)
  (n + t - 1) div t
proc clone(r: Row): Row =
  ## copie complète, sans rien partager avec l'original
  result = newSeq[Value](r.len)
  for i, v in r:
    result[i] = (case v.kind
      of vStr, vBin: (var q: ref string; new q; q[] = v.s[]; (if v.kind == vStr: Value(kind: vStr, s: q) else: Value(kind: vBin, s: q)))
      of vDec: dv(Dec(neg: v.d.neg, hi: v.d.hi, lo: v.d.lo, scale: v.d.scale))
      else: v)
proc reunir(s: Sess, l: var seq[Rows], dop: int): Rows =
  ## les résultats des morceaux, bout à bout
  var n, oct = 0
  var off = newSeq[int](l.len)
  for i, x in l: (off[i] = n; n += x.len; oct += x.bytes)
  if dop > 1 and n >= 16384 and (pool.limit <= 0 or oct < pool.limit div 8):
    let r = reserver(n)
    let c = newCtx(s)
    let (pl, po) = (addr l, addr off)
    discard s.repartirLignes(c, dop, l.len, proc(w: Ouvrier, m, a, b: int) = (for i in a ..< b: (r.poser(po[][i], pl[][i]); pl[][i] = nil)), sansRetour = true)
    discard s.repartirLignes(c, dop, r.segments, proc(w: Ouvrier, m, a, b: int) = r.sceller(a, b), sansRetour = true)
    return r
  for x in l.mitems: (result.joindre x; x = nil)
  if result == nil: result = newRows()
proc liberer(s: Sess, r: var Rows, dop: int) =
  ## rend la mémoire de lignes devenues inutiles ; le faire à plusieurs compte autant que les produire
  if r.len >= 8192 and dop > 1 and r.seul:
    let v = r
    v.epingleRien
    discard s.repartirLignes(newCtx(s), dop, v.segments, proc(w: Ouvrier, m, a, b: int) = v.jeter(a, b))
    v.oublier
  r = nil

# ---------------------------------------------------------------- tri
proc trierRangs(s: Sess, ix: var seq[int32], cmp0: proc(a, b: int32): int): int =
  ## tri par morceaux puis fusions, elles-mêmes découpées. L'ordre est total (rang à égalité) : même résultat qu'un tri simple.
  let n = ix.len
  let dop = s.degre(n)
  if dop < 2: (ix.sort(cmp0); return 1)
  var parts = 1
  while parts < dop: parts *= 2
  let c = newCtx(s)
  let p = addr ix
  var bornes = newSeq[int](parts + 1)
  for i in 0 .. parts: bornes[i] = i * n div parts
  proc chaque(k: int, f: proc(i: int)): int = s.repartirLignes(c, min(dop, k), k, proc(w: Ouvrier, m, a, b: int) = (for i in a ..< b: f(i)))
  result = chaque(parts, proc(i: int) = sort(toOpenArray(p[], bornes[i], bornes[i + 1] - 1), cmp0))
  if result == 0: return
  var tmp = newSeq[int32](n)
  let q = addr tmp
  var (src, dst) = (p, q)
  var large = 1
  while large < parts:
    # chaque fusion de deux suites voisines est découpée en tranches indépendantes
    var tr: seq[tuple[a, m, b, i, j: int]]       # suites a..<m et m..<b ; éléments i ..< j du résultat
    let nf = parts div (2 * large)
    let d = max(1, (dop + nf - 1) div nf)
    for f in 0 ..< nf:
      let (a, m, b) = (bornes[2 * large * f], bornes[2 * large * f + large], bornes[2 * large * (f + 1)])
      for t in 0 ..< d: tr.add (a, m, b, (b - a) * t div d, (b - a) * (t + 1) div d)
    let (x, y) = (src, dst)
    proc rang(a, m, b, k: int): int =
      ## combien des k premiers éléments fusionnés viennent de la première suite
      var lo = max(0, k - (b - m))
      var hi = min(k, m - a)
      while lo < hi:
        let u = (lo + hi) div 2
        if cmp0(x[][a + u], x[][m + k - u - 1]) < 0: lo = u + 1 else: hi = u
      lo
    let r = chaque(tr.len, proc(z: int) =
      let (a, m, b, i, j) = tr[z]
      var u = a + rang(a, m, b, i)
      var v = m + i - (u - a)
      for k in a + i ..< a + j:
        if v >= b or u < m and cmp0(x[][u], x[][v]) < 0: (y[][k] = x[][u]; inc u)
        else: (y[][k] = x[][v]; inc v))
    if r == 0: return 0
    swap(src, dst)
    large *= 2
  if src == q: ix = tmp
proc trieur(s: Sess): Trieur =
  result = proc(ix: var seq[int32], cmp0: proc(a, b: int32): int) =
    let r = s.trierRangs(ix, cmp0)
    if r == 0:
      for i in 0 ..< ix.len: ix[i] = i.int32
      ix.sort(cmp0)
    elif r > 1 and s.node != nil: s.node.par = max(s.node.par, r)
