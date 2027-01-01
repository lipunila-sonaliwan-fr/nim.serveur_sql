# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Protocole TDS 7.1 à 7.4 : trames, connexion, lots, RPC, transactions, copie en masse.
import std/[sets, sequtils, math, net, nativesockets, strutils, unicode, tables, os, monotimes, times]
import arret, valeurs, codepages, analyse, base, moteur, tdstypes, tls
export tdstypes
when defined(windows): import std/winlean else: import std/posix

type
  Conn* = ref object
    net: Canal            ## la connexion, en clair ou chiffrée
    loginSeul: bool       ## TLS ne couvre que l'identification
    s*: Sess
    outb*: string
    reste: int            ## au début de outb : la fin de ce qui est déjà parti en partie, à ne pas couper
    ptype: int
    pkt: int
    seqn: int
    ver*: uint32          ## version demandée par le client
    sink: TdsSink
    dead: bool
    json: bool            ## le client a demandé le type json (sinon : nvarchar(max))
    vect: int             ## 1 : vecteurs de float32 ; 2 : aussi de float16 (sinon : varchar(max))
    utf8: bool                    ## le client sait lire les varchar en UTF-8
    reprise: bool                 ## le pilote sait reprendre une connexion coupée : il garde l'état de la session
    etatDit: string               ## dernier état annoncé
    reprenableDit: bool
    seqEtat: int
    bulk: tuple[t: Tbl, longs: Table[string, int], options: HashSet[string]]          ## INSERT BULK en cours : longueurs annoncées, options
  TdsSink* = ref object of Sink
    c {.cursor.}: Conn
    cols: seq[RCol]
    pend: string          ## DONE en attente (indicateur « suite » inconnu)
    pendSt: int
    rpc: bool
    sansMeta: bool
    fixes: seq[bool]      ## par colonne : type fixe, sans octet de longueur

# ---- envoi ----
proc send(c: Conn, last: bool) =
  let mx = c.pkt - 8
  var i = 0
  var o = ""
  while c.outb.len - i > mx or last:
    let k = min(mx, c.outb.len - i)
    let fin = last and i + k == c.outb.len
    inc c.seqn
    o.add chr(c.ptype); o.add (if fin: '\1' else: '\0')
    o.add chr((k + 8) shr 8); o.add chr((k + 8) and 255)
    o.add chr((c.s.id shr 8) and 255); o.add chr(c.s.id and 255); o.add chr(c.seqn and 255); o.add '\0'
    o.add c.outb[i ..< i + k]
    i += k
    if fin: break
  c.outb = (if i >= c.outb.len: "" else: c.outb[i .. ^1])
  c.reste = c.outb.len
  if o.len > 0:
    try: c.net.envoyer(o)
    except OSError, TlsErr: c.dead = true

# ---- types ----
proc sansPage(t: SqlType): SqlType =
  ## rdType note dans prec la page de codes d'un varchar reçu ; le moteur, lui, n'en veut pas
  result = t
  if t.id in Strs: result.prec = 0
proc colla(c: Conn, t: SqlType): string =
  ## collation annoncée : celle du texte, à défaut celle de la base
  result = octetsColl(t.collN)
  if result == "": result = octetsColl(collDe(c.s.db.collation).n)
  if result.len < 5: result = "\x0C\x04\xD0\x00\x00"
  if not c.utf8 and (result[3].ord and 4) != 0: result[3] = chr(result[3].ord and not 4)          # client qui ne lit pas l'UTF-8 : sa page usuelle
proc pageReseau(c: Conn, t: SqlType): int = (let p = t.pageDe; if p == 65001 and not c.utf8: pageTds(c.colla(t)) else: p)
proc natif(c: Conn, t: SqlType): bool = c.vect > t.scale
proc fixe(t: SqlType): char =
  ## type d'une colonne qui n'est jamais nulle : le client n'attend alors aucun octet de longueur devant les valeurs (SqlClient, .NET)
  case t.id
  of tBit: '\x32'
  of tTiny: '\x30'
  of tSmall: '\x34'
  of tInt: '\x38'
  of tBig: '\x7F'
  of tReal: '\x3B'
  of tFloat: '\x3E'
  of tMoney: '\x3C'
  of tSmallMoney: '\x7A'
  of tDateTime: '\x3D'
  of tSmallDT: '\x3A'
  else: '\0'
proc tinfo(c: Conn, t: SqlType): string =
  let old = c.ver < 0x73000000'u32
  case t.id
  of tBit: "\x68\x01"
  of tTiny: "\x26\x01"
  of tSmall: "\x26\x02"
  of tInt, tNull: "\x26\x04"
  of tBig: "\x26\x08"
  of tReal: "\x6D\x04"
  of tFloat: "\x6D\x08"
  of tMoney: "\x6E\x08"
  of tSmallMoney: "\x6E\x04"
  of tDateTime: "\x6F\x08"
  of tSmallDT: "\x6F\x04"
  of tDec: (if t.len == 1: "\x6C\x11" else: "\x6A\x11") & chr(t.prec) & chr(t.scale)           # 17 quelle que soit la précision, comme SQL Server : SqlBulkCopy recopie cette longueur
  of tGuid: "\x24\x10"
  of tVarchar, tText, tChar:
    let n = if t.len < 0 or t.id == tText: 65535 else: max(1, t.len)
    (if t.id == tChar: "\xAF" else: "\xA7") & chr(n and 255) & chr(n shr 8) & c.colla(t)
  of tNVarchar, tNText, tNChar:
    let n = if t.len < 0 or t.len > 4000 or t.id == tNText: 65535 else: max(1, t.len) * 2
    (if t.id == tNChar: "\xEF" else: "\xE7") & chr(n and 255) & chr(n shr 8) & c.colla(t)
  of tVarbinary, tImage, tBinary, tTimestamp:
    let n = if t.len < 0 or t.id == tImage: 65535 else: max(1, t.len)
    (if t.id in {tBinary, tTimestamp}: "\xAD" else: "\xA5") & chr(n and 255) & chr(n shr 8)
  of tXml: "\xF1\x00"
  of tJson: (if c.json: "\xF4" else: c.tinfo(ty(tNVarchar, -1)))
  of tVector:
    if c.natif(t): (let n = 8 + t.len * (if t.scale == 1: 2 else: 4); "\xF5" & chr(n and 255) & chr(n shr 8) & chr(t.scale))
    else: c.tinfo(ty(tVarchar, -1))
  of tGeog, tGeom:
    var o = "\xF0\xFF\xFF"
    o.bvar c.s.db.name; o.bvar "sys"; o.bvar t.baseName
    o.usvar "Microsoft.SqlServer.Types.Sql" & (if t.id == tGeog: "Geography" else: "Geometry") & ", Microsoft.SqlServer.Types, Version=11.0.0.0, Culture=neutral, PublicKeyToken=89845dcd8080cc91"
    o
  of tDate: (if old: c.tinfo(ty(tNVarchar, 10)) else: "\x28")
  of tTime: (if old: c.tinfo(ty(tNVarchar, 16)) else: "\x29" & chr(t.scale))
  of tDateTime2: (if old: c.tinfo(ty(tNVarchar, 27)) else: "\x2A" & chr(t.scale))
  of tDTO: (if old: c.tinfo(ty(tNVarchar, 34)) else: "\x2B" & chr(t.scale))
  of tVariant: "\x62\x49\x1F\x00\x00"
  of tTable, tCursor: c.tinfo(ty(tNVarchar, 10))
