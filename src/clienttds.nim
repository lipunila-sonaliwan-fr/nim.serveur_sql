# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Client TDS 7.4 en Nim pur : connexion SQL, lots, résultats au fil de l'eau, annulation.
import std/[net, nativesockets, strutils]
import valeurs, tdstypes, tls

const NullCell* = "\x00"            ## cellule NULL
type
  EvK* = enum evHello, evMeta, evRows, evDone, evErr, evInfo, evDb, evEnd, evLost
  Kol* = object
    name*, typ*: string
    num*: bool
  Ev* = object
    k*: EvK
    cols*: seq[Kol]
    rows*: seq[seq[string]]
    msg*, prc*: string
    line*, num*, sev*: int
    n*: int64
  ColBrut* = tuple[nom: string, t: SqlType, nul: bool]
  Client* = ref object
    attente*: proc() {.closure.}     ## appelé avant la lecture de chaque paquet
    brut*: proc(cols: seq[ColBrut], x: sink Row) {.closure.}      ## s'il est donné, reçoit les colonnes, puis les lignes en valeurs typées
    net*: Canal                     ## la connexion, en clair ou chiffrée
    r: Rdr
    pkt: int
    last: bool                      ## dernier paquet du message reçu
    db*, server*: string
    spid*: int
    sink: proc(e: sink Ev) {.closure.}
  Res* = object
    cols*: seq[Kol]
    rows*: seq[seq[string]]

proc packet(c: Client): bool =
  ## lit un paquet ; faux si le message est terminé
  if c.last: return false
  if c.attente != nil: c.attente()
  let h = c.net.recevoir(8)
  let n = (h[2].ord shl 8) or h[3].ord
  if n < 8: raise newException(IOError, "paquet TDS invalide")
  c.last = (h[1].ord and 1) != 0
  if c.r.i > 1_000_000: (c.r.b = c.r.b[c.r.i .. ^1]; c.r.i = 0)
  c.r.b.add c.net.recevoir(n - 8)
  true
proc sendMsg(c: Client, typ: int, b: string) =
  var i = 0
  var id = 1
  var o = ""
  while true:
    let k = min(c.pkt - 8, b.len - i)
    let fin = i + k >= b.len
    o.add chr(typ); o.add (if fin: '\1' else: '\0'); o.add chr((k + 8) shr 8); o.add chr((k + 8) and 255); o.add "\0\0"; o.add chr(id and 255); o.add '\0'
    o.add b[i ..< i + k]
    i += k; inc id
    if fin: break
  c.net.envoyer(o)
  c.r = Rdr(); c.last = false
  let cc = c
  c.r.more = proc(): bool = cc.packet
proc sendAttention*(net: Canal) =
  ## annulation ; peut être appelée d'un autre fil d'exécution
  net.annulation = true
  try: net.envoyer("\x06\x01\x00\x08\x00\x00\x01\x00") except CatchableError: discard

