# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- méthodes de geometry et geography, fonctions de vecteurs ----
versJson = jserre
versGeo = proc(v: Value, frm: SqlType, geog: bool): string {.nimcall, gcsafe.} =
  if v.kind == vBin: lireSerie(v.s[], geog).serialise(geog)
  else: lireWkt(v.s[], (if geog: 4326 else: 0), geog).serialise(geog)
var recents {.threadvar.}: array[4, tuple[s: ref string, geog: bool, g: Geo]]      ## derniers objets décodés par ce fil : une constante l'est pour chaque ligne
var tourR {.threadvar.}: int
proc objet(v: Value, geog: bool): Geo =
  for x in recents: (if x.s == v.s and x.geog == geog and x.g != nil: return x.g)
  result = lireSerie(v.s[], geog)
  recents[tourR and 3] = (v.s, geog, result)
  inc tourR
proc ranger(g: Geo, geog: bool): Value = (if g == nil: Null else: binv(g.serialise(geog)))
proc proprietes(e: Expr, connue: proc(p: seq[string]): bool) =
  ## colonne.Lat, alias.colonne.STSrid : quand aucune colonne ne porte ce nom, c'est une propriété
  walk(e, proc(x: Expr): bool =
    if x.k == ekCol and x.parts.len > 1 and x.parts[^1].proprieteGeo and not connue(x.parts) and connue(x.parts[0 ..< ^1]):
      let c = Expr(k: ekCol, parts: x.parts[0 ..< ^1], pos: x.pos, fin: max(x.pos, x.fin - x.parts[^1].len - 1), src: x.src)
      x.k = ekMethod; x.s = x.parts[^1]; x.op = "\\1g"; x.a = @[c]; x.parts = @[]
      return false
    true)

