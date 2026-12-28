# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## XML et XQuery : arbre avec parents et espaces de noms, analyse, chemins, FLWOR, constructeurs, fonctions, et le
## langage de modification de .modify(). Ce que SQL Server accepte et que ce module ignore lève l'erreur 9303.
import std/[strutils, unicode, math, algorithm, tables, locks, atomics]
import valeurs

# ---------------------------------------------------------------- arbre
type
  XK* = enum xDoc, xEl, xAttr, xTxt, xCom, xPi
  XN* = ref object
    k*: XK
    nom*, uri*, v*: string            ## nom tel qu'écrit (préfixe compris), espace de noms, texte ou valeur
    ns*: seq[tuple[p, u: string]]     ## déclarations xmlns portées par l'élément
    at*, ch*: seq[XN]
    par* {.cursor.}: XN
    ty*, tn*: string                  ## document contrôlé par un schéma : type simple vu par XQuery (« *x » : liste), type nommé « uri|nom »
    nul*: bool                        ## xsi:nil
    cle*: string                      ## valeur comparable, quand le schéma a des clés ; précédée de N si l'élément est nillable
    doc*, ord*: int                   ## document et rang : l'ordre du document
var annoter*: proc(r: XN, coll: int, document: bool) {.nimcall, gcsafe.}       ## contrôle par une collection de schémas
var validerNoeud*: proc(n: XN, coll: int, mode: char, typ: string): XN {.nimcall, gcsafe.}      ## XQuery validate
var compteurDoc: Atomic[int]
proc neufDoc(): int = compteurDoc.fetchAdd(1) + 1
proc loc*(n: XN): string = (let i = n.nom.find(':'); if i < 0: n.nom else: n.nom[i + 1 .. ^1])
proc pref(nom: string): string = (let i = nom.find(':'); if i < 0: "" else: nom[0 ..< i])
proc numeroter*(r: XN) =
  let d = neufDoc()
  var k = 0
  proc go(n: XN) =
    n.doc = d; n.ord = k; inc k
    for a in n.at: (a.par = n; a.doc = d; a.ord = k; inc k)
    for c in n.ch: (c.par = n; go(c))
  go(r)
proc copie(n: XN): XN
proc copieXml*(n: XN): XN = copie(n)
proc copie(n: XN): XN =
  result = XN(k: n.k, nom: n.nom, uri: n.uri, v: n.v, ns: n.ns)
  for a in n.at: (let c = copie(a); c.par = result; result.at.add c)
  for x in n.ch: (let c = copie(x); c.par = result; result.ch.add c)
proc texte*(n: XN): string =
  case n.k
  of xDoc, xEl:
    if n.ch.len == 1: return texte(n.ch[0])
    for c in n.ch: (if c.k in {xEl, xTxt}: result.add texte(c))
  else: result = n.v

proc debNom(c: char): bool {.inline.} = c in Letters + {'_'} or c >= '\x80'
proc carNom(c: char): bool {.inline.} = c in Letters + Digits + {'_', '-', '.'} or c >= '\x80'
const EspXml = "http://www.w3.org/XML/1998/namespace"
type Espaces = seq[tuple[p, u: string]]
proc uriDe(e: Espaces, p: string): string =
  for i in countdown(e.high, 0): (if e[i].p == p: return e[i].u)
  if p == "xml": return EspXml
  if p != "": return "\0"
proc malXml(s: string, i: int, m: string, num = 9400) =
  var (l, c) = (1, 1)
  for k in 0 ..< min(i, s.len): (if s[k] == '\n': (inc l; c = 1) else: inc c)
  raise err(num, "XML parsing: line " & $l & ", character " & $c & ", " & m)
proc entite(s: string, i: var int, fin: int): string =
  ## i est sur « & »
  let e = s.find(';', i)
  if e < 0 or e >= fin or e - i > 12: malXml(s, i, "semicolon expected", 9411)
  let n = s[i + 1 ..< e]
  case n
  of "lt": result = "<"
  of "gt": result = ">"
  of "amp": result = "&"
  of "quot": result = "\""
  of "apos": result = "'"
  else:
    if n.len < 2 or n[0] != '#': malXml(s, i, "undeclared entity", 9448)
    var u = 0
    try: u = (if n[1] == 'x': parseHexInt(n[2 .. ^1]) else: parseInt(n[1 .. ^1])) except ValueError: malXml(s, i, "illegal xml character", 9420)
    if u == 0 or u > 0x10FFFF or u in 0xD800 .. 0xDFFF or u < 32 and u notin [9, 10, 13]: malXml(s, i, "illegal xml character", 9420)
    result = $Rune(u)
  i = e + 1
proc lireNom(s: string, i: var int): string =
  let d = i
  if i >= s.len or not debNom(s[i]): malXml(s, i, "illegal qualified name character", 9455)
  while i < s.len and (carNom(s[i]) or s[i] == ':' and i + 1 < s.len and debNom(s[i + 1])): inc i
  result = s[d ..< i]
  if result.count(':') > 1: malXml(s, d, "illegal qualified name character", 9455)
proc lireXml*(s: string, garderBlancs = false): XN =
  ## document ou fragment ; les textes faits seulement de blancs sont retirés, comme le fait SQL Server
  let racine = XN(k: xDoc)
  var pile = @[racine]
  var esp: Espaces
  var bases = @[0]
  var garde = @[garderBlancs]
  var i = 0
  var t = ""
  var signif = false            # le texte contient autre chose que des blancs, ou une référence de caractère
  template vider() =
    if t.len > 0:
      if signif or garde[^1]: pile[^1].ch.add XN(k: xTxt, v: t)
      t = ""
    signif = false
  template blancs() = (while i < s.len and s[i] in Whitespace: inc i)
  if s.startsWith("\xEF\xBB\xBF"): i = 3
  while i < s.len and s[i] in Whitespace: inc i
  if s.continuesWith("<?xml", i) and i + 5 < s.len and s[i + 5] in Whitespace:
    let e = s.find("?>", i)
    if e < 0: malXml(s, i, "unexpected end of input", 9400)
    i = e + 2
  while i < s.len:
    let c = s[i]
    if c == '&': (t.add entite(s, i, s.len); signif = true)
    elif c != '<':
      if c == '\r': (t.add '\n'; inc i; (if i < s.len and s[i] == '\n': inc i))
      else:
        if c notin Whitespace: (if c < ' ': malXml(s, i, "illegal xml character", 9420)); signif = true
        t.add c; inc i
    elif s.continuesWith("<![CDATA[", i):
      let e = s.find("]]>", i)
      if e < 0: malXml(s, i, "unexpected end of input")
      t.add s[i + 9 ..< e]; signif = true
      i = e + 3
    elif s.continuesWith("<!--", i):
      let e = s.find("-->", i + 4)
      if e < 0: malXml(s, i, "unexpected end of input")
      vider()
      pile[^1].ch.add XN(k: xCom, v: s[i + 4 ..< e])
      i = e + 3
    elif s.continuesWith("<!", i): raise err(6359, "Parsing XML with internal subset DTDs not allowed. Use CONVERT with style option 2 to enable limited internal subset DTD support.")
    elif s.continuesWith("<?", i):
      let e = s.find("?>", i)
      if e < 0: malXml(s, i, "unexpected end of input")
      vider()
      i += 2
      let n = lireNom(s, i)
      if n.toLowerAscii == "xml": malXml(s, i, "text/xmldecl not at the beginning of input", 9438)
      pile[^1].ch.add XN(k: xPi, nom: n, v: s[i ..< e].strip(trailing = false))
      i = e + 2
    elif s.continuesWith("</", i):
      vider()
      i += 2
      let d = i
      let n = lireNom(s, i)
      blancs()
      if i >= s.len or s[i] != '>': malXml(s, i, "'>' expected", 9436)
      if pile.len == 1 or pile[^1].nom != n: malXml(s, d, "end tag does not match start tag", 9436)
      inc i
      pile.setLen pile.len - 1
      esp.setLen bases.pop
      discard garde.pop
    else:
      vider()
      inc i
      let el = XN(k: xEl, nom: lireNom(s, i))
      bases.add esp.len
      garde.add garde[^1]
      var clos = false
      while true:
        let d = i
        blancs()
        if i >= s.len: malXml(s, i, "unexpected end of input")
        if s[i] == '>': (inc i; break)
        if s[i] == '/':
          if i + 1 >= s.len or s[i + 1] != '>': malXml(s, i, "'>' expected", 9436)
          i += 2; clos = true; break
        if d == i: malXml(s, i, "whitespace expected", 9413)
        let n = lireNom(s, i)
        blancs()
        if i >= s.len or s[i] != '=': malXml(s, i, "equal expected", 9410)
        inc i; blancs()
        if i >= s.len or s[i] notin {'"', '\''}: malXml(s, i, "A string literal was expected", 9413)
        let g = s[i]
        inc i
        var v = ""
        while true:
          if i >= s.len: malXml(s, i, "unexpected end of input")
          if s[i] == g: (inc i; break)
          if s[i] == '<': malXml(s, i, "illegal character in attribute value", 9421)
          if s[i] == '&': v.add entite(s, i, s.len)
          elif s[i] in Whitespace: (v.add ' '; inc i)
          else: (v.add s[i]; inc i)
        if n == "xmlns": (el.ns.add ("", v); esp.add ("", v))
        elif n.startsWith("xmlns:"): (el.ns.add (n[6 .. ^1], v); esp.add (n[6 .. ^1], v))
        else:
          for a in el.at: (if a.nom == n: malXml(s, d, "duplicate attribute", 9437))
          el.at.add XN(k: xAttr, nom: n, v: v)
          if n == "xml:space": garde[^1] = v == "preserve"
      el.uri = esp.uriDe(pref(el.nom))
      if el.uri == "\0": malXml(s, i, "undeclared prefix", 9459)
      for a in el.at:
        let p = pref(a.nom)
        a.uri = (if p == "": "" else: esp.uriDe(p))
        if a.uri == "\0": malXml(s, i, "undeclared prefix", 9459)
      pile[^1].ch.add el
      if clos: (esp.setLen bases.pop; discard garde.pop) else: pile.add el
      if pile.len > 129: raise err(6335, "XML datatype instance has too many levels of nested nodes. Maximum allowed depth is 128 levels.")
  vider()
  if pile.len > 1: malXml(s, s.len, "unexpected end of input")
  numeroter(racine)
  racine

proc ecTexte(s: string, o: var string) =
  for c in s:
    case c
    of '&': o.add "&amp;"
    of '<': o.add "&lt;"
    of '>': o.add "&gt;"
    of '\r': o.add "&#x0D;"
    else: o.add c