proc numeric(t: SqlType): bool = t.id in Nums and t.id != tBit
proc readTokens(c: Client) =
  ## lit la réponse entière ; chaque élément est remis à `sink`
  let r = c.r
  var cols: seq[tuple[t: SqlType, fixed: bool]]
  var batch: seq[seq[string]]
  var att = false
  proc flush() = (if batch.len > 0: (c.sink(Ev(k: evRows, rows: batch)); batch = @[]))
  proc cell(v: Value, t: SqlType): string = (if v.isNull: NullCell else: toStr(v, (if t.id == tVariant: (case v.kind
    of vFloat: ty(tFloat)
    of vDec: ty(tDec, 0, 38, v.d.scale)
    of vDT: ty(tDateTime2, 0, 0, 3)
    of vBin: ty(tVarbinary, -1)
    else: ty(tNVarchar, -1)) else: t), (if v.kind == vBin: 1 elif t.id == tDateTime: 121 elif t.id in {tFloat, tReal}: 0 else: 0)))
  proc typeAt(): tuple[t: SqlType, fixed: bool] =
    var tv: seq[tuple[n: string, t: SqlType]]
    discard r.n(1); dec r.i
    result.fixed = r.b[r.i].ord in [0x1F, 0x30, 0x32, 0x34, 0x38, 0x7F, 0x3B, 0x3E, 0x3C, 0x7A, 0x3D, 0x3A]
    result.t = r.rdType(tv)
    if result.t.id in {tText, tNText, tImage}: (let n = r.n(1); (for _ in 1 .. n: discard r.nb(r.n(2) * 2)))
  while true:
    if r.i >= r.b.len and not c.packet: break
    let t = r.n(1)
    case t
    of 0x81:
      flush()
      let n = r.n(2)
      cols = @[]
      var ks: seq[Kol]
      var bs: seq[ColBrut]
      if n != 0xFFFF:
        for _ in 1 .. n:
          discard r.n(4)
          let nul = (r.n(2) and 1) != 0
          let q = typeAt()
          cols.add q
          (var tq = q.t; (if tq.id in Strs: tq.prec = 0); bs.add (r.bv8, tq, nul))
          ks.add Kol(name: bs[^1].nom, typ: q.t.typeName, num: q.t.numeric)
        if c.brut != nil: c.brut(bs, @[]) else: c.sink(Ev(k: evMeta, cols: ks))
    of 0xD1:
      if c.brut != nil:
        var x = newSeqOfCap[Value](cols.len)
        for q in cols: x.add r.rdVal(q.t, q.fixed, true)
        c.brut(@[], x); continue
      var o = newSeqOfCap[string](cols.len)
      for q in cols: o.add cell(r.rdVal(q.t, q.fixed, true), q.t)
      batch.add o
      if batch.len >= 256: flush()
    of 0xD2:
      let m = r.nb((cols.len + 7) div 8)
      if c.brut != nil:
        var x = newSeqOfCap[Value](cols.len)
        for i, q in cols: x.add (if (m[i div 8].ord and (1 shl (i and 7))) != 0: Null else: r.rdVal(q.t, q.fixed, true))
        c.brut(@[], x); continue
      var o = newSeqOfCap[string](cols.len)
      for i, q in cols: o.add (if (m[i div 8].ord and (1 shl (i and 7))) != 0: NullCell else: cell(r.rdVal(q.t, q.fixed, true), q.t))
      batch.add o
      if batch.len >= 256: flush()
    of 0xFD, 0xFE, 0xFF:
      flush()
      let st = r.n(2)
      discard r.n(2)
      let n = r.nb(8)
      var x = 0'i64
      for j in countdown(7, 0): x = (x shl 8) or n[j].ord
      if (st and 0x20) != 0: att = true
      if (st and 0x10) != 0: c.sink(Ev(k: evDone, n: x))
      if (st and 1) == 0 and t == 0xFD and c.last and r.i >= r.b.len:
        # annulation demandée : la réponse interrompue est finie, l'accusé de réception vient dans un second message
        if c.net.annulation and not att: c.last = false else: break
    of 0xAA, 0xAB:
      flush()
      let l = r.n(2)
      let e = r.i + l
      var x = Ev(k: (if t == 0xAA: evErr else: evInfo), num: r.n(4))
      discard r.n(1)
      x.sev = r.n(1)
      x.msg = from16(r.nb(r.n(2) * 2)); discard r.bv8; x.prc = r.bv8; x.line = r.n(4)
      r.i = e
      c.sink(x)
    of 0xE3:
      let l = r.n(2)
      discard r.nb(0)
      let b = r.nb(l)
      let q = Rdr(b: b)
      case q.n(1)
      of 1: (c.db = q.bv8; c.sink(Ev(k: evDb, msg: c.db)))
      of 4: (try: c.pkt = clamp(parseInt(q.bv8), 512, 32767) except ValueError: discard)
      else: discard
    of 0xAD: (let b = r.nb(r.n(2)); (let q = Rdr(b: b, i: 5); c.server = q.bv8))
    of 0xA9, 0xA4, 0xA5, 0xED: discard r.nb(r.n(2))
    of 0x79: discard r.n(4)
    of 0xAE:
      while true:
        let f = r.n(1)
        if f == 0xFF: break
        discard r.nb(r.n(4))
    of 0xAC:
      discard r.n(2); discard r.bv8; discard r.n(1); discard r.n(4); discard r.n(2)
      let q = typeAt()
      discard r.rdVal(q.t, q.fixed)
    else: raise newException(IOError, "élément TDS inconnu 0x" & toHex(t, 2))
  flush()
  if att: c.net.annulation = false
  if att: c.sink(Ev(k: evInfo, num: -2, msg: "Requête annulée."))
proc exec*(c: Client, sql: string, cb: proc(e: sink Ev) {.closure.}) =
  c.sink = cb
  var h = ""
  h.le 22, 4; h.le 18, 4; h.le 2, 2; h.le 0, 8; h.le 1, 4
  c.sendMsg(1, h & u16(sql))
  c.readTokens
proc query*(c: Client, sql: string): seq[Res] =
  ## exécution simple ; lève une exception à la première erreur
  var rs: seq[Res]
  var er = ""
  c.exec(sql, proc(e: sink Ev) =
    case e.k
    of evMeta: rs.add Res(cols: e.cols)
    of evRows: (for x in e.rows: rs[^1].rows.add x)
    of evErr: (if er == "": er = e.msg)
    else: discard)
  if er != "": raise newException(ValueError, er)
  rs
