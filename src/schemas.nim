# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Schémas XML (XSD 1.0) : CREATE XML SCHEMA COLLECTION, contrôle des documents, valeurs par défaut, types donnés à XQuery.
## Une collection réunit un ou plusieurs <xsd:schema>. Au-delà de ce que fait SQL Server : include (fichiers du
## dossier des imports), les clés (key, unique, keyref) et l'expression XQuery validate.
import std/[strutils, tables, sets, unicode, locks, sequtils, base64]
import valeurs, xquery, fonctions

const
  Xsd = "http://www.w3.org/2001/XMLSchema"
  Xsi = "http://www.w3.org/2001/XMLSchema-instance"
type
  GenreS = enum gAtome, gListe, gUnion
  TypeS = ref object                   ## type simple
    nom: string                        ## « uri|nom » ; vide : anonyme
    k: GenreS
    prim, xq: string                   ## type primitif ; type vu par XQuery
    elt: TypeS
    membres: seq[TypeS]
    enums: seq[string]
    aEnum: bool
    motifs: seq[seq[Motif]]            ## un motif de chaque groupe doit convenir
    mini, maxi: string
    miniX, maxiX: bool                 ## bornes exclues
    lmin, lmax, chiffres, decim: int   ## -1 : sans limite
    blancs: char                       ## p conservés, r remplacés, c réduits
    base: TypeS
  AttrS = object
    nom, uri: string
    typ: TypeS
    requis, interdit, aDef, fixe: bool
    v: string
  GenreP = enum pElem, pSeq, pChoix, pTout, pAny
  Part = ref object                    ## particule d'un modèle de contenu
    k: GenreP
    mn, mx: int                        ## mx = -1 : sans limite
    l: seq[Part]
    el: Decl
    ns, uri: string                    ## pAny : espaces permis ; espace cible du schéma
    rigueur: char                      ## s strict, l lax, k skip
  PasC = object                        ## pas du petit XPath des clés
    attr: bool
    nom, uri: string                   ## « * » : n'importe lequel
  CheminC = object
    desc: bool                         ## commence par .//
    pas: seq[PasC]
  Cle = ref object
    genre: char                        ## k key, u unique, r keyref
    nom, renvoi: string                ## « uri|nom »
    choix: seq[CheminC]                ## selector
    champs: seq[seq[CheminC]]          ## chaque field
    src: XN
  Decl = ref object
    nom, uri: string
    st: TypeS
    ct: TypeC
    nillable, abstrait, aDef, fixe: bool
    v, tete: string                    ## valeur par défaut ; tête du groupe de substitution
    cles: seq[Cle]
  TypeC = ref object
    nom: string
    mixte, abstrait, libre: bool       ## libre : anyType
    simple: TypeS
    attrs: seq[AttrS]
    anyAt: Part
    contenu: Part
    base: TypeC
    baseS: TypeS
  Schema* = ref object
    glob: Table[string, XN]            ## « e|uri|nom » : e élément, t type, a attribut, g groupe, h groupe d'attributs
    uris*: seq[string]
    ts: Table[string, TypeS]
    tc: Table[string, TypeC]
    els: Table[string, Decl]
    subst: Table[string, seq[string]]  ## tête -> membres
    prof: int
    cles: Table[string, Cle]
    docs: seq[XN]                      ## tient les arbres : un nœud ne tient pas son parent

proc xsd(n: XN, m: string): bool = n.k == xEl and n.uri == Xsd and n.loc == m
proc at(n: XN, a: string): string = (for x in n.at: (if x.nom == a: return x.v))
proc aAt(n: XN, a: string): bool = (for x in n.at: (if x.nom == a: return true))
proc els(n: XN): seq[XN] = (for c in n.ch: (if c.k == xEl and not c.xsd("annotation"): result.add c))
proc mauvaisXsd(m: string, num = 2314) = raise err(num, "XML Schema : " & m)
proc schemaDe(n: XN): XN = (result = n; (while not result.xsd("schema"): result = result.par))
proc qnom(n: XN, q: string): string =
  ## « uri|nom » du nom qualifié q, lu à l'endroit du nœud n
  let i = q.find(':')
  let p = (if i < 0: "" else: q[0 ..< i])
  var x = n
  while x != nil:
    for d in x.ns: (if d.p == p: return d.u & "|" & q[i + 1 .. ^1])
    x = x.par
  if p == "xml": return "http://www.w3.org/XML/1998/namespace|" & q[i + 1 .. ^1]
  if p != "": mauvaisXsd("préfixe « " & p & " » non déclaré dans « " & q & " »", 2307)
  "|" & q
proc entier(n: XN, a: string, defaut: int): int =
  if not n.aAt(a): return defaut
  let v = n.at(a).strip
  if v == "unbounded": return -1
  try: (result = parseInt(v); (if result < 0: raise newException(ValueError, ""))) except ValueError: mauvaisXsd("« " & a & " = \"" & v & "\" » : entier attendu")

# ---------------------------------------------------------------- types simples
proc neufS(nom, prim, xq: string, blancs = 'c', base: TypeS = nil): TypeS = TypeS(nom: Xsd & "|" & nom, prim: prim, xq: xq, blancs: blancs, lmin: -1, lmax: -1, chiffres: -1, decim: -1, base: base)
proc integres(): Table[string, TypeS] =
  let r = addr result
  proc p(nom, prim, xq, base: string, blancs = 'c', mini = "", maxi = "") =
    let b = (if base == "": nil else: r[][Xsd & "|" & base])
    let t = neufS(nom, prim, xq, blancs, b)
    if b != nil: (t.mini = b.mini; t.maxi = b.maxi)
    if mini != "": t.mini = mini
    if maxi != "": t.maxi = maxi
    r[][t.nom] = t
  p("anySimpleType", "string", "untypedAtomic", "", 'p')
  p("string", "string", "string", "anySimpleType", 'p'); p("normalizedString", "string", "string", "string", 'r'); p("token", "string", "string", "normalizedString")
  for x in ["language", "Name", "NMTOKEN"]: p(x, x, "string", "token")
  p("NCName", "NCName", "string", "Name")
  for x in ["ID", "IDREF", "ENTITY"]: p(x, "NCName", "string", "NCName")
  for x in ["anyURI", "QName", "NOTATION", "duration", "gYear", "gYearMonth", "gMonth", "gMonthDay", "gDay", "hexBinary", "base64Binary"]: p(x, x, "string", "anySimpleType")
  for x in ["date", "dateTime", "time"]: p(x, x, x, "anySimpleType")
  p("boolean", "boolean", "boolean", "anySimpleType"); p("float", "double", "double", "anySimpleType"); p("double", "double", "double", "anySimpleType")
  p("decimal", "decimal", "decimal", "anySimpleType"); p("integer", "integer", "integer", "decimal")
  p("nonPositiveInteger", "integer", "integer", "integer", maxi = "0"); p("negativeInteger", "integer", "integer", "nonPositiveInteger", maxi = "-1")
  p("nonNegativeInteger", "integer", "integer", "integer", mini = "0"); p("positiveInteger", "integer", "integer", "nonNegativeInteger", mini = "1")
  p("long", "integer", "integer", "integer", mini = "-9223372036854775808", maxi = "9223372036854775807"); p("int", "integer", "integer", "long", mini = "-2147483648", maxi = "2147483647")
  p("short", "integer", "integer", "int", mini = "-32768", maxi = "32767"); p("byte", "integer", "integer", "short", mini = "-128", maxi = "127")
  p("unsignedLong", "integer", "integer", "nonNegativeInteger", maxi = "18446744073709551615"); p("unsignedInt", "integer", "integer", "unsignedLong", maxi = "4294967295")
  p("unsignedShort", "integer", "integer", "unsignedInt", maxi = "65535"); p("unsignedByte", "integer", "integer", "unsignedShort", maxi = "255")
  for (l, e) in [("NMTOKENS", "NMTOKEN"), ("IDREFS", "IDREF"), ("ENTITIES", "ENTITY")]:
    let t = neufS(l, "string", "*string")
    t.k = gListe; t.elt = r[][Xsd & "|" & e]; t.lmin = 1
    r[][t.nom] = t
