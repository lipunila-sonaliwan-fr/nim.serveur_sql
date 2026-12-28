# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Types SQL, valeurs, décimaux exacts, dates, conversions, comparaison avec collation.
import std/[strutils, math, hashes, unicode, times, locks]
import fils

type
  SqlErr* = ref object of CatchableError
    abat*: bool               ## arrête le lot : erreur née dans un déclencheur
    num*, sev*, state*, line*: int
    procName*: string
  Tid* = enum
    tNull, tBit, tTiny, tSmall, tInt, tBig, tReal, tFloat, tDec, tMoney, tSmallMoney,
    tChar, tVarchar, tNChar, tNVarchar, tText, tNText, tXml, tVariant,
    tBinary, tVarbinary, tImage, tTimestamp, tGuid,
    tDate, tTime, tSmallDT, tDateTime, tDateTime2, tDTO, tTable, tCursor,
    tJson, tVector, tGeog, tGeom        ## à la fin : le rang d'un type est écrit sur disque
  SqlType* = object
    id*: Tid
    len*: int          ## caractères ou octets ; -1 = max
    prec*, scale*: int
    coll*: int16       ## collation : voir CollCS… ; 0 = insensible à la casse, sensible aux accents
    collN*: int16      ## rang de son nom dans nomsColl, plus un
  Kind* = enum vNull, vInt, vFloat, vDec, vStr, vBin, vDT, vDto
  Dec* = ref object
    neg*: bool
    hi*, lo*: uint64
    scale*: int
  Value* = object
    aux*: int16        ## vDto : décalage en minutes ; vInt : 1 = bit ; vDT : 1 = date, 2 = heure ; vStr : collation
    case kind*: Kind
    of vNull: discard
    of vInt, vDT, vDto: i*: int64      ## vDT : ticks de 100 ns depuis 0001-01-01
    of vFloat: f*: float
    of vDec: d*: Dec
    of vStr, vBin: s*: ref string
  Row* = seq[Value]

proc err*(num: int, msg: string, sev = 16, state = 1): SqlErr =
  SqlErr(msg: msg, num: num, sev: sev, state: state)

template Null*: Value = Value(kind: vNull)
# ---- profondeur : une requête trop imbriquée doit donner une erreur, jamais épuiser la pile et arrêter le serveur
const TermesMax* = 20_000         ## opérateurs de même rang à la suite : a + a + a…, a or a or a…
var fondPile {.threadvar.}: int
var permisPile* {.threadvar.}: int       ## octets que ce fil peut employer ; 0 : les trois quarts de la pile d'un fil
proc tropProfond*() = raise err(191, "Some part of your SQL statement is nested too deeply. Rewrite the query or break it up into smaller queries.", 15)
proc gardePile*() {.inline.} =
  var ici = 0
  let a = cast[int](addr ici)
  if fondPile == 0 or a > fondPile: fondPile = a
  elif fondPile - a > (if permisPile > 0: permisPile else: Pile div 4 * 3): tropProfond()
const
  TicksSec* = 10_000_000'i64
  TicksDay* = 864_000_000_000'i64
  Ints* = {tBit, tTiny, tSmall, tInt, tBig}
  Strs* = {tChar, tVarchar, tNChar, tNVarchar, tText, tNText, tXml, tJson}
  NStrs* = {tNChar, tNVarchar, tNText, tXml, tJson}
  Geos* = {tGeog, tGeom}
  Opaques* = {tJson, tVector, tGeog, tGeom}      ## ni comparés, ni triés, ni regroupés
  Bins* = {tBinary, tVarbinary, tImage, tTimestamp}
  Decs* = {tDec, tMoney, tSmallMoney}
  Dates* = {tDate, tTime, tSmallDT, tDateTime, tDateTime2, tDTO}
  Nums* = Ints + Decs + {tReal, tFloat}

proc ty*(id: Tid, len = 0, prec = 0, scale = 0): SqlType =
  result = SqlType(id: id, len: len, prec: prec, scale: scale)
  if prec == 0:
    case id
    of tMoney: result.prec = 19; result.scale = 4
    of tSmallMoney: result.prec = 10; result.scale = 4
    of tGuid: result.len = 16
    of tTimestamp: result.len = 8
    of tText, tNText, tXml, tImage, tJson, tGeog, tGeom: result.len = -1
    else: discard

proc iv*(x: SomeInteger): Value {.inline.} = Value(kind: vInt, i: x.int64)
proc bv*(b: bool): Value {.inline.} = Value(kind: vInt, i: b.int64, aux: 1)
proc fv*(x: float): Value {.inline.} = Value(kind: vFloat, f: x)
proc sv*(x: sink string): Value =
  var r: ref string
  new r
  r[] = x
  Value(kind: vStr, s: r)
proc binv*(x: sink string): Value =
  var r: ref string
  new r
  r[] = x
  Value(kind: vBin, s: r)
proc dtv*(t: int64): Value {.inline.} = Value(kind: vDT, i: t)
proc isNull*(v: Value): bool {.inline.} = v.kind == vNull

# ---------------------------------------------------------------- entiers 128 bits
type U128* = tuple[hi, lo: uint64]
proc cmpU(a, b: U128): int = (if a.hi != b.hi: cmp(a.hi, b.hi) else: cmp(a.lo, b.lo))
proc addU(a, b: U128): U128 =
  result.lo = a.lo + b.lo
  result.hi = a.hi + b.hi + (if result.lo < a.lo: 1'u64 else: 0'u64)
proc subU(a, b: U128): U128 =
  result.lo = a.lo - b.lo
  result.hi = a.hi - b.hi - (if a.lo < b.lo: 1'u64 else: 0'u64)
