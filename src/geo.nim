# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Types geometry et geography : WKT, WKB, format binaire de SQL Server (MS-SSCLRT), mesures et opérations.
##
## Dans le plan, prédicats et opérations découlent d'un même calcul : les arêtes des deux objets sont coupées à leurs
## croisements, et chaque morceau est situé par rapport à l'autre objet. Sur la Terre, les arêtes sont des arcs de grande
## ellipse ; une projection depuis le centre (gnomonique) en fait des droites, et le calcul du plan sert de nouveau.
## Longueurs et distances suivent l'ellipsoïde (Vincenty) ; les surfaces, la sphère de même surface.
import std/[math, strutils, tables, algorithm, sequtils]
import valeurs

type
  Pt* = object
    x*, y*, z*, m*: float       ## geography : x longitude, y latitude ; z et m : NaN si absents
  GeoK* = enum gkPoint = 1, gkLigne, gkPolygone, gkMultiPoint, gkMultiLigne, gkMultiPolygone, gkCollection
  Geo* = ref object
    k*: GeoK
    srid*: int
    pts*: seq[Pt]               ## point (0 ou 1), ligne
    anneaux*: seq[seq[Pt]]      ## polygone : l'extérieur d'abord
    ch*: seq[Geo]               ## multi, collection
  P2 = tuple[x, y: float]
  V3 = array[3, float]
const NomsGeo* = ["", "Point", "LineString", "Polygon", "MultiPoint", "MultiLineString", "MultiPolygon", "GeometryCollection"]
proc geoErr*(code: int, msg: string, geog = false): SqlErr =
  let t = (if geog: "geography" else: "geometry")
  err(6522, "A .NET Framework error occurred during execution of user-defined routine or aggregate \"" & t & "\": \nSystem.FormatException: " & $code & ": " & msg)
proc pt*(x, y: float, z = NaN, m = NaN): Pt = Pt(x: x, y: y, z: z, m: m)
proc vide*(g: Geo): bool =
  case g.k
  of gkPoint, gkLigne: g.pts.len == 0
  of gkPolygone: g.anneaux.len == 0
  else: g.ch.allIt(it.vide)
iterator points*(g: Geo): Pt =
  var pile = @[g]
  while pile.len > 0:
    let x = pile.pop
    for p in x.pts: yield p
    for a in x.anneaux: (for p in a: yield p)
    for i in countdown(x.ch.high, 0): pile.add x.ch[i]
proc aZ*(g: Geo): bool = (for p in g.points: (if p.z == p.z: return true))
proc aM*(g: Geo): bool = (for p in g.points: (if p.m == p.m: return true))
proc transforme(g: Geo, f: proc(p: Pt): Pt): Geo =
  Geo(k: g.k, srid: g.srid, pts: g.pts.map(f), anneaux: g.anneaux.mapIt(it.map(f)), ch: g.ch.mapIt(it.transforme(f)))

# ---------------------------------------------------------------- WKT
proc nb*(x: float): string =
  ## le texte le plus court qui redonne le même nombre
  if x == 0: return "0"
  result = $x
  if result.endsWith(".0"): result.setLen result.len - 2
  let e = result.find('e')
  if e > 0:
    var (m, k) = (result[0 ..< e], parseInt(result[e + 1 .. ^1]))
    if m.endsWith(".0"): m.setLen m.len - 2
    if k in -5 .. 14:
      let neg = m[0] == '-'
      var c = m.strip(chars = {'-'}).replace(".", "")
      if k >= 0: (while c.len < k + 1: c.add '0'); (if c.len > k + 1: c.insert(".", k + 1))
      else: c = "0." & repeat('0', -k - 1) & c
      return (if neg: "-" else: "") & c
    result = m & "E" & (if k < 0: "-" else: "+") & align($abs(k), 2, '0')
proc coord(p: Pt, zm: bool): string =
  result = nb(p.x) & " " & nb(p.y)
  if zm and (p.z == p.z or p.m == p.m):
    result.add " " & (if p.z == p.z: nb(p.z) else: "NULL")
    if p.m == p.m: result.add " " & nb(p.m)
proc suite(l: seq[Pt], zm: bool): string = "(" & l.mapIt(it.coord(zm)).join(", ") & ")"
proc wkt*(g: Geo, zm = false, nom = true): string =
  if nom: result = NomsGeo[ord(g.k)].toUpperAscii & " "
  if (if g.k in {gkPoint, gkLigne, gkPolygone}: g.vide else: g.ch.len == 0): return result & "EMPTY"
  result.add (case g.k
    of gkPoint, gkLigne: g.pts.suite(zm)
    of gkPolygone: "(" & g.anneaux.mapIt(it.suite(zm)).join(", ") & ")"
    of gkCollection: "(" & g.ch.mapIt(it.wkt(zm)).join(", ") & ")"
    else: "(" & g.ch.mapIt(it.wkt(zm, false)).join(", ") & ")")
proc verifier*(g: Geo, geog: bool) =
  ## ce que SQL Server exige dès la lecture
  case g.k
  of gkLigne: (if g.pts.len == 1: raise geoErr(24117, "The LineString input is not valid because it does not have enough distinct points. A LineString must have at least two distinct points.", geog))
  of gkPolygone:
    for i, a in g.anneaux:
      let q = (if i == 0: "exterior ring" else: "interior ring number " & $i)
      if a.len < 4: raise geoErr(24305, "The Polygon input is not valid because the ring does not have enough points. Each ring of a polygon must contain at least four points.", geog)
      if a[0].x != a[^1].x or a[0].y != a[^1].y: raise geoErr(24119, "The Polygon input is not valid because the start and end points of the " & q & " are not the same. Each ring of a polygon must have the same start and end points.", geog)
  else: (for x in g.ch: x.verifier(geog))
  if geog:
    for p in g.points:
      if not (abs(p.y) <= 90): raise geoErr(24201, "Latitude values must be between -90 and 90 degrees.", true)
      if not (abs(p.x) <= 15069): raise geoErr(24202, "Longitude values must be between -15069 and 15069 degrees.", true)
proc lireWkt*(s: string, srid: int, geog: bool, attendu = 0): Geo =
  var i = 0
  proc ko(quoi: string) = raise geoErr(24141, "A " & quoi & " is expected at position " & $(i + 1) & " of the input. The input has " & (if i < s.len: s[i ..< min(s.len, i + 20)] else: "ended") & ".", geog)
  proc sp() = (while i < s.len and s[i] in Whitespace: inc i)
  proc mot(): string = (sp(); (while i < s.len and s[i] in Letters: (result.add s[i].toUpperAscii; inc i)))
  proc a(c: char): bool = (sp(); (if i < s.len and s[i] == c: (inc i; return true)))
  proc faut(c: char) = (if not a(c): ko("\"" & c & "\""))
  proc nombre(nul = false): float =
    sp()
    let d = i
    if nul and s.toOpenArray(i, min(s.high, i + 3)).len == 4 and s[i ..< i + 4].toUpperAscii == "NULL": (i += 4; return NaN)
    while i < s.len and s[i] in Digits + {'.', '-', '+', 'e', 'E'}: inc i
    try: result = parseFloat(s[d ..< i])
    except ValueError: (i = d; ko("number"))
  proc point(): Pt =
    result = pt(nombre(), nombre())
    for q in [addr result.z, addr result.m]:
      sp()
      if i < s.len and s[i] notin {',', ')'}: q[] = nombre(true)
  proc liste(): seq[Pt] =
    faut('(')
    while true:
      result.add point()
      if not a(','): break
    faut(')')
  proc estVide(): bool =
    sp()
    if i + 5 <= s.len and s[i ..< i + 5].toUpperAscii == "EMPTY": (i += 5; return true)
  proc corps(k: GeoK): Geo
  proc objet(): Geo =
    sp()
    let d = i
    let m = mot()
    if m in ["CIRCULARSTRING", "COMPOUNDCURVE", "CURVEPOLYGON", "FULLGLOBE"]: raise err(50000, "Les arcs de cercle (" & m & ") ne sont pas pris en charge : seulement points, lignes, polygones et leurs collections.")
    for k in GeoK: (if NomsGeo[ord(k)].toUpperAscii == m: return corps(k))
    raise geoErr(24114, "The label " & (if m == "": s[d ..< min(s.len, d + 20)] else: s[d ..< i]) & " in the input well-known text (WKT) is not valid. Valid labels are POINT, LINESTRING, POLYGON, MULTIPOINT, MULTILINESTRING, MULTIPOLYGON, GEOMETRYCOLLECTION, CIRCULARSTRING, COMPOUNDCURVE, CURVEPOLYGON and FULLGLOBE (geography Data Type only).", geog)
  proc corps(k: GeoK): Geo =
    result = Geo(k: k, srid: srid)
    if estVide(): return
    case k
    of gkPoint: (faut('('); result.pts = @[point()]; faut(')'))
    of gkLigne: result.pts = liste()
    of gkPolygone:
      faut('(')
      while true:
        result.anneaux.add liste()
        if not a(','): break
      faut(')')
    else:
      faut('(')
      while true:
        if k == gkMultiPoint:
          sp()
          if i < s.len and s[i] notin {'(', 'E', 'e'}: result.ch.add Geo(k: gkPoint, srid: srid, pts: @[point()])      # MULTIPOINT(1 2, 3 4)
          else: result.ch.add corps(gkPoint)
        elif k == gkCollection: result.ch.add objet()
        else: result.ch.add corps(if k == gkMultiLigne: gkLigne else: gkPolygone)
        if not a(','): break
      faut(')')
  sp()
  result = objet()
  sp()
  if i < s.len: ko("end of input")
  if attendu != 0 and ord(result.k) != attendu: raise geoErr(24142, "Expected \"" & NomsGeo[attendu].toUpperAscii & "\" at position 1. The input has \"" & s[0 ..< min(s.len, 20)] & "\".", geog)
  result.verifier(geog)