let Integres = integres()

proc decimalOk(s: string, entier: bool): bool =
  var i = (if s.len > 0 and s[0] in {'+', '-'}: 1 else: 0)
  var (n, points) = (0, 0)
  while i < s.len:
    if s[i] in Digits: inc n elif s[i] == '.' and not entier: inc points else: return false
    inc i
  n > 0 and points <= 1
proc partsDec(s: string): tuple[neg: bool, e, f: string] =
  result.neg = s.startsWith("-")
  let t = s.strip(chars = {'+', '-'}, trailing = false)
  let p = t.find('.')
  result.e = (if p < 0: t else: t[0 ..< p]).strip(chars = {'0'}, trailing = false)
  result.f = (if p < 0: "" else: t[p + 1 .. ^1]).strip(chars = {'0'}, leading = false)
  if result.e == "" and result.f == "": result.neg = false
proc cmpDec(a, b: string): int =
  ## nombres écrits en base dix, de longueur quelconque
  let (x, y) = (partsDec(a), partsDec(b))
  if x.neg != y.neg: return (if x.neg: -1 else: 1)
  result = cmp(x.e.len, y.e.len)
  if result == 0: result = cmp(x.e, y.e)
  if result == 0: result = cmp(x.f, y.f)
  if x.neg: result = -result
proc fuseau(s: var string): tuple[ok: bool, m: int] =
  ## retire « Z » ou « +hh:mm » de la fin
  if s.endsWith("Z"): (s.setLen s.len - 1; return (true, 0))
  if s.len > 6 and s[^3] == ':' and s[^6] in {'+', '-'} and s[^5 .. ^4].allCharsInSet(Digits) and s[^2 .. ^1].allCharsInSet(Digits):
    let m = parseInt(s[^5 .. ^4]) * 60 + parseInt(s[^2 .. ^1])
    if m > 840: return
    result = (true, (if s[^6] == '-': -m else: m))
    s.setLen s.len - 6
  else: result = (true, 0)
proc jours(a, m, j: int): int64 =
  let y = (if m <= 2: a - 1 else: a).int64
  let e = (if y >= 0: y else: y - 399) div 400
  let k = y - e * 400
  let d = (153 * (m + (if m > 2: -3 else: 9)) + 2) div 5 + j - 1
  e * 146097 + k * 365 + k div 4 - k div 100 + d
proc instant(s0, prim: string): tuple[ok: bool, v: float] =
  ## date, dateTime ou time : secondes, ramenées à l'heure universelle
  var s = s0
  let f = fuseau(s)
  if not f.ok: return
  var (d, h) = ("", "")
  if prim == "dateTime": (let i = s.find('T'); (if i < 0: return); d = s[0 ..< i]; h = s[i + 1 .. ^1]) elif prim == "date": d = s else: h = s
  var v = 0.0
  if d != "":
    let neg = d[0] == '-'
    let q = d.strip(chars = {'-'}, trailing = false).split('-')
    if q.len != 3 or q[0].len < 4 or q[1].len != 2 or q[2].len != 2 or not q.allIt(it.allCharsInSet(Digits)) or q[0].len > 6: return
    let (a, m, j) = (parseInt(q[0]), parseInt(q[1]), parseInt(q[2]))
    let bis = a mod 4 == 0 and (a mod 100 != 0 or a mod 400 == 0)
    if a == 0 or m notin 1 .. 12 or j < 1 or j > [31, (if bis: 29 else: 28), 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1]: return
    v = jours((if neg: -a else: a), m, j).float * 86400
  if prim != "date":
    let q = h.split(':')
    if q.len != 3 or q[0].len != 2 or q[1].len != 2 or q[2].len < 2 or not (q[0] & q[1]).allCharsInSet(Digits): return
    let sec = q[2].split('.')
    if sec.len > 2 or sec[0].len != 2 or not sec.allIt(it.len > 0 and it.allCharsInSet(Digits)): return
    let (hh, mm, ss) = (parseInt(q[0]), parseInt(q[1]), parseFloat(q[2]))
    if hh > 24 or mm > 59 or ss >= 60 or hh == 24 and (mm > 0 or ss > 0): return
    v += float(hh * 3600 + mm * 60) + ss
  (true, v - float(f.m * 60))
proc dureeOk(s: string): bool =
  var i = (if s.startsWith("-"): 1 else: 0)
  if i >= s.len or s[i] != 'P': return
  inc i
  var ordre = "YMD"
  var (n, temps) = (0, false)
  while i < s.len:
    if s[i] == 'T' and not temps: (temps = true; ordre = "HMS"; n = 0; inc i; continue)
    let d = i
    while i < s.len and s[i] in Digits + {'.'}: inc i
    if i == d or i >= s.len: return
    let k = ordre.find(s[i])
    if k < 0 or '.' in s[d ..< i] and not (temps and s[i] == 'S'): return
    ordre = ordre[k + 1 .. ^1]; inc n; inc i
  n > 0
proc motSur(s: string, deb, reste: set[char]): bool =
  if s.len == 0 or not (s[0] in deb or s[0] >= '\x80'): return
  for c in s: (if not (c in reste or c >= '\x80'): return)
  true
proc lexical(s, prim: string): bool =
  const L = Letters + {'_'}
  const N = Letters + Digits + {'_', '-', '.'}
  case prim
  of "string", "anyURI", "NOTATION": true
  of "boolean": s in ["true", "false", "0", "1"]
  of "decimal": decimalOk(s, false)
  of "integer": decimalOk(s, true)
  of "double": s in ["INF", "-INF", "NaN"] or s.len > 0 and s.allCharsInSet(Digits + {'+', '-', '.', 'e', 'E'}) and (try: (discard parseFloat(s); true) except ValueError: false)
  of "date", "dateTime", "time": instant(s, prim).ok
  of "duration": dureeOk(s)
  of "hexBinary": s.len mod 2 == 0 and s.allCharsInSet(HexDigits)
  of "base64Binary": (let t = s.filterIt(it notin Whitespace).join; t.len mod 4 == 0 and (let u = t.strip(leading = false, chars = {'='}); t.len - u.len <= 2 and u.allCharsInSet(Letters + Digits + {'+', '/'})))
  of "NCName": motSur(s, L, N)
  of "Name": motSur(s, L + {':'}, N + {':'})
  of "NMTOKEN": motSur(s, N + {':'}, N + {':'})
  of "QName": (let q = s.split(':'); q.len <= 2 and q.allIt(motSur(it, L, N)))
  of "language": (let q = s.split('-'); q.allIt(it.len in 1 .. 8 and it.allCharsInSet(Letters + Digits)) and q[0].allCharsInSet(Letters))
  else:
    var t = s
    if not fuseau(t).ok: return false
    let forme = (case prim
      of "gYear": "9999"
      of "gYearMonth": "9999-99"
      of "gMonth": "--99"
      of "gMonthDay": "--99-99"
      else: "---99")
    if t.len != forme.len: return false
    for i, c in forme: (if c == '9' and t[i] notin Digits or c == '-' and t[i] != '-': return false)
    true
