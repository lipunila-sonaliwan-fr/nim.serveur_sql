# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- curseurs DYNAMIC : rien n'est lu à l'ouverture, chaque lecture cherche la ligne suivante dans la table telle qu'elle est ----
# Le curseur retient une position : une clé de l'index suivi (celui de l'ORDER BY, sinon l'index cluster), ou un numéro de ligne quand la
# table n'en a pas. Une ligne insérée plus loin apparaît, une ligne supprimée ne revient pas, une ligne dont la clé avance est revue.
# Il faut une seule table, et un index pour l'ORDER BY : sinon le curseur est KEYSET, comme SQL Server le décide aussi sans index.
const TamponMax = (when defined(petits): 3 else: 256)
proc colonneOrdre(q: Select, t: Tbl, e: Expr): int =
  ## colonne de t que désigne ce terme d'ORDER BY : son nom, son alias ou son rang ; -1 : autre chose
  var e = e
  if e.k == ekLit and e.val.kind == vInt:
    if e.val.i < 1 or e.val.i > q.items.len: return -1
    for i in 0 ..< e.val.i.int: (if q.items[i].e.k == ekStar: return -1)
    e = q.items[e.val.i.int - 1].e
  elif e.k == ekCol and e.parts.len == 1:
    for it in q.items: (if it.alias != "" and ciEq(it.alias, e.parts[0]): (e = it.e; break))
  if e.k == ekCol: t.colIdx(e.parts[^1]) else: -1
proc dynamisable(s: Sess, c: Cursor, q: Select, t: Tbl): bool =
  ## ce curseur peut-il être DYNAMIC ? Choisit alors l'index suivi
  if q.frm.len != 1 or q.frm[0].k notin {tsName, tsVar} or q.top != nil or q.offset != nil or q.fetch != nil or q.ctes.len > 0 or q.forKind != "": return
  if t.isView or t.memOpt or q.frm[0].asOf != nil or q.frm[0].asOfAll: return
  var ok = true
  for it in q.items: walk(it.e, proc(x: Expr): bool = (if x.over != nil: ok = false); ok)
  if not ok: return
  c.dix = nil; c.dinv = false
  proc va(x: Index): bool = not x.column and not x.disabled and x.filter == nil and x.keys.len > 0 and t.onTree(x)
  if q.ord.len == 0:
    for x in t.ixs: (if x.clustered and x.va: c.dix = x)
    return true
  var cs: seq[tuple[c: int, desc: bool]]
  for o in q.ord:
    let k = colonneOrdre(q, t, o.e)
    if k < 0: return
    cs.add (k, o.desc)
  for pass in 0 .. 1:
    for x in t.ixs:
      if c.dix != nil or x.clustered != (pass == 0) or not x.va or cs.len > x.keys.len: continue
      var sens = -1
      var bon = true
      for i, k in cs:
        let r = ord(x.keys[i].desc != k.desc)
        if x.keys[i].c != k.c or sens >= 0 and sens != r: (bon = false; break)
        sens = r
      if bon: (c.dix = x; c.dinv = sens == 1)
  c.dix != nil
proc candidates(c: Cursor, avant: bool, cle: string, r, n: int, inclus: bool): seq[int32] =
  ## les n lignes qui suivent (ou précèdent) cette position, sans regarder le WHERE ; r = -1 : depuis le bord
  let t = c.dt
  if c.dix == nil:
    var i = (if r < 0: (if avant: 0 else: t.alive.len - 1) elif inclus: r elif avant: r + 1 else: r - 1)
    while i >= 0 and i < t.alive.len and result.len < n:
      if t.alive[i]: result.add i.int32
      (if avant: inc i else: dec i)
    return
  t.build(c.dix)
  let saut = r >= 0 and not inclus
  if avant != c.dinv:
    for x in c.dix.tree.scan(cle, ""):
      if saut and result.len == 0 and t.rowKey(c.dix, x) == cle: continue
      result.add x
      if result.len >= n: break
  else:
    for x in c.dix.tree.scanRev("", cle, n + 1):
      if saut and result.len == 0 and t.rowKey(c.dix, x) == cle: continue
      if result.len < n: result.add x
proc surLignes(s: Sess, c: Cursor, q: Select, l: seq[int32]): Rel =
  ## la requête du curseur, sur ces seules lignes ; leur numéro finit chaque ligne rendue
  let rc = s.ridsCur
  s.ridsCur = @[(c.dt, c.tbls[0].alias)]
  s.candidats = (c.dt, l, "Curseur"); s.stricte = true
  try: result = s.masquer(s.execSelect(q, nil, newCtx(s)))
  finally: (s.ridsCur = rc; s.candidats.t = nil; s.stricte = false)
proc verifierDyn(s: Sess, c: Cursor) =
  let t = c.dt
  if t.gen != c.dgen or c.dix != nil and (c.dix notin t.ixs or c.dix.disabled) or t.cols.len != c.dcols:
    raise err(16943, "Could not complete cursor operation because the table schema changed after the cursor was declared.")