# ---------------------------------------------------------------- WKB et format de SQL Server
proc p32(s: var string, x: int) = (let u = cast[uint32](x.int32); (for k in 0 .. 3: s.add chr(int((u shr (8 * k)) and 255))))
proc p64(s: var string, x: float) = (let u = cast[uint64](x); (for k in 0 .. 7: s.add chr(int((u shr (8 * k)) and 255))))
proc wkb*(g: Geo, zm = false): string =
  let (z, m) = (zm and g.aZ, zm and g.aM)
  proc ecrire(o: var string, g: Geo) =
    o.add '\1'
    o.p32 ord(g.k) + (if z: 1000 else: 0) + (if m: 2000 else: 0)
    proc pts(o: var string, l: seq[Pt]) =
      for p in l:
        o.p64 p.x; o.p64 p.y
        if z: o.p64 p.z
        if m: o.p64 p.m
    case g.k
    of gkPoint: (if g.pts.len == 0: o.pts @[pt(NaN, NaN)] else: o.pts g.pts)
    of gkLigne: (o.p32 g.pts.len; o.pts g.pts)
    of gkPolygone: (o.p32 g.anneaux.len; (for a in g.anneaux: (o.p32 a.len; o.pts a)))
    else: (o.p32 g.ch.len; (for x in g.ch: o.ecrire x))
  result.ecrire g
proc lireWkb*(s: string, srid: int, geog: bool, attendu = 0): Geo =
  var i = 0
  proc ko() = raise geoErr(24210, "Unexpected end of input, or the well-known binary (WKB) input is not valid.", geog)
  proc octets(n: int, gros: bool): uint64 =
    if i + n > s.len: ko()
    for k in 0 ..< n: result = result or (s[i + (if gros: n - 1 - k else: k)].uint64 shl (8 * k))
    i += n
  proc lire(prof: int): Geo =
    if i >= s.len or prof > 32: ko()
    let gros = s[i] == '\0'; inc i
    let u = octets(4, gros).int
    let z = (u and 0x80000000) != 0 or (u and 0xffff) div 1000 in [1, 3]
    let m = (u and 0x40000000) != 0 or (u and 0xffff) div 1000 in [2, 3]
    let k = (u and 0xffff) mod 1000
    if k notin 1 .. 7: (if k in 8 .. 10: raise err(50000, "Les arcs de cercle ne sont pas pris en charge.") else: ko())
    result = Geo(k: GeoK(k), srid: srid)
    proc point(): Pt =
      result = pt(cast[float](octets(8, gros)), cast[float](octets(8, gros)))
      if z: result.z = cast[float](octets(8, gros))
      if m: result.m = cast[float](octets(8, gros))
    proc liste(): seq[Pt] =
      let n = octets(4, gros).int
      if n * 16 > s.len - i: ko()
      for _ in 1 .. n: result.add point()
    case result.k
    of gkPoint: (let p = point(); (if p.x == p.x: result.pts = @[p]))
    of gkLigne: result.pts = liste()
    of gkPolygone: (for _ in 1 .. octets(4, gros).int: result.anneaux.add liste())
    else: (for _ in 1 .. octets(4, gros).int: result.ch.add lire(prof + 1))
  result = lire(0)
  if i != s.len: ko()
  if attendu != 0 and ord(result.k) != attendu: ko()
  result.verifier(geog)
proc valide*(g: Geo, geog = false): bool
proc serialise*(g: Geo, geog: bool): string =
  let (z, m) = (g.aZ, g.aM)
  var pts: seq[Pt]
  var figs: seq[tuple[a, p: int]]
  var formes: seq[tuple[p, f, k: int]]
  proc voir(g: Geo, parent: int) =
    let moi = formes.len
    formes.add (parent, (if g.vide: -1 else: figs.len), ord(g.k))
    case g.k
    of gkPoint, gkLigne: (if g.pts.len > 0: (figs.add (1, pts.len); pts.add g.pts))
    of gkPolygone: (for i, a in g.anneaux: (figs.add ((if i == 0: 2 else: 0), pts.len); pts.add a))
    else: (for x in g.ch: x.voir(moi))
  g.voir(-1)
  result.p32 g.srid
  result.add '\1'
  let un = g.k == gkPoint and pts.len == 1
  let seg = g.k == gkLigne and pts.len == 2
  result.add chr((if z: 1 else: 0) or (if m: 2 else: 0) or (if g.valide(geog): 4 else: 0) or (if un: 8 else: 0) or (if seg: 16 else: 0))
  if not un and not seg: result.p32 pts.len
  for p in pts: (if geog: (result.p64 p.y; result.p64 p.x) else: (result.p64 p.x; result.p64 p.y))
  if z: (for p in pts: result.p64 p.z)
  if m: (for p in pts: result.p64 p.m)
  if un or seg: return
  result.p32 figs.len
  for f in figs: (result.add chr(f.a); result.p32 f.p)
  result.p32 formes.len
  for f in formes: (result.p32 f.p; result.p32 f.f; result.add chr(f.k))
proc lireSerie*(s: string, geog: bool): Geo =
  var i = 0
  proc ko() = raise geoErr(24210, "The serialized instance is not valid.", geog)
  proc oct(): int = (if i >= s.len: ko()); result = s[i].ord; inc i
  proc n32(): int =
    if i + 4 > s.len: ko()
    var u = 0'u32
    for k in 0 .. 3: u = u or (s[i + k].uint32 shl (8 * k))
    i += 4
    cast[int32](u).int
  proc f64(): float =
    if i + 8 > s.len: ko()
    copyMem(addr result, unsafeAddr s[i], 8)
    i += 8
  let srid = n32()
  let v = oct()
  if v notin [1, 2]: ko()
  let p = oct()
  let (un, seg) = ((p and 8) != 0, (p and 16) != 0)
  let n = (if un: 1 elif seg: 2 else: n32())
  if n < 0 or n * 16 > s.len: ko()
  var pts = newSeq[Pt](n)
  for q in pts.mitems:
    let (a, b) = (f64(), f64())
    q = (if geog: pt(b, a) else: pt(a, b))
  if (p and 1) != 0: (for q in pts.mitems: q.z = f64())
  if (p and 2) != 0: (for q in pts.mitems: q.m = f64())
  if un: return Geo(k: gkPoint, srid: srid, pts: pts)
  if seg: return Geo(k: gkLigne, srid: srid, pts: pts)
  var figs = newSeq[tuple[a, p: int]](max(0, min(n32(), s.len)))
  for f in figs.mitems: f = (oct(), n32())
  var formes = newSeq[tuple[p, f, k: int]](max(0, min(n32(), s.len)))
  for f in formes.mitems: f = (n32(), n32(), oct())
  if formes.len == 0: ko()
  var g = newSeq[Geo](formes.len)
  for j, f in formes:
    if f.k notin 1 .. 7: (if f.k in 8 .. 11: raise err(50000, "Les arcs de cercle ne sont pas pris en charge.") else: ko())
    g[j] = Geo(k: GeoK(f.k), srid: srid)
    if f.f >= 0 and f.k <= 3:
      var fin = figs.len
      for q in j + 1 ..< formes.len: (if formes[q].f >= 0: (fin = formes[q].f; break))
      for q in f.f ..< fin:
        let b = (if q + 1 < figs.len: figs[q + 1].p else: n)
        if figs[q].p < 0 or b > n or figs[q].p > b: ko()
        if f.k == 3: g[j].anneaux.add pts[figs[q].p ..< b] else: g[j].pts = pts[figs[q].p ..< b]
    if j > 0:
      if f.p notin 0 ..< j: ko()
      g[f.p].ch.add g[j]
  g[0]