proc blanchir(s: string, m: char): string =
  if m == 'p': return s
  result = s
  for c in result.mitems: (if c in {'\t', '\n', '\r'}: c = ' ')
  if m == 'c': result = strutils.splitWhitespace(result).join(" ")
proc comparerV(a, b, prim: string): int =
  case prim
  of "decimal", "integer": cmpDec(a, b)
  of "double":
    proc f(s: string): float = (if s == "INF": Inf elif s == "-INF": -Inf else: parseFloat(s))
    cmp(f(a), f(b))
  of "date", "dateTime", "time": cmp(instant(a, prim).v, instant(b, prim).v)
  of "boolean": cmp(a in ["true", "1"], b in ["true", "1"])
  else: cmp(a, b)
proc controleS(t: TypeS, s0: string, v: var string): bool =
  ## valeur permise ? v : sa forme après réduction des blancs
  v = blanchir(s0, t.blancs)
  case t.k
  of gUnion:
    var ok = false
    for m in t.membres: (if not ok and m.controleS(s0, v): ok = true)
    if not ok: return
  of gListe:
    v = blanchir(s0, 'c')
    var x: string
    let l = (if v == "": @[] else: v.split(' '))
    for m in l: (if not t.elt.controleS(m, x): return)
    if t.lmin >= 0 and l.len < t.lmin or t.lmax >= 0 and l.len > t.lmax: return
  of gAtome:
    if not lexical(v, t.prim): return
    if t.mini != "": (let c = comparerV(v, t.mini, t.prim); (if c < 0 or c == 0 and t.miniX: return))
    if t.maxi != "": (let c = comparerV(v, t.maxi, t.prim); (if c > 0 or c == 0 and t.maxiX: return))
    if t.lmin >= 0 or t.lmax >= 0:
      let n = (case t.prim
        of "hexBinary": v.len div 2
        of "base64Binary": base64.decode(v.filterIt(it notin Whitespace).join).len
        else: v.runeLen)
      if t.lmin >= 0 and n < t.lmin or t.lmax >= 0 and n > t.lmax: return
    if t.chiffres >= 0 or t.decim >= 0:
      let p = partsDec(v)
      if t.decim >= 0 and p.f.len > t.decim or t.chiffres >= 0 and p.e.len + p.f.len > t.chiffres: return
  for g in t.motifs:
    var ok = false
    let r = v.toRunes
    for m in g: (if not ok and m.trouver(r, 0).len > 0: ok = true)
    if not ok: return
  if t.aEnum:
    var ok = false
    for e in t.enums: (if not ok and (if t.k == gAtome: comparerV(v, e, t.prim) == 0 else: v == e): ok = true)
    if not ok: return
  true
proc motifXsd(p: string): Motif =
  ## un motif XSD porte sur la valeur entière ; ^ et $ y sont des caractères ordinaires
  var o = "^(?:"
  var (i, d) = (0, 0)
  while i < p.len:
    let c = p[i]
    if c == '\\' and i + 1 < p.len:
      let e = p[i + 1]
      i += 2
      case e
      of 'i': o.add (if d > 0: "A-Za-z_:" else: "[A-Za-z_:]")
      of 'c': o.add (if d > 0: "A-Za-z0-9._:\\-" else: "[A-Za-z0-9._:\\-]")
      of 'I', 'C': mauvaisXsd("motif « " & p & " » : \\" & e & " n'est pas pris en charge")
      else: (o.add '\\'; o.add e)
      continue
    if c == '[':
      if d > 0: mauvaisXsd("motif « " & p & " » : la soustraction de classes n'est pas prise en charge")
      inc d; o.add c
      if i + 1 < p.len and p[i + 1] == '^': (o.add '^'; inc i)
    elif c == ']': (d = max(0, d - 1); o.add c)
    elif c in {'^', '$'} and d == 0: (o.add '\\'; o.add c)
    else: o.add c
    inc i
  motif(o & ")$", "")

proc typeSimple(s: Schema, n: XN): TypeS
proc simpleNomme(s: Schema, q: string): TypeS =
  if q in Integres: return Integres[q]
  if q in s.ts: return s.ts[q]
  let n = s.glob.getOrDefault("t|" & q)
  if n == nil or not n.xsd("simpleType"): return nil
  s.ts[q] = nil
  result = s.typeSimple(n)
  result.nom = q
  s.ts[q] = result
proc simpleExige(s: Schema, n: XN, q: string): TypeS =
  result = s.simpleNomme(n.qnom(q))
  if result == nil: mauvaisXsd("type simple « " & q & " » introuvable", 2306)
proc facettes(s: Schema, t: TypeS, n: XN) =
  ## restrictions ajoutées par les enfants de <restriction>
  var mo: seq[Motif]
  var en: seq[string]
  var aEn = false
  for f in n.els:
    if f.loc in ["simpleType", "attribute", "attributeGroup", "anyAttribute"]: continue
    let v = f.at("value")
    template borne(): string = (var x: string; (if not t.base.controleS(v, x): mauvaisXsd("la valeur « " & v & " » de " & f.loc & " ne convient pas au type de base", 6926)); x)
    case f.loc
    of "enumeration": (en.add borne(); aEn = true)
    of "pattern": mo.add motifXsd(v)
    of "minInclusive": (t.mini = borne(); t.miniX = false)
    of "maxInclusive": (t.maxi = borne(); t.maxiX = false)
    of "minExclusive": (t.mini = blanchir(v, 'c'); t.miniX = true)
    of "maxExclusive": (t.maxi = blanchir(v, 'c'); t.maxiX = true)
    of "length": (t.lmin = f.entier("value", 0); t.lmax = t.lmin)
    of "minLength": t.lmin = f.entier("value", 0)
    of "maxLength": t.lmax = f.entier("value", 0)
    of "totalDigits": t.chiffres = f.entier("value", 0)
    of "fractionDigits": t.decim = f.entier("value", 0)
    of "whiteSpace": t.blancs = (case v
      of "preserve": 'p'
      of "replace": 'r'
      else: 'c')
    else: mauvaisXsd("« " & f.nom & " » inattendu dans une restriction")
  if mo.len > 0: t.motifs.add mo
  if aEn: (t.enums = en; t.aEnum = true)
  if t.k == gAtome and t.prim in ["duration", "gYear", "gYearMonth", "gMonth", "gMonthDay", "gDay"] and (t.mini & t.maxi) != "": mauvaisXsd("bornes non prises en charge sur xs:" & t.prim)