proc ecAttr(s: string, o: var string) =
  for c in s:
    case c
    of '&': o.add "&amp;"
    of '<': o.add "&lt;"
    of '>': o.add "&gt;"
    of '"': o.add "&quot;"
    of '\r': o.add "&#x0D;"
    of '\n': o.add "&#x0A;"
    of '\t': o.add "&#x09;"
    else: o.add c
proc ecrire(n: XN, o: var string, esp: var Espaces) =
  case n.k
  of xDoc: (for c in n.ch: ecrire(c, o, esp))
  of xTxt:
    # un texte de blancs serait perdu à la relecture : son premier caractère est écrit en référence
    if n.v.len > 0 and n.v.allCharsInSet(Whitespace): (o.add "&#x" & toHex(n.v[0].ord, 2) & ";"; ecTexte(n.v[1 .. ^1], o)) else: ecTexte(n.v, o)
  of xCom: o.add "<!--" & n.v & "-->"
  of xPi: o.add "<?" & n.nom & (if n.v == "": "" else: " " & n.v) & "?>"
  of xAttr: ecAttr(n.v, o)
  of xEl:
    let b = esp.len
    o.add '<'; o.add n.nom
    template declarer(p, u: string) =
      if esp.uriDe(p) != u:
        esp.add (p, u)
        o.add (if p == "": " xmlns=\"" else: " xmlns:" & p & "=\""); ecAttr(u, o); o.add '"'
    for x in n.ns: declarer(x.p, x.u)
    declarer(pref(n.nom), n.uri)
    for a in n.at: (let p = pref(a.nom); (if p != "" and p != "xml": declarer(p, a.uri)))
    for a in n.at: (o.add ' '; o.add a.nom; o.add "=\""; ecAttr(a.v, o); o.add '"')
    if n.ch.len == 0: o.add "/>"
    else:
      o.add '>'
      for c in n.ch: ecrire(c, o, esp)
      o.add "</"; o.add n.nom; o.add '>'
    esp.setLen b
proc ecrireXml*(n: XN): string = (var e: Espaces; ecrire(n, result, e))
proc verifierXml*(s: string, garderBlancs = false, coll = 0, document = false): string =
  let r = lireXml(s, garderBlancs)
  if coll > 0: annoter(r, coll, document)
  ecrireXml(r)    ## texte vérifié, dans sa forme normale

# ---------------------------------------------------------------- requêtes : arbre
type
  IK* = enum iNode, iStr, iUnt, iInt, iDec, iDbl, iBool
  Item* = object
    k*: IK
    n*: XN
    s*: string                        ## iStr, iUnt
    i*: int64                         ## iInt, iBool
    f*: float                         ## iDec, iDbl
  Suite* = seq[Item]
  Axe = enum aEnfant, aDesc, aDescSoi, aSoi, aParent, aAttr, aAnc, aAncSoi, aSuiv, aPrec
  TestK = enum tNom, tTout, tTexte, tCom, tPi, tElem, tAttrib, tDoc
  EK = enum eLit, eVar, eSuite, eFlwor, eQuant, eSi, eOu, eEt, eCmp, eJusqua, eCalc, eMoins, eUnion, eInter, eSauf, eInst, eCast, eCastable,
    eChemin, eRacine, ePas, eFiltre, eFn, eElem, eAttr, eTexteC, eComC, ePiC, eCtx, eExt, eSelonType, eTraite, eValide
  Clause = object
    k: char                           ## f, l, w, o
    v, at: string
    e: XE
    ord: seq[tuple[e: XE, desc, grand: bool]]
  XE = ref object
    k: EK
    s, u: string                      ## opérateur, nom, type ; espace de noms
    v: Item
    a, pr: seq[XE]                    ## opérandes ; prédicats
    cl: seq[Clause]
    axe: Axe
    te: TestK
    neg, pos: bool                    ## pos : un prédicat dépend de la position
    ns: seq[tuple[p, u: string]]
    n: int
  Requete* = ref object
    e: XE
    dml: char                         ## I insert, D delete, R replace ; '\0' : requête
    cible, avec: XE
    ou: char                          ## f as first, l as last, a after, b before
    ext*: seq[tuple[col: bool, nom: string]]      ## sql:variable et sql:column demandés
    texte: string
  Lecteur = object
    s: string
    i: int
    ns: Espaces                       ## préfixes connus ; "" : espace par défaut des éléments
    q: Requete
    vars: seq[string]
    prof: int
const
  XsUri = "http://www.w3.org/2001/XMLSchema"
  FnUri = "http://www.w3.org/2004/07/xpath-functions"
  SqlUri = "urn:schemas-microsoft-com:xml-sql"
proc refuse(p: Lecteur, quoi: string) = raise err(9303, "XQuery : " & quoi & " n'est pas pris en charge (« " & p.q.texte & " »).")
proc faute(p: Lecteur) =
  let r = p.s[min(p.i, p.s.len) .. ^1].strip
  raise err(9303, "XQuery : Syntax error near '" & (if r == "": "<eof>" else: r[0 ..< min(20, r.len)]) & "' (« " & p.q.texte & " »).")

# ---- lecture sans analyse lexicale préalable : les constructeurs mêlent XML et XQuery
proc bl(p: var Lecteur) =
  while p.i < p.s.len:
    if p.s[p.i] in Whitespace: inc p.i
    elif p.s.continuesWith("(:", p.i):
      var d = 1
      p.i += 2
      while d > 0:
        if p.i >= p.s.len: p.faute
        if p.s.continuesWith("(:", p.i): (inc d; p.i += 2)
        elif p.s.continuesWith(":)", p.i): (dec d; p.i += 2)
        else: inc p.i
    else: break
proc est(p: var Lecteur, t: string): bool = (p.bl; p.s.continuesWith(t, p.i))
proc pris(p: var Lecteur, t: string): bool = (result = p.est(t); (if result: p.i += t.len))
proc faut(p: var Lecteur, t: string) = (if not p.pris(t): p.faute)
proc motIci(p: var Lecteur, m: string): bool =
  p.bl
  p.s.continuesWith(m, p.i) and (p.i + m.len >= p.s.len or not (carNom(p.s[p.i + m.len]) or p.s[p.i + m.len] == ':' and p.i + m.len + 1 < p.s.len and p.s[p.i + m.len + 1] != ':'))
proc mot(p: var Lecteur, m: string): bool = (result = p.motIci(m); (if result: p.i += m.len))
proc mots(p: var Lecteur, l: varargs[string]): bool =
  let d = p.i
  for m in l: (if not p.mot(m): (p.i = d; return false))
  true
proc suivi(p: var Lecteur, m, t: string): bool =
  ## le mot m, suivi de t ; ne consomme rien
  let d = p.i
  result = p.mot(m) and p.est(t)
  p.i = d
proc nomQ(p: var Lecteur): string =
  p.bl
  let d = p.i
  if p.i >= p.s.len or not debNom(p.s[p.i]): p.faute
  while p.i < p.s.len and carNom(p.s[p.i]): inc p.i
  if p.i + 1 < p.s.len and p.s[p.i] == ':' and debNom(p.s[p.i + 1]):
    inc p.i
    while p.i < p.s.len and carNom(p.s[p.i]): inc p.i
  p.s[d ..< p.i]
proc espace(p: Lecteur, prefixe: string, defaut = true): string =
  if prefixe == "": return (if defaut: p.ns.uriDe("") else: "")
  result = p.ns.uriDe(prefixe)
  if result == "\0": raise err(2229, "XQuery: The name \"" & prefixe & "\" does not denote a namespace.")
proc chaine(p: var Lecteur): string =
  p.bl
  let g = p.s[p.i]
  inc p.i
  while true:
    if p.i >= p.s.len: p.faute
    if p.s[p.i] == g:
      if p.i + 1 < p.s.len and p.s[p.i + 1] == g: (result.add g; p.i += 2; continue)
      inc p.i; break
    if p.s[p.i] == '&': result.add entite(p.s, p.i, p.s.len) else: (result.add p.s[p.i]; inc p.i)
proc chaineIci(p: var Lecteur): bool = p.est("\"") or p.est("'")

proc xStr*(s: string): Item = Item(k: iStr, s: s)
proc xInt*(i: int64): Item = Item(k: iInt, i: i)
proc xBool*(b: bool): Item = Item(k: iBool, i: b.int64)
proc xDec*(f: float): Item = Item(k: iDec, f: f)
proc xDbl*(f: float): Item = Item(k: iDbl, f: f)

proc seqE(p: var Lecteur): XE
proc un(p: var Lecteur): XE
proc element(p: var Lecteur): XE
proc blocExpr(p: var Lecteur): XE = (p.faut("{"); result = (if p.est("}"): XE(k: eSuite) else: p.seqE); p.faut("}"))
proc dependPosition(e: XE): bool =
  ## la valeur de ce prédicat est-elle un numéro, ou emploie-t-elle position() ou last() ?
  proc parle(e: XE): bool =
    if e == nil: return false
    if e.k == eFn and e.s in ["position", "last"]: return true
    for x in e.a: (if parle(x): return true)
    for c in e.cl: (if parle(c.e): return true)
    false
  if parle(e): return true
  case e.k
  of eCmp, eEt, eOu, eQuant: false
  of ePas: false
  of eChemin: false
  of eFn: e.s notin ["not", "contains", "starts-with", "ends-with", "empty", "exists", "true", "false", "boolean"]
  else: true
proc predicats(p: var Lecteur, e: XE) =
  while p.pris("["):
    let q = p.seqE
    p.faut("]")
    if q.dependPosition: e.pos = true
    e.pr.add q
proc testDe(p: var Lecteur, e: XE) =
  ## test de nœud : nom, *, p:*, *:n, text(), node(), comment(), processing-instruction(), element(), attribute()
  if p.pris("*"):
    if p.i < p.s.len and p.s[p.i] == ':': (inc p.i; e.te = tNom; e.s = p.nomQ; e.u = "*")
    else: (e.te = tNom; e.s = "*"; e.u = "*")
    return
  let n = p.nomQ
  if p.i + 1 < p.s.len and p.s[p.i] == ':' and p.s[p.i + 1] == '*': (p.i += 2; e.te = tNom; e.s = "*"; e.u = p.espace(n); return)
  if p.est("(") and n in ["text", "node", "comment", "processing-instruction", "element", "attribute", "document-node"]:
    p.faut("(")
    e.te = (case n
      of "text": tTexte
      of "node": tTout
      of "comment": tCom
      of "element": tElem
      of "attribute": tAttrib
      of "document-node": tDoc
      else: tPi)
    if not p.est(")"):
      if p.pris("*"): discard
      elif p.chaineIci: e.s = p.chaine
      else: (let q = p.nomQ; e.s = q; e.te = (if e.te in {tElem, tAttrib}: tNom else: e.te); e.u = p.espace(pref(q), e.te != tAttrib); (let i = e.s.find(':'); (if i >= 0: e.s = e.s[i + 1 .. ^1])))
    p.faut(")")
    return
  e.te = tNom
  e.u = p.espace(pref(n), e.axe != aAttr)
  let i = n.find(':')
  e.s = (if i < 0: n else: n[i + 1 .. ^1])