# ---------------------------------------------------------------- géométrie plane
type
  Plan = object                 ## contenu d'un objet, à plat ; l'intérieur des anneaux est à leur gauche
    pts: seq[P2]
    lignes: seq[seq[P2]]
    polys: seq[seq[seq[P2]]]
  Arete = object
    a, b: int                   ## nœuds
    anneau: bool
  Noeuds = object
    t: float
    c: Table[(int64, int64), seq[int]]
    p: seq[P2]
proc `-`(a, b: P2): P2 = (a.x - b.x, a.y - b.y)
proc croix(a, b: P2): float = a.x * b.y - a.y * b.x
proc dist2(a, b: P2): float = (a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)
proc aire(r: seq[P2]): float =
  for i in 1 ..< r.len - 1: result += croix(r[i] - r[0], r[i + 1] - r[0])
  result / 2
proc aPlat(g: Geo): Plan =
  proc voir(g: Geo, o: var Plan) =
    case g.k
    of gkPoint: (for p in g.pts: o.pts.add (p.x, p.y))
    of gkLigne: (if g.pts.len > 0: o.lignes.add g.pts.mapIt((it.x, it.y)))
    of gkPolygone:
      var rs: seq[seq[P2]]
      for i, a in g.anneaux:
        var r = a.mapIt((it.x, it.y))
        if (r.aire > 0) != (i == 0): r.reverse
        rs.add r
      if rs.len > 0: o.polys.add rs
    else: (for x in g.ch: x.voir(o))
  g.voir(result)
proc projete(p, a, b: P2): P2 =
  ## le point de [a, b] le plus proche de p
  let d = b - a
  let l = d.x * d.x + d.y * d.y
  if l == 0: return a
  let t = clamp(((p.x - a.x) * d.x + (p.y - a.y) * d.y) / l, 0, 1)
  (a.x + t * d.x, a.y + t * d.y)
proc surSegment(p, a, b: P2, t: float): bool = dist2(p, projete(p, a, b)) <= t * t
type Lieu = enum lInt, lBord, lExt
proc dansAnneau(p: P2, r: seq[P2], t: float): Lieu =
  var dedans = false
  for i in 0 ..< r.len - 1:
    let (a, b) = (r[i], r[i + 1])
    if min(a.x, b.x) - t <= p.x and p.x <= max(a.x, b.x) + t and min(a.y, b.y) - t <= p.y and p.y <= max(a.y, b.y) + t and surSegment(p, a, b, t): return lBord
    if (a.y > p.y) != (b.y > p.y) and p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x: dedans = not dedans
  if dedans: lInt else: lExt
proc situer(p: P2, o: Plan, t: float, surfaces = false): Lieu =
  result = lExt
  for poly in o.polys:
    let e = p.dansAnneau(poly[0], t)
    if e == lExt: continue
    if e == lBord: (result = lBord; continue)
    var l = lInt
    for i in 1 ..< poly.len:
      let k = p.dansAnneau(poly[i], t)
      if k == lBord: (l = lBord; break)
      if k == lInt: (l = lExt; break)
    if l == lInt: return lInt
    if l == lBord: result = lBord
  if surfaces or result == lBord: return
  var bouts = 0
  var sur = false
  for l in o.lignes:
    if l.len < 2: continue
    let ferme = dist2(l[0], l[^1]) <= t * t
    if not ferme: (for q in [l[0], l[^1]]: (if dist2(p, q) <= t * t: (inc bouts; sur = true)))
    if not sur: (for i in 0 ..< l.len - 1: (if surSegment(p, l[i], l[i + 1], t): (sur = true; break)))
  if bouts mod 2 == 1: return lBord          # une extrémité partagée par deux lignes est intérieure
  if sur: return lInt
  for q in o.pts: (if dist2(p, q) <= t * t: return lInt)
proc noeud(n: var Noeuds, p: P2): int =
  let (i, j) = (int64(floor(p.x / (4 * n.t))), int64(floor(p.y / (4 * n.t))))
  for a in i - 1 .. i + 1:
    for b in j - 1 .. j + 1:
      for k in n.c.getOrDefault((a, b)): (if dist2(n.p[k], p) <= n.t * n.t: return k)
  result = n.p.len
  n.p.add p
  n.c.mgetOrPut((i, j), @[]).add result
proc tolerance(a, b: Plan): float =
  var m = 0.0
  for o in [a, b]:
    for p in o.pts: m = max(m, max(abs(p.x), abs(p.y)))
    for l in o.lignes: (for p in l: m = max(m, max(abs(p.x), abs(p.y))))
    for y in o.polys: (for r in y: (for p in r: m = max(m, max(abs(p.x), abs(p.y)))))
  max(m, 1e-9) * 1e-11
type Seg = object
  a, b: P2
  anneau: bool
  t: seq[float]                 ## coupures, de 0 à 1
proc segments(o: Plan): seq[Seg] =
  for l in o.lignes: (for i in 0 ..< l.len - 1: (if l[i] != l[i + 1]: result.add Seg(a: l[i], b: l[i + 1])))
  for y in o.polys: (for r in y: (for i in 0 ..< r.len - 1: (if r[i] != r[i + 1]: result.add Seg(a: r[i], b: r[i + 1], anneau: true))))
proc couper(x, y: var Seg, tol: float) =
  if max(x.a.x, x.b.x) + tol < min(y.a.x, y.b.x) or max(y.a.x, y.b.x) + tol < min(x.a.x, x.b.x) or
    max(x.a.y, x.b.y) + tol < min(y.a.y, y.b.y) or max(y.a.y, y.b.y) + tol < min(x.a.y, x.b.y): return
  proc rang(s: Seg, p: P2): float =
    let d = s.b - s.a
    ((p.x - s.a.x) * d.x + (p.y - s.a.y) * d.y) / (d.x * d.x + d.y * d.y)
  var touche = false
  for p in [y.a, y.b]: (if surSegment(p, x.a, x.b, tol): (x.t.add rang(x, p); touche = true))
  for p in [x.a, x.b]: (if surSegment(p, y.a, y.b, tol): (y.t.add rang(y, p); touche = true))
  let (d, e) = (x.b - x.a, y.b - y.a)
  let c = croix(d, e)
  if touche and abs(c) <= 1e-9 * sqrt((d.x * d.x + d.y * d.y) * (e.x * e.x + e.y * e.y)): return        # alignés
  if c == 0: return
  let w = y.a - x.a
  let (s, t) = (croix(w, e) / c, croix(w, d) / c)
  if s > 0 and s < 1 and t > 0 and t < 1: (x.t.add s; y.t.add t)
proc croiser(a, b: var seq[Seg], tol: float) =
  ## coupe les arêtes de a et de b à leurs croisements ; balayage en x
  var ib = toSeq(0 ..< b.len)
  let pb = addr b
  ib.sort(proc(i, j: int): int = cmp(min(pb[][i].a.x, pb[][i].b.x), min(pb[][j].a.x, pb[][j].b.x)))
  var large = 0.0
  for s in b: large = max(large, abs(s.a.x - s.b.x))
  for x in a.mitems:
    let (g, d) = (min(x.a.x, x.b.x) - large - tol, max(x.a.x, x.b.x) + tol)
    var lo = 0
    var hi = ib.len
    while lo < hi:
      let m = (lo + hi) div 2
      if min(b[ib[m]].a.x, b[ib[m]].b.x) < g: lo = m + 1 else: hi = m
    while lo < ib.len and min(b[ib[lo]].a.x, b[ib[lo]].b.x) <= d: (couper(x, b[ib[lo]], tol); inc lo)
proc morceaux(l: seq[Seg], n: var Noeuds): seq[Arete] =
  for s in l:
    var t = s.t & @[0.0, 1.0]
    t.sort
    var avant = n.noeud(s.a)
    for x in t:
      if x <= 0: continue
      let p = (if x >= 1: s.b else: (s.a.x + x * (s.b.x - s.a.x), s.a.y + x * (s.b.y - s.a.y)))
      let k = n.noeud(p)
      if k != avant: result.add Arete(a: avant, b: k, anneau: s.anneau)
      avant = k
      if x >= 1: break