proc typeSimple(s: Schema, n: XN): TypeS =
  let c = n.els
  if c.len != 1: mauvaisXsd("un <simpleType> contient restriction, list ou union")
  let x = c[0]
  case x.loc
  of "restriction":
    let b = (if x.aAt("base"): s.simpleExige(x, x.at("base")) else: (let l = x.els.filterIt(it.xsd("simpleType")); (if l.len == 0: mauvaisXsd("restriction sans type de base")); s.typeSimple(l[0])))
    result = TypeS()
    result[] = b[]
    result.nom = ""; result.base = b
    s.facettes(result, x)
  of "list":
    let e = (if x.aAt("itemType"): s.simpleExige(x, x.at("itemType")) else: s.typeSimple(x.els[0]))
    result = TypeS(k: gListe, prim: "string", xq: "*" & e.xq, elt: e, blancs: 'c', lmin: -1, lmax: -1, chiffres: -1, decim: -1, base: Integres[Xsd & "|anySimpleType"])
  of "union":
    result = TypeS(k: gUnion, prim: "string", xq: "untypedAtomic", blancs: 'c', lmin: -1, lmax: -1, chiffres: -1, decim: -1, base: Integres[Xsd & "|anySimpleType"])
    for q in strutils.splitWhitespace(x.at("memberTypes")): result.membres.add s.simpleExige(x, q)
    for q in x.els: result.membres.add s.typeSimple(q)
    if result.membres.len == 0: mauvaisXsd("union sans membre")
  else: mauvaisXsd("« " & x.nom & " » inattendu dans un <simpleType>")

# ---------------------------------------------------------------- types complexes
proc typeComplexe(s: Schema, n: XN, nom: string): TypeC
proc declaration(s: Schema, n: XN): Decl
let AnyType = TypeC(nom: Xsd & "|anyType", mixte: true, libre: true)
proc complexeNomme(s: Schema, q: string): TypeC =
  if q == Xsd & "|anyType": return AnyType
  if q in s.tc: return s.tc[q]
  let n = s.glob.getOrDefault("t|" & q)
  if n == nil or not n.xsd("complexType"): return nil
  s.typeComplexe(n, q)
proc elementGlobal(s: Schema, q: string): Decl =
  if q in s.els: return s.els[q]
  let n = s.glob.getOrDefault("e|" & q)
  if n == nil: return nil
  s.declaration(n)
proc cheminsC(n: XN, xp: string, champ: bool): seq[CheminC] =
  ## selector : (.//)?pas(/pas)* ; field : de même, le dernier pas pouvant être un attribut ; plusieurs chemins séparés par |
  proc ko() = mauvaisXsd("chemin « " & xp & " » : seuls les noms, *, ., .// et, pour un champ, @ en dernier sont permis")
  for c0 in xp.split('|'):
    var c = strutils.splitWhitespace(c0).join("")
    var r = CheminC()
    if c == "": ko()
    if c.startsWith(".//"): (r.desc = true; c = c[3 .. ^1])
    let l = c.split('/')
    for i, p0 in l:
      var p = p0
      if p == ".": continue
      var q = PasC()
      if p.startsWith("child::"): p = p[7 .. ^1]
      elif p.startsWith("attribute::"): (q.attr = true; p = p[11 .. ^1])
      elif p.startsWith("@"): (q.attr = true; p = p[1 .. ^1])
      if q.attr and (not champ or i < l.high): ko()
      let d = p.find(':')
      let nom = p[d + 1 .. ^1]
      if p == "" or nom != "*" and not motSur(nom, Letters + {'_'}, Letters + Digits + {'_', '-', '.'}): ko()
      q.nom = nom
      q.uri = (if p == "*": "*" elif d < 0: "" else: n.qnom(p).split('|')[0])
      r.pas.add q
    result.add r
proc lireCle(s: Schema, n: XN): Cle =
  let q = n.schemaDe.at("targetNamespace") & "|" & n.at("name")
  if n.at("name") == "": mauvaisXsd("<" & n.loc & "> sans nom")
  if q in s.cles:                          # une déclaration peut être lue plusieurs fois, par les groupes qui la citent
    if s.cles[q].src != n: mauvaisXsd("la contrainte « " & n.at("name") & " » est définie deux fois")
    return s.cles[q]
  result = Cle(genre: (if n.loc == "key": 'k' elif n.loc == "unique": 'u' else: 'r'), nom: q, src: n)
  for x in n.els:
    if x.loc == "selector" and result.choix.len == 0: result.choix = cheminsC(x, x.at("xpath"), false)
    elif x.loc == "field" and result.choix.len > 0: result.champs.add cheminsC(x, x.at("xpath"), true)
    else: mauvaisXsd("« " & x.nom & " » inattendu dans <" & n.loc & ">")
  if result.champs.len == 0: mauvaisXsd("<" & n.loc & " name=\"" & n.at("name") & "\"> : un selector et au moins un field sont exigés")
  if result.genre == 'r': result.renvoi = n.qnom(n.at("refer"))
  s.cles[q] = result
proc typer(s: Schema, d: Decl, n: XN) =
  ## type d'un élément : attribut type, type anonyme, tête du groupe de substitution, ou anyType
  let l = n.els
  if n.aAt("type"):
    let q = n.qnom(n.at("type"))
    d.st = s.simpleNomme(q)
    if d.st == nil: d.ct = s.complexeNomme(q)
    if d.st == nil and d.ct == nil: mauvaisXsd("type « " & n.at("type") & " » introuvable", 2306)
  elif l.len > 0 and l[0].xsd("simpleType"): d.st = s.typeSimple(l[0])
  elif l.len > 0 and l[0].xsd("complexType"): d.ct = s.typeComplexe(l[0], "")
  elif d.tete != "":
    let h = s.elementGlobal(d.tete)
    if h != nil: (d.st = h.st; d.ct = h.ct)
  else: d.ct = AnyType
  for x in l: (if x.loc in ["key", "keyref", "unique"]: d.cles.add s.lireCle(x))
proc declaration(s: Schema, n: XN): Decl =
  let sc = n.schemaDe
  let glob = n.par == sc
  if n.at("name") == "": mauvaisXsd("élément sans nom")
  let f = (if n.aAt("form"): n.at("form") else: sc.at("elementFormDefault"))
  let d = Decl(nom: n.at("name"), uri: (if glob or f == "qualified": sc.at("targetNamespace") else: ""), nillable: n.at("nillable") in ["true", "1"], abstrait: n.at("abstract") in ["true", "1"])
  if n.aAt("substitutionGroup"): d.tete = n.qnom(n.at("substitutionGroup"))
  for a in ["default", "fixed"]: (if n.aAt(a): (d.aDef = true; d.fixe = a == "fixed"; d.v = n.at(a)))
  if glob: s.els[d.uri & "|" & d.nom] = d          # avant son type, qui peut s'y référer
  s.typer(d, n)
  let vt = (if d.st != nil: d.st elif d.ct != nil: d.ct.simple else: nil)
  if d.aDef and vt != nil: (var v: string; (if not vt.controleS(d.v, v): mauvaisXsd("la valeur par défaut « " & d.v & " » de l'élément " & d.nom & " ne convient pas à son type", 6926)))
  d