proc fonctionConnue(n: string): bool = n in ["data", "string", "number", "count", "sum", "avg", "min", "max", "empty", "exists", "distinct-values", "contains", "starts-with",
  "ends-with", "concat", "substring", "string-length", "upper-case", "lower-case", "normalize-space", "translate", "substring-before", "substring-after", "string-join",
  "round", "floor", "ceiling", "abs", "true", "false", "not", "boolean", "position", "last", "local-name", "name", "namespace-uri", "reverse", "zero-or-one", "exactly-one",
  "one-or-more", "subsequence", "index-of", "insert-before", "remove", "root"]
const TypesXs = ["string", "boolean", "decimal", "integer", "int", "long", "short", "byte", "unsignedInt", "unsignedByte", "unsignedShort", "nonNegativeInteger", "positiveInteger", "double", "float", "date", "dateTime", "time", "untypedAtomic", "anyURI", "token", "normalizedString"]
proc typeXs(p: var Lecteur): string =
  let n = p.nomQ
  if p.espace(pref(n)) != XsUri and pref(n) != "xdt": p.refuse("le type " & n)
  result = n[n.find(':') + 1 .. ^1]
  if result notin TypesXs and result != "anyAtomicType": p.refuse("le type " & n)
proc appel(p: var Lecteur, n: string): XE =
  ## n( … ) ; la parenthèse n'est pas encore lue
  let pr = pref(n)
  let l = n[n.find(':') + 1 .. ^1]
  p.faut("(")
  var a: seq[XE]
  if not p.est(")"):
    while true:
      a.add p.un
      if not p.pris(","): break
  p.faut(")")
  let u = (if pr == "": FnUri elif pr == "sql": (let z = p.ns.uriDe("sql"); (if z == "\0": SqlUri else: z)) else: p.espace(pr))
  if u == SqlUri:
    if l notin ["variable", "column"] or a.len != 1 or a[0].k != eLit or a[0].v.k != iStr: p.faute
    let x = (l == "column", a[0].v.s)
    var k = p.q.ext.find(x)
    if k < 0: (k = p.q.ext.len; p.q.ext.add x)
    return XE(k: eExt, n: k)
  if u == XsUri:
    if a.len != 1 or l notin TypesXs: p.refuse("la fonction " & n)
    return XE(k: eCast, s: l, a: a, neg: true)
  if u != FnUri or not fonctionConnue(l): raise err(2395, "XQuery: There is no function '{" & u & "}:" & l & "()'")
  let (mn, mx) = (case l
    of "true", "false", "position", "last": (0, 0)
    of "string", "number", "string-length", "normalize-space", "local-name", "name", "namespace-uri", "root", "data": (0, 1)
    of "contains", "starts-with", "ends-with", "substring-before", "substring-after", "index-of", "remove": (2, 2)
    of "string-join": (1, 2)
    of "substring", "subsequence": (2, 3)
    of "translate", "insert-before": (3, 3)
    of "concat": (2, 999)
    else: (1, 1))
  if a.len < mn or a.len > mx: raise err(2230, "XQuery: The function '" & l & "()' expects " & (if mn == mx: $mn else: $mn & " to " & $mx) & " argument(s).")
  XE(k: eFn, s: l, a: a)
proc primaire(p: var Lecteur): XE =
  p.bl
  if p.i >= p.s.len: p.faute
  let c = p.s[p.i]
  if c in {'"', '\''}: return XE(k: eLit, v: xStr(p.chaine))
  if c in Digits or c == '.' and p.i + 1 < p.s.len and p.s[p.i + 1] in Digits:
    let d = p.i
    while p.i < p.s.len and p.s[p.i] in Digits: inc p.i
    var k = iInt
    if p.i < p.s.len and p.s[p.i] == '.': (k = iDec; inc p.i; (while p.i < p.s.len and p.s[p.i] in Digits: inc p.i))
    if p.i < p.s.len and p.s[p.i] in {'e', 'E'}:
      k = iDbl; inc p.i
      if p.i < p.s.len and p.s[p.i] in {'+', '-'}: inc p.i
      while p.i < p.s.len and p.s[p.i] in Digits: inc p.i
    let t = p.s[d ..< p.i]
    try: return XE(k: eLit, v: (if k == iInt: xInt(parseBiggestInt(t)) else: Item(k: k, f: parseFloat(t)))) except ValueError: p.faute
  if c == '$':
    inc p.i
    let n = p.nomQ
    if n notin p.vars: raise err(2373, "XQuery: Variable '$" & n & "' was not found in the scope in which it was referenced.")
    return XE(k: eVar, s: n)
  if c == '(':
    inc p.i
    if p.pris(")"): return XE(k: eSuite)
    result = p.seqE
    p.faut(")")
    return XE(k: eSuite, a: @[result])
  if c == '.' and not p.s.continuesWith("..", p.i): (inc p.i; return XE(k: eCtx))
  if c == '<': return p.element
  let d = p.i
  let n = p.nomQ
  if n in ["element", "attribute"] and not p.est("("):
    # constructeur calculé
    let e = XE(k: (if n == "element": eElem else: eAttr))
    if p.est("{"): e.a.add p.blocExpr
    else:
      e.s = p.nomQ
      e.u = p.espace(pref(e.s), n == "element")
      e.a.add nil
    p.faut("{")
    if not p.est("}"): e.a.add p.seqE
    p.faut("}")
    e.neg = true             # calculé
    return e
  if n in ["text", "comment"] and p.est("{"): (let q = p.blocExpr; return XE(k: (if n == "text": eTexteC else: eComC), a: @[q]))
  if n in ["ordered", "unordered"] and p.est("{"): return p.blocExpr
  if n == "document" and p.est("{"): p.refuse(n)
  if n == "validate" and not p.est("("):
    result = XE(k: eValide, s: "s")
    if p.mot("lax"): result.s = "l"
    elif p.mot("type"): (result.s = "t"; let q = p.nomQ; result.u = p.espace(pref(q)) & "|" & q[q.find(':') + 1 .. ^1])
    else: discard p.mot("strict")
    result.a.add p.blocExpr
    return
  if p.est("("): return p.appel(n)
  p.i = d
  p.faute
proc pas(p: var Lecteur): XE =
  ## un pas de chemin, ou une expression primaire avec ses prédicats
  p.bl
  if p.pris(".."): (result = XE(k: ePas, axe: aParent, te: tTout); p.predicats(result); return)
  if p.pris("@"): (result = XE(k: ePas, axe: aAttr); p.testDe(result); p.predicats(result); return)
  let d = p.i
  if p.i < p.s.len and (debNom(p.s[p.i]) or p.s[p.i] == '*'):
    if p.s[p.i] == '*': (result = XE(k: ePas, axe: aEnfant); p.testDe(result); p.predicats(result); return)
    let n = p.nomQ
    if p.pris("::"):
      result = XE(k: ePas, axe: (case n
        of "child": aEnfant
        of "descendant": aDesc
        of "descendant-or-self": aDescSoi
        of "self": aSoi
        of "parent": aParent
        of "attribute": aAttr
        of "ancestor": aAnc
        of "ancestor-or-self": aAncSoi
        of "following-sibling": aSuiv
        of "preceding-sibling": aPrec
        else: (p.refuse("l'axe " & n); aEnfant)))
      p.testDe(result); p.predicats(result); return
    let kt = n in ["text", "node", "comment", "processing-instruction", "element", "attribute", "document-node"] and p.est("(")
    let calcule = n in ["element", "attribute"] and not p.est("(") and (p.est("{") or (block:
      let e = p.i
      p.bl
      let r = p.i < p.s.len and debNom(p.s[p.i]) and (discard p.nomQ; p.est("{"))
      p.i = e
      r)) or n in ["text", "comment", "document", "ordered", "unordered", "validate"] and p.est("{") or
      n == "validate" and (p.suivi("lax", "{") or p.suivi("strict", "{") or p.motIci("type"))
    let fn = p.est("(") and not kt
    p.i = d
    if not fn and not calcule:
      result = XE(k: ePas, axe: aEnfant)
      p.testDe(result)
      if result.te == tAttrib: result.axe = aAttr
      p.predicats(result)
      return
  result = p.primaire
  if p.est("["):
    result = XE(k: eFiltre, a: @[result])
    p.predicats(result)
proc chemin(p: var Lecteur): XE =
  p.bl
  let dd = XE(k: ePas, axe: aDescSoi, te: tTout)
  if p.est("//"): (p.i += 2; result = XE(k: eChemin, a: @[XE(k: eRacine), dd, p.pas]))
  elif p.est("/"):
    inc p.i
    p.bl
    if p.i >= p.s.len or not (debNom(p.s[p.i]) or p.s[p.i] in {'@', '*', '.', '(', '$'}): return XE(k: eRacine)
    result = XE(k: eChemin, a: @[XE(k: eRacine), p.pas])
  else:
    result = p.pas
    if not p.est("/"): return
    result = XE(k: eChemin, a: @[result])
  while p.est("/"):
    if p.est("//"): (p.i += 2; result.a.add XE(k: ePas, axe: aDescSoi, te: tTout)) else: inc p.i
    result.a.add p.pas
  # « //x » : un seul parcours suffit quand aucun prédicat ne compte les positions
  var l: seq[XE]
  for x in result.a:
    if l.len > 0 and l[^1].k == ePas and l[^1].axe == aDescSoi and l[^1].te == tTout and l[^1].pr.len == 0 and x.k == ePas and x.axe == aEnfant and not x.pos: (x.axe = aDesc; l[^1] = x)
    else: l.add x
  result.a = l
proc unaire(p: var Lecteur): XE =
  inc p.prof
  defer: dec p.prof
  if p.prof > 100: raise err(9303, "XQuery : expression trop imbriquée.")
  if p.pris("-"): return XE(k: eMoins, a: @[p.unaire])
  if p.pris("+"): return p.unaire
  p.chemin