type
  Matrice* = array[3, array[3, int]]        ## DE-9IM : dimension de l'intersection, -1 si elle est vide
  Cote = object
    o: Plan
    ar: seq[Arete]
    lieu: seq[Lieu]             ## de chaque arête, dans l'autre objet
    sens: seq[int]              ## 1, -1 : aussi arête d'anneau de l'autre objet, dans le même sens ou à l'envers
proc preparer(a, b: Plan, n: var Noeuds): array[2, Cote] =
  let t = tolerance(a, b)
  n.t = t
  for o in [a, b]:
    for p in o.pts: discard n.noeud(p)
  var (sa, sb) = (a.segments, b.segments)
  croiser(sa, sb, t)
  # un point isolé posé sur une arête la coupe aussi
  proc poser(p: P2, l: var seq[Seg]) =
    for x in l.mitems:
      if surSegment(p, x.a, x.b, t):
        let d = x.b - x.a
        x.t.add ((p.x - x.a.x) * d.x + (p.y - x.a.y) * d.y) / (d.x * d.x + d.y * d.y)
  for p in a.pts: poser(p, sb)
  for p in b.pts: poser(p, sa)
  result[0].o = a; result[1].o = b
  result[0].ar = sa.morceaux(n); result[1].ar = sb.morceaux(n)
  for q in 0 .. 1:
    var autres: Table[(int, int), int]
    for e in result[1 - q].ar: (if e.anneau: (autres[(e.a, e.b)] = 1; (if (e.b, e.a) notin autres: autres[(e.b, e.a)] = -1)))
    for e in result[q].ar:
      let s = autres.getOrDefault((e.a, e.b))
      let (u, v) = (n.p[e.a], n.p[e.b])
      result[q].sens.add s
      result[q].lieu.add (if s != 0: lBord else: situer(((u.x + v.x) / 2, (u.y + v.y) / 2), result[1 - q].o, 2 * t))
proc relation*(ga, gb: Geo): Matrice =
  for l in result.mitems: (for x in l.mitems: x = -1)
  result[2][2] = 2
  let (a, b) = (ga.aPlat, gb.aPlat)
  var n: Noeuds
  let c = preparer(a, b, n)
  var m = result
  proc noter(q: int, i, j: Lieu, d: int) = (if q == 0: m[ord(i)][ord(j)] = max(m[ord(i)][ord(j)], d) else: m[ord(j)][ord(i)] = max(m[ord(j)][ord(i)], d))
  let t2 = 2 * n.t
  for q in 0 .. 1:
    let (moi, lui) = (c[q].o, c[1 - q].o)
    for p in moi.pts:
      if situer(p, moi, t2) == lInt: noter(q, lInt, situer(p, lui, t2), 0)
    var vus: Table[int, bool]
    for k, e in c[q].ar:
      noter(q, (if e.anneau: lBord else: lInt), c[q].lieu[k], 1)
      for x in [e.a, e.b]:
        if vus.hasKeyOrPut(x, true): continue
        noter(q, situer(n.p[x], moi, t2), situer(n.p[x], lui, t2), 0)
    if moi.polys.len > 0:
      if lui.polys.len == 0: noter(q, lInt, lExt, 2)
      for k, e in c[q].ar:
        if not e.anneau: continue
        if c[q].lieu[k] == lExt: noter(q, lInt, lExt, 2)
        elif c[q].sens[k] == -1: noter(q, lInt, lExt, 2)
        elif c[q].sens[k] == 1 and lui.polys.len > 0: noter(q, lInt, lInt, 2)
        elif c[q].lieu[k] == lInt and lui.polys.len > 0 and situer(((n.p[e.a].x + n.p[e.b].x) / 2, (n.p[e.a].y + n.p[e.b].y) / 2), lui, t2, true) == lInt:
          noter(q, lInt, lInt, 2); noter(q, lExt, lInt, 2)
  m
proc enTexte*(m: Matrice): string = (for l in m: (for x in l: result.add (if x < 0: 'F' else: chr(48 + x))))
proc dim*(g: Geo): int =
  if g.vide: return -1
  case g.k
  of gkPoint, gkMultiPoint: 0
  of gkLigne, gkMultiLigne: 1
  of gkPolygone, gkMultiPolygone: 2
  else: (var m = -1; (for x in g.ch: m = max(m, x.dim)); m)
proc correspond*(m: Matrice, motif: string): bool =
  let t = m.enTexte
  for i, c in motif:
    case c
    of '*': discard
    of 'T': (if t[i] == 'F': return false)
    else: (if t[i] != c: return false)
  true

# ---- assemblage d'un résultat
proc lisser(r: seq[int], n: Noeuds, francs: Table[int, bool]): seq[P2] =
  ## retire les points ajoutés par le découpage qui sont alignés avec leurs voisins
  let k = r.len
  for i in 0 ..< k:
    let (a, p, b) = (n.p[r[(i + k - 1) mod k]], n.p[r[i]], n.p[r[(i + 1) mod k]])
    if r[i] in francs or not surSegment(p, a, b, 4 * n.t): result.add p
proc anneaux(ar: seq[(int, int)], n: Noeuds, francs: Table[int, bool]): seq[seq[P2]] =
  ## suit les arêtes orientées, la face à gauche
  var sorties: Table[int, seq[int]]
  for i, e in ar: sorties.mgetOrPut(e[0], @[]).add i
  var pris = newSeq[bool](ar.len)
  for i0 in 0 ..< ar.len:
    if pris[i0]: continue
    var r: seq[int]
    var i = i0
    while true:
      pris[i] = true
      r.add ar[i][0]
      let v = ar[i][1]
      if v == ar[i0][0] and sorties[v].allIt(pris[it] or it == i0): break
      let u = n.p[ar[i][0]] - n.p[v]
      let base = arctan2(u.y, u.x)
      var (mieux, ang) = (-1, 10.0)
      for j in sorties.getOrDefault(v):
        if pris[j]: continue
        let w = n.p[ar[j][1]] - n.p[v]
        var d = base - arctan2(w.y, w.x)          # premier rencontré dans le sens des aiguilles depuis l'arrière
        while d <= 1e-12: d += 2 * PI
        while d > 2 * PI: d -= 2 * PI
        if d < ang: (ang = d; mieux = j)
      if v == ar[i0][0] and (mieux < 0 or (block:
        let w = n.p[ar[i0][1]] - n.p[v]
        var d = base - arctan2(w.y, w.x)
        while d <= 1e-12: d += 2 * PI
        d <= ang)): break
      if mieux < 0: break                          # ne se referme pas : arête parasite
      i = mieux
    if ar[i][1] != ar[i0][0]: continue
    # un anneau qui repasse par un point en contient plusieurs : un trou qui touche le bord, par exemple
    var pile: seq[int]
    var place: Table[int, int]
    var parts: seq[seq[int]]
    for x in r:
      if x in place:
        let d = place[x]
        parts.add pile[d .. ^1]
        for y in pile[d .. ^1]: place.del y
        pile.setLen d
      place[x] = pile.len
      pile.add x
    parts.add pile
    for q in parts:
      if q.len < 3: continue
      var o = q.lisser(n, francs)
      if o.len >= 3: (o.add o[0]; result.add o)
proc polygones(rs: seq[seq[P2]], srid: int, t: float): seq[Geo] =
  proc enPts(r: seq[P2]): seq[Pt] = r.mapIt(pt(it.x, it.y))
  var ext, trous: seq[seq[P2]]
  for r in rs:
    let a = r.aire
    if abs(a) <= t * t: continue
    if a > 0: ext.add r else: trous.add r
  var g = ext.mapIt(Geo(k: gkPolygone, srid: srid, anneaux: @[it.enPts]))
  for h in trous:
    var (m, am) = (-1, Inf)
    for i, e in ext:
      var dedans = false
      for k in 0 ..< h.len - 1:
        let l = dansAnneau(((h[k].x + h[k + 1].x) / 2, (h[k].y + h[k + 1].y) / 2), e, t)
        if l != lBord: (dedans = l == lInt; break)
      if dedans and e.aire < am: (m = i; am = e.aire)
    if m >= 0: g[m].anneaux.add h.enPts
  g
proc rassembler(po, li, pn: seq[Geo], srid: int): Geo =
  let tout = pn & li & po
  if tout.len == 0: return Geo(k: gkCollection, srid: srid)
  if tout.len == 1: return tout[0]
  let k = (if li.len + po.len == 0: gkMultiPoint elif pn.len + po.len == 0: gkMultiLigne elif pn.len + li.len == 0: gkMultiPolygone else: gkCollection)
  Geo(k: k, srid: srid, ch: tout)