proc geoMethode(s: Sess, e: Expr, sc: Scope, a: CE): CE =
  let t = a.t
  if t.id notin Geos + {tNull}: raise err(258, "Cannot call methods on " & t.baseName & ".", 15)
  let geog = t.id == tGeog
  let m = e.s.toLowerAscii
  var b: seq[CE]
  for x in e.a[1 .. ^1]: b.add s.compile(x, sc)
  proc nb0(n: int) = (if b.len != n: raise err(174, "The " & e.s & " function requires " & $n & " argument(s)."))
  proc seul(plan: bool) =
    if plan == geog: raise err(6506, "Could not find method '" & e.s & "' for type 'Microsoft.SqlServer.Types.Sql" & (if geog: "Geography" else: "Geometry") & "' in assembly 'Microsoft.SqlServer.Types'")
  let f = a.f
  proc un(r: SqlType, h: proc(g: Geo): Value): CE =
    CE(t: r, nullable: true, konst: a.konst, f: proc(c: Ctx): Value = (let x = f(c); if x.isNull: Null else: h(objet(x, geog))))
  proc deux(r: SqlType, h: proc(g, z: Geo): Value): CE =
    ## avec un autre objet, de même type ; un texte est lu comme du WKT
    nb0(1)
    let y = s.toT(b[0], t).f
    CE(t: r, nullable: true, konst: a.konst and b[0].konst, f: proc(c: Ctx): Value =
      let x = f(c)
      if x.isNull: return Null
      let z = y(c)
      if z.isNull: return Null
      let (p, q) = (objet(x, geog), objet(z, geog))
      if p.srid != q.srid: Null else: h(p, q))
  proc nombre(i: int, r: SqlType, h: proc(g: Geo, x: float): Value): CE =
    let y = s.toT(b[i], ty(tFloat)).f
    CE(t: r, nullable: true, konst: a.konst and b[i].konst, f: proc(c: Ctx): Value =
      let x = f(c)
      if x.isNull: return Null
      let z = y(c)
      if z.isNull: Null else: h(objet(x, geog), z.f))
  let (fl, bt, en, tx) = (ty(tFloat), ty(tBit), ty(tInt), ty(tNVarchar, -1))
  proc coord(h: proc(p: Pt): float): CE = un(fl, proc(g: Geo): Value = (if g.k != gkPoint or g.vide: Null else: (let v = h(g.pts[0]); (if v == v: fv(v) else: Null))))
  proc predicat(vides: bool, plan, terre: proc(m: Matrice, p, q: Geo): bool): CE =
    deux(bt, proc(p, q: Geo): Value =
      if p.vide or q.vide: return bv(vides and (m != "stequals" or p.vide and q.vide))
      bv(if geog: terre(relationG(p, q), p, q) else: plan(relation(p, q), p, q)))
  proc motif(x: string): CE = (let z = x; predicat(false, proc(m: Matrice, p, q: Geo): bool = m.correspond(z), proc(m: Matrice, p, q: Geo): bool = m.correspond(z)))
  proc nieme(l: proc(g: Geo): seq[Geo]): CE =
    nb0(1)
    nombre(0, t, proc(g: Geo, x: float): Value =
      let i = x.int
      if i < 1: raise geoErr(24204, "The index must be at least 1.", geog)
      let r = l(g)
      if i > r.len: Null else: ranger(r[i - 1], geog))
  proc tous(g: Geo): seq[Pt] = (for p in g.points: result.add p)
  proc unPt(g: Geo, p: Pt): Geo = Geo(k: gkPoint, srid: g.srid, pts: @[p])
  proc ligne(g: Geo, l: seq[Pt]): Geo = Geo(k: gkLigne, srid: g.srid, pts: l)
  proc parties(g: Geo): seq[Geo] = (if g.k in {gkPoint, gkLigne, gkPolygone}: (if g.vide: @[] else: @[g]) else: g.ch)
  proc ferme(l: seq[Pt]): bool = l.len > 1 and l[0].x == l[^1].x and l[0].y == l[^1].y
  proc clos(g: Geo): bool = (case g.k
    of gkLigne: g.pts.ferme
    of gkPoint, gkMultiPoint: false
    of gkPolygone: not g.vide
    else: g.ch.len > 0 and g.ch.allIt(it.clos))
  case m
  of "lat": (seul(false); coord(proc(p: Pt): float = p.y))
  of "long": (seul(false); coord(proc(p: Pt): float = p.x))
  of "stx": (seul(true); coord(proc(p: Pt): float = p.x))
  of "sty": (seul(true); coord(proc(p: Pt): float = p.y))
  of "z": coord(proc(p: Pt): float = p.z)
  of "m": coord(proc(p: Pt): float = p.m)
  of "hasz": un(bt, proc(g: Geo): Value = bv(g.aZ))
  of "hasm": un(bt, proc(g: Geo): Value = bv(g.aM))
  of "stsrid": un(en, proc(g: Geo): Value = iv(g.srid))
  of "stastext": (nb0(0); un(tx, proc(g: Geo): Value = sv(g.wkt)))
  of "tostring", "astextzm": (nb0(0); un(tx, proc(g: Geo): Value = sv(g.wkt(true))))
  of "stasbinary", "asbinaryzm": (nb0(0); un(ty(tVarbinary, -1), proc(g: Geo): Value = binv(g.wkb(m == "asbinaryzm"))))
  of "starea": (nb0(0); un(fl, proc(g: Geo): Value = fv(if geog: g.surfaceG else: g.surface)))
  of "stlength": (nb0(0); un(fl, proc(g: Geo): Value = fv(if geog: g.longueurG else: g.longueur)))
  of "stdistance": deux(fl, proc(p, q: Geo): Value = (if p.vide or q.vide: Null else: fv(if geog: distanceG(p, q) else: distance(p, q))))
  of "stintersects", "filter": predicat(false, proc(m: Matrice, p, q: Geo): bool = not m.correspond("FF*FF****"), proc(m: Matrice, p, q: Geo): bool = not m.correspond("FF*FF****"))
  of "stdisjoint": predicat(true, proc(m: Matrice, p, q: Geo): bool = m.correspond("FF*FF****"), proc(m: Matrice, p, q: Geo): bool = m.correspond("FF*FF****"))
  of "stcontains": motif("T*****FF*")
  of "stwithin": motif("T*F**F***")
  of "stequals": predicat(true, proc(m: Matrice, p, q: Geo): bool = m.correspond("T*F**FFF*"), proc(m: Matrice, p, q: Geo): bool = m.correspond("T*F**FFF*"))
  of "sttouches": (seul(true); predicat(false, proc(m: Matrice, p, q: Geo): bool = m.correspond("FT*******") or m.correspond("F**T*****") or m.correspond("F***T****"), nil))
  of "stoverlaps":
    let h = proc(m: Matrice, p, q: Geo): bool = p.dim == q.dim and m.correspond(if p.dim == 1: "1*T***T**" else: "T*T***T**")
    predicat(false, h, h)
  of "stcrosses": (seul(true); predicat(false, proc(m: Matrice, p, q: Geo): bool = (if p.dim < q.dim: m.correspond("T*T******") elif p.dim == 1 and q.dim == 1: m.correspond("0********") else: false), nil))
  of "strelate":
    seul(true); nb0(2)
    let z = s.toT(b[1], tx).f
    let y = s.toT(b[0], t).f
    CE(t: bt, nullable: true, f: proc(c: Ctx): Value =
      let (x, w, k) = (f(c), y(c), z(c))
      if x.isNull or w.isNull or k.isNull: return Null
      if k.s[].len != 9: raise geoErr(24133, "The intersection matrix pattern is not valid: it must have nine characters among 0, 1, 2, T, F and *.")
      let (p, q) = (objet(x, geog), objet(w, geog))
      if p.srid != q.srid: Null else: bv(relation(p, q).correspond(k.s[].toUpperAscii)))
  of "stunion", "stintersection", "stdifference", "stsymdifference":
    let o = (case m
      of "stunion": 'u'
      of "stintersection": 'i'
      of "stdifference": 'd'
      else: 'x')
    deux(t, proc(p, q: Geo): Value = ranger((if geog: operer2(p, q, o) else: operer(p, q, o)), geog))
  of "stbuffer", "bufferwithtolerance":
    if m == "stbuffer": nb0(1) else: nb0(3)
    nombre(0, t, proc(g: Geo, x: float): Value = ranger((if geog: g.tamponG(x) else: g.tampon(x)), geog))
  of "stconvexhull": (nb0(0); un(t, proc(g: Geo): Value = ranger((if geog: g.convexeG else: g.convexe), geog)))
  of "stenvelope": (seul(true); nb0(0); un(t, proc(g: Geo): Value = ranger(g.enveloppe, geog)))
  of "stcentroid": (seul(true); nb0(0); un(t, proc(g: Geo): Value = ranger(g.centre, geog)))
  of "stboundary": (seul(true); nb0(0); un(t, proc(g: Geo): Value = ranger(g.bord, geog)))
  of "stpointonsurface":
    seul(true); nb0(0)
    un(t, proc(g: Geo): Value =
      if g.vide: return Null
      let c = g.centre
      if c != nil and relation(g, c).correspond("T********"): return ranger(c, geog)
      let env = g.enveloppe
      if g.dim < 2: return ranger(unPt(g, tous(g)[0]), geog)
      # milieu du plus large morceau d'une coupe horizontale
      let (y0, y1) = (env.anneaux[0][0].y, env.anneaux[0][2].y)
      for d in 1 .. 64:
        let y = y0 + (y1 - y0) * float(2 * d - 1) / 128
        let k = operer(ligne(g, @[pt(env.anneaux[0][0].x - 1, y), pt(env.anneaux[0][1].x + 1, y)]), g, 'i')
        for z in k.parties: (if z.k == gkLigne: return ranger(unPt(g, pt((z.pts[0].x + z.pts[^1].x) / 2, y)), geog))
      Null)
  of "stnumpoints": (nb0(0); un(en, proc(g: Geo): Value = iv(g.tous.len)))
  of "stpointn": nieme(proc(g: Geo): seq[Geo] = g.tous.mapIt(unPt(g, it)))
  of "ststartpoint": (nb0(0); un(t, proc(g: Geo): Value = (let l = g.tous; if l.len == 0: Null else: ranger(unPt(g, l[0]), geog))))
  of "stendpoint": (nb0(0); un(t, proc(g: Geo): Value = (let l = g.tous; if l.len == 0: Null else: ranger(unPt(g, l[^1]), geog))))
  of "stnumgeometries": (nb0(0); un(en, proc(g: Geo): Value = iv(g.parties.len)))
  of "stgeometryn": nieme(proc(g: Geo): seq[Geo] = g.parties)
  of "stexteriorring": (seul(true); nb0(0); un(t, proc(g: Geo): Value = (if g.k != gkPolygone or g.vide: Null else: ranger(ligne(g, g.anneaux[0]), geog))))
  of "stnuminteriorring": (seul(true); nb0(0); un(en, proc(g: Geo): Value = (if g.k != gkPolygone: Null else: iv(max(0, g.anneaux.len - 1)))))
  of "stinteriorringn": (seul(true); nieme(proc(g: Geo): seq[Geo] = (if g.k == gkPolygone and g.anneaux.len > 1: g.anneaux[1 .. ^1].mapIt(ligne(g, it)) else: @[])))
  of "numrings": (seul(false); nb0(0); un(en, proc(g: Geo): Value = (if g.k != gkPolygone: Null else: iv(g.anneaux.len))))
  of "ringn": (seul(false); nieme(proc(g: Geo): seq[Geo] = (if g.k == gkPolygone: g.anneaux.mapIt(ligne(g, it)) else: @[])))
  of "stgeometrytype": (nb0(0); un(ty(tNVarchar, 4000), proc(g: Geo): Value = sv(NomsGeo[ord(g.k)])))
  of "instanceof":
    nb0(1)
    let y = s.toT(b[0], tx).f
    CE(t: bt, nullable: true, f: proc(c: Ctx): Value =
      let (x, k) = (f(c), y(c))
      if x.isNull or k.isNull: return Null
      let n = lc(k.s[])
      let g = objet(x, geog)
      let noms = NomsGeo.mapIt(lc(it)) & @["geometry", "curve", "surface", "multicurve", "multisurface"]
      if n == "" or n notin noms: raise geoErr(24148, "The type name \"" & k.s[] & "\" is not valid.", geog)
      bv(n == lc(NomsGeo[ord(g.k)]) or n == "geometry" or n == "curve" and g.k == gkLigne or n == "surface" and g.k == gkPolygone or n == "geometrycollection" and ord(g.k) >= 4 or
        n == "multicurve" and g.k == gkMultiLigne or n == "multisurface" and g.k == gkMultiPolygone))
  of "stdimension": (nb0(0); un(en, proc(g: Geo): Value = iv(g.dim)))
  of "stisempty": (nb0(0); un(bt, proc(g: Geo): Value = bv(g.vide)))
  of "stisclosed": (nb0(0); un(bt, proc(g: Geo): Value = bv(g.clos)))
  of "stissimple": (seul(true); nb0(0); un(bt, proc(g: Geo): Value = bv(g.simple)))
  of "stisring": (seul(true); nb0(0); un(bt, proc(g: Geo): Value = (if g.k != gkLigne: Null else: bv(g.pts.ferme and g.simple))))
  of "stisvalid": (nb0(0); un(bt, proc(g: Geo): Value = bv(g.valide(geog))))
  of "isvaliddetailed": (nb0(0); un(ty(tNVarchar, 4000), proc(g: Geo): Value = sv(if g.valide(geog): "24400: Valid" else: "24404: Not valid because an edge crosses or overlaps another edge, or a ring is misplaced.")))
  of "makevalid":
    nb0(0)
    if geog: un(t, proc(g: Geo): Value = (if g.valide(true): ranger(g, true) else: ranger(g.reparer, true)))
    else: un(t, proc(g: Geo): Value = ranger(g.reparer, false))
  of "reorientobject": (seul(false); nb0(0); un(t, proc(g: Geo): Value = ranger(g.retourner, true)))
  of "reduce":
    nb0(1)
    if geog: nombre(0, t, proc(g: Geo, x: float): Value = ranger(g.reduire(x / 111_195), true))        # tolérance en mètres
    else: nombre(0, t, proc(g: Geo, x: float): Value = ranger(g.reduire(x), false))
  of "envelopecenter": (seul(false); nb0(0); un(t, proc(g: Geo): Value = (if g.vide: Null else: ranger(unPt(g, g.centreG.p), true))))
  of "envelopeangle": (seul(false); nb0(0); un(fl, proc(g: Geo): Value = (if g.vide: Null else: fv(g.centreG.angle))))
  else: raise err(6506, "Could not find method '" & e.s & "' for type 'Microsoft.SqlServer.Types.Sql" & (if geog: "Geography" else: "Geometry") & "' in assembly 'Microsoft.SqlServer.Types'")

