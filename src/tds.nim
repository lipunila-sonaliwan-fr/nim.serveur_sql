# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Protocole TDS 7.1 à 7.4 : trames, connexion, lots, RPC, transactions, copie en masse.
import std/[net, nativesockets, strutils, unicode, tables, os, monotimes, times]
import valeurs, analyse, base, moteur, tdstypes, tls
export tdstypes
when defined(windows): import std/winlean else: import std/posix

type
  Conn* = ref object
    net: Canal            ## la connexion, en clair ou chiffrée
    loginSeul: bool       ## TLS ne couvre que l'identification
    s*: Sess
    outb*: string
    ptype: int
    pkt: int
    seqn: int
    ver*: uint32          ## version demandée par le client
    sink: TdsSink
    dead: bool
    json: bool            ## le client a demandé le type json (sinon : nvarchar(max))
    vect: int             ## 1 : vecteurs de float32 ; 2 : aussi de float16 (sinon : varchar(max))
    bulk: tuple[t: Tbl, cols: seq[string]]
  TdsSink* = ref object of Sink
    c {.cursor.}: Conn
    cols: seq[RCol]
    pend: string          ## DONE en attente (indicateur « suite » inconnu)
    pendSt: int
    rpc: bool
    sansMeta: bool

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
  if o.len > 0:
    try: c.net.envoyer(o)
    except OSError, TlsErr: c.dead = true

# ---- types ----
const Colla = "\x0C\x04\xD0\x00\x00"
proc natif(c: Conn, t: SqlType): bool = c.vect > t.scale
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
  of tDec: "\x6A" & chr(if t.prec <= 9: 5 elif t.prec <= 19: 9 elif t.prec <= 28: 13 else: 17) & chr(t.prec) & chr(t.scale)
  of tGuid: "\x24\x10"
  of tVarchar, tText, tChar:
    let n = if t.len < 0 or t.id == tText: 65535 else: max(1, t.len)
    (if t.id == tChar: "\xAF" else: "\xA7") & chr(n and 255) & chr(n shr 8) & Colla
  of tNVarchar, tNText, tNChar:
    let n = if t.len < 0 or t.len > 4000 or t.id == tNText: 65535 else: max(1, t.len) * 2
    (if t.id == tNChar: "\xEF" else: "\xE7") & chr(n and 255) & chr(n shr 8) & Colla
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
proc rawVal(v: Value, t: SqlType): string =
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
  of tVarchar, tChar, tText: result = toCp(if v.kind == vStr: v.s[] else: toStr(v, t))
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
      let b = rawVal(v, t)
      if mx: o.plp b
      else:
        let lim = min(65534, max(1, t.len) * (if t.id in {tNVarchar, tNChar}: 2 else: 1))
        let k = if t.id in {tTable, tCursor, tTimestamp}: b.len else: min(b.len, lim)
        o.le k, 2; o.add b[0 ..< k]
  of tVariant:
    if v.isNull: o.le 0, 4; return
    var (bt, props, b) = (0, "", "")
    case v.kind
    of vInt: (if v.aux == 1: (bt = 0x32; b = rawVal(v, ty(tBit))) elif v.i in -2147483648 .. 2147483647: (bt = 0x38; b = rawVal(v, ty(tInt))) else: (bt = 0x7F; b = rawVal(v, ty(tBig))))
    of vFloat: bt = 0x3E; b = rawVal(v, ty(tFloat))
    of vDec: bt = 0x6A; props = chr(38) & chr(v.d.scale); b = rawVal(v, ty(tDec, 0, 38, v.d.scale))
    of vDT: bt = 0x3D; b = rawVal(v, ty(tDateTime))
    of vBin: bt = 0xA5; props = "\x40\x1F"; b = v.s[]
    else: bt = 0xE7; props = Colla & "\x40\x1F"; b = u16(toStr(v, ty(tNVarchar)))
    o.le b.len + 2 + props.len, 4; o.add chr(bt); o.add chr(props.len); o.add props; o.add b
  else:
    if v.isNull: o.add '\0'
    else: (let b = rawVal(v, t); o.add chr(b.len); o.add b)