proc chainer(ar: seq[(int, int)], n: Noeuds, francs: Table[int, bool], srid: int): seq[Geo] =
  ## réunit les morceaux de lignes bout à bout
  var v: Table[int, seq[int]]
  for i, e in ar: (v.mgetOrPut(e[0], @[]).add i; v.mgetOrPut(e[1], @[]).add i)
  var pris = newSeq[bool](ar.len)
  proc suivre(i0, dep: int): seq[int] =
    var (i, x) = (i0, dep)
    result.add x
    while true:
      pris[i] = true
      x = (if ar[i][0] == x: ar[i][1] else: ar[i][0])
      result.add x
      if v[x].len != 2: break
      let j = (if v[x][0] == i: v[x][1] else: v[x][0])
      if pris[j]: break
      i = j
  for passe in 0 .. 1:
    for i, e in ar:
      for x in [e[0], e[1]]:
        if pris[i] or passe == 0 and v[x].len == 2: continue
        let c = suivre(i, x)
        var l: seq[Pt]
        for k, q in c: (if k in [0, c.high] or q in francs or not surSegment(n.p[q], n.p[c[k - 1]], n.p[c[k + 1]], 4 * n.t): l.add pt(n.p[q].x, n.p[q].y))
        result.add Geo(k: gkLigne, srid: srid, pts: l)
proc operer*(ga, gb: Geo, op: char): Geo =
  ## 'u' union, 'i' intersection, 'd' différence, 'x' différence symétrique
  if op == 'x': return operer(operer(ga, gb, 'd'), operer(gb, ga, 'd'), 'u')
  let (a, b) = (ga.aPlat, gb.aPlat)
  var n: Noeuds
  let c = preparer(a, b, n)
  var francs: Table[int, bool]
  for o in [a, b]: (for s in o.segments: (francs[n.noeud(s.a)] = true; francs[n.noeud(s.b)] = true))
  let t2 = 2 * n.t
  proc milieu(e: Arete): P2 = ((n.p[e.a].x + n.p[e.b].x) / 2, (n.p[e.a].y + n.p[e.b].y) / 2)
  var bords, lignes: seq[(int, int)]
  let (sa, sb) = (a.polys.len > 0, b.polys.len > 0)
  for q in 0 .. 1:
    for k, e in c[q].ar:
      let s = c[q].sens[k]
      if e.anneau:
        let l = (if s != 0: lBord else: situer(milieu(e), c[1 - q].o, t2, true))
        case op
        of 'u': (if l == lExt or s == 1 and q == 0: bords.add (e.a, e.b))
        of 'i':
          if sa and sb and (l == lInt or s == 1 and q == 0): bords.add (e.a, e.b)
          elif s == -1 and q == 0: lignes.add (e.a, e.b)          # côtés qui se touchent
        else:
          if q == 0 and (l == lExt or s == -1): bords.add (e.a, e.b)
          elif q == 1 and sa and l == lInt: bords.add (e.b, e.a)
      else:
        let l = situer(milieu(e), c[1 - q].o, t2)
        case op
        of 'u': (if situer(milieu(e), c[1 - q].o, t2, true) == lExt and (l == lExt or q == 0): lignes.add (e.a, e.b))
        of 'i': (if l != lExt and (q == 0 or situer(milieu(e), c[0].o, t2, true) != lExt): lignes.add (e.a, e.b))
        else: (if q == 0 and l == lExt: lignes.add (e.a, e.b))
  # un même côté peut venir des deux objets
  var u: Table[(int, int), bool]
  var l2: seq[(int, int)]
  for e in lignes: (if (e[0], e[1]) notin u and (e[1], e[0]) notin u: (u[e] = true; l2.add e))
  let po = polygones(bords.deduplicate.anneaux(n, francs), ga.srid, n.t)
  let li = l2.chainer(n, francs, ga.srid)
  # points isolés
  var pn: seq[Geo]
  let deja = rassembler(po, li, @[], ga.srid).aPlat
  proc ajouter(p: P2) =
    if situer(p, deja, t2) == lExt and not pn.anyIt(dist2((it.pts[0].x, it.pts[0].y), p) <= n.t * n.t): pn.add Geo(k: gkPoint, srid: ga.srid, pts: @[pt(p.x, p.y)])
  case op
  of 'u': (for o in [a, b]: (for p in o.pts: ajouter p))
  of 'd': (for p in a.pts: (if situer(p, b, t2) == lExt: ajouter p))
  else: (for p in n.p: (if situer(p, a, t2) != lExt and situer(p, b, t2) != lExt: ajouter p))
  rassembler(po, li, pn, ga.srid)

# ---- mesures dans le plan
proc surface*(g: Geo): float = (for y in g.aPlat.polys: (for i, r in y: result += r.aire))
proc longueur*(g: Geo): float =
  let o = g.aPlat
  for l in o.lignes: (for i in 1 ..< l.len: result += sqrt(dist2(l[i - 1], l[i])))
  for y in o.polys: (for r in y: (for i in 1 ..< r.len: result += sqrt(dist2(r[i - 1], r[i]))))
proc distance*(ga, gb: Geo): float =
  let (a, b) = (ga.aPlat, gb.aPlat)
  let t = tolerance(a, b)
  for (o, q) in [(a, b), (b, a)]:
    for p in o.pts: (if situer(p, q, t) != lExt: return 0)
    for l in o.lignes: (if situer(l[0], q, t) != lExt: return 0)
    for y in o.polys: (if situer(y[0][0], q, t) != lExt: return 0)
  var d = Inf
  proc tous(o: Plan): seq[Seg] = (result = o.segments; (for p in o.pts: result.add Seg(a: p, b: p)))
  let (sa, sb) = (a.tous, b.tous)
  for x in sa:
    for y in sb:
      let c = croix(x.b - x.a, y.b - y.a)
      if c != 0:
        let w = y.a - x.a
        let (s, t) = (croix(w, y.b - y.a) / c, croix(w, x.b - x.a) / c)
        if s >= 0 and s <= 1 and t >= 0 and t <= 1: return 0
      for (p, q) in [(x.a, y), (x.b, y), (y.a, x), (y.b, x)]: d = min(d, dist2(p, projete(p, q.a, q.b)))
  sqrt(d)
proc enveloppe*(g: Geo): Geo =
  var (x0, y0, x1, y1) = (Inf, Inf, -Inf, -Inf)
  for p in g.points: (x0 = min(x0, p.x); y0 = min(y0, p.y); x1 = max(x1, p.x); y1 = max(y1, p.y))
  if x0 > x1: return Geo(k: gkCollection, srid: g.srid)
  if x0 == x1 and y0 == y1: return Geo(k: gkPoint, srid: g.srid, pts: @[pt(x0, y0)])
  if x0 == x1 or y0 == y1: return Geo(k: gkLigne, srid: g.srid, pts: @[pt(x0, y0), pt(x1, y1)])
  Geo(k: gkPolygone, srid: g.srid, anneaux: @[@[pt(x0, y0), pt(x1, y0), pt(x1, y1), pt(x0, y1), pt(x0, y0)]])
proc convexe*(g: Geo): Geo =
  var p: seq[P2]
  for q in g.points: p.add (q.x, q.y)
  p = p.sorted(proc(a, b: P2): int = (result = cmp(a.x, b.x); (if result == 0: result = cmp(a.y, b.y)))).deduplicate(true)
  if p.len == 0: return Geo(k: gkCollection, srid: g.srid)
  if p.len == 1: return Geo(k: gkPoint, srid: g.srid, pts: @[pt(p[0].x, p[0].y)])
  var h: seq[P2]
  for passe in 0 .. 1:
    let d = h.len
    for q in p:
      while h.len >= d + 2 and croix(h[^1] - h[^2], q - h[^1]) <= 0: h.setLen h.len - 1
      h.add q
    h.setLen h.len - 1
    p.reverse
  if h.len < 3: return Geo(k: gkLigne, srid: g.srid, pts: @[pt(h[0].x, h[0].y), pt(h[^1].x, h[^1].y)])
  h.add h[0]
  Geo(k: gkPolygone, srid: g.srid, anneaux: @[h.mapIt(pt(it.x, it.y))])
proc centre*(g: Geo): Geo =
  ## centre de gravité des surfaces
  let o = g.aPlat
  var (s, cx, cy) = (0.0, 0.0, 0.0)
  if o.polys.len == 0: return nil
  let q = o.polys[0][0][0]
  for y in o.polys:
    for r in y:
      for i in 0 ..< r.len - 1:
        let c = croix(r[i] - q, r[i + 1] - q)
        s += c; cx += (r[i].x + r[i + 1].x - 2 * q.x) * c; cy += (r[i].y + r[i + 1].y - 2 * q.y) * c
  Geo(k: gkPoint, srid: g.srid, pts: @[pt(q.x + cx / (3 * s), q.y + cy / (3 * s))])
