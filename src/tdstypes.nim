# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Éléments du protocole TDS communs au serveur et à la console : textes, lecture des types et des valeurs.
import std/[strutils, unicode]
import valeurs, codepages

proc u16*(s: string): string =
  result = newStringOfCap(s.len * 2)
  for r in runes(s):
    var c = r.int
    if c >= 0x10000:
      c -= 0x10000
      let (h, l) = (0xD800 + (c shr 10), 0xDC00 + (c and 1023))
      result.add chr(h and 255); result.add chr(h shr 8); result.add chr(l and 255); result.add chr(l shr 8)
    else: result.add chr(c and 255); result.add chr(c shr 8)
proc from16*(s: string): string =
  var i = 0
  while i + 1 < s.len:
    var c = s[i].ord or (s[i+1].ord shl 8)
    i += 2
    if c in 0xD800..0xDBFF and i + 1 < s.len:
      c = 0x10000 + ((c - 0xD800) shl 10) + ((s[i].ord or (s[i+1].ord shl 8)) - 0xDC00); i += 2
    result.add $Rune(c)
proc le*(s: var string, x: SomeInteger, n: int) = (let u = cast[uint64](x.int64); (for k in 0 ..< n: s.add chr(int((u shr (8 * k)) and 255))))
proc bvar*(s: var string, x: string) = (let u = u16(x); s.add chr(min(255, u.len div 2)); s.add u[0 ..< min(510, u.len)])
proc usvar*(s: var string, x: string) = (let u = u16(x); let n = min(u.len, 8000); s.le n div 2, 2; s.add u[0 ..< n])

# ---- lecture ----
type Rdr* = ref object
  b*: string
  i*: int
  udtCourt*: bool                     ## paramètre : UDT_INFO sans longueur
  more*: proc(): bool {.closure.}     ## ajoute le paquet suivant à b (lecture au fil de l'eau)
proc nb*(r: Rdr, n: int): string =
  while n >= 0 and r.i + n > r.b.len and r.more != nil and r.more(): discard
  if n < 0 or r.i + n > r.b.len: raise newException(IOError, "message TDS tronqué")
  result = r.b[r.i ..< r.i + n]; r.i += n
proc n*(r: Rdr, k: int): int =
  while r.i + k > r.b.len and r.more != nil and r.more(): discard
  if r.i + k > r.b.len: raise newException(IOError, "message TDS tronqué")
  for j in 0 ..< k: result = result or (r.b[r.i + j].ord shl (8 * j))
  r.i += k
proc bv8*(r: Rdr): string = (let k = r.n(1); from16(r.nb(k * 2)))