proc typeSuite(p: var Lecteur): XE =
  ## type d'« instance of » : s = type, u = occurrence
  result = XE(k: eInst)
  p.bl
  let d = p.i
  let n = p.nomQ
  if n == "empty" and p.pris("("): (p.faut(")"); result.s = "empty"; return)
  if p.est("("):
    p.faut("(")
    if not p.est(")") and n in ["element", "attribute", "schema-element", "schema-attribute"]:
      # nom, puis type s'il y en a un
      if p.pris("*"): result.pr.add XE(s: "*", u: "*")
      else: (let q = p.nomQ; result.pr.add XE(s: q[q.find(':') + 1 .. ^1], u: p.espace(pref(q), n.endsWith("element"))))
      if p.pris(","): (let q = p.nomQ; result.pr.add XE(s: q[q.find(':') + 1 .. ^1], u: p.espace(pref(q))); discard p.pris("?"))
    if not p.est(")"): p.refuse("le type " & n & "(…)")
    p.faut(")")
    if n notin ["element", "attribute", "text", "node", "comment", "item", "processing-instruction", "document-node", "schema-element", "schema-attribute"]: p.refuse("le type " & n & "()")
    result.s = n.replace("schema-", "") & "()"
  else: (p.i = d; result.s = p.typeXs)
  for o in ["?", "*", "+"]: (if p.i < p.s.len and p.s[p.i] == o[0]: (inc p.i; result.u = o; break))
proc conversion(p: var Lecteur): XE =
  result = p.unaire
  while true:
    if p.mots("cast", "as"): (result = XE(k: eCast, a: @[result]); result.s = p.typeXs; result.neg = p.i < p.s.len and p.s[p.i] == '?'; (if result.neg: inc p.i))
    elif p.mots("castable", "as"): (result = XE(k: eCastable, a: @[result]); result.s = p.typeXs; (if p.i < p.s.len and p.s[p.i] == '?': (inc p.i; result.neg = true)))
    elif p.mots("treat", "as"): (let t = p.typeSuite; t.k = eTraite; t.a = @[result]; result = t)
    elif p.mots("instance", "of"): (let t = p.typeSuite; t.a = @[result]; result = t)
    else: break
proc union(p: var Lecteur): XE =
  result = p.conversion
  while true:
    if p.mot("intersect"): result = XE(k: eInter, a: @[result, p.conversion])
    elif p.mot("except"): result = XE(k: eSauf, a: @[result, p.conversion])
    elif p.mot("union") or p.pris("|"): result = XE(k: eUnion, a: @[result, p.conversion])
    else: break
proc produit(p: var Lecteur): XE =
  result = p.union
  while true:
    if p.pris("*"): result = XE(k: eCalc, s: "*", a: @[result, p.union])
    elif p.mot("div"): result = XE(k: eCalc, s: "div", a: @[result, p.union])
    elif p.mot("idiv"): result = XE(k: eCalc, s: "idiv", a: @[result, p.union])
    elif p.mot("mod"): result = XE(k: eCalc, s: "mod", a: @[result, p.union])
    else: break
proc somme(p: var Lecteur): XE =
  result = p.produit
  while true:
    if p.pris("+"): result = XE(k: eCalc, s: "+", a: @[result, p.produit])
    elif p.pris("-"): result = XE(k: eCalc, s: "-", a: @[result, p.produit])
    else: break
proc plage(p: var Lecteur): XE =
  result = p.somme
  if p.mot("to"): result = XE(k: eJusqua, a: @[result, p.somme])
proc comparaison(p: var Lecteur): XE =
  result = p.plage
  for o in ["<<", ">>", "!=", "<=", ">=", "=", "<", ">"]:
    if p.pris(o): return XE(k: eCmp, s: o, a: @[result, p.plage])
  for o in ["eq", "ne", "lt", "le", "gt", "ge", "is"]:
    if p.mot(o): return XE(k: eCmp, s: o, a: @[result, p.plage])
proc et(p: var Lecteur): XE =
  result = p.comparaison
  while p.mot("and"): result = XE(k: eEt, a: @[result, p.comparaison])
proc flwor(p: var Lecteur): XE =
  result = XE(k: eFlwor)
  let base = p.vars.len
  while true:
    if p.suivi("for", "$"):
      discard p.mot("for")
      while true:
        p.faut("$")
        var c = Clause(k: 'f', v: p.nomQ)
        if p.mot("as"): discard p.typeSuite
        if p.mot("at"): (p.faut("$"); c.at = p.nomQ)
        if not p.mot("in"): p.faute
        c.e = p.un
        p.vars.add c.v
        if c.at != "": p.vars.add c.at
        result.cl.add c
        if not p.pris(","): break
    elif p.suivi("let", "$"):
      discard p.mot("let")
      while true:
        p.faut("$")
        var c = Clause(k: 'l', v: p.nomQ)
        if p.mot("as"): discard p.typeSuite
        p.faut(":=")
        c.e = p.un
        p.vars.add c.v
        result.cl.add c
        if not p.pris(","): break
    else: break
  if p.mot("where"): result.cl.add Clause(k: 'w', e: p.un)
  discard p.mot("stable")
  if p.mots("order", "by"):
    var c = Clause(k: 'o')
    while true:
      let e = p.un
      let d = p.mot("descending")
      if not d: discard p.mot("ascending")
      var g = false
      if p.mot("empty"): (g = p.mot("greatest"); (if not g and not p.mot("least"): p.faute))
      c.ord.add (e, d, g)
      if not p.pris(","): break
    result.cl.add c
  if not p.mot("return"): p.faute
  result.a = @[p.un]
  p.vars.setLen base
proc un(p: var Lecteur): XE =
  inc p.prof
  defer: dec p.prof
  if p.prof > 100: raise err(9303, "XQuery : expression trop imbriquée.")
  if p.suivi("for", "$") or p.suivi("let", "$"): return p.flwor
  if p.suivi("some", "$") or p.suivi("every", "$"):
    result = XE(k: eQuant, neg: p.mot("every"))
    if not result.neg: discard p.mot("some")
    let base = p.vars.len
    while true:
      p.faut("$")
      var c = Clause(k: 'f', v: p.nomQ)
      if not p.mot("in"): p.faute
      c.e = p.un
      p.vars.add c.v
      result.cl.add c
      if not p.pris(","): break
    if not p.mot("satisfies"): p.faute
    result.a = @[p.un]
    p.vars.setLen base
    return
  if p.suivi("typeswitch", "("):
    discard p.mot("typeswitch")
    p.faut("("); result = XE(k: eSelonType, a: @[p.seqE]); p.faut(")")
    while true:
      let cas = p.mot("case")
      if not cas and not p.mot("default"): p.faute
      var c = Clause(k: 't')
      let base = p.vars.len
      if p.pris("$"):
        c.v = p.nomQ
        if cas and not p.mot("as"): p.faute
      result.pr.add (if cas: p.typeSuite else: nil)
      if not p.mot("return"): p.faute
      if c.v != "": p.vars.add c.v
      c.e = p.un
      p.vars.setLen base
      result.cl.add c
      if not cas: break
    if result.cl.len < 2: p.faute
    return
  if p.suivi("if", "("):
    discard p.mot("if")
    p.faut("("); let c = p.seqE; p.faut(")")
    if not p.mot("then"): p.faute
    let o = p.un
    if not p.mot("else"): p.faute
    return XE(k: eSi, a: @[c, o, p.un])
  result = p.et
  while p.mot("or"): result = XE(k: eOu, a: @[result, p.et])
proc seqE(p: var Lecteur): XE =
  result = p.un
  if p.est(","):
    result = XE(k: eSuite, a: @[result])
    while p.pris(","): result.a.add p.un
proc element(p: var Lecteur): XE =
  ## constructeur direct : <a b="{…}">texte{…}</a>
  let s = p.s
  inc p.prof
  defer: dec p.prof
  if p.prof > 100: raise err(9303, "XQuery : expression trop imbriquée.")
  if s.continuesWith("<!--", p.i):
    let e = s.find("-->", p.i)
    if e < 0: p.faute
    result = XE(k: eComC, s: s[p.i + 4 ..< e]); p.i = e + 3; return
  if s.continuesWith("<?", p.i):
    let e = s.find("?>", p.i)
    if e < 0: p.faute
    p.i += 2
    let n = p.nomQ
    result = XE(k: ePiC, u: n, s: s[p.i ..< e].strip); p.i = e + 2; return
  inc p.i
  if p.i >= s.len or not debNom(s[p.i]): p.faute
  result = XE(k: eElem, s: p.nomQ)
  let base = p.ns.len
  template blancs() = (while p.i < s.len and s[p.i] in Whitespace: inc p.i)
  var ats: seq[tuple[n: string, d, f: int]]
  var clos = false
  while true:
    blancs()
    if p.i >= s.len: p.faute
    if s[p.i] == '>': (inc p.i; break)
    if s.continuesWith("/>", p.i): (p.i += 2; clos = true; break)
    var n = ""
    while p.i < s.len and (carNom(s[p.i]) or s[p.i] == ':'): (n.add s[p.i]; inc p.i)
    blancs()
    if n == "" or p.i >= s.len or s[p.i] != '=': p.faute
    inc p.i; blancs()
    if p.i >= s.len or s[p.i] notin {'"', '\''}: p.faute
    let g = s[p.i]
    inc p.i
    let d = p.i
    var acc = 0
    while p.i < s.len and (s[p.i] != g or acc > 0):         # les guillemets d'une expression {…} ne ferment pas l'attribut
      if s[p.i] == '{': (if acc == 0 and p.i + 1 < s.len and s[p.i + 1] == '{': inc p.i else: inc acc)
      elif s[p.i] == '}' and acc > 0: dec acc
      inc p.i
    if p.i >= s.len: p.faute
    if n == "xmlns" or n.startsWith("xmlns:"):
      let q = (if n == "xmlns": "" else: n[6 .. ^1])
      result.ns.add (q, s[d ..< p.i]); p.ns.add (q, s[d ..< p.i])
    else: ats.add (n, d, p.i)
    inc p.i
  result.u = p.espace(pref(result.s))
  result.a.add nil
  let apres = p.i
  proc contenu(p: var Lecteur, fin: int, texteSeul: bool): seq[XE] =
    ## texte et expressions entre p.i et fin ; pour un élément, s'arrête à sa balise fermante
    var t = ""
    var signif = false
    template vider() =
      if t != "" and (signif or texteSeul): result.add XE(k: eTexteC, s: t)
      t = ""; signif = false
    while true:
      if p.i >= fin: (if texteSeul: break else: p.faute)
      let c = p.s[p.i]
      if p.s.continuesWith("{{", p.i): (t.add '{'; signif = true; p.i += 2)
      elif p.s.continuesWith("}}", p.i): (t.add '}'; signif = true; p.i += 2)
      elif c == '{': (vider(); let q = p.blocExpr; result.add XE(k: eSuite, a: @[q]))
      elif c == '&': (t.add entite(p.s, p.i, p.s.len); signif = true)
      elif c == '<' and not texteSeul:
        if p.s.continuesWith("</", p.i): (vider(); break)
        if p.s.continuesWith("<![CDATA[", p.i):
          let e = p.s.find("]]>", p.i)
          if e < 0: p.faute
          t.add p.s[p.i + 9 ..< e]; signif = true; p.i = e + 3
        else: (vider(); result.add p.element)
      else: (t.add c; (if c notin Whitespace: signif = true); inc p.i)
    vider()
  for (n, d, f) in ats:
    p.i = d
    result.a.add XE(k: eAttr, s: n, u: p.espace(pref(n), false), a: @[XE(nil)] & p.contenu(f, true))
  p.i = apres
  if not clos:
    result.a.add p.contenu(s.len, false)
    p.i += 2
    if p.nomQ != result.s: p.faute
    blancs()
    if p.i >= s.len or s[p.i] != '>': p.faute
    inc p.i
  p.ns.setLen base