proc bord*(g: Geo): Geo =
  let o = g.aPlat
  if o.polys.len > 0:
    var l: seq[Geo]
    for y in o.polys: (for r in y: l.add Geo(k: gkLigne, srid: g.srid, pts: r.mapIt(pt(it.x, it.y))))
    return (if l.len == 1: l[0] else: Geo(k: gkMultiLigne, srid: g.srid, ch: l))
  var n: CountTable[P2]
  for l in o.lignes: (if l[0] != l[^1]: (n.inc l[0]; n.inc l[^1]))
  var p: seq[Geo]
  for k, c in n: (if c mod 2 == 1: p.add Geo(k: gkPoint, srid: g.srid, pts: @[pt(k.x, k.y)]))
  p.sort(proc(a, b: Geo): int = (result = cmp(a.pts[0].x, b.pts[0].x); (if result == 0: result = cmp(a.pts[0].y, b.pts[0].y))))
  if p.len == 0: Geo(k: gkCollection, srid: g.srid) else: Geo(k: gkMultiPoint, srid: g.srid, ch: p)
proc croisements(l: seq[Seg], t: float, lignes: bool): bool =
  ## deux arêtes d'un même objet se coupent-elles ailleurs qu'à leurs bouts ?
  var ix = toSeq(0 ..< l.len)
  ix.sort(proc(i, j: int): int = cmp(min(l[i].a.x, l[i].b.x), min(l[j].a.x, l[j].b.x)))
  for q in 0 ..< ix.len:
    let x = l[ix[q]]
    for r in q + 1 ..< ix.len:
      let y = l[ix[r]]
      if min(y.a.x, y.b.x) > max(x.a.x, x.b.x) + t: break
      var (u, v) = (x, y)
      u.t.setLen 0; v.t.setLen 0
      couper(u, v, t)
      for z in u.t & v.t: (if z > 1e-9 and z < 1 - 1e-9: return true)
      if u.t.len >= 2 and dist2(x.a, y.b) <= t * t and dist2(x.b, y.a) <= t * t: return true        # aller et retour
      if u.t.len >= 2 and dist2(x.a, y.a) <= t * t and dist2(x.b, y.b) <= t * t: return true
proc valide*(g: Geo, geog = false): bool =
  case g.k
  of gkPoint: true
  of gkLigne: g.pts.len == 0 or g.pts.anyIt(it.x != g.pts[0].x or it.y != g.pts[0].y)
  of gkPolygone:
    if g.anneaux.len == 0: return true
    let o = g.aPlat
    let t = tolerance(o, o)
    if croisements(o.segments, t, false): return false
    for r in o.polys[0]: (if abs(r.aire) <= t * t: return false)
    if geog: return true
    for i in 1 ..< o.polys[0].len:
      for p in o.polys[0][i]:
        let l = p.dansAnneau(o.polys[0][0], t)
        if l == lExt: return false
        if l == lInt: break
      for j in 1 ..< i: (if o.polys[0][i][0].dansAnneau(o.polys[0][j], t) == lInt or o.polys[0][j][0].dansAnneau(o.polys[0][i], t) == lInt: return false)
    true
  of gkMultiPolygone:
    for x in g.ch: (if not x.valide(geog): return false)
    if not geog:
      for i in 0 ..< g.ch.len:
        for j in 0 ..< i:
          let m = relation(g.ch[i], g.ch[j])
          if m[0][0] >= 0 or m[1][1] > 0: return false
    true
  else:
    for x in g.ch: (if not x.valide(geog): return false)
    true
proc simple*(g: Geo): bool =
  case g.k
  of gkLigne, gkMultiLigne: (let o = g.aPlat; not croisements(o.segments, tolerance(o, o), true))
  else: true
proc reparer*(g: Geo): Geo =
  ## MakeValid : les anneaux qui se croisent sont redécoupés, règle pair-impair
  if g.valide: return g
  if g.k == gkLigne: return Geo(k: gkPoint, srid: g.srid, pts: @[g.pts[0]])
  if g.k == gkPolygone:
    result = Geo(k: gkCollection, srid: g.srid)
    for a in g.anneaux:
      var s: seq[Seg]
      for i in 1 ..< a.len: (if a[i - 1].x != a[i].x or a[i - 1].y != a[i].y: s.add Seg(a: (a[i - 1].x, a[i - 1].y), b: (a[i].x, a[i].y)))
      let r = a.mapIt((it.x, it.y))
      let pl = Plan(lignes: @[r])
      let t = tolerance(pl, pl)
      for i in 0 ..< s.len: (for j in 0 ..< i: couper(s[i], s[j], t))
      var n = Noeuds(t: t)
      var francs: Table[int, bool]
      for x in s: (francs[n.noeud(x.a)] = true; francs[n.noeud(x.b)] = true)
      var vus: CountTable[(int, int)]
      for e in s.morceaux(n): vus.inc((min(e.a, e.b), max(e.a, e.b)))
      var ar: seq[(int, int)]
      for e, c in vus:
        if c mod 2 == 0: continue
        # l'intérieur à gauche : un point juste à gauche du milieu
        let (u, v) = (n.p[e[0]], n.p[e[1]])
        let l = sqrt(dist2(u, v))
        let m: P2 = ((u.x + v.x) / 2 - (v.y - u.y) / l * 4 * t * 100, (u.y + v.y) / 2 + (v.x - u.x) / l * 4 * t * 100)
        ar.add (if dansAnneau(m, r, 0) == lInt: (e[0], e[1]) else: (e[1], e[0]))
      let ps = polygones(ar.anneaux(n, francs), g.srid, t)
      let q = rassembler(ps, @[], @[], g.srid)
      result = operer(result, q, 'x')
    return
  result = Geo(k: gkCollection, srid: g.srid)
  for x in g.ch: result = operer(result, x.reparer, 'u')
const Pas = 32                  ## côtés d'un cercle
proc tampon*(g: Geo, r: float): Geo =
  ## tous les points à moins de r ; r négatif : rétrécit les surfaces
  let o = g.aPlat
  if r == 0: return g
  let d = abs(r)
  proc capsule(a, b: P2): Geo =
    var l: seq[Pt]
    let u = (if a == b: 0.0 else: arctan2(b.y - a.y, b.x - a.x))
    for i in 0 .. Pas div 2: (let t = u - PI / 2 + PI * i.float / float(Pas div 2); l.add pt(b.x + d * cos(t), b.y + d * sin(t)))
    for i in (if a == b: 1 else: 0) .. (if a == b: Pas div 2 - 1 else: Pas div 2): (let t = u + PI / 2 + PI * i.float / float(Pas div 2); l.add pt(a.x + d * cos(t), a.y + d * sin(t)))
    l.add l[0]
    Geo(k: gkPolygone, srid: g.srid, anneaux: @[l])
  var l: seq[Geo]
  if r > 0: (for p in o.pts: l.add capsule(p, p))
  for s in o.segments: (if r > 0 or s.anneau: l.add capsule(s.a, s.b))
  if r > 0: (for y in o.polys: l.add Geo(k: gkPolygone, srid: g.srid, anneaux: y.mapIt(it.mapIt(pt(it.x, it.y)))))
  if l.len == 0: return Geo(k: gkCollection, srid: g.srid)
  while l.len > 1:                # réunis deux à deux : les morceaux restent petits
    var m: seq[Geo]
    for i in countup(0, l.high, 2): m.add (if i < l.high: operer(l[i], l[i + 1], 'u') else: l[i])
    l = m
  if r > 0: l[0]
  else: operer(Geo(k: gkMultiPolygone, srid: g.srid, ch: o.polys.mapIt(Geo(k: gkPolygone, srid: g.srid, anneaux: it.mapIt(it.mapIt(pt(it.x, it.y)))))), l[0], 'd')
