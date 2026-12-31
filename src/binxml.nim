# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## XML binaire de SQL Server, décrit par Microsoft dans [MS-BINXML] : la forme rangée des colonnes xml. Rend le texte.
import std/[strutils, base64]
import valeurs, tdstypes, codepages
type BinXmlErr* = object of ValueError
proc mal(m: string) = raise newException(BinXmlErr, "XML binaire : " & m)
type L = object
  b: string
  i: int
proc o(l: var L): int =
  if l.i >= l.b.len: mal("fin inattendue")
  result = l.b[l.i].ord; inc l.i
proc nb(l: var L, n: int): string =
  if n < 0 or l.i + n > l.b.len: mal("fin inattendue")
  result = l.b[l.i ..< l.i + n]; l.i += n
proc mb(l: var L): int =
  var d = 0
  while true:
    let x = l.o
    result = result or ((x and 127) shl d); d += 7
    if x < 128: break
    if d > 28: mal("entier trop long")
proc le(l: var L, n: int): int64 = (let s = l.nb(n); for i in countdown(n - 1, 0): result = (result shl 8) or s[i].ord)
proc signe(v: int64, n: int): int64 = (if n == 8: v else: (let b = 1'i64 shl (8 * n - 1); (v xor b) - b))
proc dansTexte(s: string, attribut: bool): string =
  for c in s:
    case c
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '"': (if attribut: result.add "&quot;" else: result.add c)
    of '\r': result.add "&#x0D;"
    of '\n': (if attribut: result.add "&#x0A;" else: result.add c)
    of '\t': (if attribut: result.add "&#x09;" else: result.add c)
    else: result.add c
proc reel(x: float, simple: bool): string =
  if x != x: return "NaN"
  if x == Inf: return "INF"
  if x == -Inf: return "-INF"
  result = toStr(fv(x), ty(if simple: tReal else: tFloat))
proc fuseau(m: int): string = (if m == 0: "Z" else: (if m < 0: "-" else: "+") & align($(abs(m) div 60), 2, '0') & ":" & align($(abs(m) mod 60), 2, '0'))
proc net(s: string): string = (if '.' in s: s.strip(leading = false, chars = {'0'}).strip(leading = false, chars = {'.'}) else: s)
proc quand(l: var L, genre: int): string =
  ## 7A à 7F : échelle, heure, date, décalage
  var x = 0'i64
  let avecH = genre != 0x7F                    # seule une date sans fuseau est rangée sans heure
  var ech = 0
  if avecH:
    ech = l.o
    x = l.le(if ech <= 2: 3 elif ech <= 4: 4 else: 5)
    for _ in ech ..< 7: x *= 10
  x += l.le(3) * TicksDay
  var z = 0
  let avecZ = genre in [0x7A, 0x7B, 0x7C]
  if avecZ: (z = signe(l.le(2), 2).int; x += z.int64 * 60 * TicksSec)
  result = (case genre
    of 0x7A, 0x7D: toStr(dtv(x mod TicksDay), ty(tTime, 0, 0, ech))
    of 0x7C, 0x7F: toStr(dtv(x div TicksDay * TicksDay), ty(tDate))
    else: toStr(dtv(x), ty(tDateTime2, 0, 0, ech)).replace(" ", "T"))
  if '.' in result: result = net(result)
  if avecZ: result.add fuseau(z)
proc quand2005(v0: int64, genre: int): string =
  ## 81 à 83 : forme de SQL Server 2005, ramenée à l'heure universelle
  var v = v0 div 4
  proc p(n: int64, k = 2): string = align($n, k, '0')
  if genre == 0x83:
    let m = int(v mod (29 * 60)) - 14 * 60
    v = v div (29 * 60)
    let j = v mod 31 + 1; v = v div 31
    return p(v div 12 - 9999, 4) & "-" & p(v mod 12 + 1) & "-" & p(j) & fuseau(-m)
  let ms = v mod 1000; v = v div 1000
  let s = v mod 60; v = v div 60
  let mi = v mod 60; v = v div 60
  let h = v mod 24; v = v div 24
  let t = p(h) & ":" & p(mi) & ":" & p(s) & (if ms > 0: "." & p(ms, 3) else: "") & "Z"
  if genre == 0x81: return t
  let j = v mod 31 + 1; v = v div 31
  p(v div 12 - 9999, 4) & "-" & p(v mod 12 + 1) & "-" & p(j) & "T" & t
proc atome(l: var L, k: int, noms: seq[string], qn: seq[tuple[pre, loc: string]]): string =
  ## une valeur typée, en texte
  case k
  of 0x01: $signe(l.le(2), 2)
  of 0x02: $signe(l.le(4), 4)
  of 0x03: (var f: float32; let s = l.nb(4); copyMem(addr f, unsafeAddr s[0], 4); reel(f.float, true))
  of 0x04: (var f: float; let s = l.nb(8); copyMem(addr f, unsafeAddr s[0], 8); reel(f, false))
  of 0x05: (let h = signe(l.le(4), 4); let b = l.le(4); $decOf((h shl 32) or b, 4))
  of 0x06, 0x86: (if l.o != 0: (if k == 6: "1" else: "true") else: (if k == 6: "0" else: "false"))
  of 0x07: $l.o
  of 0x08: $signe(l.le(8), 8)
  of 0x09: toStr(binv(l.nb(16)), ty(tGuid))
  of 0x0A, 0x0B, 0x87:
    let n = l.o
    let s = l.nb(n)
    if n < 3: mal("décimal illisible")
    let t = $toStr(rdRaw(s[2 .. ^1], ty(tDec, 0, s[0].ord, s[1].ord)), ty(tDec, 0, s[0].ord, s[1].ord))
    if k == 0x87: net(t) else: t
  of 0x0C, 0x0E, 0x17, 0x85: encode(l.nb(l.mb))
  of 0x84: toHex(l.nb(l.mb))
  of 0x0D, 0x0F, 0x16:
    let n = l.mb
    let cp = l.le(4).int
    let s = l.nb(n - 4)
    if cp == 65001: s else: dePage(s, cp)
  of 0x10, 0x11, 0x18: from16(l.nb(l.mb * 2))
  of 0x12: (let d = signe(l.le(4), 4); let u = l.le(4); toStr(dtv((d + Day1900) * TicksDay + u div 300 * TicksSec + (u mod 300 * 10 + 1) div 3 * 10000), ty(tDateTime2, 0, 0, 3)).replace(" ", "T").net)
  of 0x13: (let d = l.le(2); let u = l.le(2); toStr(dtv((d + Day1900) * TicksDay + u * 60 * TicksSec), ty(tDateTime2, 0, 0, 0)).replace(" ", "T"))
  of 0x14: $decOf(signe(l.le(4), 4), 4)
  of 0x7A .. 0x7F: l.quand(k)
  of 0x81 .. 0x83: quand2005(l.le(8), k)
  of 0x88: $signe(l.le(1), 1)
  of 0x89: $l.le(2)
  of 0x8A: $l.le(4)
  of 0x8B: $cast[uint64](l.le(8))
  of 0x8C: (let i = l.mb; (if i notin 1 .. qn.len: mal("nom inconnu")); (if qn[i - 1].pre == "": qn[i - 1].loc else: qn[i - 1].pre & ":" & qn[i - 1].loc))
  else: (mal("valeur d'un genre inconnu, 0x" & toHex(k, 2) & " après " & l.b[max(0, l.i - 60) ..< l.i].toHex & " puis " & l.b[l.i ..< min(l.b.len, l.i + 40)].toHex); "")
proc lireBinXml*(s: string): string =
  ## le texte d'une valeur xml ; déjà du texte : tel quel
  if s.len < 2 or s[0] != '\xDF' or s[1] != '\xFF': return (if s.len >= 2 and s[0] == '\xFF' and s[1] == '\xFE': from16(s[2 .. ^1]) else: from16(s))
  if s.len < 5: return ""
  var l = L(b: s, i: 5)
  var noms = @[""]
  var qn: seq[tuple[pre, loc: string]]
  var pile: seq[string]
  var ouvert = false              ## la balise de l'élément courant n'est pas encore fermée
  var attribut = false
  proc nomDe(i: int): string =
    if i notin 1 .. qn.len: mal("nom inconnu")
    let q = qn[i - 1]
    if q.pre == "": q.loc elif q.loc == "": q.pre else: q.pre & ":" & q.loc
  template finAttribut() = (if attribut: (result.add '"'; attribut = false))
  template finBalise() = (finAttribut(); (if ouvert: (result.add '>'; ouvert = false)))
  while l.i < s.len:
    let k = l.o
    case k
    of 0xF0: noms.add from16(l.nb(l.mb * 2))
    of 0xEF:
      let a = l.mb
      let b = l.mb
      let c = l.mb
      if max(a, max(b, c)) >= noms.len: mal("nom inconnu")
      qn.add (noms[b], noms[c])
    of 0xEA: discard l.nb(l.mb)
    of 0xE9: discard
    of 0xF8:
      finBalise()
      let n = nomDe(l.mb)
      result.add "<" & n
      pile.add n; ouvert = true
    of 0xF6:
      finAttribut()
      result.add " " & nomDe(l.mb) & "=\""
      attribut = true
    of 0xF5: finAttribut()
    of 0xF7:
      if pile.len == 0: mal("fin d'élément sans début")
      finAttribut()
      if ouvert: (result.add "/>"; ouvert = false) else: result.add "</" & pile[^1] & ">"
      pile.setLen pile.len - 1
    of 0xF4: (finBalise(); let n = l.mb; (if n >= noms.len: mal("nom inconnu")); let t = from16(l.nb(l.mb * 2)); result.add "<?" & noms[n] & (if t == "": "" else: " " & t) & "?>")
    of 0xF3: (finBalise(); result.add "<!--" & from16(l.nb(l.mb * 2)) & "-->")
    of 0xFE:
      discard l.nb(l.mb * 2)                      # déclaration : elle n'est pas rendue
      if l.i < s.len and l.b[l.i] == '\xB0': (inc l.i; discard l.le(2))
      if l.i < s.len: discard l.o
    else:
      let t = l.atome(k, noms, qn)
      if not attribut: finBalise()
      result.add dansTexte(t, attribut)
  finBalise()
  if pile.len > 0: mal("élément non fermé")
