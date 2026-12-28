# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Lignes intermédiaires d'une requête : segments de 1 024 lignes, évincés sur disque quand le cache est plein.
## Tri externe par fusion et répartition par hachage reposent dessus.
import std/[algorithm]
import valeurs, pages, coeurs

const
  LB = 10
  LN = 1 shl LB
type
  RSeg = ref object of PagedObj
    rows: seq[Row]
  RowsObj = object
    sg: seq[RSeg]
    n: int
    ja, jb: int                   ## segments épinglés : les deux derniers consultés
    size: int                     ## octets des segments pleins
  Rows* = ref RowsObj

proc rowCost*(r: Row): int =
  result = 48 + 16 * r.len
  for v in r: (if v.kind in {vStr, vBin}: result += v.s[].len + 48 elif v.kind == vDec: result += 64)
proc unpin(g: RSeg) {.inline.} = atomicDec g.pins
proc pin(g: RSeg) {.inline.} = atomicInc g.pins
proc `=destroy`(r: RowsObj) =
  if r.ja >= 0 and r.ja < r.sg.len and r.sg[r.ja] != nil: r.sg[r.ja].unpin
  if r.jb >= 0 and r.jb < r.sg.len and r.sg[r.jb] != nil: r.sg[r.jb].unpin
  `=destroy`(r.sg)

# ---------------------------------------------------------------- écriture sur disque
proc wT(s: var string, v: Value) =
  if v.kind == vDec:
    s.add chr(31); s.add chr(v.d.scale or (if v.d.neg: 128 else: 0)); s.wI cast[int64](v.d.lo); s.wI cast[int64](v.d.hi)
  elif v.kind == vDT:
    s.add chr(ord(vDT) or (if v.aux != 0: 16 else: 0)); s.wI v.i
    if v.aux != 0: s.wI v.aux
  elif v.kind == vStr and v.aux != 0: (s.add chr(ord(vStr) or 16); s.wI v.aux; s.wS v.s[])
  else: s.wV v
proc rT(r: var Rd): Value =
  let b = r.s[r.i].ord
  if b == 31:
    let q = r.s[r.i + 1].ord
    r.i += 2
    let lo = cast[uint64](r.rI)
    return dv(Dec(neg: q >= 128, scale: q and 127, lo: lo, hi: cast[uint64](r.rI)))
  if b == (ord(vStr) or 16):
    inc r.i
    let a = r.rI.int16
    result = sv(r.rS)
    result.aux = a
    return
  if (b and 15) == ord(vDT):
    inc r.i
    result = dtv(r.rI)
    if (b and 16) != 0: result.aux = r.rI.int16
    return
  r.rV
method encode*(g: RSeg): string =
  result = newStringOfCap(g.rows.len * (if g.rows.len > 0: 12 * g.rows[0].len + 8 else: 8))
  result.wI g.rows.len
  for i in 0 ..< g.rows.len:
    result.wI g.rows[i].len
    for j in 0 ..< g.rows[i].len: result.wT g.rows[i][j]
method unload*(g: RSeg) = g.rows = @[]
proc relire(g: RSeg): int =
  var r = Rd(s: g.fetch)
  var b = 0
  let n = r.rI.int
  var rows = newSeqOfCap[Row](LN)
  for _ in 1 .. n:
    let k = r.rI.int
    var x = newSeqOfCap[Value](k)
    for _ in 1 .. k: x.add r.rT
    b += x.rowCost
    rows.add x
  g.rows = rows
  b
proc bring(g: RSeg) =
  charger(g, LN * 64): g.inscrire(g.relire)

# ---------------------------------------------------------------- conteneur
proc newRows*(): Rows = Rows(ja: -1, jb: -1)
proc len*(r: Rows): int {.inline.} = (if r == nil: 0 else: r.n)
proc bytes*(r: Rows): int =
  ## taille estimée, en mémoire
  if r == nil or r.n == 0: return 0
  result = r.size
  let t = r.n and (LN - 1)
  if t > 0 and r.sg[^1] != nil and r.sg[^1].loaded: (for i in 0 ..< t: result += rowCost(r.sg[^1].rows[i]))