proc attribut(s: Schema, n: XN): AttrS =
  var g = n
  if n.aAt("ref"):
    let q = n.qnom(n.at("ref"))
    if q.startsWith("http://www.w3.org/XML/1998/namespace|"): result = AttrS(nom: q.split('|')[1], uri: q.split('|')[0], typ: Integres[Xsd & "|string"])
    else:
      g = s.glob.getOrDefault("a|" & q)
      if g == nil: mauvaisXsd("attribut « " & n.at("ref") & " » introuvable", 2306)
      result.nom = g.at("name"); result.uri = q.split('|')[0]
  else:
    let sc = n.schemaDe
    result.nom = n.at("name")
    if result.nom == "": mauvaisXsd("attribut sans nom")
    if n.par == sc or (if n.aAt("form"): n.at("form") else: sc.at("attributeFormDefault")) == "qualified": result.uri = sc.at("targetNamespace")
  if result.typ == nil: result.typ = (if g.aAt("type"): s.simpleExige(g, g.at("type")) else: (let l = g.els; if l.len > 0: s.typeSimple(l[0]) else: Integres[Xsd & "|anySimpleType"]))
  result.requis = n.at("use") == "required"
  result.interdit = n.at("use") == "prohibited"
  for x in [g, n]: (for a in ["default", "fixed"]: (if x.aAt(a): (result.aDef = true; result.fixe = a == "fixed"; result.v = x.at(a))))
  if result.aDef: (var v: string; (if not result.typ.controleS(result.v, v): mauvaisXsd("la valeur par défaut « " & result.v & " » de l'attribut " & result.nom & " ne convient pas à son type", 6926)))
proc joker(n: XN): Part =
  Part(k: pAny, mn: n.entier("minOccurs", 1), mx: n.entier("maxOccurs", 1), ns: (if n.aAt("namespace"): n.at("namespace") else: "##any"), uri: n.schemaDe.at("targetNamespace"),
    rigueur: (case n.at("processContents")
      of "lax": 'l'
      of "skip": 'k'
      else: 's'))
proc attributs(s: Schema, t: TypeC, n: XN) =
  for a in n.els:
    case a.loc
    of "attribute":
      let x = s.attribut(a)
      var k = -1
      for i, y in t.attrs: (if y.nom == x.nom and y.uri == x.uri: k = i)
      if x.interdit: (if k >= 0: t.attrs.delete k)
      elif k >= 0: t.attrs[k] = x
      else: t.attrs.add x
    of "attributeGroup":
      let g = s.glob.getOrDefault("h|" & a.qnom(a.at("ref")))
      if g == nil: mauvaisXsd("groupe d'attributs « " & a.at("ref") & " » introuvable", 2306)
      inc s.prof
      if s.prof > 100: mauvaisXsd("groupe d'attributs circulaire")
      s.attributs(t, g)
      dec s.prof
    of "anyAttribute": t.anyAt = joker(a)
    else: discard
proc particule(s: Schema, n: XN): Part =
  inc s.prof
  defer: dec s.prof
  if s.prof > 100: mauvaisXsd("modèle de contenu circulaire ou trop imbriqué")
  let (mn, mx) = (n.entier("minOccurs", 1), n.entier("maxOccurs", 1))
  if mx >= 0 and mn > mx: mauvaisXsd("minOccurs dépasse maxOccurs")
  case n.loc
  of "element":
    var d: Decl
    if n.aAt("ref"):
      d = s.elementGlobal(n.qnom(n.at("ref")))
      if d == nil: mauvaisXsd("élément « " & n.at("ref") & " » introuvable", 2306)
    else: d = s.declaration(n)
    Part(k: pElem, mn: mn, mx: mx, el: d)
  of "any": joker(n)
  of "group":
    let g = s.glob.getOrDefault("g|" & n.qnom(n.at("ref")))
    if g == nil: mauvaisXsd("groupe « " & n.at("ref") & " » introuvable", 2306)
    Part(k: pSeq, mn: mn, mx: mx, l: @[s.particule(g.els[0])])
  of "sequence", "choice", "all":
    let p = Part(k: (if n.loc == "sequence": pSeq elif n.loc == "choice": pChoix else: pTout), mn: mn, mx: mx)
    for c in n.els: p.l.add s.particule(c)
    p
  else: (mauvaisXsd("« " & n.nom & " » inattendu dans un modèle de contenu"); nil)
proc typeComplexe(s: Schema, n: XN, nom: string): TypeC =
  let t = TypeC(nom: nom, mixte: n.at("mixed") in ["true", "1"], abstrait: n.at("abstract") in ["true", "1"])
  if nom != "": s.tc[nom] = t                      # avant son contenu : un type peut se contenir
  let l = n.els
  template contenu(x: XN) = (for c in x.els: (if c.loc in ["sequence", "choice", "all", "group"]: t.contenu = s.particule(c)))
  if l.len > 0 and l[0].loc in ["simpleContent", "complexContent"]:
    let simple = l[0].loc == "simpleContent"
    if l[0].at("mixed") in ["true", "1"]: t.mixte = true
    let d = l[0].els[0]
    let q = d.qnom(d.at("base"))
    let bc = s.complexeNomme(q)
    let bs = s.simpleNomme(q)
    if bc == nil and bs == nil: mauvaisXsd("type de base « " & d.at("base") & " » introuvable", 2306)
    t.base = bc; t.baseS = bs
    if bc != nil: (t.attrs = bc.attrs; t.anyAt = bc.anyAt)
    if simple:
      let b = (if bs != nil: bs else: bc.simple)
      if b == nil: mauvaisXsd("simpleContent sur un type de base à contenu complexe")
      t.simple = b
      if d.loc == "restriction":
        t.simple = TypeS(); t.simple[] = b[]; t.simple.base = b; t.simple.nom = ""
        s.facettes(t.simple, d)
    else:
      contenu(d)
      if d.loc == "extension" and bc != nil and not bc.libre:
        if t.contenu == nil: t.contenu = bc.contenu
        elif bc.contenu != nil: t.contenu = Part(k: pSeq, mn: 1, mx: 1, l: @[bc.contenu, t.contenu])
        if bc.mixte: t.mixte = true
    s.attributs(t, d)
  else:
    contenu(n)
    s.attributs(t, n)
  t
proc ajouterSchemas(s: Schema, texte: string) =
  let doc = lireXml(texte)
  s.docs.add doc
  var n = 0
  for sc in doc.ch:
    if sc.k != xEl: continue
    if not sc.xsd("schema"): mauvaisXsd("<xsd:schema> attendu, « " & sc.nom & " » trouvé", 2307)
    inc n
    let u = sc.at("targetNamespace")
    if u notin s.uris: s.uris.add u
    for x in sc.els:
      let g = (case x.loc
        of "element": 'e'
        of "simpleType", "complexType": 't'
        of "attribute": 'a'
        of "group": 'g'
        of "attributeGroup": 'h'
        of "import", "notation": '-'
        of "include", "redefine": (mauvaisXsd("<" & x.loc & "> n'est pas pris en charge" & (if x.loc == "redefine": " : réunissez les schémas dans la collection" else: ""), 6967); '-')
        else: (mauvaisXsd("« " & x.nom & " » inattendu"); '-'))
      if g == '-': continue
      let k = g & "|" & u & "|" & x.at("name")
      if x.at("name") == "": mauvaisXsd("composant global sans nom")
      if k in s.glob: mauvaisXsd("le composant « " & x.at("name") & " » de l'espace « " & u & " » existe déjà dans la collection", 2379)
      s.glob[k] = x
      if g == 'e' and x.aAt("substitutionGroup"): s.subst.mgetOrPut(x.qnom(x.at("substitutionGroup")), @[]).add u & "|" & x.at("name")
  if n == 0: mauvaisXsd("aucun <xsd:schema>", 2307)