proc reduire*(g: Geo, tol: float): Geo =
  ## Douglas-Peucker
  proc dp(l: seq[Pt], ferme: bool): seq[Pt] =
    if l.len < 3: return l
    var garde = newSeq[bool](l.len)
    garde[0] = true; garde[^1] = true
    var pile = @[(0, l.high)]
    while pile.len > 0:
      let (a, b) = pile.pop
      var (m, k) = (tol, -1)
      for i in a + 1 ..< b:
        let d = sqrt(dist2((l[i].x, l[i].y), projete((l[i].x, l[i].y), (l[a].x, l[a].y), (l[b].x, l[b].y))))
        if d > m: (m = d; k = i)
      if k > 0: (garde[k] = true; pile.add (a, k); pile.add (k, b))
    for i, p in l: (if garde[i]: result.add p)
  Geo(k: g.k, srid: g.srid, pts: g.pts.dp(false), anneaux: g.anneaux.mapIt(it.dp(true)).filterIt(it.len >= 4), ch: g.ch.mapIt(it.reduire(tol)).filterIt(not it.vide))

# ---------------------------------------------------------------- sur la Terre
proc ellipsoide(srid: int): tuple[a, f: float] =
  case srid
  of 4258, 4269, 4617, 4283, 4167, 4674: (6378137.0, 1 / 298.257222101)         # GRS 80
  of 4230, 4231, 4225: (6378388.0, 1 / 297.0)                                   # international 1924
  of 4267: (6378206.4, 1 / 294.978698214)                                       # Clarke 1866
  of 4277: (6377563.396, 1 / 299.3249646)                                       # Airy
  of 4314: (6377397.155, 1 / 299.1528128)                                       # Bessel
  of 4275, 4807: (6378249.2, 1 / 293.466021294)                                 # NTF
  of 4322: (6378135.0, 1 / 298.26)
  of 104001: (1.0, 0.0)
  else: (6378137.0, 1 / 298.257223563)
proc inverse(p, q: Pt, srid: int): tuple[d, az: float] =
  ## Vincenty ; entre points presque opposés, où il ne converge pas, la sphère
  let (a, f) = ellipsoide(srid)
  let b = a * (1 - f)
  if p.x == q.x and p.y == q.y: return (0.0, 0.0)
  let l = degToRad(q.x - p.x)
  let (u1, u2) = (arctan((1 - f) * tan(degToRad(p.y))), arctan((1 - f) * tan(degToRad(q.y))))
  let (s1, c1, s2, c2) = (sin(u1), cos(u1), sin(u2), cos(u2))
  var la = l
  for _ in 0 .. 200:
    let (sl, cl) = (sin(la), cos(la))
    let ss = sqrt((c2 * sl) ^ 2 + (c1 * s2 - s1 * c2 * cl) ^ 2)
    if ss == 0: return (0.0, 0.0)
    let cs = s1 * s2 + c1 * c2 * cl
    let sg = arctan2(ss, cs)
    let sa = c1 * c2 * sl / ss
    let ca2 = 1 - sa * sa
    let c2m = (if ca2 < 1e-15: 0.0 else: cs - 2 * s1 * s2 / ca2)
    let c = f / 16 * ca2 * (4 + f * (4 - 3 * ca2))
    let avant = la
    la = l + (1 - c) * f * sa * (sg + c * ss * (c2m + c * cs * (-1 + 2 * c2m * c2m)))
    if abs(la - avant) < 1e-13:
      let u = ca2 * (a * a - b * b) / (b * b)
      let aa = 1 + u / 16384 * (4096 + u * (-768 + u * (320 - 175 * u)))
      let bb = u / 1024 * (256 + u * (-128 + u * (74 - 47 * u)))
      let ds = bb * ss * (c2m + bb / 4 * (cs * (-1 + 2 * c2m * c2m) - bb / 6 * c2m * (-3 + 4 * ss * ss) * (-3 + 4 * c2m * c2m)))
      return (b * aa * (sg - ds), arctan2(c2 * sl, c1 * s2 - s1 * c2 * cl))
  let (f1, f2) = (degToRad(p.y), degToRad(q.y))
  let h = sin((f2 - f1) / 2) ^ 2 + cos(f1) * cos(f2) * sin(l / 2) ^ 2
  ((2 * a + b) / 3 * 2 * arcsin(min(1.0, sqrt(h))), arctan2(sin(l) * cos(f2), cos(f1) * sin(f2) - sin(f1) * cos(f2) * cos(l)))
proc direct(p: Pt, az, s: float, srid: int): Pt =
  let (a, f) = ellipsoide(srid)
  let b = a * (1 - f)
  let u1 = arctan((1 - f) * tan(degToRad(p.y)))
  let sg1 = arctan2(tan(u1), cos(az))
  let sa = cos(u1) * sin(az)
  let ca2 = 1 - sa * sa
  let u = ca2 * (a * a - b * b) / (b * b)
  let aa = 1 + u / 16384 * (4096 + u * (-768 + u * (320 - 175 * u)))
  let bb = u / 1024 * (256 + u * (-128 + u * (74 - 47 * u)))
  var sg = s / (b * aa)
  var c2m = 0.0
  for _ in 0 .. 100:
    c2m = cos(2 * sg1 + sg)
    let ds = bb * sin(sg) * (c2m + bb / 4 * (cos(sg) * (-1 + 2 * c2m * c2m) - bb / 6 * c2m * (-3 + 4 * sin(sg) ^ 2) * (-3 + 4 * c2m * c2m)))
    let n = s / (b * aa) + ds
    let fini = abs(n - sg) < 1e-13
    sg = n
    if fini: break
  let t = sin(u1) * sin(sg) - cos(u1) * cos(sg) * cos(az)
  let lat = arctan2(sin(u1) * cos(sg) + cos(u1) * sin(sg) * cos(az), (1 - f) * sqrt(sa * sa + t * t))
  let la = arctan2(sin(sg) * sin(az), cos(u1) * cos(sg) - sin(u1) * sin(sg) * cos(az))
  let c = f / 16 * ca2 * (4 + f * (4 - 3 * ca2))
  let l = la - (1 - c) * f * sa * (sg + c * sin(sg) * (c2m + c * cos(sg) * (-1 + 2 * c2m * c2m)))
  var lon = p.x + radToDeg(l)
  while lon > 180: lon -= 360
  while lon < -180: lon += 360
  pt(lon, radToDeg(lat))
proc vers(p: Pt, f: float): V3 =
  ## direction du point vue du centre de la Terre
  let e = arctan((1 - f) * (1 - f) * tan(degToRad(p.y)))
  let c = (if abs(p.y) == 90: 0.0 else: cos(e))
  [c * cos(degToRad(p.x)), c * sin(degToRad(p.x)), (if abs(p.y) == 90: (if p.y > 0: 1.0 else: -1.0) else: sin(e))]
proc depuis(v: V3, f: float): Pt =
  let r = sqrt(v[0] * v[0] + v[1] * v[1])
  pt((if r < 1e-15: 0.0 else: radToDeg(arctan2(v[1], v[0]))), radToDeg(arctan2(v[2], (1 - f) * (1 - f) * r)))