proc timeB(ticks: int64, scale: int): string =
  var p = 1'i64
  for _ in scale ..< 7: p *= 10
  result.le ticks div p, (if scale <= 2: 3 elif scale <= 4: 4 else: 5)
proc rawVal(c: Conn, v: Value, t: SqlType): string =
  ## octets de la valeur, sans préfixe de longueur
  case t.id
  of tBit, tTiny: result.le v.i, 1
  of tSmall: result.le v.i, 2
  of tInt, tNull: result.le v.i, 4
  of tBig: result.le v.i, 8
  of tReal: (var f = float32(v.f); result.setLen 4; copyMem(addr result[0], addr f, 4))
  of tFloat: (var f = v.f; result.setLen 8; copyMem(addr result[0], addr f, 8))
  of tMoney: (let x = v.d.rescale(4).toMoney; result.le x shr 32, 4; result.le x and 0xffffffff, 4)
  of tSmallMoney: result.le v.d.rescale(4).toMoney, 4
  of tDateTime: (let d = v.i div TicksDay - Day1900; result.le d, 4; result.le datetimeUnits(v.i mod TicksDay), 4)
  of tSmallDT: result.le v.i div TicksDay - Day1900, 2; result.le v.i mod TicksDay div (60 * TicksSec), 2
  of tDec:
    let d = v.d.rescale(t.scale)
    result.add (if d.neg: '\0' else: '\1')
    let n = if t.prec <= 9: 4 elif t.prec <= 19: 8 elif t.prec <= 28: 12 else: 16
    result.le cast[int64](d.lo), min(n, 8)
    if n > 8: result.le cast[int64](d.hi), n - 8
  of tDate: result.le v.i div TicksDay, 3
  of tTime: result = timeB(v.i mod TicksDay, t.scale)
  of tDateTime2: result = timeB(v.i mod TicksDay, t.scale); result.le v.i div TicksDay, 3
  of tDTO: result = timeB(v.i mod TicksDay, t.scale); result.le v.i div TicksDay, 3; result.le v.aux, 2
  of tVarchar, tChar, tText: result = toCp((if v.kind == vStr: v.s[] else: toStr(v, t)), c.pageReseau(t))
  of tNVarchar, tNChar, tNText, tXml: result = u16(if v.kind == vStr: v.s[] else: toStr(v, t))
  else: result = (if v.kind in {vBin, vStr}: v.s[] else: toStr(v, t))
proc plp(o: var string, b: string) =
  o.le b.len, 8
  if b.len > 0: o.le b.len, 4; o.add b
  o.le 0, 4
proc putVal(c: Conn, o: var string, v: Value, t0: SqlType) =
  var t = t0
  var v = v
  if c.ver < 0x73000000'u32 and t.id in {tDate, tTime, tDateTime2, tDTO}:
    if not v.isNull: v = sv(toStr(v, t))
    t = ty(tNVarchar, 34)
  case t.id
  of tJson:
    if not c.json: c.putVal(o, v, ty(tNVarchar, -1))
    elif v.isNull: o.add "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF"
    else: o.plp v.s[]
  of tVector:
    if not c.natif(t): c.putVal(o, (if v.isNull: v else: sv(toStr(v, t))), ty(tVarchar, -1))
    elif v.isNull: o.add "\xFF\xFF"
    else:
      o.le v.s[].len + 8, 2
      o.add "\xA9\x01"; o.le t.len, 2; o.add chr(t.scale); o.add "\0\0\0"; o.add v.s[]
  of tGeog, tGeom: (if v.isNull: o.add "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF" else: o.plp v.s[])
  of tVarchar, tChar, tNVarchar, tNChar, tVarbinary, tBinary, tText, tNText, tImage, tTimestamp, tXml, tTable, tCursor:
    let mx = t.len < 0 or t.id in {tText, tNText, tImage, tXml} or (t.id == tNVarchar and t.len > 4000)
    if v.isNull:
      if mx: o.add "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF" else: o.add "\xFF\xFF"
    else:
      let b = c.rawVal(v, t)
      if mx: o.plp b
      else:
        let lim = min(65534, max(1, t.len) * (if t.id in {tNVarchar, tNChar}: 2 else: 1))
        let k = if t.id in {tTable, tCursor, tTimestamp}: b.len else: min(b.len, lim)
        o.le k, 2; o.add b[0 ..< k]
  of tVariant:
    if v.isNull: o.le 0, 4; return
    var (bt, props, b) = (0, "", "")
    let t = v.typeVariant
    var w = v
    if v.kind == vStr: w.aux = 0
    case t.id
    of tBit, tTiny, tSmall, tInt, tBig, tReal, tFloat, tMoney, tSmallMoney, tDateTime, tSmallDT: bt = t.fixe.ord
    of tDec: bt = (if t.len == 1: 0x6C else: 0x6A); props = chr(t.prec) & chr(t.scale)
    of tGuid: bt = 0x24
    of tDate: bt = 0x28
    of tTime: bt = 0x29; props = $chr(t.scale)
    of tDateTime2: bt = 0x2A; props = $chr(t.scale)
    of tDTO: bt = 0x2B; props = $chr(t.scale)
    of tVarchar, tChar: bt = (if t.id == tChar: 0xAF else: 0xA7); props = c.colla(t) & "\x40\x1F"
    of tNVarchar, tNChar: bt = (if t.id == tNChar: 0xEF else: 0xE7); props = c.colla(t) & "\x40\x1F"
    of tBinary: bt = 0xAD; props = "\x40\x1F"
    else: bt = 0xA5; props = "\x40\x1F"
    b = c.rawVal(w, (if t.id == tDec: ty(tDec, 0, 38, t.scale) else: t))        # un nombre décimal y occupe toujours 17 octets
    o.le b.len + 2 + props.len, 4; o.add chr(bt); o.add chr(props.len); o.add props; o.add b
  else:
    if v.isNull: o.add '\0'
    else: (let b = c.rawVal(v, t); o.add chr(b.len); o.add b)