proc geoStatique(s: Sess, e: Expr, sc: Scope): CE =
  ## geography::Point(…), geometry::STGeomFromText(…)
  let geog = e.op == "geography"
  let t = ty(if geog: tGeog else: tGeom)
  let n = e.s[5 .. ^1]
  var b: seq[CE]
  for x in e.a: b.add s.compile(x, sc)
  proc nb0(k: int) = (if b.len != k: raise err(174, "The " & e.parts[0][5 .. ^1] & " function requires " & $k & " argument(s)."))
  let k = b.allIt(it.konst)
  if n == "NULL": return CE(t: t, nullable: true, konst: true, f: proc(c: Ctx): Value = Null)
  if n == "POINT":
    nb0(3)
    let (x, y, z) = (s.toT(b[0], ty(tFloat)).f, s.toT(b[1], ty(tFloat)).f, s.toT(b[2], ty(tInt)).f)
    return CE(t: t, nullable: true, konst: k, f: proc(c: Ctx): Value =
      let (u, v, w) = (x(c), y(c), z(c))
      if u.isNull or v.isNull or w.isNull: return Null
      let g = Geo(k: gkPoint, srid: w.i.int, pts: @[if geog: pt(v.f, u.f) else: pt(u.f, v.f)])        # geography : la latitude d'abord
      g.verifier(geog)
      ranger(g, geog))
  if n == "PARSE":
    nb0(1)
    let x = s.toT(b[0], ty(tNVarchar, -1)).f
    return CE(t: t, nullable: true, konst: k, f: proc(c: Ctx): Value =
      let u = x(c)
      if u.isNull or u.s[].strip.toUpperAscii == "NULL": Null else: ranger(lireWkt(u.s[], (if geog: 4326 else: 0), geog), geog))
  const formes = {"GEOM": 0, "POINT": 1, "LINE": 2, "POLY": 3, "MPOINT": 4, "MLINE": 5, "MPOLY": 6, "GEOMCOLL": 7}.toTable
  for (fin, texte) in [("FROMTEXT", true), ("FROMWKB", false)]:
    if n.startsWith("ST") and n.endsWith(fin) and n[2 ..< n.len - fin.len] in formes:
      nb0(2)
      let forme = formes[n[2 ..< n.len - fin.len]]
      let (x, y) = (s.toT(b[0], (if texte: ty(tNVarchar, -1) else: ty(tVarbinary, -1))).f, s.toT(b[1], ty(tInt)).f)
      let enTexte = texte
      return CE(t: t, nullable: true, konst: k, f: proc(c: Ctx): Value =
        let (u, v) = (x(c), y(c))
        if u.isNull or v.isNull: return Null
        ranger((if enTexte: lireWkt(u.s[], v.i.int, geog, forme) else: lireWkb(u.s[], v.i.int, geog, forme)), geog))
  raise err(6506, "Could not find method '" & e.parts[0][5 .. ^1] & "' for type 'Microsoft.SqlServer.Types.Sql" & (if geog: "Geography" else: "Geometry") & "' in assembly 'Microsoft.SqlServer.Types'")