proc `.*`(a, b: V3): float = a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
proc vect(a, b: V3): V3 = [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
proc norme(a: V3): V3 = (let n = sqrt(a .* a); [a[0] / n, a[1] / n, a[2] / n])
type Vue = object
  c, e, n: V3
  f: float
  srid: int
proc vue(gs: openArray[Geo]): Vue =
  let f = ellipsoide(gs[0].srid).f
  var s: V3
  for g in gs: (for p in g.points: (let v = p.vers(f); (for i in 0 .. 2: s[i] += v[i])))
  if s .* s < 1e-12: s = [1.0, 0.0, 0.0]
  result = Vue(c: s.norme, f: f, srid: gs[0].srid)
  var e = vect([0.0, 0.0, 1.0], result.c)
  if e .* e < 1e-12: e = [0.0, 1.0, 0.0]
  result.e = e.norme
  result.n = vect(result.c, result.e)
  for g in gs:
    for p in g.points:
      if (p.vers(f) .* result.c) < 0.05: raise geoErr(24205, "The specified input does not represent a valid geography instance because it exceeds a single hemisphere. Each geography instance must fit inside a single hemisphere. A common reason for this error is that a polygon has the wrong ring orientation. To create a larger than hemisphere geography instance, upgrade the version of SQL Server and change the database compatibility level to at least 110.", true)
proc aGauche(g: Geo): bool =
  ## l'anneau extérieur d'un polygone laisse-t-il la surface à sa gauche ?
  if g.k == gkPolygone and g.anneaux.len > 0:
    let r = g.anneaux[0].mapIt((it.x, it.y))
    return r.aire > 0
  for x in g.ch: (if not x.aGauche: return false)
  true
proc projeter(v: Vue, g: Geo): Geo =
  result = g.transforme(proc(p: Pt): Pt = (let u = p.vers(v.f); let d = u .* v.c; pt((u .* v.e) / d, (u .* v.n) / d)))
  if not result.aGauche: raise err(50000, "Ce polygone couvre plus d'un hémisphère (son anneau extérieur tourne dans le sens des aiguilles d'une montre) : cette opération n'est pas prise en charge. ReorientObject() l'inverse.")
proc revenir(v: Vue, g: Geo): Geo =
  result = g.transforme(proc(p: Pt): Pt =
    var u: V3
    for i in 0 .. 2: u[i] = v.c[i] + p.x * v.e[i] + p.y * v.n[i]
    result = u.depuis(v.f)
    result.x = round(result.x * 1e13) / 1e13; result.y = round(result.y * 1e13) / 1e13)
proc relationG*(a, b: Geo): Matrice = (let v = vue([a, b]); relation(v.projeter(a), v.projeter(b)))
proc operer2*(a, b: Geo, op: char): Geo =
  if a.vide and b.vide: return Geo(k: gkCollection, srid: a.srid)
  let v = vue([a, b])
  v.revenir(operer(v.projeter(a), v.projeter(b), op))
type Boite* = array[6, float32]   ## x, y, z au plus petit, puis au plus grand
proc boite*(g: Geo, geog: bool, marge = 0.0): Boite =
  ## boîte qui contient g et tout ce qui se trouve à moins de marge (dans l'unité des coordonnées, ou en mètres sur la Terre).
  ## Sur la Terre, la boîte est celle d'une calotte de la sphère : elle contient aussi les arcs et l'intérieur des polygones
  const Tout: Boite = [-3f32, -3, -3, 3, 3, 3]
  if g.vide: return [1f32, 1, 1, -1, -1, -1]
  proc large(x: float, s: float): float32 = float32(x + s * (abs(x) * 1e-6 + 1e-30))
  if not geog:
    var (x0, y0, x1, y1) = (Inf, Inf, -Inf, -Inf)
    for p in g.points: (x0 = min(x0, p.x); x1 = max(x1, p.x); y0 = min(y0, p.y); y1 = max(y1, p.y))
    let m = max([abs(x0), abs(x1), abs(y0), abs(y1)]) * 1e-7 + marge
    return [large(x0 - m, -1), large(y0 - m, -1), 0f32, large(x1 + m, 1), large(y1 + m, 1), 0f32]
  let v = (try: vue([g]) except SqlErr: return Tout)
  if g.dim == 2: (try: discard v.projeter(g) except SqlErr: return Tout)
  var c = 1.0
  for p in g.points: c = min(c, p.vers(v.f) .* v.c)
  let (a, f) = ellipsoide(g.srid)
  let r = arccos(clamp(c, -1, 1)) * 1.0001 + marge / (a * (1 - f)) + 1e-7
  if r > 1.5: return Tout
  let d = 2 * sin(r / 2)
  for i in 0 .. 2: (result[i] = float32(v.c[i] - d - 1e-6); result[i + 3] = float32(v.c[i] + d + 1e-6))
proc secoupent*(a, b: Boite): bool {.inline.} = a[0] <= b[3] and b[0] <= a[3] and a[1] <= b[4] and b[1] <= a[4] and a[2] <= b[5] and b[2] <= a[5]
proc longueurG*(g: Geo): float =
  proc suite(l: seq[Pt], srid: int): float = (for i in 1 ..< l.len: result += inverse(l[i - 1], l[i], srid).d)
  result = g.pts.suite(g.srid)
  for a in g.anneaux: result += a.suite(g.srid)
  for x in g.ch: result += x.longueurG
proc surfaceG*(g: Geo): float =
  let (a, f) = ellipsoide(g.srid)
  let e2 = f * (2 - f)
  let e = sqrt(e2)
  proc q(s: float): float = (if e == 0: 2 * s else: (1 - e2) * (s / (1 - e2 * s * s) + arctanh(e * s) / e))
  let qp = q(1)
  let r2 = a * a * qp / 2
  proc anneau(l: seq[Pt]): float =
    ## surface à gauche du parcours, en stéradians
    var tour = 0.0
    for i in 1 ..< l.len:
      var d = degToRad(l[i].x - l[i - 1].x)
      while d > PI: d -= 2 * PI
      while d < -PI: d += 2 * PI
      tour += d
      proc t(p: Pt): float = tan(arcsin(clamp(q(sin(degToRad(p.y))) / qp, -1, 1)) / 2)
      let (t1, t2) = (t(l[i - 1]), t(l[i]))
      result -= 2 * arctan2(tan(d / 2) * (t1 + t2), 1 + t1 * t2)
    if abs(tour) > PI: result += 2 * PI * (if tour > 0: 1.0 else: -1.0)       # un pôle est dedans
    while result < 0: result += 4 * PI
    while result > 4 * PI: result -= 4 * PI
  if g.k == gkPolygone and g.anneaux.len > 0:
    result = g.anneaux[0].anneau
    for i in 1 ..< g.anneaux.len: (let s = g.anneaux[i].anneau; result -= min(s, 4 * PI - s))
    result *= r2
  for x in g.ch: result += x.surfaceG
proc proche(p, a, b: V3): V3 =
  ## le point de l'arc [a, b] le plus proche de p
  let n = vect(a, b)
  let l = n .* n
  if l > 1e-28:
    let k = (p .* n) / l
    let q: V3 = [p[0] - k * n[0], p[1] - k * n[1], p[2] - k * n[2]]
    if (q .* q) > 1e-20 and (vect(a, q) .* n) >= 0 and (vect(q, b) .* n) >= 0: return q.norme
  if (p .* a) >= (p .* b): a else: b
proc distanceG*(a, b: Geo): float =
  if a.k == gkPoint and b.k == gkPoint: return inverse(a.pts[0], b.pts[0], a.srid).d
  let f = ellipsoide(a.srid).f
  if a.dim == 2 or b.dim == 2 or a.dim == 1 and b.dim == 1:
    try: (if relationG(a, b).correspond("FF*FF****") == false: return 0)
    except SqlErr as e: (if e.num != 6522: raise e)         # trop étendu pour une seule vue : sommets et arêtes seulement
  proc arcs(g: Geo, o: var seq[(V3, V3)]) =
    if g.k == gkPoint: (for p in g.pts: o.add (p.vers(f), p.vers(f)))
    for i in 1 ..< g.pts.len: o.add (g.pts[i - 1].vers(f), g.pts[i].vers(f))
    for r in g.anneaux: (for i in 1 ..< r.len: o.add (r[i - 1].vers(f), r[i].vers(f)))
    for x in g.ch: x.arcs(o)
  var aa, ab: seq[(V3, V3)]
  a.arcs(aa); b.arcs(ab)
  var (mieux, u, v) = (-2.0, [0.0, 0.0, 0.0], [0.0, 0.0, 0.0])
  for x in aa:
    for y in ab:
      for (p, q, s) in [(x[0], y, false), (x[1], y, false), (y[0], x, true), (y[1], x, true)]:
        let r = proche(p, q[0], q[1])
        let c = p .* r
        if c > mieux: (mieux = c; (if s: (u = r; v = p) else: (u = p; v = r)))
  inverse(u.depuis(f), v.depuis(f), a.srid).d
proc tamponG*(g: Geo, r: float): Geo =
  if g.vide: return g
  let v = vue([g])
  let c = v.c.depuis(v.f)
  # vue à distances exactes depuis le centre de l'objet
  let plan = g.transforme(proc(p: Pt): Pt = (let i = inverse(c, p, g.srid); pt(i.d * sin(i.az), i.d * cos(i.az))))
  plan.tampon(r).transforme(proc(p: Pt): Pt = (let d = sqrt(p.x * p.x + p.y * p.y); (if d == 0: c else: direct(c, arctan2(p.x, p.y), d, g.srid))))
proc convexeG*(g: Geo): Geo = (if g.vide: g else: (let v = vue([g]); v.revenir(v.projeter(g).convexe)))
proc centreG*(g: Geo): tuple[p: Pt, angle: float] =
  ## EnvelopeCenter et EnvelopeAngle
  let v = vue([g])
  result.p = v.c.depuis(v.f)
  for p in g.points: result.angle = max(result.angle, radToDeg(arccos(clamp(p.vers(v.f) .* v.c, -1, 1))))
proc retourner*(g: Geo): Geo =
  result = Geo(k: g.k, srid: g.srid, pts: g.pts, anneaux: g.anneaux, ch: g.ch.mapIt(it.retourner))
  for a in result.anneaux.mitems: a.reverse

texteGeo = proc(s: string, geog: bool): string {.nimcall, gcsafe.} = lireSerie(s, geog).wkt(true)