# ---- résultats ----
proc attention(c: Conn): bool
proc annoncer(k: TdsSink) =
  ## transactions ouvertes, validées, annulées : annoncées là où elles ont lieu, avant ce qui suit
  let ev = k.c.s.evts
  k.c.s.evts = ""
  let id = "\x01\x00\x00\x00" & chr(k.c.s.id and 255) & "\x00\x00\x00"
  for e in ev:
    let o = chr(case e
      of 'B': 8
      of 'C': 9
      else: 10) & (if e == 'B': "\x08" & id & "\0" else: "\0\x08" & id)
    k.c.outb.add '\xE3'; k.c.outb.le o.len, 2; k.c.outb.add o
proc flushDone(k: TdsSink, more: bool) =
  defer: (if more and k.c.s != nil and k.c.s.evts != "": k.annoncer)
  if k.pend == "": return
  var d = k.pend
  let st = k.pendSt or (if more: 1 else: 0)
  d[1] = chr(st and 255); d[2] = chr(st shr 8)
  k.c.outb.add d
  k.pend = ""
  if k.c.outb.len > 32_000_000:
    horsMonde: k.c.send(false)
proc doneTok(k: TdsSink, tok, st, cmd: int, n: int) =
  k.flushDone(true)
  var o = ""
  o.add chr(tok); o.le st, 2; o.le cmd and 0xffff, 2
  o.le max(0, n), (if k.c.ver >= 0x72000000'u32: 8 else: 4)
  k.pend = o; k.pendSt = st
method meta*(k: TdsSink, cols: seq[RCol]) =
  k.flushDone(true)
  k.cols = cols
  let c = k.c
  k.fixes.setLen 0
  let deduites = c.s.origines and k.tablesDe.len == 0
  if deduites:
    for x in cols: (if x.tbl != nil and x.ob > 0 and not k.tablesDe.anyIt(it.t == x.tbl): k.tablesDe.add (x.tbl, (if x.tbl.isTemp or x.tbl.schema == "": "" else: "[" & x.tbl.schema.replace("]", "]]") & "].") & "[" & x.tbl.name.replace("]", "]]") & "]"))
  defer: (if deduites: k.tablesDe = @[])
  if k.sansMeta:
    for x in cols: k.fixes.add (not x.nullable and x.typ.fixe != '\0')
    c.outb.add "\x81\xFF\xFF"
    return
  c.outb.add '\x81'; c.outb.le cols.len, 2
  for x in cols:
    c.outb.le 0, (if c.ver >= 0x72000000'u32: 4 else: 2)
    c.outb.le (if x.nullable: 1 else: 0) or (if deduites: 8 elif k.tablesDe.len > 0 and (x.tbl == nil or x.ob == 0): 0 elif k.tablesDe.len > 0: 4 else: 8) or (if x.ident: 0x10 else: 0) or (if x.tbl != nil and x.ob in 1 .. x.tbl.cols.len and x.tbl.cols[x.ob - 1].jeu: 0x400 else: 0), 2
    let f = (if x.nullable: '\0' else: x.typ.fixe)
    k.fixes.add f != '\0'
    if f != '\0': c.outb.add f else: c.outb.add c.tinfo(x.typ)
    c.outb.bvar x.name
  if k.tablesDe.len > 0:
    # curseur de l'API : TABNAME et COLINFO disent au pilote quelle colonne de quelle table il peut modifier
    var o = ""
    for t in k.tablesDe:
      let p = nomDe(t.nom)
      o.add chr(p.len); (for x in p: o.usvar x)
    c.outb.add '\xA4'; c.outb.le o.len, 2; c.outb.add o
    o = ""
    for i, x in cols:
      var j = -1
      for q, t in k.tablesDe: (if j < 0 and x.tbl == t.t and x.ob in 1 .. t.t.cols.len: j = q)
      o.add chr((i + 1) and 255); o.add chr(j + 1)
      if j < 0: (o.add (if x.hidden: '\x14' else: '\x04'); continue)
      let base = k.tablesDe[j].t.cols[x.ob - 1]
      var cle = false
      for ix in k.tablesDe[j].t.ixs: (if ix.pk: (for y in ix.keys: (if y.c == x.ob - 1: cle = true)))
      let autre = base.name != x.name
      o.add chr((if cle: 8 else: 0) or (if autre: 0x20 else: 0))
      if autre: o.bvar base.name
    c.outb.add '\xA5'; c.outb.le o.len, 2; c.outb.add o
method row*(k: TdsSink, r: Row) =
  let n = k.c.outb.len
  k.c.outb.add '\xD1'
  for i in 0 ..< k.cols.len:
    if not k.fixes[i]: k.c.putVal(k.c.outb, r[i], k.cols[i].typ)
    elif not r[i].isNull: k.c.outb.add k.c.rawVal(r[i], k.cols[i].typ)
    else:
      # annoncée jamais nulle : le protocole ne sait plus le dire
      when defined(verif):
        stderr.writeLine("NULL IMPREVU ", k.cols[i].name, " ", k.cols[i].typ.id)
        quit 9
      k.c.outb.setLen n
      raise err(50000, "Valeur NULL inattendue dans la colonne " & k.cols[i].name & ", annoncée non nulle.")
  if k.c.outb.len > 4_000_000:
    horsMonde: k.c.send(false)
    if k.c.attention: (k.c.s.cancel = true; raise err(0, "Annulé par le client", 11))
method done*(k: TdsSink, count: int, cmd: int) =
  let tok = if k.rpc or k.c.s.nest > 0: 0xFF else: 0xFD
  if count == -1:
    if tok == 0xFD and cmd != 0: k.doneTok(tok, 0, cmd, 0)        # NOCOUNT : fin d'instruction sans nombre, au niveau du lot seulement
    return
  if count == -2: k.doneTok(tok, 2, 0, 0)
  elif count == -3: k.doneTok(tok, 0, cmd, 0)          # définition : une fin d'instruction, sans nombre de lignes
  else: k.doneTok(tok, 0x10, cmd, count)
method info*(k: TdsSink, num, state, sev: int, msg: string, line: int, prc: string) =
  if num == -1: return
  k.flushDone(true)
  let sev = (if sev == 10: 0 else: sev)          # comme SQL Server : la gravité 10 est annoncée 0
  var b = ""
  b.le num, 4; b.add chr(max(0, state) and 255); b.add chr(sev)
  b.usvar msg; b.bvar srv.cfg.serverName; b.bvar prc
  b.le max(line, 1), (if k.c.ver >= 0x72000000'u32: 4 else: 2)
  k.c.outb.add (if sev > 10: '\xAA' else: '\xAB'); k.c.outb.le b.len, 2; k.c.outb.add b
proc envTok(c: Conn, what: int, a, b: string, raw = false) =
  c.sink.flushDone(true)
  var o = ""
  o.add chr(what)
  if raw: o.add chr(a.len); o.add a; o.add chr(b.len); o.add b
  else: o.bvar a; o.bvar b
  c.outb.add '\xE3'; c.outb.le o.len, 2; c.outb.add o
method direct*(k: TdsSink): bool = true
method enAttente*(k: TdsSink): int = k.c.outb.len
method pousser*(k: TdsSink, tout: bool) =
  ## les paquets pleins ; avec tout, le reste aussi, dans un paquet court non final : le client voit alors ce qui précède une attente
  horsMonde: k.c.send(false)
  if tout and k.c.outb.len > 0:
    let o = k.c.outb
    k.c.outb = ""
    inc k.c.seqn
    k.c.reste = 0
    try:
      horsMonde: k.c.net.envoyer(chr(k.c.ptype) & "\0" & chr((o.len + 8) shr 8) & chr((o.len + 8) and 255) & chr((k.c.s.id shr 8) and 255) & chr(k.c.s.id and 255) & chr(k.c.seqn and 255) & "\0" & o)
    except OSError, TlsErr: k.c.dead = true
method flushOut*(k: TdsSink) =
  ## pause du débogueur : le client doit déjà voir les résultats et messages produits
  k.flushDone(true)
  k.pousser(true)
method env*(k: TdsSink, what: int, a, b: string) =
  k.c.envTok(what, a, b)
  if what == 1:                    # la base change : la collation annoncée aussi
    pageBase = decrireColl(k.c.s.db.collation).page
    k.c.envTok(7, k.c.colla(ty(tVarchar, 1)), "", true)

proc readMsg(c: Conn): tuple[t, st: int, b: string] =
  while true:
    let h = c.net.recevoir(8)
    let l = (h[2].ord shl 8) or h[3].ord
    if l < 8 or l > 65535: raise newException(IOError, "trame invalide")
    result.t = h[0].ord
    result.st = result.st or h[1].ord
    result.b.add c.net.recevoir(l - 8)
    if (h[1].ord and 1) != 0: break
    if result.b.len > 1_500_000_000: raise newException(IOError, "message trop long")
proc attention(c: Conn): bool =
  ## annulation demandée pendant l'exécution ?
  let b = c.net.apercu
  if b == -2: c.dead = true; return true
  b == 0x06
proc tranEnv(c: Conn, was: int) =
  ## annonce au pilote les transactions ouvertes, validées et annulées qui ne l'ont pas encore été
  if c.s.evts != "": c.sink.flushDone(true)
proc direEtat(c: Conn) =
  ## annonce au pilote ce qui a changé dans la session, pour qu'il la retrouve après une coupure ({MS-TDS} SESSIONSTATE).
  ## État 0 : les réglages ; état 1 : la session peut-elle être reprise ?
  if not c.reprise: return
  proc jeton(c: Conn, id: int, v: string, repris: bool) =
    inc c.seqEtat
    c.outb.add '\xE4'; c.outb.le 4 + 1 + 1 + (if v.len < 255: 1 else: 5) + v.len, 4
    c.outb.le c.seqEtat, 4; c.outb.add (if repris: '\1' else: '\0'); c.outb.add chr(id)
    if v.len < 255: c.outb.add chr(v.len) else: (c.outb.add '\xFF'; c.outb.le v.len, 4)
    c.outb.add v
  let (e, r) = (c.s.etatSession, c.s.reprenable)
  if e == c.etatDit and r == c.reprenableDit: return
  c.sink.flushDone(true)
  if e != c.etatDit: c.jeton(0, e, true)
  if r != c.reprenableDit: c.jeton(1, (if r: "\1" else: "\0"), r)
  c.etatDit = e; c.reprenableDit = r
proc etatsDe(b: string, i0: int): tuple[base, langue: string, etats: Table[int, string]] =
  ## moitié d'une demande de reprise : base, collation, langue, puis les états ; i0 : après sa longueur
  var i = i0
  proc court(k: int): string = (let n = b[i].ord * k; result = b[i + 1 .. i + n]; i += 1 + n)
  if i < b.len: result.base = from16(court(2))
  if i < b.len: discard court(1)
  if i < b.len: result.langue = from16(court(2))
  while i + 1 < b.len:
    let id = b[i].ord
    var n = b[i + 1].ord
    i += 2
    if n == 255: (n = b[i].ord or (b[i + 1].ord shl 8); i += (if i + 4 + n <= b.len and b[i + 2] == '\0' and b[i + 3] == '\0': 4 else: 2))
    result.etats[id] = b[i ..< i + n]
    i += n
proc finish(c: Conn, ok: bool, rpc = false, ret = 0, outs: seq[tuple[rang: int, n: string, v: Value, t: SqlType]] = @[]) =
  let k = c.sink
  if c.s.cancel:
    # comme SQL Server : la réponse interrompue se termine par une erreur, puis un second message accuse réception de la demande d'annulation
    if not c.dead:
      horsMonde: discard c.readMsg
    k.pend = ""; c.outb.setLen min(c.reste, c.outb.len)
    k.doneTok(0xFD, 2, 0, 0); k.flushDone(false)
    horsMonde: c.send(true)
    c.seqn = 0
    k.doneTok(0xFD, 0x20, 0, 0); k.flushDone(false)
  elif rpc:
    if not ok and k.pend == "" and c.s.lastErr notin [201, 586, 2812, 8144, 8145, 8178, 8179]: k.doneTok(0xFF, 2, 0, 0)          # l'instruction en erreur se termine ; l'appel, lui, rend encore son code et ses paramètres
    k.flushDone(true)
    c.direEtat
    if ok or outs.len > 0:
      c.outb.add '\x79'; c.outb.le (if ok: ret else: -6), 4
      for x in outs:
        c.outb.add '\xAC'; c.outb.le max(x.rang, 0), 2; c.outb.bvar x.n; c.outb.add (if x.rang < 0: '\2' else: '\1')
        c.outb.le 0, (if c.ver >= 0x72000000'u32: 4 else: 2); c.outb.le 0, 2
        c.outb.add c.tinfo(x.t); c.putVal(c.outb, x.v, x.t)
    k.doneTok(0xFE, (if ok: 0 else: 2), 0xE0, 0); k.flushDone(false)
  else:
    if not ok: k.doneTok(0xFD, 2, 0, 0)
    elif k.pend == "": k.doneTok(0xFD, 0, 0, 0)
    if c.reprise and c.s.tran == 0 or c.reprenableDit:
      # avant la fin du lot : elle reste la dernière
      let (p, st) = (k.pend, k.pendSt)
      k.pend = ""
      c.direEtat
      k.pend = p; k.pendSt = st
    k.flushDone(false)

proc headers(c: Conn, r: Rdr) =
  if c.ver >= 0x72000000'u32 and r.b.len >= 4: (let n = r.n(4); (if n >= 4 and n <= r.b.len: r.i = n else: r.i = 0))

proc doRpc(c: Conn, r: Rdr) =
  let s = c.s
  while r.i < r.b.len:
    var nm = ""
    let k = r.n(2)
    if k == 0xFFFF:
      let id = r.n(2)
      nm = (case id
        of 10: "sp_executesql"
        of 11: "sp_prepare"
        of 12: "sp_execute"
        of 13: "sp_prepexec"
        of 14: "sp_prepexecrpc"
        of 15: "sp_unprepare"
        of 1: "sp_cursor"
        of 2: "sp_cursoropen"
        of 3: "sp_cursorprepare"
        of 4: "sp_cursorexecute"
        of 5: "sp_cursorprepexec"
        of 6: "sp_cursorunprepare"
        of 8: "sp_cursoroption"
        of 7: "sp_cursorfetch"
        of 9: "sp_cursorclose"
        else: "sp_cursor_" & $id)
    else: nm = from16(r.nb(k * 2))
    c.sink.sansMeta = (r.n(2) and 2) != 0 and nm == "sp_cursorfetch"        # le client connaît déjà les colonnes et n'en veut pas de nouvelles
    var args: seq[Arg]
    var boxes: seq[VarBox]
    proc argument() =
      let pn = r.bv8.toLowerAscii
      let st = r.n(1)
      let k0 = r.b[r.i].ord
      var tv: seq[tuple[n: string, t: SqlType]]
      r.udtCourt = true
      let t = r.rdType(tv)
      let fixed = k0 in [0x1F, 0x30, 0x32, 0x34, 0x38, 0x7F, 0x3B, 0x3E, 0x3C, 0x7A, 0x3D, 0x3A]
      let b = VarBox(t: t, v: Null)
      if t.id == tTable:
        discard r.bv8; discard r.bv8
        let tn = r.bv8
        let o = s.db.objs.getOrDefault("$type." & lc(tn))
        if o == nil or o.tbl == nil: raise err(2715, "Cannot find data type " & tn & ".")
        let x = Tbl(name: tn, cols: o.tbl.cols, isVar: true)
        x.initData
        let nc = r.n(2)
        var ct: seq[SqlType]
        var cf: seq[bool]
        if nc != 0xFFFF:
          for _ in 1 .. nc: (discard r.n(4); discard r.n(2); let q = r.b[r.i].ord; ct.add r.rdType(tv); cf.add q in [0x30, 0x32, 0x34, 0x38, 0x7F, 0x3B, 0x3E, 0x3C, 0x7A, 0x3D, 0x3A]; discard r.bv8)
        while true:
          let tk = r.n(1)
          if tk == 0: break
          if tk in [0x10, 0x11]: (let m = r.n(2); discard r.nb(m * (if tk == 0x10: 3 else: 2)))
        while r.n(1) == 1:
          var row: Row
          for q in 0 ..< ct.len: row.add x.coerce(q, r.rdVal(ct[q], cf[q]), ct[q].sansPage)
          discard x.rawAdd(row)
        b.tbl = x
      else: b.v = r.rdVal(t, fixed)
      b.t = b.t.sansPage
      if b.v.kind == vFloat and b.v.f.classify in {fcNan, fcInf, fcNegInf}: raise err(8023, "The incoming tabular data stream (TDS) remote procedure call (RPC) protocol stream is incorrect. Parameter " & $(args.len + 1) & " (\"" & pn & "\"): The supplied value is not a valid instance of data type " & t.baseName & ". Check the source data for invalid values. An example of an invalid value is data of numeric type with scale greater than precision.")
      boxes.add b
      args.add (pn, b.v, (if (st and 2) != 0: ty(tTable) else: b.t), (if (st and 1) != 0 or b.tbl != nil: b else: nil))
    # valeur ou type que le serveur ne peut pas lire : une erreur, et la connexion reste utilisable
    var illisible: SqlErr
    while illisible == nil and r.i < r.b.len and r.b[r.i] notin {'\xFF', '\x80'}:
      try: argument()
      except SqlErr as e: illisible = e
      except IndexDefect, RangeDefect, CatchableError: illisible = err(8023, "The incoming tabular data stream (TDS) remote procedure call (RPC) protocol stream is incorrect. Parameter " & $(args.len + 1) & " (\"\"): The supplied value is not a valid instance of data type.")
    if illisible != nil: r.i = r.b.len
    if r.i < r.b.len: inc r.i
    c.sink.rpc = true
    var ret = 0
    let was = s.tran
    proc outsOf(): seq[tuple[rang: int, n: string, v: Value, t: SqlType]] =
      for i, a in args: (if a.box != nil and a.box.tbl == nil: result.add (i, a.name, a.box.v, a.box.t))
    s.lastSql = nm
    s.frame.vars = initTable[string, VarBox]()
    let t0 = getMonoTime()
    var ok = s.guarded(proc() =
      if illisible != nil: raise illisible
      case nm.toLowerAscii.split('.')[^1]
      of "sp_executesql":
        s.lastSql = toStr(args[0].v, args[0].t)
        for x in args.mitems: (if x.name in ["@stmt", "@statement", "@params", "@parameters"]: x.name = "")
        ret = s.callProc(@["sp_executesql"], args)
      else:
        ret = s.callProc(nomDe(nm), args))
    if auditActif(): ok = s.auditerFin("RCM", (if ciEq(nm, "sp_executesql"): s.lastSql else: nm), ok, (getMonoTime() - t0).inMicroseconds)
    c.tranEnv(was)
    var outs = (if illisible == nil: outsOf() else: @[])
    if ok and s.rendu.t.id != tNull: outs.insert (-1, "", s.rendu.v, s.rendu.t), 0
    s.rendu = (Null, ty(tNull))
    c.finish(ok, true, ret, outs)
    if not ok: r.i = r.b.len           # une erreur qui arrête le lot arrête aussi les appels qui le suivent dans le même message
    c.sink.rpc = false; c.sink.sansMeta = false
    if r.i < r.b.len and c.outb.len > 0:
      # d'autres RPC suivent : le dernier DONEPROC doit annoncer une suite
      let p = c.outb.len - (if c.ver >= 0x72000000'u32: 13 else: 9)
      c.outb[p + 1] = chr(c.outb[p + 1].ord or 1)

proc doBulk(c: Conn, r: Rdr) =
  let s = c.s
  let t = c.bulk.t
  var n = 0
  let ok = s.guarded(proc() =
    if t == nil: raise err(4002, "Copie en masse sans instruction INSERT BULK préalable.")
    if r.n(1) != 0x81: raise err(4002, "The incoming tabular data stream (TDS) protocol stream is incorrect.")
    let nc = r.n(2)
    var ct: seq[SqlType]
    var cf: seq[bool]
    var cols: seq[int]
    var tv: seq[tuple[n: string, t: SqlType]]
    for _ in 1 .. nc:
      discard r.n(if c.ver >= 0x72000000'u32: 4 else: 2); discard r.n(2)
      let q = r.b[r.i].ord
      ct.add r.rdType(tv); cf.add q in [0x30, 0x32, 0x34, 0x38, 0x7F, 0x3B, 0x3E, 0x3C, 0x7A, 0x3D, 0x3A]
      if ct[^1].id in {tText, tNText, tImage}: (let m = r.n(2); discard r.nb(m * 2))
      let cn = r.bv8
      let i = t.colIdx(cn)
      if i < 0: raise err(207, "Invalid column name '" & cn & "'.")
      cols.add i
      if c.bulk.longs.getOrDefault(lc(cn)) > 0 and ct[^1].len > 0 and ct[^1].id in Strs + Bins: ct[^1].len = c.bulk.longs[lc(cn)]          # la longueur annoncée par INSERT BULK l'emporte
    var rows: seq[Row]
    while r.i < r.b.len:
      let tk = r.n(1)
      if tk == 0xD1:
        var x: Row
        for q in 0 ..< nc: x.add r.rdVal(ct[q], cf[q], true)
        rows.add x
      elif tk == 0xD2:
        let bm = r.nb((nc + 7) div 8)
        var x: Row
        for q in 0 ..< nc: x.add (if (bm[q div 8].ord shr (q mod 8) and 1) == 1: Null else: r.rdVal(ct[q], cf[q], true))
        rows.add x
      else: break
    for x in rows:
      for q, v in x:
        if v.kind == vStr and ct[q].len > 0 and charLen(v.s[]) > ct[q].len or v.kind == vBin and ct[q].len > 0 and ct[q].id in Bins and v.s[].len > ct[q].len: raise err(4815, "Received an invalid column length from the bcp client for colid " & $(q + 1) & ".")
    s.bulkInsert(t, cols, ct.mapIt(it.sansPage), rows, "FIRE_TRIGGERS" in c.bulk.options, "KEEP_NULLS" in c.bulk.options, "CHECK_CONSTRAINTS" in c.bulk.options)
    n = rows.len)
  if ok: c.sink.doneTok(0xFD, 0x10, 0xF0, n); c.sink.flushDone(false)
  else: c.finish(false)
  c.bulk = (nil, initTable[string, int](), initHashSet[string]())

proc login(c: Conn, b: string): bool =
  proc fld(at: int): string =
    let o = b[at].ord or (b[at+1].ord shl 8)
    let n = (b[at+2].ord or (b[at+3].ord shl 8)) * 2
    if o + n <= b.len: b[o ..< o + n] else: ""
  c.ver = b[4].uint32 or (b[5].uint32 shl 8) or (b[6].uint32 shl 16) or (b[7].uint32 shl 24)
  let ps = b[8].ord or (b[9].ord shl 8)
  if ps in 512..32767: c.pkt = ps
  # extensions demandées : types json (0x0D) et vector (0x0E)
  var ext = ""
  var rendu = ""                # état d'une session coupée, que le pilote rapporte
  if (b[27].ord and 0x10) != 0 and b.len > 60:
    proc n32(i: int): int = (if i + 4 <= b.len: b[i].ord or (b[i + 1].ord shl 8) or (b[i + 2].ord shl 16) or (b[i + 3].ord shl 24) else: 0)
    var i = n32(b[56].ord or (b[57].ord shl 8))
    while i > 0 and i + 5 < b.len and b[i] != '\xFF':
      let (id, n) = (b[i].ord, n32(i + 1))
      if id == 0x01: (c.reprise = true; (if n > 8 and i + 5 + n <= b.len: rendu = b[i + 5 ..< i + 5 + n]))
      elif id == 0x0A: (c.utf8 = true; ext.add "\x0A\x01\0\0\0\x01")
      elif id == 0x0D and n >= 1 and b[i + 5].ord >= 1: (c.json = true; ext.add "\x0D\x01\0\0\0\x01")
      elif id == 0x0E and n >= 1 and b[i + 5].ord >= 1: (c.vect = min(2, b[i + 5].ord); ext.add "\x0E\x01\0\0\0" & chr(c.vect))
      i += 5 + max(0, n)
  let s = c.s
  s.host = from16(fld(36)); s.user = from16(fld(40)); s.app = from16(fld(48))
  var pw = fld(44)
  for ch in pw.mitems: (let x = ch.ord xor 0xA5; ch = chr(((x and 15) shl 4) or (x shr 4)))
  let lang = from16(fld(64))
  var dbn = from16(fld(68))
  var repris: array[2, tuple[base, langue: string, etats: Table[int, string]]]
  if rendu != "":
    proc n32(i: int): int = rendu[i].ord or (rendu[i + 1].ord shl 8) or (rendu[i + 2].ord shl 16) or (rendu[i + 3].ord shl 24)
    let n0 = n32(0)
    if n0 >= 3 and 8 + n0 <= rendu.len:
      repris[0] = etatsDe(rendu[4 ..< 4 + n0], 0)
      repris[1] = etatsDe(rendu[8 + n0 .. ^1], 0)
      if repris[1].base != "": dbn = repris[1].base elif repris[0].base != "": dbn = repris[0].base
  let cfg = srv.cfg
  let essai = s.connexion(from16(pw))
  if not essai.ok:
    s.auditerConnexion(false, essai.motif)
    stderr.writeLine "Connexion refusée : ", net(s.user), " depuis ", s.adresse, " (", essai.motif, ")"
    c.sink.info(18456, 1, 14, "Login failed for user '" & s.user & "'.", 1, "")
    c.sink.doneTok(0xFD, 2, 0, 0); c.sink.flushDone(false)
    return false
  if dbn == "" and not s.estSysadmin:            # base par défaut du compte ; à défaut, master
    let d = findDb(baseDefaut(s.user))
    if d != nil and d.restaure == "" and s.accede(d): s.db = d
  if dbn != "":
    let d = findDb(dbn)
    if d == nil or d.restaure != "" or not s.accede(d):
      s.auditerConnexion(false, "base inaccessible : " & dbn)
      c.sink.info(4060, 1, 11, "Cannot open database \"" & dbn & "\" requested by the login. The login failed.", 1, "")
      c.sink.info(18456, 1, 14, "Login failed for user '" & s.user & "'.", 1, "")
      c.sink.doneTok(0xFD, 2, 0, 0); c.sink.flushDone(false)
      return false
    s.db = d
  if not s.tirerLogon:
    s.auditerConnexion(false, "refusée par un déclencheur LOGON")
    stderr.writeLine "Connexion refusée : ", net(s.user), " depuis ", s.adresse, " (déclencheur LOGON)"
    c.sink.info(17892, 1, 14, "Logon failed for login '" & s.user & "' due to trigger execution.", 1, "")
    c.sink.doneTok(0xFD, 2, 0, 0); c.sink.flushDone(false)
    return false
  s.auditerConnexion(true, "")
  if lang != "": s.lang = lang; (if lang.toLowerAscii.startsWith("fr"): (s.datefirst = 1; jourDabord = true))
  s.langue0 = s.lang
  let initial = s.etatSession
  if rendu != "":
    let e = repris[1].etats.getOrDefault(0, repris[0].etats.getOrDefault(0))
    if e != "": s.rendreEtat(e)
    let l = (if repris[1].langue != "": repris[1].langue else: repris[0].langue)
    if l != "": s.lang = l
  if c.reprise:
    let i0 = repris[0].etats.getOrDefault(0, initial)
    ext.add "\x01"; ext.le 2 + i0.len, 4; ext.add "\0" & chr(i0.len) & i0
    c.etatDit = (if rendu != "": s.etatSession else: initial); c.reprenableDit = true
  c.envTok(1, s.db.name, "master")
  c.sink.info(5701, 2, 0, "Changed database context to '" & s.db.name & "'.", 1, "")
  c.envTok(7, c.colla(ty(tVarchar, 1)), "", true)
  c.envTok(2, s.lang, "")
  c.sink.info(5703, 1, 0, "Changed language setting to " & s.lang & ".", 1, "")
  c.envTok(4, $c.pkt, "4096")
  var a = "\x01"
  let v = c.ver
  for k in countdown(3, 0): a.add chr(int((v shr (8 * k)) and 255))
  a.bvar "sonaliwan SQL Server"
  let p = cfg.version.split('.')
  let bd = parseInt(p[2])
  a.add chr(parseInt(p[0])); a.add chr(parseInt(p[1])); a.add chr(bd shr 8); a.add chr(bd and 255)
  c.outb.add '\xAD'; c.outb.le a.len, 2; c.outb.add a
  if ext != "": (c.outb.add '\xAE'; c.outb.add ext; c.outb.add '\xFF')
  c.sink.doneTok(0xFD, 0, 0, 0); c.sink.flushDone(false)
  true

when defined(windows):
  proc sockShutdown(s: SocketHandle, how: cint): cint {.stdcall, importc: "shutdown", dynlib: "ws2_32.dll".}
else:
  proc sockShutdown(s: SocketHandle, how: cint): cint {.importc: "shutdown", header: "<sys/socket.h>".}
proc diagnostic(b: string): bool =
  ## KILL, sp_who, vues de l'état du serveur, réglages de session : ils doivent répondre même quand un écrivain attend la fin d'une longue lecture
  var t = newStringOfCap(b.len div 2)
  for i in countup(0, b.len - 2, 2): (if b[i + 1] == '\0': t.add toLowerAscii(b[i]))
  let u = t.strip(chars = {'\0' .. ' '})          # l'en-tête du message précède le texte
  if u.startsWith("set ") or u.startsWith("use "):        # réglages envoyés par les pilotes à la connexion
    var pur = true
    for x in ["select", "insert", "update", "delete", "merge", "exec", "while", "create"]: (if x in u: pur = false)
    if pur: return true
  for x in ["kill ", "sp_who", "sp_lock", "sp_atlas_verrous", "sp_atlas_transactions", "sp_atlas_temporaires", "dm_exec_", "dm_tran_", "dm_os_", "sysprocesses"]: (if x in t: return true)
var tlsServeur*: Contexte      ## nil : le serveur ne chiffre pas
proc noterChiffre(s: Sess, t: string) =
  ## d'autres sessions lisent ce texte (sys.dm_exec_connections) : il change monde arrêté
  prendreMoteur(true, true)
  arreter()
  s.chiffre = t
  repartir()
  rendreMoteur()
proc prelogin(c: Conn, b: string) =
  ## Annonce la version et négocie le chiffrement. Le client dit ce qu'il veut (0 : identification seulement, 1 : tout,
  ## 2 : rien, 3 : tout, exigé), le serveur répond, puis la poignée de main TLS suit dans des paquets 0x12.
  var veut = 2
  var i = 0
  while i + 5 <= b.len and b[i] != '\xFF':
    let o = (b[i + 1].ord shl 8) or b[i + 2].ord
    if b[i] == '\1' and o < b.len: veut = b[o].ord and 0x7F
    i += 5
  let exige = srv.cfg.tls == "obligatoire"
  let rep = (
    if c.net.chiffre != "": 1                       # mode strict : tout est déjà chiffré
    elif tlsServeur == nil: 2
    elif exige: (if veut == 1: 1 else: 3)
    elif veut in [1, 3]: 1
    elif veut == 0: 0
    else: 2)
  let v = srv.cfg.version.split('.')
  let bd = parseInt(v[2])
  let ver = chr(parseInt(v[0])) & chr(parseInt(v[1])) & chr(bd shr 8) & chr(bd and 255) & "\0\0"
  var o = ""
  var off = 5 * 4 + 1
  for (t, l) in [(0, 6), (1, 1), (2, 1), (4, 1)]: (o.add chr(t); o.add chr(off shr 8); o.add chr(off and 255); o.add chr(l shr 8); o.add chr(l and 255); off += l)
  o.add '\xFF'; o.add ver; o.add chr(rep); o.add '\0'; o.add '\0'
  c.outb = o; c.send(true)
  if c.net.chiffre != "" or rep == 2: return
  if veut == 2: (c.dead = true; return)             # chiffrement exigé, client qui ne sait pas faire
  c.net.accepterTls(tlsServeur, dansTds = true)
  c.loginSeul = rep == 0
  c.s.noterChiffre(if c.loginSeul: "" else: c.net.chiffre)
proc serve*(sock: Socket) =
  let c = Conn(net: nouveauCanal(sock), ptype: 4, pkt: 4096, ver: 0x74000004'u32)
  let k = TdsSink(c: c)
  c.sink = k
  # une connexion n'attend ni la fin d'une longue lecture, ni les écrivains en file : la liste des sessions change monde arrêté
  let adresse = (try: sock.getPeerAddr[0] except OSError: "")
  prendreMoteur(true, true)
  arreter()
  let s = newSess(k)
  s.status = "sleeping"
  s.adresse = adresse
  s.poll = proc(): bool = c.attention
  s.tuer = proc() {.gcsafe.} = (c.dead = true; discard sockShutdown(sock.getFd, 2))
  sessions.add s
  repartir()
  rendreMoteur()
  c.s = s
  var logged = false
  try:
    if tlsServeur != nil and c.net.premierOctet == 0x16:
      # TDS 8, mode strict : TLS d'abord, TDS ensuite
      c.net.accepterTls(tlsServeur, dansTds = false)
      s.noterChiffre(c.net.chiffre)
    while not c.dead:
      let m = c.readMsg
      if c.dead: break
      c.seqn = 0
      if m.t == 0x12:
        c.prelogin(m.b)
        continue
      if m.t == 0x10:
        if srv.cfg.tls == "obligatoire" and c.net.chiffre == "": break      # jamais d'identification en clair
        if c.loginSeul: (c.net.quitterTls; c.loginSeul = false)
        besoins = default(Besoins)
        s.prendre(true, true)
        try: logged = c.login(m.b) finally: rendreMoteur()
        c.send(true)
        if not logged: break
        continue
      if not logged: break
      if (m.st and 0x02) != 0 and m.t != 0x06:
        # demande abandonnée par le client en cours d'envoi : rien n'est exécuté
        k.doneTok(0xFD, 2, 0, 0); k.flushDone(false); c.send(true); continue
      if m.t == 0x06:
        k.doneTok(0xFD, 0x20, 0, 0); k.flushDone(false); c.send(true); continue
      # requêtes et appels commencent avec les lectures des autres sessions ; chaque instruction décide ensuite (run1)
      let partage = m.t in [0x01, 0x03, 0x0E] and (m.st and 0x18) == 0
      s.passe = partage and m.t != 0x0E and m.b.len < 20_000 and diagnostic(m.b)
      besoins = default(Besoins)
      s.prendre(partage, s.passe)
      try:
        if (m.st and 0x18) != 0: (let d = s.db; s.resetSess; s.db = d; c.etatDit = s.etatSession; c.reprenableDit = true)
        var r = Rdr(b: m.b)
        let was = s.tran
        s.evts = ""
        pageBase = pageDe(SqlType(id: tVarchar, collN: collDe(s.db.collation).n))
        case m.t
        of 0x01:
          c.headers(r)
          let sql = from16(r.b[r.i .. ^1])
          enCours(sql)
          if sql.strip.toUpperAscii.startsWith("INSERT BULK"):
            let ok = s.guarded(proc() =
              let ib = lireInsertBulk(sql.strip[11 .. ^1])
              let t = s.findTbl(ib.nom)
              if t == nil: raise err(208, "Invalid object name.")
              s.exigeInsertion(t)
              c.bulk = (t, ib.longs, ib.options))
            c.finish(ok)
          else:
            let ok = s.runBatch(sql)
            c.tranEnv(was)
            c.finish(ok)
        of 0x03:
          c.headers(r)
          enCours("appel de procédure : " & from16(r.b[r.i ..< r.i + (min(r.b.len - r.i, 4000) and not 1)]))
          c.doRpc(r)
        of 0x07: c.doBulk(r)
        of 0x0E:
          c.headers(r)
          let q = r.n(2)
          let ok = s.guarded(proc() =
            case q
            of 5:
              let iso = r.n(1)
              if iso in 1..5: s.isolation = ["READ UNCOMMITTED", "READ COMMITTED", "REPEATABLE READ", "SERIALIZABLE", "SNAPSHOT"][iso - 1]
              s.beginTran
            of 7:
              if s.tran == 0: raise err(3902, "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.")
              if s.tran == 1: s.commitAll else: dec s.tran
              discard r.bv8
              if r.i < r.b.len and (r.n(1) and 1) == 1: s.beginTran
            of 8:
              if s.tran == 0: raise err(3903, "The ROLLBACK TRANSACTION request has no corresponding BEGIN TRANSACTION.")
              discard r.bv8
              let f = if r.i < r.b.len: r.n(1) else: 0
              s.rollbackAll
              if (f and 1) == 1: s.beginTran
            of 9: s.runStmts(parseBatch("save transaction [" & r.bv8 & "]"))
            of 0: c.envTok(6, "", "")
            else: raise err(50000, "Requête de gestion de transaction non prise en charge."))
          c.tranEnv(was)
          c.finish(ok)
        else: break
      finally: rendreMoteur()
      c.send(true)
  except TlsErr as e: stderr.writeLine "Session ", s.id, " : ", e.msg
  except IOError, OSError, IndexDefect, RangeDefect:
    when defined(tracer): (if true: stderr.writeLine getCurrentException().msg & "\n" & getCurrentException().getStackTrace)
  except CatchableError as e: stderr.writeLine "Session ", s.id, " : ", e.msg
  except Defect as e: noterFaute("session " & $s.id & ", " & $e.name & ", " & e.msg)      # cette session se ferme, les autres continuent
  besoins = default(Besoins)
  s.prendre(true, true)
  if logged: s.auditerDepart
  s.closeSess
  arreter()
  let i = sessions.find(s)
  if i >= 0: sessions.delete i
  repartir()
  if s.prepare != "": (s.poll = nil; s.tuer = nil; rendreMoteur(); c.net.fermer; return)      # sa transaction promise lui survit
  s.frame = nil; s.poll = nil; s.tuer = nil          # tout ce qui touche au cache est libéré sous le verrou
  s.tbls = @[]; s.rowLks = @[]; s.chgs = @[]; s.tmpU = @[]; s.waitOn.t = nil; s.undo.clear; s.imgs = @[]; s.idInsert = nil; s.root = nil; s.node = nil; s.lastTree = nil; s.prevTree = nil; s.ridTbl = nil
  c.bulk.t = nil
  rendreMoteur()
  c.net.fermer