proc geoAgrege(l: seq[ref string], quoi: string, geog: bool): Value =
  ## UnionAggregate, CollectionAggregate, ConvexHullAggregate, EnvelopeAggregate
  if l.len == 0: return Null
  var g = l.mapIt(lireSerie(it[], geog))
  for x in g: (if x.srid != g[0].srid: return Null)
  case quoi
  of "UNIONAGGREGATE":
    while g.len > 1:
      var m: seq[Geo]
      for i in countup(0, g.high, 2): m.add (if i < g.high: (if geog: operer2(g[i], g[i + 1], 'u') else: operer(g[i], g[i + 1], 'u')) else: g[i])
      g = m
    ranger(g[0], geog)
  of "COLLECTIONAGGREGATE": ranger(Geo(k: gkCollection, srid: g[0].srid, ch: g), geog)
  else:
    let c = Geo(k: gkCollection, srid: g[0].srid, ch: g)
    if geog: ranger(c.convexeG, true) elif quoi == "ENVELOPEAGGREGATE": ranger(c.enveloppe, false) else: ranger(c.convexe, false)

# ---------------------------------------------------------------- vecteurs
proc distanceV(a, b: Value, d16: bool, mesure: char): float =
  ## a et b : mêmes dimensions. Les accumulateurs séparés laissent le compilateur employer les instructions vectorielles
  const L = 8
  var p, q, r: array[L, float32]
  template boucle(n: int, x, y: untyped) =
    var i {.inject.} = 0
    while i < n:
      let k = min(L, n - i)
      for j in 0 ..< k:
        let i {.inject.} = i + j
        let (u, v) = (x, y)
        if mesure == 'e': (let d = u - v; p[j] += d * d)
        else:
          p[j] += u * v
          if mesure == 'c': (q[j] += u * u; r[j] += v * v)
      i += L
  if d16:
    let (x, y) = (vecteur(a.s[], true), vecteur(b.s[], true))
    boucle(x.len, x[i], y[i])
  else:
    let n = a.s[].len div 4
    let (x, y) = (cast[ptr UncheckedArray[float32]](addr a.s[][0]), cast[ptr UncheckedArray[float32]](addr b.s[][0]))
    boucle(n, x[i], y[i])
  proc somme(x: array[L, float32]): float = (for v in x: result += v.float)
  case mesure
  of 'e': sqrt(p.somme)
  of 'd': -p.somme
  else: (let n = sqrt(q.somme) * sqrt(r.somme); if n == 0: NaN else: 1 - p.somme / n)
