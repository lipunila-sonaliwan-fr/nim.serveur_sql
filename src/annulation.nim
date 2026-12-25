# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- annulation et images d'avant : sur disque quand le cache déborde ----
# Chaque transaction range ses annulations dans un fichier à elle (tempdb/annulation-N.sdb), relu à l'envers par
# ROLLBACK et supprimé à la fin. Le journal, lui, reçoit les modifications au fil de l'eau (voir base.nim).
type
  UndoLog* = object
    rows: Rows                  ## [nature + 4 * table, ligne, colonnes, valeurs d'avant…]
    ts: seq[Tbl]
    cs: seq[seq[int]]
    ps: seq[proc()]             ## annulations de structure, en mémoire
    sp*: TempSpace
var nSpace: int              ## numéro d'ordre des fichiers temporaires ; incrément atomique
template dans*(sp: TempSpace, body: untyped) =
  ## les objets temporaires créés par body vont dans cet espace
  let avant = espace
  espace = sp
  try: body
  finally: espace = avant
proc ownSpace*(genre: string): TempSpace =
  let k = atomicInc nSpace
  result = newSpace(k)
  if result.path != "": result.path = pool.tempDir / (genre & "-" & $k & ".sdb")
proc len*(u: UndoLog): int {.inline.} = u.rows.len
proc add*(u: var UndoLog, x: sink Undo) =
  if u.sp == nil: u.sp = ownSpace("annulation")
  var r: Row
  if x.k == uProc:
    r = @[iv(ord(uProc)), iv(u.ps.len)]
    u.ps.add x.p
  else:
    var i = u.ts.len - 1
    while i >= 0 and u.ts[i] != x.t: dec i
    if i < 0: (u.ts.add x.t; i = u.ts.len - 1)
    r = newSeqOfCap[Value](3 + x.old.len)
    r.add iv(ord(x.k) + 4 * i); r.add iv(x.row)
    if x.k == uUpd:
      var j = u.cs.len - 1
      while j >= 0 and u.cs[j] != x.cols: dec j
      if j < 0: (u.cs.add x.cols; j = u.cs.len - 1)
      r.add iv(j)
      for v in x.old: r.add v
  dans(u.sp): u.rows.add r
proc pop*(u: var UndoLog): Undo =
  let n = u.rows.len - 1
  dans(u.sp):
    let r = u.rows[n]
    let k = UndoK(r[0].i and 3)
    if k == uProc: (result = Undo(k: uProc, p: u.ps[r[1].i.int]); u.ps.setLen r[1].i.int)
    else:
      result = Undo(k: k, t: u.ts[r[0].i.int shr 2], row: r[1].i.int32)
      if k == uUpd: (result.cols = u.cs[r[2].i.int]; result.old = r[3 .. ^1])
    u.rows.setLen n
proc clear*(u: var UndoLog) =
  u.rows = nil; u.ts = @[]; u.cs = @[]; u.ps = @[]
  if u.sp != nil and u.sp.pf != nil: (u.sp.close; u.sp = nil)      # le disque est rendu aussitôt

proc images*(): ImgSet = ImgSet(sp: ownSpace("versions"), ix: ColData(k: kInt))
proc quoi*(m: ImgSet, r: int): int {.inline.} = (if r < m.ix.len: m.ix.get(r).i.int else: 0)   ## 0 : ligne intacte ; -1 : insérée ; sinon rang de l'image + 1
proc put*(m: ImgSet, r: int, has: bool, img: Row) =
  dans(m.sp):
    if has: m.im.add img
    while m.ix.len <= r: m.ix.add iv(0)
    m.ix.put(r, iv(if has: m.im.len else: -1))
  inc m.n
proc img*(m: ImgSet, q: int): Row = m.im.lire(q - 1)
proc jeter*(m: ImgSet) = (m.im = nil; m.ix = nil; m.sp.close)
iterator lignes*(m: ImgSet): int32 =
  for r in 0 ..< m.ix.len: (if m.quoi(r) != 0: yield r.int32)