proc seg(r: Rows, j: int) =
  ## charge et épingle le segment j ; l'avant-dernier consulté reste épinglé aussi
  if j == r.ja: return
  if j == r.jb: (swap(r.ja, r.jb); return)
  let g = r.sg[j]
  g.pin                       # d'abord épinglé, puis chargé : il ne peut plus repartir
  if not pret(g): (try: g.bring except SqlErr as e: (g.unpin; raise e))
  chaud(g)
  if r.jb >= 0 and r.sg[r.jb] != nil: r.sg[r.jb].unpin
  r.jb = r.ja; r.ja = j
proc at*(r: Rows, i: int): ptr Row {.inline.} =
  ## adresse d'une ligne, valable jusqu'au deuxième changement de segment
  let j = i shr LB
  if j != r.ja: r.seg(j)
  addr r.sg[j].rows[i and (LN - 1)]
proc `[]`*(r: Rows, i: int): lent Row {.inline.} = r.at(i)[]
proc seal(r: Rows, g: RSeg) =
  var b = 200
  for x in g.rows: b += x.rowCost
  r.size += b
  g.dirty = true
  g.enter(b)
proc own(r: Rows, j: int): RSeg =
  ## segment j, propre à ce conteneur et prêt à être modifié
  r.seg(j)
  if not isUniqueRef(r.sg[j]):
    let c = RSeg(rows: r.sg[j].rows, loaded: true)
    c.owner(true)
    c.pin; r.sg[j].unpin
    r.sg[j] = c
    if c.rows.len == LN:
      var b = 200
      for x in c.rows: b += x.rowCost
      c.enter(b)
  result = r.sg[j]
  result.dirty = true
proc add*(r: var Rows, x: sink Row) =
  if r == nil: r = newRows()
  let k = r.n and (LN - 1)
  if k == 0:
    let g = RSeg(loaded: true)
    g.owner(true)
    r.sg.add g
    g.rows.add x
  else:
    let j = r.sg.len - 1
    if r.sg[j].loaded and isUniqueRef(r.sg[j]): r.sg[j].rows.add x
    else: r.own(j).rows.add x
  inc r.n
  if k == LN - 1: r.seal(r.sg[^1])
proc lire*(r: Rows, i: int): Row =
  ## copie d'une ligne d'un conteneur que d'autres sessions peuvent lire en même temps
  let g = r.sg[i shr LB]
  g.pin
  try:
    if not pret(g): g.bring
    chaud(g)
    result = g.rows[i and (LN - 1)]
  finally: g.unpin
iterator items*(r: Rows): lent Row =
  for i in 0 ..< r.len: yield r.at(i)[]
iterator pairs*(r: Rows): tuple[key: int, val: Row] =
  for i in 0 ..< r.len: yield (i, r.at(i)[])
proc `[]`*(r: Rows, i: BackwardsIndex): Row = r[r.len - i.int]
proc edit*(r: Rows, i: int): var Row = (let g = r.own(i shr LB); g.rows[i and (LN - 1)])
proc add*(r: var Rows, x: Rows) = (for i in 0 ..< x.len: r.add x.at(i)[])
proc share*(r: Rows): Rows =
  ## autre conteneur sur les mêmes segments ; une modification copie d'abord le segment
  if r == nil: return nil
  Rows(sg: r.sg, n: r.n, size: r.size, ja: -1, jb: -1)
proc drop(r: Rows, j: int) =
  if r.ja == j: (r.sg[j].unpin; r.ja = -1)
  if r.jb == j: (r.sg[j].unpin; r.jb = -1)
  r.sg[j] = nil
proc done*(r: Rows, i: int) {.inline.} =
  ## la ligne i et les précédentes ne serviront plus
  if (i and (LN - 1)) == LN - 1: r.drop(i shr LB)