proc fonctionVecteur(s: Sess, n: string, a: seq[CE]): CE =
  proc besoin(k: int) = (if a.len != k: raise err(174, "The " & n.toLowerAscii & " function requires " & $k & " argument(s)."))
  proc vect(i: int): CE =
    if a[i].t.id notin {tVector, tNull}: raise err(8116, "Argument data type " & a[i].t.baseName & " is invalid for argument " & $(i + 1) & " of " & n.toLowerAscii & " function.")
    a[i]
  let tx = ty(tNVarchar, -1)
  proc mot(i: int): string =
    try: (let v = s.toT(a[i], tx).f(newCtx(s)); (if v.isNull: "" else: lc(v.s[]))) except NilAccessDefect, SqlErr: ""
  if n == "VECTOR_DISTANCE":
    besoin(3)
    let (x, y) = (vect(1), vect(2))
    if x.t.id == tVector and y.t.id == tVector:
      if x.t.scale != y.t.scale: raise err(42238, "The vector base types float32 and float16 do not match.")
      if x.t.len != y.t.len: raise err(42204, "The vector dimensions " & $x.t.len & " and " & $y.t.len & " do not match.")
    let (f, g, h, d16) = (s.toT(a[0], tx).f, x.f, y.f, x.t.scale == 1)
    return CE(t: ty(tFloat), nullable: true, konst: a.allIt(it.konst), f: proc(c: Ctx): Value =
      let m = f(c)
      if m.isNull: return Null
      let mes = (case lc(m.s[])
        of "cosine": 'c'
        of "euclidean": 'e'
        of "dot": 'd'
        else: raise err(42203, "The distance metric '" & m.s[] & "' is not valid: use cosine, euclidean or dot."))
      let (u, v) = (g(c), h(c))
      if u.isNull or v.isNull: return Null
      let r = distanceV(u, v, d16, mes)
      if r == r: fv(r) else: Null)
  if n == "VECTORPROPERTY":
    besoin(2)
    let x = vect(0)
    let p = mot(1)
    let f = x.f
    case p
    of "dimensions": return CE(t: ty(tInt), nullable: true, f: proc(c: Ctx): Value = (if f(c).isNull: Null else: iv(x.t.len)))
    of "basetype": return CE(t: ty(tNVarchar, 128), nullable: true, f: proc(c: Ctx): Value = (if f(c).isNull: Null else: sv(if x.t.scale == 1: "float16" else: "float32")))
    else: return CE(t: ty(tInt), nullable: true, f: proc(c: Ctx): Value = Null)
  besoin(2)
  let x = vect(0)
  let (f, g, d16, normer) = (x.f, s.toT(a[1], tx).f, x.t.scale == 1, n == "VECTOR_NORMALIZE")
  CE(t: (if normer: x.t else: ty(tFloat)), nullable: true, f: proc(c: Ctx): Value =
    let (u, m) = (f(c), g(c))
    if u.isNull or m.isNull: return Null
    var l = vecteur(u.s[], d16)
    var r = 0.0
    case lc(m.s[])
    of "norm1": (for v in l: r += abs(v.float))
    of "norm2": ((for v in l: r += v.float * v.float); r = sqrt(r))
    of "norminf": (for v in l: r = max(r, abs(v.float)))
    else: raise err(42202, "The norm type '" & m.s[] & "' is not valid: use norm1, norm2 or norminf.")
    if not normer: return fv(r)
    if r > 0: (for v in l.mitems: v = float32(v.float / r))
    binv(duVecteur(l, d16)))