var
  tlsMode* = "auto"                 ## auto : chiffrer si possible ; non ; exige ; strict (TDS 8)
  tlsConfiance*: bool               ## exige, strict : accepter le certificat sans le vérifier
  tlsCertificat*: string            ## seul certificat accepté (fichier PEM)
  tlsCtx: Contexte                  ## créé par la première connexion, partagé ensuite
proc connect*(host: string, port: int, user, pwd, db: string, app = "Console SQL Nim", modeTls = "", confianceTls = false): Client =
  ## modeTls vide : le réglage général ; sinon auto, exige ou strict, pour cette connexion
  let tlsMode = (if modeTls == "": tlsMode else: modeTls)
  let tlsConfiance = (if modeTls == "": tlsConfiance else: confianceTls)
  let c = Client(pkt: 4096)
  let sock = newSocket()
  sock.connect(host, Port(port), 8000)
  sock.setSockOpt(OptNoDelay, true, level = 6)
  c.net = nouveauCanal(sock)
  let ferme = tlsMode in ["exige", "strict"]        # l'utilisateur refuse une connexion en clair
  let sait = tlsMode != "non" and (ferme or tlsPresent())
  var ctx = (if modeTls == "": tlsCtx else: nil)
  if sait and ctx == nil:
    ctx = contexteClient(ferme and not tlsConfiance and tlsCertificat == "")
    if modeTls == "": tlsCtx = ctx
  proc negocier(dansTds: bool) =
    c.net.demanderTls(ctx, host, dansTds)
    if tlsCertificat != "" and not c.net.memeCertificat(tlsCertificat): raise newException(IOError, "le certificat du serveur n'est pas celui de " & tlsCertificat)
  if tlsMode == "strict": negocier(false)
  var o = ""
  var off = 5 * 2 + 1
  for (t, l) in [(0, 6), (1, 1)]: (o.add chr(t); o.add chr(off shr 8); o.add chr(off and 255); o.add chr(l shr 8); o.add chr(l and 255); off += l)
  o.add "\xFF\x0F\x00\x07\xD0\x00\x00"
  o.add (if sait: '\1' else: '\2')                  # 1 : tout chiffrer, 2 : ne sait pas chiffrer
  c.sendMsg(0x12, o)
  while c.packet: discard
  let b = c.r.b
  var rep = 2
  var i = 0
  while i + 4 < b.len and b[i] != '\xFF':
    let q = (b[i+1].ord shl 8) or b[i+2].ord
    if b[i].ord == 1 and q < b.len: rep = b[q].ord
    i += 5
  if c.net.chiffre == "":
    if rep in [1, 3]:
      if not sait: raise newException(IOError, "ce serveur exige une connexion chiffrée" & (if tlsMode == "non": "" else: ", et OpenSSL est introuvable (dossier " & DossierOs & ")"))
      negocier(true)
    elif ferme: raise newException(IOError, "le serveur ne propose pas de connexion chiffrée")
  # login7
  var fx, vr = ""
  proc fld(x: string) =
    fx.le(94 + vr.len, 2)
    fx.le(x.len div 2, 2)
    vr.add x
  var pw = u16(pwd)
  for ch in pw.mitems: (let x = ch.ord; ch = chr((((x shl 4) or (x shr 4)) and 255) xor 0xA5))
  fld(u16(getHostname())); fld(u16(user)); fld(pw); fld(u16(app)); fld(u16(host & "," & $port)); fld(""); fld(u16("NimTDS")); fld(""); fld(u16(db))
  fx.add "\0\0\0\0\0\0"
  fld(""); fld(""); fld("")
  fx.le 0, 4
  var p = ""
  p.le 94 + vr.len, 4; p.le 0x74000004, 4; p.le 4096, 4; p.le 7, 4; p.le 1, 4; p.le 0, 4
  p.add "\xE0\x03\x00\x00"; p.le 0, 4; p.le 0x040C, 4
  var er = ""
  c.sink = proc(e: sink Ev) = (if e.k == evErr and er == "": er = e.msg)
  c.sendMsg(0x10, p & fx & vr)
  c.readTokens
  if er != "": raise newException(IOError, er)
  let q = c.query("select @@spid, db_name()")
  c.spid = parseInt(q[0].rows[0][0]); c.db = q[0].rows[0][1]
  c
proc close*(c: Client) = (try: c.net.fermer except CatchableError: discard)