proc analyserXq*(texte: string, esp: seq[tuple[p, u: string]] = @[], dml = false): Requete =
  result = Requete(texte: (if texte.len > 200: texte[0 .. 199] & "…" else: texte))
  var p = Lecteur(s: texte, q: result)
  p.ns = @[("xs", XsUri), ("fn", FnUri), ("xdt", "http://www.w3.org/2004/07/xpath-datatypes"), ("sql", SqlUri), ("xsi", "http://www.w3.org/2001/XMLSchema-instance")]
  p.ns.add esp
  while true:
    if p.mots("declare", "namespace") or p.mots("import", "schema"):
      let n = p.nomQ
      p.faut("=")
      p.ns.add (n, p.chaine)
    elif p.mots("declare", "default", "element", "namespace") or p.mots("declare", "default", "namespace") : p.ns.add ("", p.chaine)
    elif p.motIci("declare"): p.refuse("cette déclaration")
    else: break
    discard p.pris(";")
  if dml:
    if p.mot("insert"):
      result.dml = 'I'
      discard p.mot("node") or p.mot("nodes")
      result.avec = p.un
      if p.est(","): p.faute
      if p.mots("as", "first"): result.ou = 'f'
      elif p.mots("as", "last"): result.ou = 'l'
      if result.ou != '\0' or p.motIci("into"): (if not p.mot("into"): p.faute); (if result.ou == '\0': result.ou = 'l')
      elif p.mot("after"): result.ou = 'a'
      elif p.mot("before"): result.ou = 'b'
      else: p.faute
      result.cible = p.un
    elif p.mot("delete"):
      result.dml = 'D'
      result.cible = p.un
    elif p.mots("replace", "value", "of"):
      result.dml = 'R'
      result.cible = p.un
      if not p.mot("with"): p.faute
      result.avec = p.un
    else: raise err(2207, "XQuery [modify()]: Only XML DML statements (insert, delete, replace value of) are allowed.")
  else:
    if p.motIci("insert") or p.suivi("delete", "/") or p.mots("replace", "value"): raise err(2207, "XQuery: XML DML statements are only allowed in modify().")
    result.e = p.seqE
  p.bl
  if p.i < p.s.len: p.faute

# ---------------------------------------------------------------- évaluation
type Ev = object
  ctx: Item
  aCtx: bool
  pos, nb: int
  vars: seq[tuple[n: string, v: Suite]]
  ext: seq[Suite]
  coll: int                   ## collection de schémas du XML interrogé ; 0 : aucune
  garde: seq[XN]              ## racines construites pendant la requête : leurs nœuds ne tiennent leurs parents que par là
proc ev(v: var Ev, e: XE): Suite
proc convertir(x0: Item, t: string): Item
proc sansContexte(): Suite = raise err(2226, "XQuery: no context item.")
proc ecNombre(f: float): string =
  if f != f: return "NaN"
  if abs(f) == Inf: return (if f > 0: "INF" else: "-INF")
  if f == trunc(f) and abs(f) < 1e15: return $f.int64
  result = formatFloat(f, ffDefault, 15)
  if 'e' notin result and '.' in result: result = result.strip(leading = false, chars = {'0'}).strip(leading = false, chars = {'.'})
proc enTexte*(x: Item): string =
  case x.k
  of iNode: texte(x.n)
  of iStr, iUnt: x.s
  of iInt: $x.i
  of iDec, iDbl: ecNombre(x.f)
  of iBool: (if x.i != 0: "true" else: "false")
proc atome(x: Item): Item =
  if x.k != iNode: return x
  if x.n.k in {xCom, xPi}: return xStr(x.n.v)
  result = Item(k: iUnt, s: texte(x.n))
  if x.n.ty != "" and not x.n.nul and x.n.ty[0] != '*': result = convertir(result, x.n.ty)      # la valeur a déjà été contrôlée
proc atomes(s: Suite): Suite =
  for x in s:
    if x.k == iNode and x.n.ty != "":
      if x.n.nul: continue
      if x.n.ty[0] == '*': (for m in strutils.splitWhitespace(texte(x.n)): result.add convertir(Item(k: iUnt, s: m), x.n.ty[1 .. ^1])); continue
    result.add atome(x)
proc enNombre(x: Item): float =
  ## NaN si ce n'est pas un nombre
  case x.k
  of iInt, iBool: x.i.float
  of iDec, iDbl: x.f
  else:
    let t = enTexte(x).strip
    if t == "INF": Inf elif t == "-INF": -Inf
    elif t.len == 0 or t[0] notin Digits + {'+', '-', '.'} or not t.allCharsInSet(Digits + {'+', '-', '.', 'e', 'E'}): NaN
    else: (try: parseFloat(t) except ValueError: NaN)
proc vrai(s: Suite): bool =
  if s.len == 0: return false
  let x = s[0]
  case x.k
  of iNode: true
  of iBool, iInt: x.i != 0
  of iDec, iDbl: x.f != 0 and x.f == x.f
  else: x.s != ""
proc seul(s: Suite, quoi: string): Item =
  if s.len != 1: raise err(2389, "XQuery: '" & quoi & "' requires a singleton (or empty sequence), found " & $s.len & " items.")
  s[0]
proc comparer(a0, b0: Item, op: string): bool =
  let (a, b) = (atome(a0), atome(b0))
  var c: int
  const Nb = {iInt, iDec, iDbl}
  if a.k in Nb or b.k in Nb:
    if a.k == iInt and b.k == iInt: c = cmp(a.i, b.i)
    else:
      if a.k == iStr or b.k == iStr: raise err(2234, "XQuery: The operator \"" & op & "\" cannot be applied to \"xs:string\" and numeric operands.")
      let (x, y) = (enNombre(a), enNombre(b))
      if x != x or y != y: return op == "!=" and (a.k != iUnt and b.k != iUnt)
      c = cmp(x, y)
  elif a.k == iBool or b.k == iBool:
    proc bo(x: Item): int = (if x.k == iBool: x.i.int elif x.s.strip in ["true", "1"]: 1 elif x.s.strip in ["false", "0"]: 0 else: -1)
    let (x, y) = (bo(a), bo(b))
    if x < 0 or y < 0: return false
    c = cmp(x, y)
  else: c = cmp(a.s, b.s)
  case op
  of "=", "eq": c == 0
  of "!=", "ne": c != 0
  of "<", "lt": c < 0
  of ">", "gt": c > 0
  of "<=", "le": c <= 0
  else: c >= 0
proc avant(a, b: XN): bool = a.doc < b.doc or a.doc == b.doc and a.ord < b.ord
proc trier(s: var Suite) =
  ## ordre du document, sans doublon
  var bon = true
  for i in 1 ..< s.len: (if not avant(s[i - 1].n, s[i].n): (bon = false; break))
  if bon: return
  s.sort(proc(a, b: Item): int = (if avant(a.n, b.n): -1 elif avant(b.n, a.n): 1 else: 0))
  var k = 0
  for i in 0 ..< s.len: (if i == 0 or s[i].n != s[k - 1].n: (s[k] = s[i]; inc k))
  s.setLen k
proc noeuds(s: Suite): bool = (for x in s: (if x.k != iNode: return false)); true
proc va(e: XE, n: XN): bool =
  case e.te
  of tTout: true
  of tTexte: n.k == xTxt
  of tCom: n.k == xCom
  of tPi: n.k == xPi and (e.s == "" or n.nom == e.s)
  of tElem: n.k == xEl
  of tAttrib: n.k == xAttr
  of tDoc: n.k == xDoc
  of tNom: n.k == (if e.axe == aAttr: xAttr else: xEl) and (e.s == "*" or n.loc == e.s) and (e.u == "*" or n.uri == e.u)
proc filtrer(v: var Ev, s: Suite, pr: seq[XE]): Suite =
  result = s
  for q in pr:
    if q.k == eLit and q.v.k == iInt: (result = (if q.v.i in 1 .. result.len: @[result[q.v.i.int - 1]] else: @[]); continue)
    var r: Suite
    let (c0, a0, p0, n0) = (v.ctx, v.aCtx, v.pos, v.nb)
    v.aCtx = true
    v.nb = result.len
    for i, x in result:
      v.ctx = x; v.pos = i + 1
      let t = v.ev(q)
      if (if t.len == 1 and t[0].k in {iInt, iDec, iDbl}: enNombre(t[0]) == float(i + 1) else: vrai(t)): r.add x
    v.ctx = c0; v.aCtx = a0; v.pos = p0; v.nb = n0
    result = r