proc mul64(a, b: uint64): U128 =
  let (al, ah, bl, bh) = (a and 0xffffffff'u64, a shr 32, b and 0xffffffff'u64, b shr 32)
  let ll = al * bl
  let m = ah * bl + (ll shr 32)
  let m2 = al * bh + (m and 0xffffffff'u64)
  (ah * bh + (m shr 32) + (m2 shr 32), (m2 shl 32) or (ll and 0xffffffff'u64))
type Limbs = array[10, uint32]
proc limbs(a: U128): Limbs =
  result[0] = uint32(a.lo and 0xffffffff'u64); result[1] = uint32(a.lo shr 32)
  result[2] = uint32(a.hi and 0xffffffff'u64); result[3] = uint32(a.hi shr 32)
proc mulL(a, b: Limbs): Limbs =
  for i in 0..4:
    var c = 0'u64
    for j in 0..4:
      if i + j < 10:
        let t = uint64(a[i]) * uint64(b[j]) + uint64(result[i+j]) + c
        result[i+j] = uint32(t and 0xffffffff'u64); c = t shr 32
    if i + 5 < 10: result[i+5] = uint32(c)
proc divSmall(a: var Limbs, d: uint32): uint32 =
  var r = 0'u64
  for i in countdown(9, 0):
    let t = (r shl 32) or uint64(a[i])
    a[i] = uint32(t div d); r = t mod d
  uint32(r)
proc cmpL(a, b: Limbs): int =
  for i in countdown(9, 0):
    if a[i] != b[i]: return cmp(a[i], b[i])
proc divL(a, b: Limbs): tuple[q, r: Limbs] =
  for bit in countdown(319, 0):
    var c = (a[bit shr 5] shr (bit and 31)) and 1
    for i in 0..9:
      let n = result.r[i] shr 31
      result.r[i] = (result.r[i] shl 1) or c
      c = n
    if cmpL(result.r, b) >= 0:
      var brw = 0'i64
      for i in 0..9:
        var t = int64(result.r[i]) - int64(b[i]) - brw
        if t < 0: t += 4294967296'i64; brw = 1
        else: brw = 0
        result.r[i] = uint32(t)
      result.q[bit shr 5] = result.q[bit shr 5] or (1'u32 shl (bit and 31))
proc pow10L(n: int): Limbs =
  result[0] = 1
  for _ in 1..n:
    var c = 0'u64
    for i in 0..9:
      let t = uint64(result[i]) * 10 + c
      result[i] = uint32(t and 0xffffffff'u64); c = t shr 32
proc toU(a: Limbs): U128 =
  for i in 4..9:
    if a[i] != 0: raise err(8115, "Arithmetic overflow error converting expression to data type numeric.")
  (uint64(a[3]) shl 32 or uint64(a[2]), uint64(a[1]) shl 32 or uint64(a[0]))
proc isZero*(d: Dec): bool = d.hi == 0 and d.lo == 0
proc mk(neg: bool, u: U128, scale: int): Dec =
  Dec(neg: neg and (u.hi != 0 or u.lo != 0), hi: u.hi, lo: u.lo, scale: scale)
proc rescale*(d: Dec, scale: int, trunc = false): Dec =
  if scale == d.scale: return d
  if scale > d.scale:
    if d.hi == 0 and scale - d.scale <= 18:
      var p = 1'u64
      for _ in 1..(scale - d.scale): p *= 10
      return mk(d.neg, mul64(d.lo, p), scale)
    return mk(d.neg, toU(mulL(limbs((d.hi, d.lo)), pow10L(scale - d.scale))), scale)
  var l = limbs((d.hi, d.lo))
  var last = 0'u32
  for _ in 1..(d.scale - scale): last = divSmall(l, 10)
  var u = toU(l)
  if last >= 5 and not trunc: u = addU(u, (0'u64, 1'u64))
  mk(d.neg, u, scale)
proc decOf*(i: int64, scale = 0): Dec =
  Dec(neg: i < 0, lo: (if i < 0: not cast[uint64](i) + 1 else: uint64(i)), scale: scale)
proc cmpDec*(a, b: Dec): int =
  let s = max(a.scale, b.scale)
  let (x, y) = (a.rescale(s), b.rescale(s))
  if x.neg != y.neg: return (if x.neg: -1 else: 1)
  result = cmpU((x.hi, x.lo), (y.hi, y.lo))
  if x.neg: result = -result
proc addDec*(a, b: Dec, sub = false): Dec =
  let s = max(a.scale, b.scale)
  let (x, y) = (a.rescale(s), b.rescale(s))
  let yn = y.neg xor sub
  let (u, v) = ((x.hi, x.lo), (y.hi, y.lo))
  if x.neg == yn: return mk(x.neg, addU(u, v), s)
  if cmpU(u, v) >= 0: mk(x.neg, subU(u, v), s) else: mk(yn, subU(v, u), s)
proc mulDec*(a, b: Dec, scale: int): Dec =
  var l = mulL(limbs((a.hi, a.lo)), limbs((b.hi, b.lo)))
  var s = a.scale + b.scale
  var last = 0'u32
  while s > scale: last = divSmall(l, 10); dec s
  var u = toU(l)
  if last >= 5: u = addU(u, (0'u64, 1'u64))
  mk(a.neg xor b.neg, u, s)
proc divDec*(a, b: Dec, scale: int): Dec =
  if b.isZero: raise err(8134, "Divide by zero error encountered.")
  let k = scale + b.scale - a.scale
  let n = if k >= 0: mulL(limbs((a.hi, a.lo)), pow10L(k)) else: limbs((a.hi, a.lo))
  mk(a.neg xor b.neg, toU(divL(n, limbs((b.hi, b.lo))).q), scale)
proc modDec*(a, b: Dec): Dec =
  if b.isZero: raise err(8134, "Divide by zero error encountered.")
  let s = max(a.scale, b.scale)
  let (x, y) = (a.rescale(s), b.rescale(s))
  mk(a.neg, toU(divL(limbs((x.hi, x.lo)), limbs((y.hi, y.lo))).r), s)
proc digits*(d: Dec): string =
  if d.hi == 0: return $d.lo
  var l = limbs((d.hi, d.lo))
  while true:
    let r = divSmall(l, 1_000_000_000)
    var z = true
    for x in l: (if x != 0: z = false)
    if z: return $r & result
    result = align($r, 9, '0') & result
proc `$`*(d: Dec): string =
  var s = d.digits
  if d.scale > 0:
    if s.len <= d.scale: s = repeat('0', d.scale - s.len + 1) & s
    s.insert(".", s.len - d.scale)
  if d.neg: "-" & s else: s
proc parseDec*(t: string): Dec =
  var s = t.strip
  var neg = false
  var i = 0
  if s.len > 0 and s[0] in {'+', '-'}: neg = s[0] == '-'; i = 1
  var u: U128 = (0'u64, 0'u64)
  var scale = -1
  var n = 0
  while i < s.len:
    let c = s[i]
    if c == '.':
      if scale >= 0: return nil
      scale = 0
    elif c in Digits:
      inc n
      if u.hi > 0x0ccccccccccccccc'u64: raise err(8115, "Arithmetic overflow error converting varchar to data type numeric.")
      let a = mul64(u.lo, 10)
      u = addU((a.hi + u.hi * 10, a.lo), (0'u64, uint64(ord(c) - 48)))
      if scale >= 0: inc scale
    elif c == ',': discard
    else: return nil
    inc i
  if n == 0: return nil
  mk(neg, u, max(scale, 0))
proc toFloat*(d: Dec): float =
  if d.hi == 0 and d.lo < (1'u64 shl 53) and d.scale <= 22:
    result = d.lo.float / pow(10.0, d.scale.float)
    if d.neg: result = -result
  else: result = parseFloat($d)
proc decPrec*(d: Dec): int = max(d.digits.len, d.scale)
proc toInt*(d: Dec): int64 =
  let r = d.rescale(0, trunc = true)
  if r.hi != 0 or r.lo > 9223372036854775807'u64 + (if r.neg: 1'u64 else: 0'u64):
    raise err(8115, "Arithmetic overflow error converting expression to data type bigint.")
  if r.neg: cast[int64](not r.lo + 1) else: r.lo.int64
proc dv*(d: Dec): Value = Value(kind: vDec, d: d)

# ---------------------------------------------------------------- dates
proc daysFromCivil*(y, m, d: int): int64 =
  ## jours depuis 0001-01-01
  let yy = if m <= 2: y - 1 else: y
  let era = (if yy >= 0: yy else: yy - 399) div 400
  let yoe = yy - era * 400
  let doy = (153 * (m + (if m > 2: -3 else: 9)) + 2) div 5 + d - 1
  int64(era) * 146097 + int64(yoe * 365 + yoe div 4 - yoe div 100 + doy) - 306
proc civil*(days: int64): tuple[y, m, d: int] =
  let z = days + 306
  let era = (if z >= 0: z else: z - 146096) div 146097
  let doe = int(z - era * 146097)
  let yoe = (doe - doe div 1460 + doe div 36524 - doe div 146096) div 365
  let doy = doe - (365 * yoe + yoe div 4 - yoe div 100)
  let mp = (5 * doy + 2) div 153
  let m = if mp < 10: mp + 3 else: mp - 9
  (int(yoe) + int(era) * 400 + (if m <= 2: 1 else: 0), m, doy - (153 * mp + 2) div 5 + 1)
proc daysInMonth*(y, m: int): int =
  case m
  of 2: (if (y mod 4 == 0 and y mod 100 != 0) or y mod 400 == 0: 29 else: 28)
  of 4, 6, 9, 11: 30
  else: 31
proc mkTicks*(y, m, d: int, h = 0, mi = 0, s = 0, frac = 0'i64): int64 =
  daysFromCivil(y, m, d) * TicksDay + (int64(h) * 3600 + int64(mi) * 60 + int64(s)) * TicksSec + frac
const Day1900* = 693595'i64
const epochTicks = 719162'i64 * TicksDay
proc epochTicksP*(): int64 = epochTicks
proc nowUtcTicks*(): int64 =
  let t = getTime()
  epochTicks + t.toUnix * TicksSec + t.nanosecond div 100
var vHeure: Lock                ## localtime() de la bibliothèque C rend un tampon commun à tous les fils
initLock(vHeure)
proc tzMinutes*(): int =
  withLock vHeure: result = -(now().utcOffset div 60)
proc tzMinutesA*(unix: int64): int =
  ## décalage local à une date donnée
  withLock vHeure: result = -(fromUnix(unix).local.utcOffset div 60)
proc nowTicks*(): int64 = nowUtcTicks() + int64(tzMinutes()) * 60 * TicksSec

proc fmtTime(t: int64, scale: int): string =
  let s = t div TicksSec
  result = align($(s div 3600), 2, '0') & ":" & align($(s div 60 mod 60), 2, '0') & ":" & align($(s mod 60), 2, '0')
  if scale > 0: result.add "." & align($(t mod TicksSec), 7, '0')[0 ..< scale]
proc fmtDate*(t: int64): string =
  let (y, m, d) = civil(t div TicksDay)
  align($y, 4, '0') & "-" & align($m, 2, '0') & "-" & align($d, 2, '0')
const Mois* = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
const MoisL* = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]

var jourDabord* {.threadvar.}: bool     ## langue de la session : 01/02/2025 est le 1er février
proc parseDT*(txt: string, off: var int): int64 =
  ## renvoie -1 si illisible. Accepte ISO, aaaammjj, m/j/a (ou j/m/a si non ambigu), "Jan 2 2020 3:04PM".
  let s = txt.strip
  if s.len == 0: return Day1900 * TicksDay
  var nums: seq[int]
  var seps: seq[char]
  var y, m, d = -1
  var i = 0
  proc rd(i: var int): int =
    while i < s.len and s[i] in Digits: result = result * 10 + ord(s[i]) - 48; inc i
  let st = i
  let isTime = s.find(':') >= 0 and s.find(':') <= 2
  if not isTime:
    if s[0] in Letters:
      let nm = s[0 .. min(2, s.high)].toLowerAscii
      for k, x in Mois: (if x.toLowerAscii == nm: m = k + 1)
      if m < 0: return -1
      while i < s.len and s[i] in Letters: inc i
      while i < s.len and s[i] in {' ', ','}: inc i
      d = rd(i)
      while i < s.len and s[i] in {' ', ','}: inc i
      y = rd(i)
    elif s[0] in Digits:
      let a = rd(i)
      if i - st == 8: (y, m, d) = (a div 10000, a div 100 mod 100, a mod 100)
      elif i - st == 6 and (i >= s.len or s[i] == ' '):
        (y, m, d) = (a div 10000, a div 100 mod 100, a mod 100)
        y += (if y < 50: 2000 else: 1900)
      elif i < s.len and s[i] in {'-', '/', '.'}:
        let long = i - st == 4
        inc i
        let b = rd(i)
        if i < s.len and s[i] in {'-', '/', '.'}: inc i
        let c0 = i
        let c = rd(i)
        if long: (y, m, d) = (a, b, c)
        else:
          y = if i - c0 <= 2: (if c < 50: 2000 + c else: 1900 + c) else: c
          (m, d) = if jourDabord: (if b > 12: (a, b) else: (b, a)) elif a > 12: (b, a) else: (a, b)
      elif i < s.len and s[i] == ' ':
        inc i
        d = a
        let nm = s[i .. min(i + 2, s.high)].toLowerAscii
        for k, x in Mois: (if x.toLowerAscii == nm: m = k + 1)
        while i < s.len and s[i] in Letters: inc i
        while i < s.len and s[i] in {' ', ','}: inc i
        y = rd(i)
      elif i - st == 4: (y, m, d) = (a, 1, 1)
      else: return -1
    else: return -1
  else: (y, m, d) = (1900, 1, 1)
  if y < 1 or y > 9999 or m < 1 or m > 12 or d < 1 or d > daysInMonth(y, m): return -1
  var h, mi, sec = 0
  var frac = 0'i64
  while i < s.len and s[i] in {' ', 'T', 't'}: inc i
  if i < s.len and s[i] in Digits:
    h = rd(i)
    if i < s.len and s[i] == ':':
      inc i; mi = rd(i)
      if i < s.len and s[i] == ':':
        inc i; sec = rd(i)
        if i < s.len and s[i] in {'.', ':'}:
          inc i
          var k = 0
          while i < s.len and s[i] in Digits:
            if k < 7: frac = frac * 10 + ord(s[i]) - 48; inc k
            inc i
          while k < 7: frac *= 10; inc k
    while i < s.len and s[i] == ' ': inc i
    if i + 1 < s.len and s[i] in {'A', 'a', 'P', 'p'} and s[i+1] in {'M', 'm'}:
      if s[i] in {'P', 'p'} and h < 12: h += 12
      elif s[i] in {'A', 'a'} and h == 12: h = 0
      i += 2
  if h > 23 or mi > 59 or sec > 59: return -1
  while i < s.len and s[i] == ' ': inc i
  if i < s.len:
    if s[i] in {'Z', 'z'}: inc i
    elif s[i] in {'+', '-'}:
      let sg = if s[i] == '-': -1 else: 1
      inc i
      let oh = rd(i)
      if i < s.len and s[i] == ':': inc i
      off = sg * (oh * 60 + rd(i))
  if i < s.len: return -1
  mkTicks(y, m, d, h, mi, sec, frac)

# ---------------------------------------------------------------- texte / collation (insensible à la casse, sensible aux accents)
proc isAscii*(s: string): bool =
  for c in s: (if c.ord >= 128: return false)
  true
proc rtrimLen(s: string): int =
  result = s.len
  while result > 0 and s[result-1] == ' ': dec result
proc fold*(s: string): string =
  let n = rtrimLen(s)
  if isAscii(s):
    result = newString(n)
    for i in 0 ..< n: result[i] = toLowerAscii(s[i])
  else: result = unicode.toLower(s[0 ..< n])
const accA = "àâäáãåçéèêëíìîïñóòôöõúùûüýÿ"
const accB = "aaaaaaceeeeiiiinooooouuuuyy"
proc baseChar*(r: Rune): int =
  var k = 0
  for x in runes(accA):
    if x == r: return ord(accB[k])
    inc k
  r.int
iterator foldPairs*(f: string): tuple[b, c: int] =
  ## (lettre sans accent, caractère) pour un texte déjà passé par `fold`
  for r in runes(f): yield (baseChar(r), r.int)
proc rang(c: int): int =
  ## ordre linguistique approché : ponctuation < chiffres < lettres
  if c < 128:
    let ch = chr(c)
    if ch in Letters: 2000 + c
    elif ch in Digits: 1000 + c
    else: c
  else: 3000 + c
const
  CollSet* = 1'i16       ## collation précisée (distingue « CI_AS voulue » de « rien dit »)
  CollCS* = 2'i16        ## sensible à la casse
  CollAI* = 4'i16        ## insensible aux accents
  CollBin* = 8'i16       ## octet par octet
  CollExp* = 16'i16      ## imposée par une clause COLLATE : l'emporte sur les colonnes
  CollFaible* = 32'i16   ## littéral ou variable : cède devant une colonne
  CollTri* = CollCS or CollAI or CollBin
var
  nomsColl: seq[string]
  vColl: Lock
initLock(vColl)
proc nomColl*(n: int16): string =
  {.cast(gcsafe).}:
    withLock vColl:
      if n > 0 and n.int <= nomsColl.len: result = nomsColl[n - 1]
proc collDe*(nom: string): tuple[c, n: int16] =
  ## règles d'une collation d'après son nom ; c = -1 si le nom n'est pas celui d'une collation
  let p = nom.toUpperAscii.split('_')
  result.c = -1
  if p.len < 2 or not nom.allCharsInSet(Letters + Digits + {'_'}): return
  if p[^1] in ["BIN", "BIN2"] or (p[^1] == "UTF8" and p.len > 2 and p[^2] in ["BIN", "BIN2"]): result.c = CollSet or CollBin
  else:
    let casse = p.find("CS")
    if casse < 0 and p.find("CI") < 0: return
    if p.find("AS") < 0 and p.find("AI") < 0: return
    result.c = CollSet or (if casse >= 0: CollCS else: 0) or (if p.find("AI") >= 0: CollAI else: 0)
  {.cast(gcsafe).}:
    withLock vColl:
      var k = nomsColl.find(nom)
      if k < 0: (nomsColl.add nom; k = nomsColl.high)
      result.n = int16(k + 1)
proc avecColl*(t: SqlType, nom: string): SqlType =
  result = t
  let (c, n) = collDe(nom)
  if c < 0: raise err(448, "Invalid collation '" & nom & "'.")
  if (c and CollTri) != 0: result.coll = c
  result.collN = n
proc collChoix*(a, b: int16): int16 {.inline.} =
  ## collation d'une comparaison : COLLATE explicite, puis colonne, puis littéral
  if a == b: a
  elif (a and CollExp) != 0: a
  elif (b and CollExp) != 0: b
  elif (a and CollFaible) != 0: b
  elif (b and CollFaible) != 0: a
  elif a == 0: b
  else: a
proc deCol*(c: int16): int16 {.inline.} = (if (c and CollTri) != 0: c and (CollTri or CollSet) else: 0)
proc enCol*(t: SqlType): SqlType = (result = t; result.coll = t.coll.deCol)      ## type d'une colonne tirée d'une expression
proc memeColl*(col, t: SqlType): bool = (collChoix(col.coll, t.coll) and CollTri) == (col.coll and CollTri)
proc plier*(r: Rune, c: int16): Rune =
  ## caractère réduit à ce que la collation distingue
  if (c and CollBin) != 0: return r
  let l = r.toLower
  if (c and CollAI) == 0: return (if (c and CollCS) != 0: r else: l)
  let b = Rune(baseChar(l))
  if (c and CollCS) != 0 and l != r: b.toUpper else: b
proc plier*(s: string, c: int16): string =
  if (c and CollTri) == 0: return unicode.toLower(s)
  if (c and (CollBin or CollAI)) == 0 or (c and CollBin) != 0: return s
  for r in runes(s): result.add plier(r, c)
proc cmpStr*(a, b: string): int =
  if isAscii(a) and isAscii(b):
    let (n, m) = (rtrimLen(a), rtrimLen(b))
    for i in 0 ..< min(n, m):
      let (x, y) = (toLowerAscii(a[i]), toLowerAscii(b[i]))
      if x != y: return cmp(rang(x.ord), rang(y.ord))
    return cmp(n, m)
  let (x, y) = (fold(a).toRunes, fold(b).toRunes)
  for i in 0 ..< min(x.len, y.len):
    let (p, q) = (rang(baseChar(x[i])), rang(baseChar(y[i])))
    if p != q: return cmp(p, q)
  if x.len != y.len: return cmp(x.len, y.len)
  for i in 0 ..< x.len:
    if x[i] != y[i]: return cmp(x[i].int, y[i].int)
proc cmpMem(a, b: pointer, n: int): int {.importc: "memcmp", header: "<string.h>".}
proc cmpColl*(a, b: string, c: int16): int =
  ## comparaison selon une collation : lettres, puis accents, puis casse (minuscule d'abord)
  if (c and CollTri) == 0: return cmpStr(a, b)
  if (c and CollBin) != 0:
    let (n, m) = (rtrimLen(a), rtrimLen(b))
    let k = (if min(n, m) > 0: cmpMem(unsafeAddr a[0], unsafeAddr b[0], min(n, m)) else: 0)
    return (if k != 0: k else: cmp(n, m))
  let (x, y) = (a[0 ..< rtrimLen(a)].toRunes, b[0 ..< rtrimLen(b)].toRunes)
  for i in 0 ..< min(x.len, y.len):
    let (p, q) = (rang(baseChar(x[i].toLower)), rang(baseChar(y[i].toLower)))
    if p != q: return cmp(p, q)
  if x.len != y.len: return cmp(x.len, y.len)
  if (c and CollAI) == 0:
    for i in 0 ..< x.len:
      let (p, q) = (x[i].toLower.int, y[i].toLower.int)
      if p != q: return cmp(p, q)
  if (c and CollCS) != 0:
    for i in 0 ..< x.len:
      let (p, q) = (x[i].toLower != x[i], y[i].toLower != y[i])
      if p != q: return cmp(p, q)
proc eqStr*(a, b: string): bool = (a == b) or cmpStr(a, b) == 0
proc ciEq*(a, b: string): bool = cmpIgnoreCase(a, b) == 0

proc typeName*(t: SqlType): string =
  proc l(t: SqlType): string = (if t.len < 0: "(max)" else: "(" & $t.len & ")")
  case t.id
  of tNull: "int"
  of tBit: "bit"
  of tTiny: "tinyint"
  of tSmall: "smallint"
  of tInt: "int"
  of tBig: "bigint"
  of tReal: "real"
  of tFloat: "float"
  of tDec: "decimal(" & $t.prec & "," & $t.scale & ")"
  of tMoney: "money"
  of tSmallMoney: "smallmoney"
  of tChar: "char" & l(t)
  of tVarchar: "varchar" & l(t)
  of tNChar: "nchar" & l(t)
  of tNVarchar: "nvarchar" & l(t)
  of tText: "text"
  of tNText: "ntext"
  of tXml: "xml"
  of tVariant: "sql_variant"
  of tBinary: "binary" & l(t)
  of tVarbinary: "varbinary" & l(t)
  of tImage: "image"
  of tTimestamp: "timestamp"
  of tGuid: "uniqueidentifier"
  of tDate: "date"
  of tTime: "time(" & $t.scale & ")"
  of tSmallDT: "smalldatetime"
  of tDateTime: "datetime"
  of tDateTime2: "datetime2(" & $t.scale & ")"
  of tDTO: "datetimeoffset(" & $t.scale & ")"
  of tTable: "table"
  of tCursor: "cursor"
  of tJson: "json"
  of tVector: "vector(" & $t.len & (if t.scale == 1: ", float16)" else: ")")
  of tGeog: "geography"
  of tGeom: "geometry"
proc nu*(v: sink Value): Value =
  ## sans collation : valeur rangée dans une variable
  result = v
  if result.kind == vStr: result.aux = 0
proc baseName*(t: SqlType): string = t.typeName.split('(')[0]
proc maxLen*(t: SqlType): int =
  ## octets, comme sys.columns.max_length
  case t.id
  of tBit, tTiny: 1
  of tSmall: 2
  of tInt, tReal, tSmallMoney, tSmallDT: 4
  of tBig, tFloat, tMoney, tDateTime, tTimestamp: 8
  of tDate: 3
  of tTime: (if t.scale <= 2: 3 elif t.scale <= 4: 4 else: 5)
  of tDateTime2: (if t.scale <= 2: 6 elif t.scale <= 4: 7 else: 8)
  of tDTO: (if t.scale <= 2: 8 elif t.scale <= 4: 9 else: 10)
  of tGuid: 16
  of tDec: (if t.prec <= 9: 5 elif t.prec <= 19: 9 elif t.prec <= 28: 13 else: 17)
  of tNChar, tNVarchar: (if t.len < 0: -1 else: t.len * 2)
  of tText, tNText, tImage: 16
  of tVariant: 8016
  of tVector: 8 + t.len * (if t.scale == 1: 2 else: 4)
  else: t.len

proc fmtFloat*(f: float, real = false): string =
  if f == 0: return "0"
  let p = if real: 7 else: 6
  let a = abs(f)
  if a >= 1e15 or a < 1e-4 or (a >= 1e6 and p == 6 and a != floor(a)):
    if a < 1e15 and a >= 1e6:
      result = formatFloat(f, ffDefault, p)
    else: result = formatFloat(f, ffScientific, p - 1)
    if 'e' in result:
      let k = result.find('e')
      var m = result[0 ..< k]
      if '.' in m: m = m.strip(leading = false, chars = {'0'}).strip(leading = false, chars = {'.'})
      var ex = parseInt(result[k+1 .. ^1])
      return m & "e" & (if ex < 0: "-" else: "+") & align($abs(ex), 3, '0')
  elif a >= 1e6: return formatFloat(f, ffDefault, 6).strip(chars = {'.'}).replace("e+06", "e+006").replace("e+07", "e+007").replace("e+08", "e+008").replace("e+09", "e+009")
  else:
    result = formatFloat(f, ffDecimal, max(0, p - 1 - int(floor(log10(a)))))
    if '.' in result: result = result.strip(leading = false, chars = {'0'}).strip(leading = false, chars = {'.'})

proc guidStr*(b: string): string =
  for k in [3, 2, 1, 0, -1, 5, 4, -1, 7, 6, -1, 8, 9, -1, 10, 11, 12, 13, 14, 15]:
    if k < 0: result.add '-' else: result.add toHex(b[k].ord, 2)
proc parseGuid*(s: string): string =
  let h = s.multiReplace(("-", ""), ("{", ""), ("}", "")).strip
  if h.len != 32: raise err(8169, "Conversion failed when converting from a character string to uniqueidentifier.")
  let b = try: parseHexStr(h) except ValueError: raise err(8169, "Conversion failed when converting from a character string to uniqueidentifier.")
  for k in [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]: result.add b[k]

proc dtStyle*(t: int64, id: Tid, scale, style, off: int): string =
  let (y, m, d) = civil(t div TicksDay)
  let tod = t mod TicksDay
  let (h, mi, s, ms) = (int(tod div (3600 * TicksSec)), int(tod div (60 * TicksSec) mod 60), int(tod div TicksSec mod 60), int(tod mod TicksSec div 10000))
  proc p2(x: int): string = align($x, 2, '0')
  let yy = p2(y mod 100)
  let y4 = align($y, 4, '0')
  let h12 = if h mod 12 == 0: 12 else: h mod 12
  let ap = if h < 12: "AM" else: "PM"
  let hms = p2(h) & ":" & p2(mi) & ":" & p2(s)
  let ms3 = align($ms, 3, '0')
  case style
  of 1: p2(m) & "/" & p2(d) & "/" & yy
  of 101: p2(m) & "/" & p2(d) & "/" & y4
  of 2: yy & "." & p2(m) & "." & p2(d)
  of 102: y4 & "." & p2(m) & "." & p2(d)
  of 3: p2(d) & "/" & p2(m) & "/" & yy
  of 103: p2(d) & "/" & p2(m) & "/" & y4
  of 4: p2(d) & "." & p2(m) & "." & yy
  of 104: p2(d) & "." & p2(m) & "." & y4
  of 5: p2(d) & "-" & p2(m) & "-" & yy
  of 105: p2(d) & "-" & p2(m) & "-" & y4
  of 106: p2(d) & " " & Mois[m-1] & " " & y4
  of 107: Mois[m-1] & " " & p2(d) & ", " & y4
  of 8, 24, 108: hms
  of 10: p2(m) & "-" & p2(d) & "-" & yy
  of 110: p2(m) & "-" & p2(d) & "-" & y4
  of 11: yy & "/" & p2(m) & "/" & p2(d)
  of 111: y4 & "/" & p2(m) & "/" & p2(d)
  of 12: yy & p2(m) & p2(d)
  of 112: y4 & p2(m) & p2(d)
  of 13, 113: p2(d) & " " & Mois[m-1] & " " & y4 & " " & hms & ":" & ms3
  of 14, 114: hms & ":" & ms3
  of 20, 120: fmtDate(t) & " " & hms
  of 23: fmtDate(t)
  of 126, 127: fmtDate(t) & "T" & hms & (if ms == 0 and id != tDateTime2: "" else: "." & (if id == tDateTime2: fmtTime(tod, max(scale, 1))[9..^1] else: ms3))
  of 21, 25, 121, -1:
    case id
    of tDate: fmtDate(t)
    of tTime: fmtTime(tod, scale)
    of tDateTime2: fmtDate(t) & " " & fmtTime(tod, scale)
    of tDTO:
      let o = abs(off)
      fmtDate(t) & " " & fmtTime(tod, scale) & (if off < 0: " -" else: " +") & p2(o div 60) & ":" & p2(o mod 60)
    else: fmtDate(t) & " " & hms & "." & ms3
  of 9, 109: Mois[m-1] & " " & align($d, 2) & " " & y4 & " " & align($h12, 2) & ":" & p2(mi) & ":" & p2(s) & ":" & ms3 & ap
  else: Mois[m-1] & " " & align($d, 2) & " " & y4 & " " & align($h12, 2) & ":" & p2(mi) & ap

var
  versJson*: proc(s: string): string {.nimcall, gcsafe.}         ## vérifie un texte JSON et retire ses blancs
  texteGeo*: proc(s: string, geog: bool): string {.nimcall, gcsafe.}      ## WKT
  versGeo*: proc(v: Value, frm: SqlType, geog: bool): string {.nimcall, gcsafe.}       ## texte ou binaire vers la forme rangée
# ---- vecteurs : nombres de 32 bits (ou 16) à la suite, petit-boutistes
proc demi*(x: float32): uint16 =
  ## flottant de 16 bits le plus proche
  let u = cast[uint32](x)
  let s = uint16((u shr 16) and 0x8000)
  let e = int((u shr 23) and 255) - 112
  let m = u and 0x7fffff
  if e >= 31: return s or 0x7c00
  if e <= 0:
    if e < -10: return s
    let k = m or 0x800000
    let d = 14 - e
    var r = k shr d
    let reste = k and ((1'u32 shl d) - 1)
    if reste > 1'u32 shl (d - 1) or reste == 1'u32 shl (d - 1) and (r and 1) == 1: inc r
    return s or uint16(r)
  var r = (e.uint32 shl 10) or (m shr 13)
  let reste = m and 0x1fff
  if reste > 0x1000 or reste == 0x1000 and (r and 1) == 1: inc r
  s or uint16(r)
proc deDemi*(h: uint16): float32 =
  let s = (if (h and 0x8000) != 0: -1.0 else: 1.0)
  let e = int((h shr 10) and 31)
  let m = float(h and 1023)
  float32(if e == 0: s * m * pow(2.0, -24) elif e == 31: (if m == 0: s * Inf else: NaN) else: s * (1 + m / 1024) * pow(2.0, float(e - 15)))
proc vecteur*(s: string, demi16: bool): seq[float32] =
  if demi16:
    result = newSeq[float32](s.len div 2)
    for i in 0 ..< result.len: result[i] = deDemi(uint16(s[2 * i].ord or (s[2 * i + 1].ord shl 8)))
  else:
    result = newSeq[float32](s.len div 4)
    if result.len > 0: copyMem(addr result[0], unsafeAddr s[0], result.len * 4)
proc duVecteur*(l: openArray[float32], demi16: bool): string =
  if demi16: (for x in l: (let h = demi(x); result.add chr(int(h and 255)); result.add chr(int(h shr 8))))
  else:
    result = newString(l.len * 4)
    if l.len > 0: copyMem(addr result[0], unsafeAddr l[0], result.len)
proc texteVecteur*(s: string, demi16: bool, json = false): string =
  result = "["
  for i, x in vecteur(s, demi16):
    if i > 0: result.add ","
    if json: result.add formatFloat(x.float, ffDecimal, 10)
    else:
      let t = formatFloat(x.float, ffScientific, 7)           # exposant sur trois chiffres, comme SQL Server
      let k = t.find('e')
      result.add t[0 .. k + 1] & align(t[k + 2 .. ^1], 3, '0')
  result.add "]"
proc lireVecteur*(s: string, t: SqlType): string =
  let u = s.strip
  proc ko() = raise err(13670, "The input is not a valid JSON array of numbers for the vector data type.")
  if u.len < 2 or u[0] != '[' or u[^1] != ']': ko()
  var l: seq[float32]
  if u[1 .. ^2].strip != "":
    for x in u[1 .. ^2].split(','):
      let y = x.strip
      if y == "" or y[0] notin Digits + {'-'}: ko()
      try: l.add float32(parseFloat(y)) except ValueError: ko()
      if abs(l[^1]) == Inf: raise err(8115, "Arithmetic overflow error converting expression to data type vector.")
  if l.len != t.len: raise err(42204, "The vector dimensions " & $t.len & " and " & $l.len & " do not match.")
  duVecteur(l, t.scale == 1)
proc toStr*(v: Value, t: SqlType, style = 0): string =
  case v.kind
  of vNull: ""
  of vInt: $v.i
  of vFloat:
    if style in 1..3: formatFloat(v.f, ffScientific, (if style == 1: 7 else: 15)) else: fmtFloat(v.f, t.id == tReal)
  of vDec: (if t.id in {tMoney, tSmallMoney} and style < 2: $v.d.rescale(2) else: $v.d)
  of vStr: v.s[]
  of vBin:
    if t.id == tGuid: guidStr(v.s[])
    elif t.id == tVector: texteVecteur(v.s[], t.scale == 1)
    elif t.id in Geos: texteGeo(v.s[], t.id == tGeog)
    elif style == 1: "0x" & toHex(v.s[])
    elif style == 2: toHex(v.s[])
    else: v.s[]
  of vDT:
    if t.id in {tDate, tTime, tDateTime2, tDTO} and style == 0: dtStyle(v.i, t.id, t.scale, 121, 0)
    else: dtStyle(v.i, t.id, t.scale, style, 0)
  of vDto: dtStyle(v.i + int64(v.aux) * 60 * TicksSec, tDTO, (if t.id == tDTO: t.scale else: 7), (if style == 0: 121 else: style), v.aux)

const Cp1252* = [0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F,
  0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178]
proc de1252*(s: string): string =
  for c in s: (if c < '\x80': result.add c else: result.add $Rune(if c.ord < 0xA0: Cp1252[c.ord - 0x80] else: c.ord))
proc toCp*(s: string): string =
  ## texte en Windows-1252, un octet par caractère ; « ? » pour ce que cette page de codes n'a pas
  var a = true
  for c in s: (if c.ord >= 128: (a = false; break))
  if a: return s
  for r in runes(s):
    let c = r.int
    if c < 128 or (c >= 160 and c < 256): result.add chr(c)
    else:
      let k = Cp1252.find(c)
      result.add (if k >= 0: chr(128 + k) else: '?')
var utf8Defaut*: bool             ## la collation du serveur finit par _UTF8
proc enUtf8*(t: SqlType): bool =
  ## ce varchar se range-t-il en UTF-8 (collation …_UTF8) plutôt qu'en Windows-1252 ?
  if t.collN > 0: nomColl(t.collN).toUpperAscii.endsWith("_UTF8") else: utf8Defaut
var verifXml*: proc(s: string, garder: bool, coll = 0, document = false): string {.nimcall, gcsafe.}     ## vérifie un texte XML et rend sa forme normale
proc octetsN*(s: string): string =
  ## texte national en UTF-16 petit-boutiste, comme SQL Server le range
  for r in runes(s):
    var c = r.int
    if c > 0xFFFF:
      c -= 0x10000
      let h = 0xD800 + (c shr 10)
      result.add chr(h and 255); result.add chr(h shr 8)
      c = 0xDC00 + (c and 1023)
    result.add chr(c and 255); result.add chr((c shr 8) and 255)
proc texteN*(s: string): string =
  var (i, haut) = (0, 0)
  while i + 1 < s.len:
    let c = s[i].ord + (s[i + 1].ord shl 8)
    i += 2
    if haut > 0:
      if c in 0xDC00 .. 0xDFFF: (result.add $Rune(0x10000 + ((haut - 0xD800) shl 10) + (c - 0xDC00)); haut = 0; continue)
      result.add "\u{FFFD}"; haut = 0
    if c in 0xD800 .. 0xDBFF: haut = c elif c in 0xDC00 .. 0xDFFF: result.add "\u{FFFD}" else: result.add $Rune(c)
  if haut > 0: result.add "\u{FFFD}"

proc roundTicks*(t: int64, scale: int): int64 =
  var p = 1'i64
  for _ in scale ..< 7: p *= 10
  (t + p div 2) div p * p
proc roundDatetime*(t: int64): int64 =
  ## précision 1/300 s du type datetime
  let day = t div TicksDay
  let tod = t mod TicksDay
  let u = (tod * 3 + 50_000) div 100_000
  let (s, r) = (u div 300, u mod 300)
  day * TicksDay + s * TicksSec + (r * 10 + 1) div 3 * 10_000
proc datetimeUnits*(tod: int64): int64 = (tod * 3 + 50_000) div 100_000

proc cutU(s: string, n: int): string =
  if n < 0 or s.len <= n: return s
  var k = 0
  var i = 0
  while i < s.len and k < n:
    i += runeLenAt(s, i); inc k
  s[0 ..< min(i, s.len)]
proc charLen*(s: string): int =
  for c in s: (if (c.ord and 0xC0) != 0x80: inc result)

proc overflow(v: Value, vt, t: SqlType) =
  if v.kind == vStr: raise err(248, "The conversion of the " & vt.baseName & " value '" & v.s[] & "' overflowed an " & t.baseName & " column.")
  raise err(8115, "Arithmetic overflow error converting " & (if vt.id == tNull: "expression" else: vt.baseName) & " to data type " & t.baseName & ".")

proc convertTo*(v: Value, frm, t: SqlType, style = 0): Value =
  if v.kind == vNull: return Null
  if frm.id in {tVector, tGeog, tGeom} and t.id notin Strs + {tVector, tGeog, tGeom, tVariant, tNull} and not (frm.id in Geos and t.id in Bins):
    raise err(529, "Explicit conversion from data type " & frm.baseName & " to " & t.baseName & " is not allowed.")
  case t.id
  of tNull, tVariant, tTable, tCursor:
    if t.id == tVariant and frm.id in Opaques: raise err(206, "Operand type clash: " & frm.baseName & " is incompatible with sql_variant")
    return v
  of tJson:
    if frm.id == tJson: return v
    if frm.id == tVector: return sv(texteVecteur(v.s[], frm.scale == 1, true))
    if v.kind != vStr: raise err(529, "Explicit conversion from data type " & frm.baseName & " to json is not allowed.")
    return sv(versJson(v.s[]))
  of tVector:
    if frm.id == tVector:
      if frm.scale != t.scale: raise err(42238, "The vector base types float32 and float16 do not match.")
      if frm.len != t.len: raise err(42204, "The vector dimensions " & $t.len & " and " & $frm.len & " do not match.")
      return v
    if v.kind != vStr: raise err(529, "Explicit conversion from data type " & frm.baseName & " to vector is not allowed.")
    return binv(lireVecteur(v.s[], t))
  of tGeog, tGeom:
    if frm.id == t.id: return v
    if frm.id in Geos or v.kind notin {vStr, vBin}: raise err(529, "Explicit conversion from data type " & frm.baseName & " to " & t.baseName & " is not allowed.")
    return binv(versGeo(v, frm, t.id == tGeog))
  of tBit:
    case v.kind
    of vInt: return bv(v.i != 0)
    of vFloat: return bv(v.f != 0)
    of vDec: return bv(not v.d.isZero)
    of vStr:
      let s = v.s[].strip
      if s.ciEq("true"): return bv(true)
      if s.ciEq("false") or s == "": return bv(false)
      try: return bv(parseInt(s) != 0)
      except ValueError: raise err(245, "Conversion failed when converting the " & frm.baseName & " value '" & v.s[] & "' to data type bit.")
    else: raise err(529, "Explicit conversion from data type " & frm.baseName & " to bit is not allowed.")
  of tTiny, tSmall, tInt, tBig:
    var x: int64
    case v.kind
    of vInt: x = v.i
    of vFloat:
      if not (abs(v.f) < 9.2233720368547e18): overflow(v, frm, t)
      x = int64(trunc(v.f))
    of vDec: x = (if frm.id in {tMoney, tSmallMoney}: v.d.rescale(0).toInt else: v.d.toInt)
    of vStr:
      let s = v.s[].strip
      if s == "": x = 0
      else:
        try: x = parseBiggestInt(s)
        except ValueError:
          var allDig = s.len > 0
          for k, c in s: (if c notin Digits and not (k == 0 and c in {'-', '+'}): allDig = false)
          if allDig: overflow(v, frm, t)
          raise err(245, "Conversion failed when converting the " & frm.baseName & " value '" & v.s[] & "' to data type " & t.baseName & ".")
    of vBin:
      let b = v.s[]
      var u = 0'u64
      for k in max(0, b.len - 8) ..< b.len: u = (u shl 8) or b[k].uint64
      x = if t.id == tInt: int64(cast[int32](uint32(u and 0xffffffff'u64))) elif t.id == tBig: cast[int64](u) else: int64(u and 0xffff)
    of vDT:
      if t.id == tBig or t.id == tInt: x = (v.i + TicksDay div 2) div TicksDay - Day1900
      else: overflow(v, frm, t)
    else: overflow(v, frm, t)
    let (lo, hi) = case t.id
      of tTiny: (0'i64, 255'i64)
      of tSmall: (-32768'i64, 32767'i64)
      of tInt: (-2147483648'i64, 2147483647'i64)
      else: (low(int64), high(int64))
    if x < lo or x > hi: overflow(v, frm, t)
    return iv(x)
  of tReal, tFloat:
    var f: float
    case v.kind
    of vInt: f = v.i.float
    of vFloat: f = v.f
    of vDec: f = v.d.toFloat
    of vStr:
      let s = v.s[].strip
      try: f = (if s == "": 0.0 else: parseFloat(s))
      except ValueError: raise err(8114, "Error converting data type " & frm.baseName & " to " & t.baseName & ".")
    of vDT: f = (v.i - Day1900 * TicksDay).float / TicksDay.float
    else: overflow(v, frm, t)
    if t.id == tReal:
      let g = float(float32(f))
      if abs(g) == Inf: overflow(v, frm, t)
      return fv(g)
    return fv(f)
  of tDec, tMoney, tSmallMoney:
    var d: Dec
    case v.kind
    of vInt: d = decOf(v.i)
    of vDec: d = v.d
    of vFloat:
      if abs(v.f) >= 1e38: overflow(v, frm, t)
      var s = formatFloat(v.f, ffDecimal, min(t.scale + 1, 30))
      if abs(v.f) >= 1e17: s = formatFloat(v.f, ffDecimal, 0)
      if abs(v.f) < 1e15: # évite les artefacts binaires : 17 chiffres significatifs, puis arrondi
        s = formatFloat(v.f, ffDecimal, min(30, max(t.scale, 16 - (if v.f == 0: 0 else: int(floor(log10(abs(v.f))))))))
      d = parseDec(s)
    of vStr:
      var s = v.s[].strip
      if t.id in {tMoney, tSmallMoney}: s = s.multiReplace(("$", ""), ("€", ""))
      if t.id in {tMoney, tSmallMoney} and s == "": d = decOf(0)
      else: d = parseDec(s)
      if d == nil:
        if t.id == tDec: raise err(8114, "Error converting data type " & frm.baseName & " to numeric.")
        raise err(235, "Cannot convert a char value to money. The char value has incorrect syntax.")
    of vDT: d = decOf((v.i - Day1900 * TicksDay) div 864).rescale(9); d = divDec(decOf((v.i - Day1900 * TicksDay)), decOf(TicksDay), max(t.scale, 1))
    else: overflow(v, frm, t)
    result = dv(d.rescale(t.scale))
    if result.d.digits.len > t.prec: overflow(v, SqlType(id: (if frm.id == tNull: tNull else: frm.id)), t)
    return
  of tChar, tVarchar, tNChar, tNVarchar, tText, tNText, tXml:
    var s: string
    if frm.id == tVector or frm.id in Geos:
      s = toStr(v, frm)
      if t.id == tXml: raise err(529, "Explicit conversion from data type " & frm.baseName & " to xml is not allowed.")
      if frm.id == tVector and t.len >= 0 and s.len > t.len: raise err(42211, "The target string is too short to hold the vector: " & $s.len & " characters are needed.")
      return sv(cutU(s, t.len))
    if frm.id == tXml and v.kind == vStr and v.s[].startsWith("\2"): raise err(493, "The column that was returned from the nodes() method cannot be used directly. It can only be used with one of the four XML data type methods, exist(), nodes(), query(), and value(), or in IS NULL and IS NOT NULL checks.")
    if t.id == tXml and frm.id != tXml:
      if frm.id notin Strs + Bins + {tNull, tVariant}: raise err(529, "Explicit conversion from data type " & frm.baseName & " to xml is not allowed.")
      return sv(verifXml((if v.kind == vStr: v.s[] else: toStr(v, frm, 0)), style in [1, 3], t.scale, t.prec == 1))
    if t.id == tXml and t.scale > 0 and (frm.scale != t.scale or frm.prec != t.prec): return sv(verifXml(v.s[], false, t.scale, t.prec == 1))
    if v.kind == vStr:
      if t.len < 0 or v.s[].len <= t.len and t.id notin {tChar, tNChar}: return v
      s = v.s[]
    else:
      s = toStr(v, frm, style)
      if v.kind == vBin and frm.id != tGuid and style notin 1 .. 2:
        if t.id in NStrs: s = texteN(s) elif not t.enUtf8 or validateUtf8(s) >= 0: s = de1252(s)
      if t.len >= 0 and v.kind in {vInt, vDec, vFloat} and s.len > t.len:
        if v.kind == vInt and t.id in {tVarchar, tChar}: return sv("*")
        raise err(8115, "Arithmetic overflow error converting " & (if frm.id == tDec: "numeric" else: frm.baseName) & " to data type " & t.baseName & ".")
    s = cutU(s, t.len)
    if t.id in {tChar, tNChar} and t.len > 0:
      let n = charLen(s)
      if n < t.len: s.add repeat(' ', t.len - n)
    return sv(s)
  of tBinary, tVarbinary, tImage, tTimestamp:
    var s: string
    case v.kind
    of vBin: s = v.s[]
    of vStr:
      s = v.s[]
      if style in {1, 2}:
        if style == 1 and s.len >= 2: s = s[2 .. ^1]
        try: s = parseHexStr(s) except ValueError: raise err(8114, "Error converting data type varchar to varbinary.")
      elif frm.id in NStrs:
        s = octetsN(s)
      elif not frm.enUtf8: s = toCp(s)
    of vInt:
      let n = if frm.id == tBig: 8 elif frm.id == tSmall: 2 elif frm.id in {tTiny, tBit}: 1 else: 4
      for k in countdown(n - 1, 0): s.add chr((v.i shr (8 * k)) and 255)
      if t.len > n and t.id == tBinary: s = repeat('\0', t.len - n) & s
      elif t.len > 0 and t.len < n: s = s[n - t.len .. ^1]
    of vFloat:
      let u = cast[uint64](v.f)
      for k in countdown(7, 0): s.add chr(int((u shr (8 * k)) and 255))
    of vDec: s = $v.d
    else: s = toStr(v, frm, 121)
    if t.len > 0 and s.len > t.len: s = s[0 ..< t.len]
    if t.id == tBinary and s.len < t.len: s.add repeat('\0', t.len - s.len)
    return binv(s)
  of tGuid:
    if v.kind == vBin: return (if v.s[].len >= 16: binv(v.s[][0..15]) else: binv(v.s[] & repeat('\0', 16 - v.s[].len)))
    if v.kind != vStr: raise err(529, "Explicit conversion from data type " & frm.baseName & " to uniqueidentifier is not allowed.")
    return binv(parseGuid(v.s[]))
  of tDate, tTime, tSmallDT, tDateTime, tDateTime2, tDTO:
    var x: int64
    var off = 0
    case v.kind
    of vDT: x = v.i
    of vDto: (off = v.aux.int; x = v.i + int64(off) * 60 * TicksSec)
    of vStr:
      let st = if style in {103, 3, 104, 4, 105, 5}: (let p = v.s[].strip.split({'/', '.', '-'}, 2); (if p.len == 3 and p[0].len <= 2: (if jourDabord: p[0] & "/" & p[1] else: p[1] & "/" & p[0]) & "/" & p[2] else: v.s[])) else: v.s[]
      x = parseDT(st, off)
      if x < 0:
        if t.id in {tDateTime, tSmallDT}:
          raise err(241, "Conversion failed when converting date and/or time from character string.")
        raise err(241, "Conversion failed when converting date and/or time from character string.")
    of vInt:
      if t.id notin {tDateTime, tSmallDT}: raise err(529, "Explicit conversion from data type int to " & t.baseName & " is not allowed.")
      x = (v.i + Day1900) * TicksDay
    of vFloat: x = int64((v.f + Day1900.float) * TicksDay.float)
    of vDec: x = int64((v.d.toFloat + Day1900.float) * TicksDay.float)
    else: raise err(529, "Explicit conversion from data type " & frm.baseName & " to " & t.baseName & " is not allowed.")
    case t.id
    of tDate: x = x div TicksDay * TicksDay
    of tTime: x = roundTicks(x mod TicksDay, t.scale) mod TicksDay
    of tSmallDT: x = (x + 30 * TicksSec) div (60 * TicksSec) * (60 * TicksSec)
    of tDateTime:
      if frm.id == tTime: x = x mod TicksDay + Day1900 * TicksDay
      if x < 639905 * TicksDay: raise err(242, "The conversion of a " & frm.baseName & " data type to a datetime data type resulted in an out-of-range value.")
      x = roundDatetime(x)
    else:
      if frm.id == tTime: x = x mod TicksDay + Day1900 * TicksDay
      x = roundTicks(x, t.scale)
      if t.id == tDTO: return Value(kind: vDto, i: x - int64(off) * 60 * TicksSec, aux: off.int16)
    return dtv(x)

# ---------------------------------------------------------------- comparaison / hachage
proc compare*(a, b: Value): int =
  ## valeurs non nulles
  if a.kind == b.kind:
    case a.kind
    of vNull: return 0
    of vInt, vDT, vDto: return cmp(a.i, b.i)
    of vFloat: return cmp(a.f, b.f)
    of vDec: return cmpDec(a.d, b.d)
    of vStr: return (if a.s == b.s: 0 elif (a.aux or b.aux) == 0: cmpStr(a.s[], b.s[]) else: cmpColl(a.s[], b.s[], collChoix(a.aux, b.aux)))
    of vBin: return cmp(a.s[], b.s[])
  if a.kind == vNull: return -1
  if b.kind == vNull: return 1
  if a.kind == vFloat or b.kind == vFloat:
    return cmp(convertTo(a, SqlType(), ty(tFloat)).f, convertTo(b, SqlType(), ty(tFloat)).f)
  if a.kind == vDec and b.kind == vInt: return cmpDec(a.d, decOf(b.i))
  if a.kind == vInt and b.kind == vDec: return cmpDec(decOf(a.i), b.d)
  if a.kind in {vDT, vDto} and b.kind in {vDT, vDto}: return cmp(a.i, b.i)
  if a.kind == vStr: return compare(convertTo(a, ty(tVarchar, -1), (if b.kind == vInt: ty(tBig) elif b.kind == vDec: ty(tDec, 0, 38, 10) elif b.kind == vBin: ty(tGuid) else: ty(tDateTime2, 0, 0, 7))), b)
  if b.kind == vStr: return -compare(b, a)
  cmp(ord(a.kind), ord(b.kind))
proc hashTexte(s: string): Hash =
  ## Identique pour deux textes égaux aux accents, à la casse et aux espaces finaux près : la même empreinte convient
  ## donc à toutes les collations, et l'égalité tranche ensuite. Sans allocation pour l'ASCII
  var h = 0xcbf29ce484222325'u64
  template suite(c: char) = h = (h xor c.uint64) * 0x100000001b3'u64
  if isAscii(s): (for i in 0 ..< rtrimLen(s): suite(toLowerAscii(s[i])))
  else: (for (b, c) in foldPairs(fold(s)): (for k in 0 .. (if b < 128: 0 else: 2): suite(chr((b shr (8 * k)) and 255))))
  h = (h xor (h shr 32)) * 0xff51afd7ed558ccd'u64
  cast[Hash](h xor (h shr 29))
proc hashV*(v: Value): Hash =
  case v.kind
  of vNull: Hash(7)
  of vInt, vDT, vDto: hash(v.i)
  of vFloat: (if v.f == floor(v.f) and abs(v.f) < 9e15: hash(v.f.int64) else: hash(v.f))
  of vDec:
    let r = v.d
    var l = limbs((r.hi, r.lo))
    var s = r.scale
    while s > 0:
      var c = l
      if divSmall(c, 10) != 0: break
      l = c; dec s
    if s == 0 and l[2] == 0 and l[3] == 0:
      let u = uint64(l[1]) shl 32 or uint64(l[0])
      hash(if r.neg: cast[int64](not u + 1) else: cast[int64](u))
    else: hash(r.toFloat)
  of vStr: hashTexte(v.s[])
  of vBin: hash(v.s[])
proc hashRow*(r: openArray[Value]): Hash =
  for v in r: result = result !& hashV(v)
  result = !$result
proc eqV*(a, b: Value): bool {.inline.} =
  ## égalité avec null = null (regroupement, distinct)
  if a.kind == vInt and b.kind == vInt: return a.i == b.i
  if a.kind == vNull or b.kind == vNull: return a.kind == b.kind
  compare(a, b) == 0
type VKey* = object      ## valeur seule, pour count(distinct)
  v*: Value
proc hash*(k: VKey): Hash = hashV(k.v)
proc `==`*(a, b: VKey): bool = eqV(a.v, b.v)
type RIx* = object       ## table de hachage par adressage ouvert : numéros de lignes, aucune copie
  slots*: seq[int32]
  hs*: seq[Hash]
proc initRIx*(n = 64): RIx =
  var k = 64
  while k < n * 2: k *= 2
  result.slots = newSeq[int32](k)
proc grow(x: var RIx) =
  let m = x.slots.len * 2 - 1
  x.slots = newSeq[int32](m + 1)
  for i, h in x.hs:
    var p = h and m
    while x.slots[p] != 0: p = (p + 1) and m
    x.slots[p] = int32(i + 1)
template find*(x: RIx, h: Hash, cand, cond: untyped): int =
  ## comme lookup, sans insertion
  (block:
    var r = -1
    if x.slots.len > 0:
      let m = x.slots.len - 1
      var p = int(h) and m
      while x.slots[p] != 0:
        let cand {.inject.} = x.slots[p].int - 1
        if x.hs[cand] == h and cond:
          r = cand
          break
        p = (p + 1) and m
    r)
template lookup*(x: var RIx, h: Hash, cand, cond: untyped): int =
  ## numéro existant tel que cond (candidat dans `cand`), ou -1 après ajout d'un nouveau numéro
  (block:
    if (x.hs.len + 1) * 2 > x.slots.len: grow(x)
    let m = x.slots.len - 1
    var p = h and m
    var r = -1
    while x.slots[p] != 0:
      let cand {.inject.} = x.slots[p].int - 1
      if x.hs[cand] == h and cond:
        r = cand
        break
      p = (p + 1) and m
    if r < 0:
      x.hs.add h
      x.slots[p] = x.hs.len.int32
    r)
proc eqRow*(a, b: Row): bool =
  for i in 0 ..< a.len: (if not eqV(a[i], b[i]): return false)
  true
type Key* = object
  h*: Hash
  v*: Row
proc hash*(k: Key): Hash = k.h
proc `==`*(a, b: Key): bool =
  if a.h != b.h or a.v.len != b.v.len: return false
  for i in 0 ..< a.v.len:
    if not eqV(a.v[i], b.v[i]): return false
  true
proc key*(v: sink Row): Key =
  result.h = hashRow(v)
  result.v = v

proc toMoney*(d: Dec): int64 =
  ## valeur entière à l'échelle 4 (type money)
  Dec(neg: d.neg, hi: d.hi, lo: d.lo, scale: 0).toInt