proc take*(r: Rows, i: int): Row {.inline.} =
  ## lit une ligne en parcours unique : le segment est rendu après sa dernière ligne
  let p = r.at(i)
  if isUniqueRef(r.sg[i shr LB]): result = move p[] else: result = p[]
  r.done(i)
proc setLen*(r: Rows, k: int) =
  if r == nil or k >= r.n: return
  let last = (k + LN - 1) shr LB
  for j in last ..< r.sg.len: (if r.sg[j] != nil: r.drop(j))
  r.sg.setLen last
  r.n = k
  if (k and (LN - 1)) != 0: r.own(last - 1).rows.setLen(k and (LN - 1))
proc joindre*(r: var Rows, x: Rows) =
  ## ajoute les lignes de x, qui est consommé ; ses segments pleins passent tels quels si r finit sur un segment plein
  if x.len == 0: return
  if r == nil or r.n == 0: (r = x; return)
  if (r.n and (LN - 1)) == 0:
    if x.ja >= 0: (x.sg[x.ja].unpin; x.ja = -1)
    if x.jb >= 0: (x.sg[x.jb].unpin; x.jb = -1)
    for g in x.sg: r.sg.add g
    r.n += x.n; r.size += x.size
    x.sg = @[]; x.n = 0; x.size = 0
  else: (for i in 0 ..< x.len: r.add x.take(i))
proc reserver*(n: int): Rows =
  ## n lignes vides, à remplir par poser puis sceller ; hors du cache d'ici là
  result = newRows()
  result.n = n
  for j in 0 ..< (n + LN - 1) shr LB:
    let g = RSeg(loaded: true, rows: newSeq[Row](min(LN, n - j shl LB)))
    g.owner(true)
    result.sg.add g
proc poser*(r: Rows, a: int, x: Rows) =
  ## déplace les lignes de x à partir du rang a ; plusieurs fils peuvent remplir des tranches distinctes
  for i in 0 ..< x.len: r.sg[(a + i) shr LB].rows[(a + i) and (LN - 1)] = x.take(i)
proc sceller*(r: Rows, a, b: int) =
  ## inscrit au cache les segments pleins parmi a ..< b
  for j in a ..< b:
    let g = r.sg[j]
    if g.rows.len < LN: continue
    var c = 200
    for x in g.rows: c += x.rowCost
    atomicInc r.size, c
    g.dirty = true
    g.enter(c)
proc segments*(r: Rows): int = (if r == nil: 0 else: r.sg.len)
proc jeter*(r: Rows, a, b: int) =
  ## rend les segments a ..< b, dont plus personne n'a besoin ; à terminer par oublier
  for j in a ..< b: (if r.sg[j] != nil: (r.drop(j)))
proc oublier*(r: Rows) = (r.sg = @[]; r.n = 0; r.size = 0; r.ja = -1; r.jb = -1)
proc epingleRien*(r: Rows) =
  if r.ja >= 0: (r.sg[r.ja].unpin; r.ja = -1)
  if r.jb >= 0: (r.sg[r.jb].unpin; r.jb = -1)
proc seul*(r: Rows): bool = r != nil and isUniqueRef(r)
proc slice*(r: Rows, a: int): Rows = (for i in a ..< r.len: result.add r.at(i)[])
converter toRows*(s: sink seq[Row]): Rows =
  result = newRows()
  for x in s: result.add x

# ---------------------------------------------------------------- tri
proc cmpKeys*(a, b: Row, desc: openArray[bool]): int =
  for j in 0 ..< desc.len:
    result = compare(a[j], b[j])
    if result != 0: return (if desc[j]: -result else: result)