proc unPas(v: var Ev, e: XE, n: XN): Suite =
  var r: Suite
  template essai(x: XN) = (if e.va(x): r.add Item(k: iNode, n: x))
  proc desc(n: XN) =
    for c in n.ch: (essai(c); (if c.k == xEl: desc(c)))
  case e.axe
  of aEnfant: (for c in n.ch: essai(c))
  of aDesc: desc(n)
  of aDescSoi: (essai(n); desc(n))
  of aSoi: essai(n)
  of aParent: (if n.par != nil: essai(n.par))
  of aAttr: (for a in n.at: essai(a))
  of aAnc, aAncSoi:
    var x = (if e.axe == aAnc: n.par else: n)
    while x != nil: (essai(x); x = x.par)
  of aSuiv, aPrec:
    if n.par != nil and n.k != xAttr:
      let i = n.par.ch.find(n)
      if e.axe == aSuiv: (for j in i + 1 ..< n.par.ch.len: essai(n.par.ch[j]))
      else: (for j in countdown(i - 1, 0): essai(n.par.ch[j]))
  if e.pr.len > 0: v.filtrer(r, e.pr) else: r
proc convertir(x0: Item, t: string): Item =
  ## vers un type xs: ; lève 9308 si la valeur ne convient pas
  let x = atome(x0)
  proc non() = raise err(2370, "XQuery: cannot convert '" & enTexte(x) & "' to xs:" & t & ".")
  case t
  of "string", "anyURI", "token", "normalizedString": xStr(enTexte(x))
  of "untypedAtomic", "anyAtomicType": Item(k: iUnt, s: enTexte(x))
  of "boolean":
    if x.k == iBool: x
    elif x.k in {iInt, iDec, iDbl}: xBool(enNombre(x) != 0)
    else:
      let s = x.s.strip
      if s notin ["true", "false", "1", "0"]: non()
      xBool(s in ["true", "1"])
  of "double", "float", "decimal":
    let f = enNombre(x)
    if f != f and enTexte(x).strip != "NaN" or t == "decimal" and (f != f or abs(f) == Inf): non()
    (if t == "decimal": xDec(f) else: xDbl(f))
  of "date", "dateTime", "time":
    let s = enTexte(x).strip
    if s.len < 8 or not s.allCharsInSet(Digits + {'-', ':', 'T', '.', 'Z', '+'}): non()
    xStr(if t == "date" and 'T' in s: s.split('T')[0] else: s)
  else:
    if x.k in {iInt, iBool}: return xInt(x.i)
    if x.k in {iStr, iUnt}: (try: return xInt(parseBiggestInt(x.s.strip)) except ValueError: non())
    let f = enNombre(x)
    if f != f or abs(f) > 9.2e18: non()
    xInt(f.int64)
proc calcul(op: string, a0, b0: Item): Item =
  var (a, b) = (atome(a0), atome(b0))
  for x in [addr a, addr b]:
    if x[].k == iUnt: (let f = enNombre(x[]); x[] = xDbl(f))
    elif x[].k in {iStr, iBool}: raise err(2234, "XQuery: The operator \"" & op & "\" cannot be applied to \"xs:" & (if x[].k == iStr: "string" else: "boolean") & "\" operands.")
  if a.k == iInt and b.k == iInt:
    try:
      case op
      of "+": return xInt(a.i + b.i)
      of "-": return xInt(a.i - b.i)
      of "*": return xInt(a.i * b.i)
      of "idiv", "mod":
        if b.i == 0: raise err(8134, "Divide by zero error encountered.")
        return xInt(if op == "mod": a.i mod b.i else: a.i div b.i)
      else: discard
    except OverflowDefect: raise err(8115, "Arithmetic overflow error in XQuery.")
  let dbl = a.k == iDbl or b.k == iDbl
  let (x, y) = (enNombre(a), enNombre(b))
  if y == 0 and op in ["div", "idiv", "mod"] and not dbl: raise err(8134, "Divide by zero error encountered.")
  let r = (case op
    of "+": x + y
    of "-": x - y
    of "*": x * y
    of "div": x / y
    of "idiv": trunc(x / y)
    else: x mod y)
  if op == "idiv": xInt(r.int64) elif dbl: xDbl(r) else: xDec(r)
proc texteDe(s: Suite): string = (for i, x in s: ((if i > 0: result.add ' '); result.add enTexte(x)))
proc fusionner(n: XN) =
  ## textes voisins réunis, textes vides retirés
  var r: seq[XN]
  for c in n.ch:
    if c.k == xTxt and c.v == "": continue
    if c.k == xTxt and r.len > 0 and r[^1].k == xTxt: r[^1] = XN(k: xTxt, v: r[^1].v & c.v) else: r.add c
  n.ch = r
proc garnir(el: XN, s: Suite) =
  ## contenu d'un constructeur : attributs, nœuds copiés, valeurs séparées par une espace
  var atomePrec = false
  for x in s:
    if x.k == iNode:
      atomePrec = false
      case x.n.k
      of xAttr:
        if el.ch.len > 0: raise err(2388, "XQuery: Attribute '" & x.n.nom & "' must appear before the content of the element.")
        for a in el.at: (if a.loc == x.n.loc and a.uri == x.n.uri: raise err(2307, "XQuery: Attribute '" & a.nom & "' is specified more than once."))
        el.at.add copie(x.n)
      of xDoc: (for c in x.n.ch: el.ch.add copie(c))
      else: el.ch.add copie(x.n)
    else:
      el.ch.add XN(k: xTxt, v: (if atomePrec: " " else: "") & enTexte(x))
      atomePrec = true
proc fn(v: var Ev, e: XE): Suite =
  template arg(k: int): Suite = v.ev(e.a[k])
  template ici(): Suite = (if e.a.len > 0: arg(0) elif v.aCtx: @[v.ctx] else: sansContexte())
  template txt(k: int): string = (let z = arg(k); (if z.len == 0: "" else: enTexte(seul(z, e.s))))
  proc rg(f: float): int = (if f != f: int.high elif f > 1e9: 1_000_000_000 elif f < -1e9: -1_000_000_000 else: floor(f + 0.5).int)
  case e.s
  of "data": atomes(ici())
  of "string": (let z = ici(); @[xStr(if z.len == 0: "" else: enTexte(seul(z, "string()")))])
  of "number": (let z = ici(); @[xDbl(if z.len == 0: NaN else: enNombre(atome(seul(z, "number()"))))])
  of "count": @[xInt(arg(0).len)]
  of "empty": @[xBool(arg(0).len == 0)]
  of "exists": @[xBool(arg(0).len > 0)]
  of "not": @[xBool(not vrai(arg(0)))]
  of "boolean": @[xBool(vrai(arg(0)))]
  of "true": @[xBool(true)]
  of "false": @[xBool(false)]
  of "position": @[xInt(v.pos)]
  of "last": @[xInt(v.nb)]
  of "sum", "avg", "min", "max":
    let z = atomes(arg(0))
    if z.len == 0: return (if e.s == "sum": @[xInt(0)] else: @[])
    if e.s in ["min", "max"]:
      var m = z[0]
      let num = (block: (var t = true; (for x in z: (if x.k == iStr or enNombre(x) != enNombre(x): t = false)); t))
      for x in z[1 .. ^1]:
        let c = (if num: cmp(enNombre(x), enNombre(m)) else: cmp(enTexte(x), enTexte(m)))
        if e.s == "min" and c < 0 or e.s == "max" and c > 0: m = x
      return @[if num and m.k == iUnt: xDbl(enNombre(m)) else: m]
    var t = xInt(0)
    for x in z:
      let y = (if x.k == iUnt: xDbl(enNombre(x)) else: x)
      if y.k == iDbl and y.f != y.f: raise err(8114, "XQuery " & e.s & "(): '" & enTexte(x) & "' is not a number.")
      t = calcul("+", t, y)
    @[if e.s == "sum": t else: calcul("div", t, xInt(z.len))]
  of "distinct-values":
    var vus: Table[string, bool]
    var r: Suite
    for x in atomes(arg(0)): (let c = (if x.k in {iInt, iDec, iDbl}: "n" else: "s") & enTexte(x); (if not vus.hasKeyOrPut(c, true): r.add x))
    r
  of "contains": @[xBool(txt(1) in txt(0))]
  of "starts-with": @[xBool(txt(0).startsWith(txt(1)))]
  of "ends-with": @[xBool(txt(0).endsWith(txt(1)))]
  of "concat": (var s = ""; (for k in 0 ..< e.a.len: s.add txt(k)); @[xStr(s)])
  of "string-join": (var l: seq[string]; (for x in arg(0): l.add enTexte(x)); @[xStr(l.join(if e.a.len > 1: txt(1) else: ""))])
  of "string-length": @[xInt((let z = ici(); if z.len == 0: "" else: enTexte(z[0])).runeLen)]
  of "upper-case": @[xStr(unicode.toUpper(txt(0)))]
  of "lower-case": @[xStr(unicode.toLower(txt(0)))]
  of "normalize-space": @[xStr((let z = ici(); if z.len == 0: "" else: enTexte(z[0])).splitWhitespace(-1).join(" "))]
  of "translate":
    let (s, d, a) = (txt(0), txt(1).toRunes, txt(2).toRunes)
    var r = ""
    for c in runes(s): (let k = d.find(c); (if k < 0: r.add $c elif k < a.len: r.add $a[k]))
    @[xStr(r)]
  of "substring-before": (let s = txt(0); let k = s.find(txt(1)); @[xStr(if k > 0: s[0 ..< k] else: "")])
  of "substring-after": (let (s, t) = (txt(0), txt(1)); let k = s.find(t); @[xStr(if k >= 0: s[k + t.len .. ^1] else: "")])
  of "substring", "subsequence":
    let d = enNombre(atome(seul(arg(1), e.s)))
    let deb = rg(d)
    let fin = (if e.a.len > 2: (let l = enNombre(atome(seul(arg(2), e.s))); (if l != l or d != d: 0 else: rg(d + 0.0) + rg(l))) else: int.high div 2)
    if e.s == "substring":
      var (r, k) = ("", 0)
      for c in runes(txt(0)): (inc k; (if k >= deb and k < fin: r.add $c))
      return @[xStr(r)]
    var r: Suite
    for k, x in arg(0): (if k + 1 >= deb and k + 1 < fin: r.add x)
    r
  of "round", "floor", "ceiling", "abs":
    let z = arg(0)
    if z.len == 0: return
    let x = atome(seul(z, e.s))
    if x.k == iInt: return @[if e.s == "abs": xInt(abs(x.i)) else: x]
    let f = enNombre(x)
    let r = (case e.s
      of "round": floor(f + 0.5)
      of "floor": floor(f)
      of "ceiling": ceil(f)
      else: abs(f))
    @[if x.k == iDec: xDec(r) else: xDbl(r)]
  of "local-name", "name", "namespace-uri":
    let z = ici()
    if z.len == 0: return @[xStr("")]
    let n = seul(z, e.s).n
    if n == nil: raise err(2234, "XQuery: '" & e.s & "()' requires a node.")
    @[xStr(case e.s
      of "local-name": n.loc
      of "name": n.nom
      else: n.uri)]
  of "root": (let z = ici(); (if z.len == 0 or z[0].k != iNode: return); var n = z[0].n; (while n.par != nil: n = n.par); @[Item(k: iNode, n: n)])
  of "reverse": (var z = arg(0); z.reverse; z)
  of "zero-or-one", "exactly-one", "one-or-more":
    let z = arg(0)
    if e.s == "zero-or-one" and z.len > 1 or e.s == "exactly-one" and z.len != 1 or e.s == "one-or-more" and z.len == 0: raise err(2389, "XQuery: '" & e.s & "()' called with " & $z.len & " items.")
    z
  of "index-of": (let x = seul(arg(1), e.s); var r: Suite; (for k, y in arg(0): (if comparer(y, x, "="): r.add xInt(k + 1))); r)
  of "insert-before":
    var z = arg(0)
    let q = clamp(enNombre(atome(seul(arg(1), e.s))).int - 1, 0, z.len)
    z = z[0 ..< q] & arg(2) & z[q .. ^1]
    z
  of "remove": (let k = enNombre(atome(seul(arg(1), e.s))).int; var r: Suite; (for i, x in arg(0): (if i + 1 != k: r.add x)); r)
  else: raise err(2395, "XQuery: There is no function '" & e.s & "()'")