proc rdType*(r: Rdr, tv: var seq[tuple[n: string, t: SqlType]]): SqlType =
  let k = r.n(1)
  case k
  of 0x1F: ty(tNull)
  of 0x30: ty(tTiny)
  of 0x32: ty(tBit)
  of 0x34: ty(tSmall)
  of 0x38: ty(tInt)
  of 0x7F: ty(tBig)
  of 0x3B: ty(tReal)
  of 0x3E: ty(tFloat)
  of 0x3C: ty(tMoney)
  of 0x7A: ty(tSmallMoney)
  of 0x3D: ty(tDateTime)
  of 0x3A: ty(tSmallDT)
  of 0x26: (case r.n(1)
    of 1: ty(tTiny)
    of 2: ty(tSmall)
    of 4: ty(tInt)
    else: ty(tBig))
  of 0x68: (discard r.n(1); ty(tBit))
  of 0x6D: (if r.n(1) == 4: ty(tReal) else: ty(tFloat))
  of 0x6E: (if r.n(1) == 4: ty(tSmallMoney) else: ty(tMoney))
  of 0x6F: (if r.n(1) == 4: ty(tSmallDT) else: ty(tDateTime))
  of 0x6A, 0x6C, 0x37, 0x3F: (discard r.n(1); let p = r.n(1); ty(tDec, ord(k == 0x6C or k == 0x3F), p, r.n(1)))
  of 0x24: (discard r.n(1); ty(tGuid))
  of 0xA7, 0xAF: (let n = r.n(2); let p = pageTds(r.nb(5)); ty((if k == 0xA7: tVarchar else: tChar), (if n == 65535: -1 else: n), p))
  of 0xE7, 0xEF: (let n = r.n(2); discard r.nb(5); ty((if k == 0xE7: tNVarchar else: tNChar), (if n == 65535: -1 else: n div 2)))
  of 0xA5, 0xAD: (let n = r.n(2); ty((if k == 0xA5: tVarbinary else: tBinary), (if n == 65535: -1 else: n)))
  of 0x27, 0x2F: ty(tVarchar, r.n(1), 1)
  of 0x25, 0x2D: ty(tVarbinary, r.n(1), 1)
  of 0x23: (discard r.n(4); let p = pageTds(r.nb(5)); ty(tText, 0, p))
  of 0x63: (discard r.n(4); discard r.nb(5); ty(tNText))
  of 0x22: (discard r.n(4); ty(tImage))
  of 0xF1: ((if r.n(1) == 1: (discard r.bv8; discard r.bv8; let l = r.n(2); discard r.nb(l * 2))); ty(tXml))
  of 0x28: ty(tDate)
  of 0x29: ty(tTime, 0, 0, r.n(1))
  of 0x2A: ty(tDateTime2, 0, 0, r.n(1))
  of 0x2B: ty(tDTO, 0, 0, r.n(1))
  of 0x62: (discard r.n(4); ty(tVariant))
  of 0xF3: ty(tTable)
  of 0xF4: ty(tJson)
  of 0xF5: (let n = r.n(2); let b = r.n(1); ty(tVector, max(0, n - 8) div (if b == 1: 2 else: 4), 0, b))
  of 0xF0:
    # type CLR : en COLMETADATA, longueur et nom d'assemblage ; en paramètre, le nom seul
    var nom = ""
    if r.udtCourt: (discard r.bv8; discard r.bv8; nom = r.bv8)
    else:
      discard r.n(2); discard r.bv8; discard r.bv8; nom = r.bv8
      discard r.nb(r.n(2) * 2)
    case nom.toLowerAscii
    of "geography": ty(tGeog)
    of "geometry": ty(tGeom)
    else: raise err(2715, "Type CLR " & nom & " non pris en charge.")
  else: raise err(2715, "Type TDS 0x" & toHex(k, 2) & " non pris en charge.")