proc compilerSchema*(texte: string): Schema =
  result = Schema()
  result.ajouterSchemas(texte)
  # tout est résolu ici : une erreur se voit à la création, non au premier document
  for k in toSeq(result.glob.keys):
    let q = k[2 .. ^1]
    case k[0]
    of 'e': discard result.elementGlobal(q)
    of 't': (if result.glob[k].loc == "simpleType": discard result.simpleNomme(q) else: discard result.complexeNomme(q))
    of 'a': discard result.attribut(result.glob[k])
    of 'g': discard result.particule(result.glob[k].els[0])
    else: result.attributs(TypeC(), result.glob[k])
  for c in result.cles.values:
    if c.genre != 'r': continue
    let v = result.cles.getOrDefault(c.renvoi)
    if v == nil or v.genre == 'r': mauvaisXsd("keyref « " & c.nom.split('|')[^1] & " » : la clé « " & c.src.at("refer") & " » n'existe pas", 2306)
    if v.champs.len != c.champs.len: mauvaisXsd("keyref « " & c.nom.split('|')[^1] & " » : " & $c.champs.len & " champs, sa clé en a " & $v.champs.len)
proc deplierInclusions*(texte: string, lire: proc(nom, depuis: string): tuple[chemin, texte: string]): string =
  ## remplace chaque <include> par le contenu du fichier ; la collection garde ainsi tout ce dont elle a besoin
  var vus: HashSet[string]
  proc un(doc: XN, depuis: string): string =
    var suite = ""
    for sc in doc.ch:
      if not sc.xsd("schema"): continue
      let u = sc.at("targetNamespace")
      for i in countdown(sc.ch.high, 0):
        let x = sc.ch[i]
        if not x.xsd("include"): continue
        if x.at("schemaLocation") == "": mauvaisXsd("<include> sans schemaLocation")
        let (ch, tx) = lire(x.at("schemaLocation"), depuis)
        sc.ch.delete i
        if not vus.containsOrIncl(u & "|" & ch):
          if vus.len > 500: mauvaisXsd("trop de fichiers inclus")
          let d = lireXml(tx)
          for y in d.ch:
            if y.k != xEl: continue
            if not y.xsd("schema"): mauvaisXsd("« " & ch & " » n'est pas un schéma", 2307)
            if not y.aAt("targetNamespace"):
              # schéma sans espace de noms : il prend celui de qui l'inclut
              if u != "":
                y.at.add XN(k: xAttr, nom: "targetNamespace", v: u, par: y)
                if not y.ns.anyIt(it.p == ""): y.ns.add ("", u)
            elif y.at("targetNamespace") != u: mauvaisXsd("« " & ch & " » a pour espace « " & y.at("targetNamespace") & " », et non « " & u & " »")
          suite = un(d, ch) & "\n" & suite
    ecrireXml(doc) & "\n" & suite
  un(lireXml(texte), "").strip
proc composants*(s: Schema): seq[tuple[genre, uri, nom: string]] =
  for k in s.glob.keys: (let q = k.split('|'); result.add ((case k[0]
    of 'e': "ELEMENT"
    of 't': (if s.glob[k].loc == "simpleType": "SIMPLE_TYPE" else: "COMPLEX_TYPE")
    of 'a': "ATTRIBUTE"
    of 'g': "MODEL_GROUP"
    else: "ATTRIBUTE_GROUP"), q[1 .. ^2].join("|"), q[^1]))

# ---------------------------------------------------------------- contrôle d'un document
proc ou(n: XN): string =
  var x = n
  while x != nil and x.k != xDoc:
    if x.k == xAttr: result = "/@*:" & x.loc & result
    else:
      var r = 1
      if x.par != nil: (for c in x.par.ch: (if c == x: break elif c.k == xEl and c.loc == x.loc: inc r))
      result = "/*:" & x.loc & "[" & $r & "]" & result
    x = x.par
  if result == "": result = "/"
proc invalide(num: int, m: string, n: XN) = raise err(num, "XML Validation: " & m & " Location: " & ou(n))
proc joue(p: Part, uri: string): bool =
  ## l'espace uri est-il permis par ce joker ?
  case p.ns
  of "##any": true
  of "##other": uri != p.uri and uri != ""
  else:
    for x in strutils.splitWhitespace(p.ns): (if x == uri or x == "##targetNamespace" and uri == p.uri or x == "##local" and uri == "": return true)
    false
type Accord = object
  s: Schema
  kids: seq[XN]
  loin: int                     ## enfant le plus éloigné atteint
  voulus: seq[string]           ## ce qui y était attendu
  decl: Table[int, Decl]        ## déclaration retenue pour chaque enfant
  jokers: Table[int, char]
proc convient(a: var Accord, d: Decl, x: XN): Decl =
  if x.loc == d.nom and x.uri == d.uri: return d
  for q in a.s.subst.getOrDefault(d.uri & "|" & d.nom): (let r = a.convient(a.s.elementGlobal(q), x); (if r != nil: return r))
proc accorder(a: var Accord, p: Part, i: int): seq[int]
proc uneFois(a: var Accord, p: Part, i: int): seq[int] =
  template attendu(m: string) =
    if i > a.loin: (a.loin = i; a.voulus = @[])
    if i == a.loin and m notin a.voulus: a.voulus.add m
  case p.k
  of pElem:
    if i < a.kids.len:
      let d = a.convient(p.el, a.kids[i])
      if d != nil: (a.decl[i] = d; return @[i + 1])
    attendu("'" & (if p.el.uri != "": p.el.uri & ":" else: "") & p.el.nom & "'")
  of pAny:
    if i < a.kids.len and p.joue(a.kids[i].uri): (a.jokers[i] = p.rigueur; return @[i + 1])
    attendu("any element")
  of pSeq:
    result = @[i]
    for q in p.l:
      var r: seq[int]
      for k in result: (for z in a.accorder(q, k): (if z notin r: r.add z))
      result = r
      if r.len == 0: return
  of pChoix:
    if p.l.len == 0: return @[i]
    for q in p.l: (for z in a.accorder(q, i): (if z notin result: result.add z))
  of pTout:
    # chaque élément au plus une fois, dans n'importe quel ordre
    var vus = newSeq[bool](p.l.len)
    var k = i
    while k < a.kids.len:
      var pris = false
      for j, q in p.l:
        if not vus[j] and q.k == pElem and (let d = a.convient(q.el, a.kids[k]); d != nil and (a.decl[k] = d; true)): (vus[j] = true; pris = true; break)
      if not pris: break
      inc k
    for j, q in p.l:
      if not vus[j] and q.mn > 0:
        if k > a.loin: (a.loin = k; a.voulus = @[])
        a.voulus.add "'" & q.el.nom & "'"
        return @[]
    if k > a.loin: (a.loin = k; a.voulus = @[])
    return @[k]
proc accorder(a: var Accord, p: Part, i: int): seq[int] =
  ## positions où l'on peut se trouver après p, en partant de i
  var front = @[i]
  var n = 0
  if p.mn == 0: result.add i
  while front.len > 0 and (p.mx < 0 or n < p.mx):
    var suite: seq[int]
    for k in front: (for z in a.uneFois(p, k): (if z notin suite: suite.add z))
    inc n
    if n >= p.mn:
      # une position déjà atteinte n'apprend plus rien
      suite = suite.filterIt(it notin result)
      result.add suite
    elif suite == front: (result.add suite; break)        # répétition vide : le minimum est atteint sans avancer
    front = suite