proc duType(a: Suite, e: XE): bool =
  ## « a instance of e »
  if e.s == "empty": return a.len == 0
  if a.len == 0 and e.u notin ["?", "*"] or a.len > 1 and e.u notin ["+", "*"]: return false
  proc nomme(n: XN): bool =
    if e.pr.len == 0: return true
    if e.pr[0].s != "*" and (n.loc != e.pr[0].s or e.pr[0].u != "*" and n.uri != e.pr[0].u): return false
    if e.pr.len < 2: return true
    let t = e.pr[1]
    if t.s in ["anyType", "untyped", "anySimpleType"]: return t.s != "untyped" or n.ty == "" and n.tn == ""
    n.tn == t.u & "|" & t.s or t.u == XsUri and (n.ty == t.s or n.ty == "integer" and t.s == "decimal")
  for x in a:
    let r = (case e.s
      of "item()": true
      of "node()": x.k == iNode
      of "element()": x.k == iNode and x.n.k == xEl and nomme(x.n)
      of "attribute()": x.k == iNode and x.n.k == xAttr and nomme(x.n)
      of "text()": x.k == iNode and x.n.k == xTxt
      of "comment()": x.k == iNode and x.n.k == xCom
      of "processing-instruction()": x.k == iNode and x.n.k == xPi
      of "document-node()": x.k == iNode and x.n.k == xDoc
      of "string": x.k == iStr
      of "boolean": x.k == iBool
      of "integer": x.k == iInt
      of "decimal": x.k in {iInt, iDec}
      of "double": x.k == iDbl
      of "untypedAtomic": x.k == iUnt
      of "anyAtomicType": x.k != iNode
      else: false)
    if not r: return false
  true
proc ev(v: var Ev, e: XE): Suite =
  case e.k
  of eLit: @[e.v]
  of eVar:
    for i in countdown(v.vars.high, 0): (if v.vars[i].n == e.s: return v.vars[i].v)
    @[]
  of eExt: v.ext[e.n]
  of eValide:
    if v.coll == 0: raise err(6913, "XQuery [validate]: the xml instance is not bound to an XML schema collection.")
    let x = seul(v.ev(e.a[0]), "validate")
    if x.k != iNode: raise err(6901, "XQuery [validate]: the operand must be a single element or document node.")
    let n = validerNoeud(x.n, v.coll, e.s[0], e.u)
    v.garde.add n
    @[Item(k: iNode, n: n)]
  of eCtx: (if v.aCtx: @[v.ctx] else: sansContexte())
  of eSuite: (if e.a.len == 1: v.ev(e.a[0]) else: (var r: Suite; (for x in e.a: r.add v.ev(x)); r))
  of eRacine:
    if not v.aCtx or v.ctx.k != iNode: raise err(2226, "XQuery: '/' requires a node as context item.")
    var n = v.ctx.n
    while n.par != nil: n = n.par
    @[Item(k: iNode, n: n)]
  of ePas:
    if not v.aCtx or v.ctx.k != iNode: raise err(2226, "XQuery: a path step requires a node as context item.")
    var r = v.unPas(e, v.ctx.n)
    if e.axe in {aAnc, aAncSoi, aPrec}: trier(r)
    r
  of eFiltre: v.filtrer(v.ev(e.a[0]), e.pr)
  of eChemin:
    var s = v.ev(e.a[0])
    for k in 1 ..< e.a.len:
      let p = e.a[k]
      if not noeuds(s): raise err(9335, "XQuery: The '/' operator requires nodes on its left side.")
      var r: Suite
      if p.k == ePas: (for x in s: r.add v.unPas(p, x.n))
      else:
        let (c0, a0, p0, n0) = (v.ctx, v.aCtx, v.pos, v.nb)
        v.aCtx = true; v.nb = s.len
        for i, x in s: (v.ctx = x; v.pos = i + 1; r.add v.ev(p))
        v.ctx = c0; v.aCtx = a0; v.pos = p0; v.nb = n0
      if noeuds(r): trier(r)
      s = r
    s
  of eOu: @[xBool(vrai(v.ev(e.a[0])) or vrai(v.ev(e.a[1])))]
  of eEt: @[xBool(vrai(v.ev(e.a[0])) and vrai(v.ev(e.a[1])))]
  of eSi: (if vrai(v.ev(e.a[0])): v.ev(e.a[1]) else: v.ev(e.a[2]))
  of eCmp:
    let (a, b) = (v.ev(e.a[0]), v.ev(e.a[1]))
    case e.s
    of "is", "<<", ">>":
      if a.len == 0 or b.len == 0: return
      let (x, y) = (seul(a, e.s), seul(b, e.s))
      if x.k != iNode or y.k != iNode: raise err(2234, "XQuery: The operator \"" & e.s & "\" requires nodes.")
      @[xBool(if e.s == "is": x.n == y.n elif e.s == "<<": avant(x.n, y.n) else: avant(y.n, x.n))]
    of "eq", "ne", "lt", "le", "gt", "ge": (if a.len == 0 or b.len == 0: @[] else: @[xBool(comparer(seul(a, e.s), seul(b, e.s), e.s))])
    else:
      for x in a: (for y in b: (if comparer(x, y, e.s): return @[xBool(true)]))
      @[xBool(false)]
  of eJusqua:
    let (a, b) = (v.ev(e.a[0]), v.ev(e.a[1]))
    if a.len == 0 or b.len == 0: return
    let (x, y) = (convertir(seul(a, "to"), "integer").i, convertir(seul(b, "to"), "integer").i)
    if y - x > 10_000_000: raise err(701, "XQuery: range too large.")
    var r: Suite
    for i in x .. y: r.add xInt(i)
    r
  of eCalc:
    let (a, b) = (v.ev(e.a[0]), v.ev(e.a[1]))
    if a.len == 0 or b.len == 0: @[] else: @[calcul(e.s, seul(a, e.s), seul(b, e.s))]
  of eMoins: (let a = v.ev(e.a[0]); if a.len == 0: @[] else: @[calcul("-", xInt(0), seul(a, "-"))])
  of eUnion, eInter, eSauf:
    let (a, b) = (v.ev(e.a[0]), v.ev(e.a[1]))
    if not noeuds(a) or not noeuds(b): raise err(2234, "XQuery: union, intersect and except require nodes.")
    var r: Suite
    proc dans(x: Item, s: Suite): bool = (for y in s: (if y.n == x.n: return true))
    case e.k
    of eUnion: r = a & b
    of eInter: (for x in a: (if dans(x, b): r.add x))
    else: (for x in a: (if not dans(x, b): r.add x))
    trier(r)
    r
  of eCast:
    let a = v.ev(e.a[0])
    if a.len == 0: (if e.neg: return else: raise err(2389, "XQuery: 'cast as' requires a singleton."))
    @[convertir(seul(a, "cast as"), e.s)]
  of eCastable:
    let a = v.ev(e.a[0])
    if a.len != 1: return @[xBool(a.len == 0 and e.neg)]
    @[xBool(try: (discard convertir(a[0], e.s); true) except SqlErr: false)]
  of eInst: @[xBool(duType(v.ev(e.a[0]), e))]
  of eTraite:
    let a = v.ev(e.a[0])
    if not duType(a, e): raise err(2389, "XQuery: 'treat as' : la valeur n'est pas du type " & e.s & e.u & ".")
    a
  of eSelonType:
    let a = v.ev(e.a[0])
    var r: Suite
    for i, c in e.cl:
      if e.pr[i] == nil or duType(a, e.pr[i]):
        let n = v.vars.len
        if c.v != "": v.vars.add (c.v, a)
        r = v.ev(c.e)
        v.vars.setLen n
        break
    r
  of eQuant:
    let base = v.vars.len
    proc go(v: var Ev, k: int): bool =
      ## vrai s'il existe un choix qui satisfait (ou, pour every, qui contredit) la condition
      if k == e.cl.len: return vrai(v.ev(e.a[0])) != e.neg
      for x in v.ev(e.cl[k].e):
        v.vars.add (e.cl[k].v, @[x])
        let r = go(v, k + 1)
        v.vars.setLen base + k
        if r: return true
    @[xBool(go(v, 0) != e.neg)]
  of eFlwor:
    let base = v.vars.len
    var tri: seq[tuple[e: XE, desc, grand: bool]]
    for c in e.cl: (if c.k == 'o': tri = c.ord)
    var r: Suite
    var lots: seq[tuple[cles: seq[Suite], v: Suite, vars: seq[tuple[n: string, v: Suite]]]]
    proc go(v: var Ev, k: int) =
      if k == e.cl.len or e.cl[k].k == 'o':
        if tri.len == 0: r.add v.ev(e.a[0])
        else:
          var c: seq[Suite]
          for t in tri: c.add atomes(v.ev(t.e))
          lots.add (c, @[], v.vars[base .. ^1])
        return
      let c = e.cl[k]
      let n = v.vars.len
      case c.k
      of 'w': (if vrai(v.ev(c.e)): go(v, k + 1))
      of 'l': (v.vars.add (c.v, v.ev(c.e)); go(v, k + 1); v.vars.setLen n)
      else:
        for i, x in v.ev(c.e):
          v.vars.add (c.v, @[x])
          if c.at != "": v.vars.add (c.at, @[xInt(i + 1)])
          go(v, k + 1)
          v.vars.setLen n
    go(v, 0)
    if tri.len > 0:
      var o: seq[int]
      for i in 0 ..< lots.len: o.add i
      o.sort(proc(x, y: int): int =
        for k, t in tri:
          let (a, b) = (lots[x].cles[k], lots[y].cles[k])
          var c = 0
          if a.len == 0 or b.len == 0: c = (if a.len == b.len: 0 elif (a.len == 0) != t.grand: -1 else: 1)
          else:
            let num = a[0].k in {iInt, iDec, iDbl} or b[0].k in {iInt, iDec, iDbl}
            c = (if num: cmp(enNombre(a[0]), enNombre(b[0])) else: cmp(enTexte(a[0]), enTexte(b[0])))
          if c != 0: return (if t.desc: -c else: c)
        cmp(x, y))
      for i in o:
        v.vars.add lots[i].vars
        r.add v.ev(e.a[0])
        v.vars.setLen base
    r
  of eFn: v.fn(e)
  of eTexteC:
    if e.a.len == 0: return @[Item(k: iNode, n: XN(k: xTxt, v: e.s, doc: neufDoc()))]
    let s = v.ev(e.a[0])
    if s.len == 0: return
    @[Item(k: iNode, n: XN(k: xTxt, v: texteDe(s), doc: neufDoc()))]
  of eComC: @[Item(k: iNode, n: XN(k: xCom, v: (if e.a.len > 0: texteDe(v.ev(e.a[0])) else: e.s), doc: neufDoc()))]
  of ePiC: @[Item(k: iNode, n: XN(k: xPi, nom: e.u, v: e.s, doc: neufDoc()))]
  of eAttr:
    var nom = e.s
    if e.a[0] != nil: nom = texteDe(v.ev(e.a[0]))
    var t = ""
    for k in 1 ..< e.a.len: t.add (if e.a[k].k == eTexteC and e.a[k].a.len == 0: e.a[k].s else: texteDe(v.ev(e.a[k])))
    @[Item(k: iNode, n: XN(k: xAttr, nom: nom, uri: e.u, v: t, doc: neufDoc()))]
  of eElem:
    let el = XN(k: xEl, nom: (if e.a[0] != nil: texteDe(v.ev(e.a[0])) else: e.s), uri: e.u, ns: e.ns)
    for k in 1 ..< e.a.len: el.garnir(v.ev(e.a[k]))
    el.fusionner
    numeroter(el)
    v.garde.add el
    @[Item(k: iNode, n: el)]