proc lireDyn(s: Sess, c: Cursor, avant: bool, n: int, inclus = false): seq[Row] =
  ## les n lignes qui suivent la position, ou la précèdent (de la plus proche à la plus lointaine), et la position avance
  s.verifierDyn(c)
  let t = c.dt
  if c.bord == (if avant: 1 else: -1) or n <= 0: return
  var (cle, r) = (if c.bord != 0: ("", -1) elif avant: (c.kFin, c.rFin) else: (c.kDeb, c.rDeb))
  if inclus: (cle, r) = (c.kDeb, c.rDeb)
  var rendues: seq[tuple[k: string, r: int]]
  # lignes lues d'avance, tant que la table n'a pas changé
  if c.tampon.len > 0 and (c.tVer != t.ver or not avant or inclus or c.bord != 0 or not (c.tSuite == r)): c.tampon = @[]
  while c.tampon.len > 0 and result.len < n:
    let x = c.tampon.pop
    result.add x.l; rendues.add (x.k, x.r)
  let stable = c.tVer == t.ver and avant and c.pur and s.isolation in ["READ COMMITTED", "READ UNCOMMITTED"]
  c.tPas = (if stable: min(TamponMax, max(1, c.tPas) * 2) else: 1)
  if rendues.len > 0: (cle, r) = rendues[^1]
  var pas = max(n - result.len, c.tPas)
  var inclus = inclus
  while result.len < n:
    let l = c.candidates(avant, cle, r, pas, inclus)
    if l.len == 0: break
    inclus = false
    var tri = l
    tri.sort
    let rel = s.surLignes(c, c.dq, tri)
    var m: Table[int, int]
    for i in 0 ..< rel.rows.len: m[rel.rows[i][^1].i.int] = i
    var reste: seq[LigneLue]
    for x in l:
      # la clé d'abord : la recherche a pu attendre un verrou, et la ligne changer
      if not t.alive[x]: continue
      let k = (if c.dix != nil: t.rowKey(c.dix, x) else: "")
      let i = m.getOrDefault(x.int, -1)
      if i < 0: continue
      if result.len < n: (result.add rel.rows[i][0 .. ^1]; rendues.add (k, x.int))
      elif avant: reste.add (rel.rows[i][0 .. ^1], k, x.int)
    if t.alive[l[^1]]: (if c.dix != nil: cle = t.rowKey(c.dix, l[^1])); r = l[^1].int
    elif c.dix == nil: r = l[^1].int
    else: (pas = 1; (if rendues.len > 0: (cle, r) = rendues[^1]); (if l.len == 1: s.check); continue)
    if reste.len > 0 and result.len >= n and rendues.len > 0:
      reste.reverse
      c.tampon = reste
      c.tSuite = rendues[^1].r
    pas = min(4096, pas * 4)
    s.check
  c.tVer = t.ver
  if c.tampon.len > 0 and rendues.len > 0: c.tSuite = rendues[^1].r
  if rendues.len == 0: c.bord = (if avant: 1 else: -1); return
  c.bord = 0
  (c.kDeb, c.rDeb) = (if avant: rendues[0] else: rendues[^1])
  (c.kFin, c.rFin) = (if avant: rendues[^1] else: rendues[0])
proc allerDyn(s: Sess, c: Cursor, k, n: int): seq[Row] =
  ## n lignes à partir de celle qui est k rangs plus loin que la première ligne lue
  if k > 0:
    if c.bord == 0:
      (c.kFin, c.rFin) = (c.kDeb, c.rDeb); c.tampon = @[]
    if k > 1 and s.lireDyn(c, true, k - 1).len < k - 1: (c.bord = 1; return)
    result = s.lireDyn(c, true, n)
  elif k < 0:
    if s.lireDyn(c, false, -k).len < -k: (c.bord = -1; return)
    result = s.lireDyn(c, true, n, inclus = true)
  elif c.bord == 0: result = s.lireDyn(c, true, n, inclus = true)
proc ligneVive(s: Sess, c: Cursor, i: int, verrou: LkMode): tuple[l: Row, etat: int] =
  ## ligne i d'un curseur KEYSET telle qu'elle est maintenant ; état : 1 présente, 2 supprimée
  let n = c.rel.cols.len
  result = (c.rel.rows[i][0 ..< n], 1)
  if c.dt != nil:                       # une seule table : les colonnes calculées se recalculent aussi
    let v = c.rel.rows[i][n]
    if v.isNull or c.dgen != c.dt.gen: return
    let r = v.i.int
    if not c.dt.prive and s.isolation != "READ UNCOMMITTED": s.lockRow(c.dt, r, verrou)
    let x = (if c.dt.alive[r]: s.surLignes(c, c.dq, @[r.int32]) else: nil)
    if x == nil or x.rows.len == 0: result.etat = 2
    else: result.l = x.rows[0][0 ..< n]
  else:
    for k, x in c.tbls:
      let v = c.rel.rows[i][n + k]
      if v.isNull or x.gen != x.t.gen: continue
      let r = v.i.int
      if not x.t.prive and s.isolation != "READ UNCOMMITTED": s.lockRow(x.t, r, verrou)
      if not x.t.alive[r]: (result.etat = 2; break)
      for j, y in c.rel.cols: (if y.tbl == x.t and y.mq == "" and y.ob in 1 .. x.t.cols.len and (c.tbls.countIt(it.t == x.t) == 1 or ciEq(y.alias, x.alias)): result.l[j] = x.t.data[y.ob - 1].get(r))
  if result.etat == 2: (for v in result.l.mitems: v = Null)