proc derive(a: TypeC, b: TypeC): bool = (var x = a; (while x != nil: ((if x == b: return true); x = x.base)); b != nil and b.libre)
proc deriveS(a, b: TypeS): bool = (var x = a; (while x != nil: ((if x == b: return true); x = x.base)))
# ---- clés : chaque élément qui en déclare compare les valeurs trouvées sous lui
type Niveau = Table[string, Table[string, XN]]       ## clé -> valeurs ; nœud nil : la même valeur vient de deux endroits, elle ne désigne plus rien
var pile {.threadvar.}: seq[Niveau]
proc canon(t: TypeS, v: string): string =
  ## deux valeurs égales au sens de leur type ont la même forme
  case t.k
  of gUnion:
    var x: string
    for m in t.membres: (if m.controleS(v, x): return canon(m, x))
    "s" & v
  of gListe: "l" & v.split(' ').mapIt(canon(t.elt, it)).join("\1")
  of gAtome:
    case t.prim
    of "decimal", "integer": (let p = partsDec(v); "d" & (if p.neg: "-" else: "") & p.e & "." & p.f)
    of "double": "f" & (if v in ["INF", "-INF", "NaN"]: v else: $(parseFloat(v) + 0.0))
    of "date", "dateTime", "time": t.prim & $instant(v, t.prim).v
    of "boolean": "b" & $ord(v in ["true", "1"])
    of "hexBinary": "h" & v.toUpperAscii
    of "base64Binary": "6" & v.filterIt(it notin Whitespace).join
    of "string", "Name", "NCName", "NMTOKEN", "language": "s" & v
    else: t.prim & "\2" & v
proc suivre(c: CheminC, n: XN, r: var seq[XN]) =
  var l = @[n]
  if c.desc:
    var i = 0
    while i < l.len: ((for x in l[i].ch: (if x.k == xEl: l.add x)); inc i)
  for p in c.pas:
    var q: seq[XN]
    for x in l:
      for y in (if p.attr: x.at else: x.ch):
        if y.k == (if p.attr: xAttr else: xEl) and (p.nom == "*" or y.loc == p.nom) and (p.uri == "*" or y.uri == p.uri) and y.uri != Xsi: q.add y
    l = q
  for x in l: (if x notin r: r.add x)
proc clesDe(n: XN, d: Decl) =
  proc court(c: Cle): string = "'" & c.nom.split('|')[^1] & "'"
  for tour in 0 .. 1:
    for c in d.cles:
      if (c.genre == 'r') != (tour == 1): continue
      var sel: seq[XN]
      for p in c.choix: p.suivre(n, sel)
      var t: Table[string, XN]
      for x in sel:
        var val, lu = ""
        var manque = false
        for f in c.champs:
          var l: seq[XN]
          for p in f: p.suivre(x, l)
          if l.len > 1: invalide(6970, "Identity constraint " & c.court & ": a field designates " & $l.len & " nodes.", x)
          if l.len == 0 or l[0].nul: (manque = true; continue)
          if l[0].cle == "": invalide(6970, "Identity constraint " & c.court & ": a field designates an element without a simple value.", l[0])
          if c.genre == 'k' and l[0].cle[0] == 'N': invalide(6970, "Identity constraint " & c.court & ": a key field designates a nillable element.", l[0])
          val.add l[0].cle[1 .. ^1]; val.add '\0'
          if lu != "": lu.add ", "
          lu.add (if l[0].k == xAttr: l[0].v else: texte(l[0]))
        if manque:
          if c.genre == 'k': invalide(6971, "Identity constraint " & c.court & ": a key field is missing.", x)
          continue
        if c.genre == 'r':
          var bon: XN
          if c.renvoi in pile[^1]: bon = pile[^1][c.renvoi].getOrDefault(val)
          if bon == nil: invalide(6972, "Identity constraint " & c.court & ": the value '" & lu & "' has no matching key.", x)
        else:
          if val in t: invalide(6970, "Identity constraint " & c.court & ": duplicate value '" & lu & "'.", x)
          t[val] = x
      if c.genre != 'r':
        # les valeurs venues de plus bas restent visibles, celles d'ici l'emportent
        for v, x in t: pile[^1].mgetOrPut(c.nom, initTable[string, XN]())[v] = x
proc noter(s: Schema, n: XN, t: TypeS, v: string, nillable = false) {.inline.} =
  if s.cles.len > 0: n.cle = (if nillable: "N" else: " ") & canon(t, v)
proc controlerNu(s: Schema, n: XN, d: Decl)
proc controler(s: Schema, n: XN, d: Decl) =
  if s.cles.len == 0: (s.controlerNu(n, d); return)
  pile.add Niveau()
  s.controlerNu(n, d)
  if d.cles.len > 0: clesDe(n, d)
  let q = pile.pop
  if pile.len == 0: return
  for c, t in q:
    for v, x in t:
      pile[^1].mgetOrPut(c, initTable[string, XN]()).withValue(v, y): (if y[] != x: y[] = nil)
      do: pile[^1][c][v] = x
proc controlerAttrs(s: Schema, n: XN, t: TypeC) =
  var vus = newSeq[bool](if t == nil: 0 else: t.attrs.len)
  for a in n.at:
    if a.uri == Xsi: continue
    var k = -1
    if t != nil: (for i, x in t.attrs: (if x.nom == a.loc and x.uri == a.uri: k = i))
    if k < 0:
      if t != nil and t.libre: continue
      if t != nil and t.anyAt != nil and t.anyAt.joue(a.uri):
        if t.anyAt.rigueur == 'k': continue
        let g = s.glob.getOrDefault("a|" & a.uri & "|" & a.loc)
        if g != nil: (let x = s.attribut(g); var v: string; (if not x.typ.controleS(a.v, v): invalide(6926, "Invalid simple type value: '" & a.v & "'.", a)); a.ty = x.typ.xq; s.noter(a, x.typ, v); continue)
        if t.anyAt.rigueur == 'l': continue
      invalide(6905, "Attribute '" & a.nom & "' is not permitted in this context.", a)
    let x = t.attrs[k]
    vus[k] = true
    var v: string
    if not x.typ.controleS(a.v, v): invalide(6926, "Invalid simple type value: '" & a.v & "'.", a)
    if x.fixe and comparerV(v, blanchir(x.v, x.typ.blancs), x.typ.prim) != 0: invalide(6921, "Element or attribute '" & a.nom & "' was defined as fixed, the element value has to be equal to value of 'fixed' attribute specified in definition.", a)
    a.v = v; a.ty = x.typ.xq
    s.noter(a, x.typ, v)
  if t != nil:
    for i, x in t.attrs:
      if vus[i]: continue
      if x.requis: invalide(6906, "Required attribute '" & x.nom & "' is missing.", n)
      if x.aDef and x.uri == "":
        n.at.add XN(k: xAttr, nom: x.nom, v: x.v, ty: x.typ.xq, par: n)
        s.noter(n.at[^1], x.typ, blanchir(x.v, x.typ.blancs))
proc enfants(s: Schema, n: XN) =
  ## contenu libre : ce qui est déclaré est contrôlé, le reste passe
  for c in n.ch: (if c.k == xEl: (let d = s.elementGlobal(c.uri & "|" & c.loc); (if d != nil: s.controler(c, d) else: s.enfants(c))))