proc sgn*(x: int, n: int): int64 = (if n == 8: x.int64 else: (let b = 1'i64 shl (8 * n - 1); (x.int64 xor b) - b))
proc rdRaw*(b: string, t: SqlType): Value =
  var r = Rdr(b: b)
  case t.id
  of tBit: bv(b[0] != '\0')
  of tTiny: iv(r.n(1))
  of tSmall, tInt, tBig: (let k = b.len; iv(if k == 1: r.n(1).int64 else: sgn(r.n(k), k)))
  of tReal: (var f: float32; copyMem(addr f, unsafeAddr b[0], 4); fv(f.float))
  of tFloat: (var f: float; copyMem(addr f, unsafeAddr b[0], 8); fv(f))
  of tMoney: (let h = sgn(r.n(4), 4); let l = r.n(4); dv(decOf((h shl 32) or l, 4)))
  of tSmallMoney: dv(decOf(sgn(r.n(4), 4), 4))
  of tDec:
    var d = Dec(neg: b[0] == '\0', scale: t.scale)
    for k in 1 ..< b.len: (if k <= 8: d.lo = d.lo or (b[k].uint64 shl (8 * (k - 1))) else: d.hi = d.hi or (b[k].uint64 shl (8 * (k - 9))))
    dv(d)
  of tDateTime: (let d = sgn(r.n(4), 4); let u = r.n(4).int64; dtv((d + Day1900) * TicksDay + u div 300 * TicksSec + (u mod 300 * 10 + 1) div 3 * 10000))
  of tSmallDT: (let d = r.n(2).int64; dtv((d + Day1900) * TicksDay + r.n(2).int64 * 60 * TicksSec))
  of tDate: dtv(r.n(3).int64 * TicksDay)
  of tTime, tDateTime2, tDTO:
    let k = if t.scale <= 2: 3 elif t.scale <= 4: 4 else: 5
    var x = r.n(k).int64
    for _ in t.scale ..< 7: x *= 10
    if t.id == tTime: return dtv(x)
    x += r.n(3).int64 * TicksDay
    if t.id == tDTO: return Value(kind: vDto, i: x, aux: sgn(r.n(2), 2).int16)
    dtv(x)
  of tGuid, tBinary, tVarbinary, tImage, tTimestamp, tGeog, tGeom: binv(b)
  of tVector:
    if b.len < 8 or b[0] != '\xA9': raise err(42210, "The vector header is not valid.")
    binv(b[8 .. ^1])
  of tJson: sv(b)
  of tVarchar, tChar, tText: sv(deCp(b, (if t.prec > 1: t.prec else: 1252)))
  else: sv(from16(b))
proc rdVal*(r: Rdr, t: SqlType, fixed: bool, inRow = false): Value =
  if fixed:
    let n = (case t.id
      of tTiny, tBit: 1
      of tSmall: 2
      of tInt, tReal, tSmallMoney, tSmallDT: 4
      of tNull: 0
      else: 8)
    if n == 0: return Null
    return rdRaw(r.nb(n), t)
  case t.id
  of tVector:
    let k = r.n(2)
    if k == 65535: Null else: rdRaw(r.nb(k), t)
  of tVarchar, tChar, tNVarchar, tNChar, tVarbinary, tBinary, tXml, tJson, tGeog, tGeom:
    if t.len < 0 or t.id in {tXml, tJson, tGeog, tGeom}:
      let n = r.nb(8)
      if n == "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF": return Null
      var b = ""
      while true:
        let k = r.n(4)
        if k == 0: break
        b.add r.nb(k)
      return rdRaw(b, t)
    if t.prec == 1: (let k = r.n(1); return (if k == 0: Null else: rdRaw(r.nb(k), t)))
    let k = r.n(2)
    if k == 65535: return Null
    rdRaw(r.nb(k), t)
  of tText, tNText, tImage:
    if inRow:
      let p = r.n(1)
      if p == 0: return Null
      discard r.nb(p + 8)
    let k = sgn(r.n(4), 4)
    if k < 0: return Null
    rdRaw(r.nb(k.int), t)
  of tVariant:
    let k = r.n(4)
    if k == 0: return Null
    let e = r.i + k
    let bt = r.n(1)
    let pl = r.n(1)
    let pr = r.nb(pl)
    let b = r.nb(e - r.i)
    # la valeur garde son type d'origine
    let base = (case bt
      of 0x38: ty(tInt)
      of 0x7F: ty(tBig)
      of 0x34: ty(tSmall)
      of 0x30: ty(tTiny)
      of 0x32, 0x68: ty(tBit)
      of 0x3E: ty(tFloat)
      of 0x3B: ty(tReal)
      of 0x3D: ty(tDateTime)
      of 0x6A, 0x6C: ty(tDec, ord(bt == 0x6C), pr[0].ord, pr[1].ord)
      of 0xA7, 0xAF: ty(tVarchar)
      of 0xA5, 0xAD: ty(tVarbinary)
      of 0x24: ty(tGuid)
      of 0x3C: ty(tMoney)
      of 0x7A: ty(tSmallMoney)
      of 0x3A: ty(tSmallDT)
      of 0x28: ty(tDate)
      of 0x29: ty(tTime, 0, 0, pr[0].ord)
      of 0x2A: ty(tDateTime2, 0, 0, pr[0].ord)
      of 0x2B: ty(tDTO, 0, 0, pr[0].ord)
      else: ty(tNVarchar))
    convertTo(rdRaw(b, base), base, ty(tVariant))
  else:
    let k = r.n(1)
    if k == 0: Null else: rdRaw(r.nb(k), t)