type Trieur* = proc(ix: var seq[int32], cmp0: proc(a, b: int32): int)       ## trie des rangs, éventuellement sur plusieurs cœurs
proc sortSeq(rows, keys: var seq[Row], desc: seq[bool], lim: int, tri: Trieur) =
  var ix = newSeq[int32](rows.len)
  for i in 0 ..< rows.len: ix[i] = i.int32
  let k = addr keys
  let cmp0 = proc(a, b: int32): int =
    result = cmpKeys(k[][a], k[][b], desc)
    if result == 0: result = cmp(a, b)
  if tri != nil: tri(ix, cmp0) else: ix.sort(cmp0)
  let n = min(lim, rows.len)
  var o, p = newSeqOfCap[Row](n)
  for i in 0 ..< n: (o.add move rows[ix[i]]; p.add move keys[ix[i]])
  rows = o; keys = p
proc merge(rs: seq[tuple[r, k: Rows]], desc: seq[bool], lim: int): tuple[r, k: Rows] =
  ## fusion de suites triées ; à égalité, la première suite d'abord (tri stable)
  var pos = newSeq[int](rs.len)
  var h: seq[int]
  proc less(a, b: int): bool =
    let c = cmpKeys(rs[a].k.at(pos[a])[], rs[b].k.at(pos[b])[], desc)
    c < 0 or c == 0 and a < b
  proc down(i0: int) =
    var i = i0
    while true:
      var m = 2 * i + 1
      if m >= h.len: break
      if m + 1 < h.len and less(h[m + 1], h[m]): inc m
      if not less(h[m], h[i]): break
      swap(h[m], h[i]); i = m
  for i in 0 ..< rs.len: (if rs[i].r.len > 0: h.add i)
  for i in countdown(h.len div 2, 0): (if i < h.len: down(i))
  result = (newRows(), newRows())
  while h.len > 0 and result.r.len < lim:
    let q = h[0]
    result.r.add rs[q].r.take(pos[q]); result.k.add rs[q].k.take(pos[q])
    inc pos[q]
    if pos[q] >= rs[q].r.len: (h[0] = h[^1]; h.setLen h.len - 1)
    if h.len > 0: down(0)
proc sortRows*(rows, keys: var Rows, desc: seq[bool], work: int, lim = high(int), tri: Trieur = nil): int {.discardable.} =
  ## trie rows selon keys (les deux sont réordonnés). work : mémoire de travail, 0 = sans limite.
  ## Renvoie le nombre de suites écrites (0 : tri en mémoire).
  let n = rows.len
  if n < 2: (rows.setLen lim; keys.setLen lim; return)
  let tot = rows.bytes + keys.bytes
  var a, b: seq[Row]
  if work == 0 or tot <= work:
    for i in 0 ..< n: (a.add rows.take(i); b.add keys.take(i))
    sortSeq(a, b, desc, lim, tri)
    rows = newRows(); keys = newRows()
    for i in 0 ..< a.len: (rows.add move a[i]; keys.add move b[i])
    return
  var runs: seq[tuple[r, k: Rows]]
  var sz = 0
  proc flush(a, b: var seq[Row]) =
    if a.len == 0: return
    sortSeq(a, b, desc, lim, tri)
    var (r, k) = (newRows(), newRows())
    for i in 0 ..< a.len: (r.add move a[i]; k.add move b[i])
    runs.add (r, k)
    a = @[]; b = @[]
  for i in 0 ..< n:
    a.add rows.take(i); b.add keys.take(i)
    sz += a[^1].rowCost + b[^1].rowCost
    if sz > work div 2: (flush(a, b); sz = 0)
  flush(a, b)
  result = runs.len
  # chaque suite garde un ou deux segments en mémoire : autant de fusions successives que nécessaire
  let fan = clamp(work div max(1, 3 * LN * (tot div n)), 4, 64)
  while runs.len > 1:
    var nx: seq[tuple[r, k: Rows]]
    var i = 0
    while i < runs.len:
      let e = min(runs.len, i + fan)
      nx.add merge(runs[i ..< e], desc, lim)
      for j in i ..< e: runs[j] = (nil, nil)
      i = e
    runs = nx
  rows = runs[0].r; keys = runs[0].k