# ---------------------------------------------------------------- nœuds rendus par .nodes(), et mémoire des derniers documents lus
# Une ligne de .nodes() vaut « \2 numéro de document : rang du nœud ». Le document reste entier, donc « .. » et « / » en sortent.
# L'arbre lu est commun à tous les fils : il ne change jamais.
type Retenu = tuple[t: string, coll: int, r: XN, rangs: seq[XN]]
var
  verrouDocs: Lock
  docs: Table[int, ref Retenu]
  prochainDoc = 0
initLock(verrouDocs)
type Lu = tuple[t: string, r: XN, coll: int]
var lus {.threadvar.}: array[3, Lu]         ## derniers petits documents lus par ce fil : une ligne donne souvent plusieurs valeurs
var tour {.threadvar.}: int
proc rangsDe(r: XN): seq[XN] =
  var l: seq[XN]
  proc go(n: XN) = (l.add n; (for a in n.at: l.add a); (for c in n.ch: go(c)))
  go(r)
  l
proc lireType(s: string, coll: int): XN =
  result = lireXml(s)
  if coll > 0: (annoter(result, coll, false); numeroter(result))
proc document(s: string, coll: int): XN =
  if s.len > 1 shl 18: return lireType(s, coll)
  for x in lus: (if x.r != nil and x.t.len == s.len and x.coll == coll and x.t == s: return x.r)
  result = lireType(s, coll)
  tour = (tour + 1) mod lus.len
  lus[tour] = (s, result, coll)
proc contexte(s: string, coll = 0): XN =
  ## nœud de départ d'une méthode : le document, ou le nœud désigné par une ligne de .nodes()
  if not s.startsWith("\2"): return document(s, coll)
  let d = s.find(':')
  let (id, k) = (parseInt(s[1 ..< d]), parseInt(s[d + 1 .. ^1]))
  {.cast(gcsafe).}:
    withLock verrouDocs:
      if id in docs: result = docs[id].rangs[k]
  if result == nil: raise err(9303, "XQuery : une ligne de .nodes() ne s'emploie que dans la requête qui l'a produite.")
proc evaluer*(q: Requete, s: string, ext: seq[Suite], garde: var seq[XN], coll = 0): Suite =
  var v = Ev(ctx: Item(k: iNode, n: contexte(s, coll)), aCtx: true, pos: 1, nb: 1, ext: ext, coll: coll)
  result = v.ev(q.e)
  garde = v.garde
proc retenir*(s: string, sorties: var seq[int], coll = 0): int =
  ## garde un document le temps de l'instruction ; le même texte garde le même numéro
  if s.startsWith("\2"): return parseInt(s[1 ..< s.find(':')])
  {.cast(gcsafe).}:
    withLock verrouDocs: (if sorties.len > 0 and docs[sorties[^1]].coll == coll and docs[sorties[^1]].t == s: result = sorties[^1])
    if result > 0: return
    let d = new Retenu
    d.t = s; d.coll = coll
    d.r = lireType(s, coll)
    d.rangs = rangsDe(d.r)
    withLock verrouDocs:
      inc prochainDoc
      docs[prochainDoc] = d
      sorties.add prochainDoc
      result = prochainDoc
proc oublier*(sorties: var seq[int], aGarder: int) =
  if sorties.len <= aGarder: return
  {.cast(gcsafe).}:
    withLock verrouDocs:
      for i in aGarder ..< sorties.len: docs.del sorties[i]
  sorties.setLen aGarder
proc noeudsDe*(q: Requete, s: string, ext: seq[Suite], sorties: var seq[int], coll = 0): seq[string] =
  ## résultat de .nodes()
  let id = retenir(s, sorties, coll)
  let base = (if s.startsWith("\2"): s else: "\2" & $id & ":0")
  var garde: seq[XN]
  for x in evaluer(q, base, ext, garde):
    if x.k != iNode: raise err(2209, "XQuery [nodes()]: the expression must return nodes.")
    var r = x.n
    while r.par != nil: r = r.par
    if r.k != xDoc: raise err(9303, "XQuery : .nodes() ne rend que des nœuds du document, pas des nœuds construits.")
    result.add "\2" & $id & ":" & $x.n.ord
proc ecrireSuite*(s: Suite): string =
  ## résultat de .query()
  var at = false
  for x in s:
    if x.k == iNode:
      if x.n.k == xAttr: raise err(2396, "XQuery [query()]: Attribute may not appear outside of an element")
      result.add ecrireXml(x.n); at = false
    else:
      if at: result.add ' '
      ecTexte(enTexte(x), result); at = true
proc noeudEnTexte*(s: string): string =
  ## une ligne de .nodes() lue comme du XML
  ecrireXml(contexte(s))

proc modifier*(q: Requete, s: string, ext: seq[Suite], coll = 0): string =
  ## .modify() : insert, delete, replace value of
  let doc = lireType(s, coll)
  var v = Ev(ctx: Item(k: iNode, n: doc), aCtx: true, pos: 1, nb: 1, ext: ext, coll: coll)
  let cible = v.ev(q.cible)
  if not noeuds(cible): raise err(2264, "XQuery [modify()]: Only nodes can be modified.")
  if q.dml in {'I', 'R'}:
    if cible.len == 0: return s
    if cible.len > 1: raise err((if q.dml == 'I': 2226 else: 2337), "XQuery [modify()]: The target of '" & (if q.dml == 'I': "insert' must be a single node" else: "replace' must be at most one node") & ", found " & $cible.len & " nodes.")
  case q.dml
  of 'D':
    for x in cible:
      let p = x.n.par
      if p == nil: raise err(2264, "XQuery [modify()]: The document node cannot be deleted.")
      if x.n.k == xAttr: (let i = p.at.find(x.n); (if i >= 0: p.at.delete i))
      else: (let i = p.ch.find(x.n); (if i >= 0: p.ch.delete i))
    var n = doc
    proc go(n: XN) = (n.fusionner; (for c in n.ch: go(c)))
    go(n)
  of 'R':
    let c = cible[0].n
    let t = texteDe(atomes(v.ev(q.avec)))
    if c.k == xEl and c.ty != "": (c.ch = @[XN(k: xTxt, v: t, par: c)]; return ecrireXml(doc))        # contenu simple d'après le schéma
    if c.k notin {xAttr, xTxt}: raise err(2356, "XQuery [modify()]: The target of 'replace value of' must be a non-metadata attribute or an element with simple typed content, found '" & (if c.k == xEl: "element(" & c.nom & ",xdt:untyped)" else: "node") & "'. Visez (…/text())[1].")
    c.v = t
    if c.k == xTxt: c.par.fusionner
  else:
    let c = cible[0].n
    let tmp = XN(k: xEl)
    tmp.garnir(v.ev(q.avec))
    let hote = (if q.ou in {'f', 'l'}: c else: c.par)
    if hote == nil or c.k == xAttr or q.ou in {'f', 'l'} and c.k notin {xEl, xDoc}: raise err(2226, "XQuery [modify()]: The target of 'insert' must be " & (if q.ou in {'f', 'l'}: "an element or document node." else: "a node that has a parent."))
    if tmp.at.len > 0:
      if hote.k != xEl or q.ou in {'a', 'b'}: raise err(2226, "XQuery [modify()]: An attribute can only be inserted into an element.")
      for a in tmp.at:
        for b in hote.at: (if b.loc == a.loc and b.uri == a.uri: raise err(2307, "XQuery [modify()]: Attribute '" & a.nom & "' already exists in the element."))
        a.par = hote
        hote.at.add a
    let i = (case q.ou
      of 'f': 0
      of 'l': hote.ch.len
      of 'b': hote.ch.find(c)
      else: hote.ch.find(c) + 1)
    for x in tmp.ch: x.par = hote
    hote.ch = hote.ch[0 ..< i] & tmp.ch & hote.ch[i .. ^1]
    hote.fusionner
  ecrireXml(doc)