# ---- résultats ----
proc flushDone(k: TdsSink, more: bool) =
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
  if k.sansMeta: (c.outb.add "\x81\xFF\xFF"; return)
  c.outb.add '\x81'; c.outb.le cols.len, 2
  for x in cols:
    c.outb.le 0, (if c.ver >= 0x72000000'u32: 4 else: 2)
    c.outb.le (if x.nullable: 1 else: 0) or (if k.tablesDe.len > 0 and (x.tbl == nil or x.ob == 0): 0 elif k.tablesDe.len > 0: 4 else: 8) or (if x.ident: 0x10 else: 0), 2
    c.outb.add c.tinfo(x.typ)
    c.outb.bvar x.name
  if k.tablesDe.len > 0:
    # curseur de l'API : TABNAME et COLINFO disent au pilote quelle colonne de quelle table il peut modifier
    var o = ""
    for t in k.tablesDe:
      let p = (var q = initParser(t.nom); q.qname)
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
  k.c.outb.add '\xD1'
  for i in 0 ..< k.cols.len: k.c.putVal(k.c.outb, r[i], k.cols[i].typ)
  if k.c.outb.len > 64_000_000:
    horsMonde: k.c.send(false)
method done*(k: TdsSink, count: int, cmd: int) =
  if count == -1: return
  let tok = if k.rpc or k.c.s.nest > 0: 0xFF else: 0xFD
  if count == -2: k.doneTok(tok, 2, 0, 0) else: k.doneTok(tok, 0x10, cmd, count)
method info*(k: TdsSink, num, state, sev: int, msg: string, line: int, prc: string) =
  if num == -1: return
  k.flushDone(true)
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
method flushOut*(k: TdsSink) =
  ## pause du débogueur : le client doit déjà voir les résultats et messages produits
  k.flushDone(true)
  k.c.send(false)                      # paquets pleins, puis le reste dans un paquet court non final
  if k.c.outb.len > 0:
    let o = k.c.outb
    k.c.outb = ""
    inc k.c.seqn
    try: k.c.net.envoyer(chr(k.c.ptype) & "\0" & chr((o.len + 8) shr 8) & chr((o.len + 8) and 255) & chr((k.c.s.id shr 8) and 255) & chr(k.c.s.id and 255) & chr(k.c.seqn and 255) & "\0" & o)
    except OSError, TlsErr: k.c.dead = true
method env*(k: TdsSink, what: int, a, b: string) = k.c.envTok(what, a, b)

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
  if was == 0 and c.s.tran > 0: c.envTok(8, "\x01\x00\x00\x00" & chr(c.s.id and 255) & "\x00\x00\x00", "", true)
  elif was > 0 and c.s.tran == 0: c.envTok(9, "", "\x01\x00\x00\x00" & chr(c.s.id and 255) & "\x00\x00\x00", true)
proc finish(c: Conn, ok: bool, rpc = false, ret = 0, outs: seq[tuple[n: string, v: Value, t: SqlType]] = @[]) =
  let k = c.sink
  if c.s.cancel:
    # vide la demande d'annulation puis accuse réception
    if not c.dead:
      let m = c.readMsg
      discard m
    k.pend = ""; c.outb = ""
    k.doneTok(0xFD, 0x20, 0, 0); k.flushDone(false)
  elif rpc:
    k.flushDone(true)
    if ok:
      c.outb.add '\x79'; c.outb.le ret, 4
      for i, x in outs:
        c.outb.add '\xAC'; c.outb.le i, 2; c.outb.bvar x.n; c.outb.add '\1'
        c.outb.le 0, (if c.ver >= 0x72000000'u32: 4 else: 2); c.outb.le 0, 2
        c.outb.add c.tinfo(x.t); c.putVal(c.outb, x.v, x.t)
    k.doneTok(0xFE, (if ok: 0 else: 2), 0xE0, 0); k.flushDone(false)
  else:
    if not ok: k.doneTok(0xFD, 2, 0, 0)
    elif k.pend == "": k.doneTok(0xFD, 0, 0, 0)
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
    while r.i < r.b.len and r.b[r.i] notin {'\xFF', '\x80'}:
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
          for q in 0 ..< ct.len: row.add convertTo(r.rdVal(ct[q], cf[q]), ct[q], x.cols[q].typ)
          discard x.rawAdd(row)
        b.tbl = x
      else: b.v = r.rdVal(t, fixed)
      boxes.add b
      args.add (pn, b.v, (if (st and 2) != 0: ty(tTable) else: b.t), (if (st and 1) != 0 or b.tbl != nil: b else: nil))
    if r.i < r.b.len: inc r.i
    c.sink.rpc = true
    var ret = 0
    let was = s.tran
    proc outsOf(): seq[tuple[n: string, v: Value, t: SqlType]] =
      for i, a in args: (if a.box != nil and a.box.tbl == nil: result.add (a.name, a.box.v, a.box.t))
    s.lastSql = nm
    s.frame.vars = initTable[string, VarBox]()
    let t0 = getMonoTime()
    var ok = s.guarded(proc() =
      case nm.toLowerAscii.split('.')[^1]
      of "sp_prepare", "sp_prepexec":
        inc s.nextPrep
        s.prepared[s.nextPrep] = ((if args[1].v.isNull: "" else: toStr(args[1].v, args[1].t)), toStr(args[2].v, args[2].t))
        args[0].box.v = iv(s.nextPrep); args[0].box.t = ty(tInt)
        if nm.toLowerAscii.endsWith("sp_prepexec"):
          var a2 = @[args[2], ("", sv(s.prepared[s.nextPrep].params), ty(tNVarchar, -1), VarBox(nil))]
          for x in args[3 .. ^1]: a2.add x
          a2[0].name = ""; ret = s.callProc(@["sp_executesql"], a2)
      of "sp_execute":
        let h = args[0].v.i.int
        if h notin s.prepared: raise err(8179, "Could not find prepared statement with handle " & $h & ".")
        var a2: seq[Arg] = @[("", sv(s.prepared[h].sql), ty(tNVarchar, -1), VarBox(nil)), ("", sv(s.prepared[h].params), ty(tNVarchar, -1), VarBox(nil))]
        for x in args[1 .. ^1]: a2.add x
        ret = s.callProc(@["sp_executesql"], a2)
      of "sp_unprepare": s.prepared.del args[0].v.i.int
      of "sp_executesql":
        s.lastSql = toStr(args[0].v, args[0].t)
        for x in args.mitems: (if x.name in ["@stmt", "@statement", "@params", "@parameters"]: x.name = "")
        ret = s.callProc(@["sp_executesql"], args)
      else:
        var p = initParser(nm)
        ret = s.callProc(p.qname, args))
    if auditActif(): ok = s.auditerFin("RCM", (if ciEq(nm, "sp_executesql"): s.lastSql else: nm), ok, (getMonoTime() - t0).inMicroseconds)
    c.tranEnv(was)
    c.finish(ok, true, ret, outsOf())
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
    s.bulkInsert(t, cols, ct, rows)
    n = rows.len)
  if ok: c.sink.doneTok(0xFD, 0x10, 0xF0, n); c.sink.flushDone(false)
  else: c.finish(false)
  c.bulk = (nil, @[])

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
  if (b[27].ord and 0x10) != 0 and b.len > 60:
    proc n32(i: int): int = (if i + 4 <= b.len: b[i].ord or (b[i + 1].ord shl 8) or (b[i + 2].ord shl 16) or (b[i + 3].ord shl 24) else: 0)
    var i = n32(b[56].ord or (b[57].ord shl 8))
    while i > 0 and i + 5 < b.len and b[i] != '\xFF':
      let (id, n) = (b[i].ord, n32(i + 1))
      if id == 0x0D and n >= 1 and b[i + 5].ord >= 1: (c.json = true; ext.add "\x0D\x01\0\0\0\x01")
      elif id == 0x0E and n >= 1 and b[i + 5].ord >= 1: (c.vect = min(2, b[i + 5].ord); ext.add "\x0E\x01\0\0\0" & chr(c.vect))
      i += 5 + max(0, n)
  let s = c.s
  s.host = from16(fld(36)); s.user = from16(fld(40)); s.app = from16(fld(48))
  var pw = fld(44)
  for ch in pw.mitems: (let x = ch.ord xor 0xA5; ch = chr(((x and 15) shl 4) or (x shr 4)))
  let lang = from16(fld(64))
  let dbn = from16(fld(68))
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
    if d != nil and s.accede(d): s.db = d
  if dbn != "":
    let d = findDb(dbn)
    if d == nil or not s.accede(d):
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
  c.envTok(1, s.db.name, "master")
  c.sink.info(5701, 2, 0, "Changed database context to '" & s.db.name & "'.", 1, "")
  c.envTok(7, Colla, "", true)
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
      if m.t == 0x06:
        k.doneTok(0xFD, 0x20, 0, 0); k.flushDone(false); c.send(true); continue
      # requêtes et appels commencent avec les lectures des autres sessions ; chaque instruction décide ensuite (run1)
      let partage = m.t in [0x01, 0x03, 0x0E] and (m.st and 0x18) == 0
      s.passe = partage and m.t != 0x0E and m.b.len < 20_000 and diagnostic(m.b)
      besoins = default(Besoins)
      s.prendre(partage, s.passe)
      try:
        if (m.st and 0x18) != 0: (let d = s.db; s.resetSess; s.db = d)
        var r = Rdr(b: m.b)
        let was = s.tran
        case m.t
        of 0x01:
          c.headers(r)
          let sql = from16(r.b[r.i .. ^1])
          if sql.strip.toUpperAscii.startsWith("INSERT BULK"):
            let ok = s.guarded(proc() =
              var p = initParser(sql.strip[11 .. ^1])
              let t = s.findTbl(p.qname)
              if t == nil: raise err(208, "Invalid object name.")
              s.exigeInsertion(t)
              c.bulk = (t, @[]))
            c.finish(ok)
          else:
            let ok = s.runBatch(sql)
            c.tranEnv(was)
            c.finish(ok)
        of 0x03:
          c.headers(r)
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
          if q in [5, 7, 8]:
            let id = "\x01\x00\x00\x00" & chr(s.id and 255) & "\x00\x00\x00"
            if ok:
              if q == 5: c.envTok(8, id, "", true)
              else:
                c.envTok((if q == 7: 9 else: 10), "", id, true)
                if s.tran > 0: c.envTok(8, id, "", true)
          c.finish(ok)
        else: break
      finally: rendreMoteur()
      c.send(true)
  except TlsErr as e: stderr.writeLine "Session ", s.id, " : ", e.msg
  except IOError, OSError, IndexDefect, RangeDefect:
    when defined(tracer): (if getCurrentException() of Defect: stderr.writeLine getCurrentException().msg & "\n" & getCurrentException().getStackTrace)
  except CatchableError as e: stderr.writeLine "Session ", s.id, " : ", e.msg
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