proc controlerNu(s: Schema, n: XN, d: Decl) =
  if d.abstrait: invalide(6910, "Element '" & n.nom & "' is abstract.", n)
  var (st, ct) = (d.st, d.ct)
  var nul = false
  for a in n.at:
    if a.uri != Xsi: continue
    if a.loc == "nil":
      if a.v.strip notin ["true", "1", "false", "0"]: invalide(6926, "Invalid simple type value: '" & a.v & "'.", a)
      nul = a.v.strip in ["true", "1"]
      if not d.nillable: invalide(6912, "XSI:nil attribute is not allowed: element '" & n.nom & "' is not nillable.", a)
    elif a.loc == "type":
      var e: XN
      let q = (try: n.qnom(a.v.strip) except SqlErr: "|")
      let (s2, c2) = (s.simpleNomme(q), s.complexeNomme(q))
      if s2 == nil and c2 == nil: invalide(6929, "Undefined XSI type '" & a.v & "'.", n)
      if not (if c2 != nil: ct != nil and derive(c2, ct) else: st != nil and deriveS(s2, st) or ct != nil and ct.libre): invalide(6928, "XSI type '" & a.v & "' is not derived from the declared type.", n)
      (st, ct) = (s2, c2)
      discard e
  if ct != nil and ct.abstrait: invalide(6917, "Element '" & n.nom & "' may not have xsi:type of an abstract type; its type is abstract.", n)
  s.controlerAttrs(n, ct)
  let simple = (if st != nil: st elif ct != nil: ct.simple else: nil)
  if nul:
    for c in n.ch: (if c.k in {xEl, xTxt}: invalide(6914, "XSI:nil attribute requires empty content.", n))
    n.nul = true
    if simple != nil: n.ty = simple.xq
    return
  if simple != nil:
    for c in n.ch: (if c.k == xEl: invalide(6909, "Element is not allowed at this location: the type has simple content.", c))
    var t = texte(n)
    var v: string
    if t == "" and d.aDef and n.ch.len == 0: (t = d.v; n.ch.add XN(k: xTxt, v: t, par: n))
    if not simple.controleS(t, v): invalide(6926, "Invalid simple type value: '" & t & "'.", n)
    if d.fixe and comparerV(v, blanchir(d.v, simple.blancs), simple.prim) != 0: invalide(6921, "Element or attribute '" & n.nom & "' was defined as fixed, the element value has to be equal to value of 'fixed' attribute specified in definition.", n)
    if v != t and n.ch.len == 1: n.ch[0].v = v
    s.noter(n, simple, v, d.nillable)
    n.ty = simple.xq; n.tn = (if simple.nom != "": simple.nom else: "")
    return
  n.tn = ct.nom
  if ct.libre: (s.enfants(n); return)
  if not ct.mixte: (for c in n.ch: (if c.k == xTxt: invalide(6909, "Text node is not allowed at this location, the type was defined with element only content or with simple content.", n)))
  var a = Accord(s: s)
  for c in n.ch: (if c.k == xEl: a.kids.add c)
  if ct.contenu == nil:
    if a.kids.len > 0: invalide(6923, "Unexpected element(s): " & a.kids[0].nom & ".", a.kids[0])
    return
  if a.kids.len notin a.accorder(ct.contenu, 0):
    let v = a.voulus.join(", ")
    if a.loin >= a.kids.len: invalide(6908, "Invalid content. Expected element(s): " & v & ".", n)
    if v == "": invalide(6923, "Unexpected element(s): " & a.kids[min(a.loin, a.kids.high)].nom & ".", a.kids[min(a.loin, a.kids.high)])
    invalide(6965, "Invalid content. Expected element(s): " & v & ". Found: element '" & a.kids[a.loin].nom & "' instead.", a.kids[a.loin])
  for i, c in a.kids:
    if i in a.decl and (i notin a.jokers or (let x = a.convient(a.decl[i], c); x != nil)): s.controler(c, a.decl[i])
    else:
      let r = a.jokers.getOrDefault(i, 'k')
      if r == 'k': continue
      let g = s.elementGlobal(c.uri & "|" & c.loc)
      if g != nil: s.controler(c, g)
      elif r == 's': invalide(6913, "Declaration not found for element '" & c.nom & "'.", c)
      else: s.enfants(c)
proc controlerDoc*(s: Schema, doc: XN, document: bool) =
  ## contrôle, complète les valeurs par défaut et pose les types
  pile = @[]
  var n = 0
  for c in doc.ch:
    if c.k == xTxt: invalide((if document: 6901 else: 6909), (if document: "XML instance must be a document." else: "Text node is not allowed at this location, the type was defined with element only content or with simple content."), doc)
    if c.k != xEl: continue
    inc n
    let d = s.elementGlobal(c.uri & "|" & c.loc)
    if d == nil: invalide(6913, "Declaration not found for element '" & c.nom & "'.", c)
    s.controler(c, d)
  if document and n != 1: raise err(6901, "XML Validation: XML instance must be a document.")

# ---------------------------------------------------------------- collections du serveur, par identifiant d'objet
type Enreg = ref object
  texte: string
  s: Schema
var
  collections: Table[int, Enreg]
  vColl: Lock
initLock(vColl)
proc poserCollection*(id: int, texte: string) =
  withLock vColl: collections[id] = Enreg(texte: texte)
proc collectionDe*(id: int): Schema =
  {.cast(gcsafe).}:
    withLock vColl:
      let e = collections.getOrDefault(id)
      if e == nil: raise err(2306, "La collection de schémas XML de cette valeur n'existe plus.")
      if e.s == nil: e.s = compilerSchema(e.texte)
      result = e.s
proc typer(doc: XN, id: int, document: bool) {.nimcall, gcsafe.} =
  let s = collectionDe(id)
  # la résolution à la demande est terminée depuis la création ; un verrou protège les tables internes qui pourraient encore grandir
  {.cast(gcsafe).}: s.controlerDoc(doc, document)
annoter = typer
proc valider(n: XN, id: int, mode: char, typ: string): XN {.nimcall, gcsafe.} =
  ## XQuery validate : une copie contrôlée. mode : s strict, l lax, t selon le type nommé
  {.cast(gcsafe).}:
    let s = collectionDe(id)
    let doc = XN(k: xDoc)
    if n.k == xDoc: (for x in n.ch: doc.ch.add copieXml(x))
    elif n.k == xEl:
      let c = copieXml(n)
      # les préfixes déclarés plus haut restent connus (xsi:type s'en sert)
      var x = n.par
      while x != nil: ((for d in x.ns: (if not c.ns.anyIt(it.p == d.p): c.ns.add d)); x = x.par)
      doc.ch.add c
    else: raise err(6901, "XQuery [validate]: the operand must be a single element or document node.")
    for x in doc.ch: x.par = doc
    if doc.ch.countIt(it.k == xEl) != 1 or doc.ch.anyIt(it.k == xTxt): raise err(6901, "XML Validation: XML instance must be a document.")
    if mode == 's': s.controlerDoc(doc, true)
    else:
      pile = @[]
      for c in doc.ch:
        if c.k != xEl: continue
        if mode == 'l':
          let d = s.elementGlobal(c.uri & "|" & c.loc)
          if d != nil: s.controler(c, d) else: s.enfants(c)
        else:
          let d = Decl(nom: c.loc, uri: c.uri, st: s.simpleNomme(typ), ct: s.complexeNomme(typ))
          if d.st == nil and d.ct == nil: raise err(6929, "XML Validation: Undefined type '" & typ.split('|')[^1] & "'.")
          s.controler(c, d)
    numeroter(doc)
    if n.k == xDoc: return doc
    for c in doc.ch: (if c.k == xEl: (c.par = nil; return c))
validerNoeud = valider
