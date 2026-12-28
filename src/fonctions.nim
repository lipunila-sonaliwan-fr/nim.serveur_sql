# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Outils des fonctions du langage : expressions régulières, compression Gzip, lecture selon une culture, textes proches.
import std/[strutils, unicode, tables]
import valeurs, parquet

# ---------------------------------------------------------------- expressions régulières
# Machine à états de Thompson et Pike : le temps est proportionnel à la longueur du texte, quel que soit le motif. Comme dans
# SQL Server (RE2), il n'y a donc ni référence arrière ni assertion avant ou arrière : elles seules exigent de revenir en arrière.
type
  Reg = enum rCar, rTout, rClasse, rDebut, rFin, rDebutTexte, rFinTexte, rMot, rPasMot, rSauve, rFourche, rSaut, rGagne
  Classe = object
    non: bool
    plages: seq[(int32, int32)]
    sauf: seq[Classe]         ## \D, \W, \S dans des crochets
  Instr = object
    k: Reg
    c: int32
    x, y: int                 ## destinations ; rFourche : x d'abord
    cl: Classe
  Motif* = ref object
    p: seq[Instr]
    groupes*: int
    i, m, s: bool
  NoeudK = enum nVide, nCar, nTout, nClasse, nAncre, nSuite, nChoix, nRep, nGroupe
  Noeud = ref object
    k: NoeudK
    c: int32
    a: Reg
    cl: Classe
    l: seq[Noeud]
    mn, mx, g: int            ## mx = -1 : sans limite
    paresseux: bool
const MaxInstr = 20_000
proc mauvais(p, m: string) = raise err(19304, "An invalid Pattern '" & p & "' was provided. Error '" & m & "' occurred during evaluation of the Pattern.")
proc classeDe(c: char): Classe =
  case c.toLowerAscii
  of 'd': result.plages = @[(48'i32, 57'i32)]
  of 'w': result.plages = @[(48'i32, 57'i32), (65'i32, 90'i32), (95'i32, 95'i32), (97'i32, 122'i32)]
  else: result.plages = @[(9'i32, 10'i32), (12'i32, 13'i32), (32'i32, 32'i32)]
  result.non = c in {'A' .. 'Z'}
const LettreU = -1'i32        ## fausses plages : propriétés Unicode
proc propriete(n: string): Classe =
  case n
  of "L": Classe(plages: @[(LettreU, 0'i32)])
  of "Lu": Classe(plages: @[(LettreU, 1'i32)])
  of "Ll": Classe(plages: @[(LettreU, 2'i32)])
  of "N", "Nd": Classe(plages: @[(48'i32, 57'i32)])
  of "P": Classe(plages: @[(33'i32, 47'i32), (58'i32, 64'i32), (91'i32, 96'i32), (123'i32, 126'i32), (0xA1'i32, 0xBF'i32), (0x2010'i32, 0x2027'i32)])
  of "Z", "Zs": Classe(plages: @[(32'i32, 32'i32), (0xA0'i32, 0xA0'i32), (0x2000'i32, 0x200A'i32), (0x202F'i32, 0x202F'i32), (0x3000'i32, 0x3000'i32)])
  else: raise newException(ValueError, "invalid character class range: `\\p{" & n & "}'")
proc dans(c: Classe, r: int32): bool =
  for (a, b) in c.plages:
    if a == LettreU: (let u = Rune(r); (if u.isAlpha and (b == 0 or b == 1 and u.isUpper or b == 2 and u.isLower): (result = true; break)))
    elif r >= a and r <= b: (result = true; break)
  if not result: (for x in c.sauf: (if x.dans(r): (result = true; break)))
  if c.non: result = not result
proc bas(r: int32): int32 = Rune(r).toLower.int32

proc compilerMotif*(txt, drapeaux: string): Motif =
  let r = txt.toRunes
  let m = Motif()
  for c in drapeaux:
    case c
    of 'i': m.i = true
    of 'c': m.i = false
    of 'm': m.m = true
    of 's': m.s = true
    else: raise err(19300, "An invalid flag '" & $c & "' was provided. The valid flags are 'c', 'i', 'm' and 's'.")
  var i = 0
  var (oi, om, os) = (m.i, m.m, m.s)
  proc fin(): bool = i >= r.len
  proc car(k = 0): char = (if i + k < r.len and r[i + k].int32 < 128: chr(r[i + k].int32) else: '\xFF')
  proc echappe(): int32 =
    ## caractère désigné par \x ; i est après la barre
    let c = car()
    let v = r[i].int32
    inc i
    case c
    of 'n': 10
    of 't': 9
    of 'r': 13
    of 'f': 12
    of 'v': 11
    of 'a': 7
    of 'x':
      var h = ""
      if car() == '{': (inc i; (while not fin() and car() != '}': (h.add car(); inc i)); inc i)
      else: (for _ in 0 .. 1: (h.add car(); inc i))
      try: parseHexInt(h).int32 except ValueError: (mauvais(txt, "invalid escape sequence: `\\x" & h & "'"); 0)
    else:
      if c in Letters + Digits: mauvais(txt, "invalid escape sequence: `\\" & c & "'")
      v
  proc prop(): Classe =
    ## \p{…}, \pL ; i est après « p »
    let non = car(-1) == 'P'
    var n = ""
    if car() == '{': (inc i; (while not fin() and car() != '}': (n.add car(); inc i)); inc i)
    else: (n.add car(); inc i)
    try: result = propriete(n) except ValueError as e: mauvais(txt, e.msg)
    result.non = non
  proc crochets(): Noeud =
    result = Noeud(k: nClasse)
    if car() == '^': (result.cl.non = true; inc i)
    var premier = true
    while true:
      if fin(): mauvais(txt, "missing ]: `[" & $r[min(i, r.len) - 1] & "'")
      if car() == ']' and not premier: (inc i; break)
      premier = false
      if car() == '[' and car(1) == ':':
        var n = ""
        var j = i + 2
        while j < r.len and r[j].int32 != ord(':'): (n.add $r[j]; inc j)
        i = j + 2
        let neg = n.startsWith("^")
        var q: Classe
        case n.strip(chars = {'^'})
        of "alpha": q.plages = @[(65'i32, 90'i32), (97'i32, 122'i32)]
        of "digit": q = classeDe('d')
        of "alnum": q.plages = @[(48'i32, 57'i32), (65'i32, 90'i32), (97'i32, 122'i32)]
        of "upper": q.plages = @[(65'i32, 90'i32)]
        of "lower": q.plages = @[(97'i32, 122'i32)]
        of "space": q.plages = @[(9'i32, 13'i32), (32'i32, 32'i32)]
        of "blank": q.plages = @[(9'i32, 9'i32), (32'i32, 32'i32)]
        of "punct": q.plages = @[(33'i32, 47'i32), (58'i32, 64'i32), (91'i32, 96'i32), (123'i32, 126'i32)]
        of "word": q = classeDe('w')
        of "xdigit": q.plages = @[(48'i32, 57'i32), (65'i32, 70'i32), (97'i32, 102'i32)]
        else: mauvais(txt, "invalid character class range: `[:" & n & ":]'")
        q.non = neg
        result.cl.sauf.add q
        continue
      var a: int32
      if car() == '\\':
        inc i
        if fin(): mauvais(txt, "trailing \\ at end of regexp")
        if car() in {'d', 'w', 's', 'D', 'W', 'S'}: (result.cl.sauf.add classeDe(car()); inc i; continue)
        if car() in {'p', 'P'}: (inc i; result.cl.sauf.add prop(); continue)
        a = echappe()
      else: (a = r[i].int32; inc i)
      var b = a
      if car() == '-' and i + 1 < r.len and car(1) != ']':
        inc i
        if car() == '\\': (inc i; b = echappe()) else: (b = r[i].int32; inc i)
        if b < a: mauvais(txt, "invalid character class range: `" & $Rune(a) & "-" & $Rune(b) & "'")
      result.cl.plages.add (a, b)
  proc choix(): Noeud
  proc atome(): Noeud =
    let c = car()
    case c
    of '(':
      inc i
      var g = 0
      if car() == '?':
        inc i
        if car() in {'=', '!'} or car() == '<' and car(1) in {'=', '!'}: mauvais(txt, "invalid perl operator: `(?" & car() & "'")
        if car() == ':': inc i
        elif car() == 'P' and car(1) == '<' or car() == '<':
          while not fin() and car() != '>': inc i
          inc i; inc m.groupes; g = m.groupes
        else:                 # (?i) : change les options de la suite ; (?i:…) : du groupe
          let av = (oi, om, os)
          var v = true
          while not fin() and car() notin {')', ':'}:
            case car()
            of '-': v = false
            of 'i': oi = v
            of 'm': om = v
            of 's': os = v
            else: mauvais(txt, "invalid perl operator: `(?" & car() & "'")
            inc i
          if car() == ')': (inc i; return Noeud(k: nVide))
          inc i
          let q = choix()
          if car() != ')' or fin(): mauvais(txt, "missing ): `" & txt & "'")
          inc i
          (oi, om, os) = av
          return q
      else: (inc m.groupes; g = m.groupes)
      let av = (oi, om, os)
      let q = choix()
      if fin() or car() != ')': mauvais(txt, "missing ): `" & txt & "'")
      inc i
      (oi, om, os) = av
      return (if g > 0: Noeud(k: nGroupe, g: g, l: @[q]) else: q)
    of '[': (inc i; result = crochets())
    of '.': (inc i; result = Noeud(k: nTout, c: ord(os).int32); return)
    of '^': (inc i; return Noeud(k: nAncre, a: (if om: rDebut else: rDebutTexte)))
    of '$': (inc i; return Noeud(k: nAncre, a: (if om: rFin else: rFinTexte)))
    of '*', '+', '?': mauvais(txt, "no argument for repetition operator: `" & c & "'")
    of '\\':
      inc i
      if fin(): mauvais(txt, "trailing \\ at end of regexp")
      case car()
      of 'd', 'w', 's', 'D', 'W', 'S': (result = Noeud(k: nClasse, cl: classeDe(car())); inc i)
      of 'b': (inc i; return Noeud(k: nAncre, a: rMot))
      of 'B': (inc i; return Noeud(k: nAncre, a: rPasMot))
      of 'A': (inc i; return Noeud(k: nAncre, a: rDebutTexte))
      of 'z': (inc i; return Noeud(k: nAncre, a: rFinTexte))
      of 'p', 'P': (inc i; result = Noeud(k: nClasse, cl: prop()))
      else: result = Noeud(k: nCar, c: echappe())
    else: (result = Noeud(k: nCar, c: r[i].int32); inc i)
    result.g = ord(oi)        # insensible à la casse
  proc suite(): Noeud =
    result = Noeud(k: nSuite)
    while not fin() and car() notin {'|', ')'}:
      var a = atome()
      var vu = false
      while not fin():
        var (mn, mx) = (0, -1)
        case car()
        of '*': inc i
        of '+': (mn = 1; inc i)
        of '?': (mx = 1; inc i)
        of '{':
          var j = i + 1
          var t = ""
          while j < r.len and r[j].int32 != ord('}'): (t.add $r[j]; inc j)
          let q = t.split(',')
          if j >= r.len or q.len > 2 or q[0] == "" or not q[0].allCharsInSet(Digits) or q.len == 2 and not q[1].allCharsInSet(Digits): break      # une accolade ordinaire
          if q[0].len > 4 or q.len == 2 and q[1].len > 4: mauvais(txt, "invalid repetition size: `{" & t & "}'")
          mn = parseInt(q[0]); mx = (if q.len == 1: mn elif q[1] == "": -1 else: parseInt(q[1]))
          if mn > 1000 or mx > 1000 or mx >= 0 and mx < mn: mauvais(txt, "invalid repetition size: `{" & t & "}'")
          i = j + 1
        else: break
        if vu: mauvais(txt, "bad repetition operator")
        vu = true
        let par = car() == '?' and not fin()
        if par: inc i
        a = Noeud(k: nRep, l: @[a], mn: mn, mx: mx, paresseux: par)
      if car() == '{' and not fin(): (result.l.add a; result.l.add Noeud(k: nCar, c: ord('{')); inc i)
      else: result.l.add a
  proc choix(): Noeud =
    let a = suite()
    if fin() or car() != '|': return a
    result = Noeud(k: nChoix, l: @[a])
    while not fin() and car() == '|': (inc i; result.l.add suite())
  let arbre = choix()
  if not fin(): mauvais(txt, "unexpected ): `" & txt & "'")
  proc pose(x: Instr): int =
    if m.p.len >= MaxInstr: mauvais(txt, "pattern too large - compile failed")
    m.p.add x
    m.p.high
  proc gen(n: Noeud) =
    case n.k
    of nVide: discard
    of nCar: discard pose(Instr(k: rCar, c: (if n.g == 1: bas(n.c) else: n.c), x: n.g))
    of nTout: discard pose(Instr(k: rTout, x: n.c.int))
    of nClasse: discard pose(Instr(k: rClasse, cl: n.cl, x: n.g))
    of nAncre: discard pose(Instr(k: n.a))
    of nSuite: (for x in n.l: gen(x))
    of nGroupe:
      discard pose(Instr(k: rSauve, x: 2 * n.g)); gen(n.l[0]); discard pose(Instr(k: rSauve, x: 2 * n.g + 1))
    of nChoix:
      var sauts: seq[int]
      for j, x in n.l:
        if j < n.l.high:
          let f = pose(Instr(k: rFourche))
          m.p[f].x = m.p.len; gen(x); sauts.add pose(Instr(k: rSaut)); m.p[f].y = m.p.len
        else: gen(x)
      for s in sauts: m.p[s].x = m.p.len
    of nRep:
      template fourche(f: int, dedans, apres: int) =
        if n.paresseux: (m.p[f].x = apres; m.p[f].y = dedans) else: (m.p[f].x = dedans; m.p[f].y = apres)
      var debut = m.p.len
      for _ in 1 .. n.mn: (debut = m.p.len; gen(n.l[0]))
      if n.mx < 0:
        # x* s'écrit (x+)? : avec un seul test en tête, un x qui peut être vide brouillerait l'ordre des préférences
        var f = -1
        if n.mn == 0: (f = pose(Instr(k: rFourche)); debut = m.p.len; gen(n.l[0]))
        let g = pose(Instr(k: rFourche))
        fourche(g, debut, m.p.len)
        if f >= 0: fourche(f, debut, m.p.len)
      else:
        var fs: seq[int]
        for _ in n.mn + 1 .. n.mx: (fs.add pose(Instr(k: rFourche)); gen(n.l[0]))
        for f in fs: fourche(f, f + 1, m.p.len)
  gen(arbre)
  discard pose(Instr(k: rGagne))
  m

type Fil = object
  pc: int
  cap: seq[int]
proc trouver*(m: Motif, t: seq[Rune], depuis: int): seq[int] =
  ## première correspondance à partir de depuis : bornes du tout, puis de chaque groupe (-1 : absent) ; vide si aucune
  var (cl, nl) = (newSeq[Fil](), newSeq[Fil]())
  var vu = newSeq[int](m.p.len)
  var gen = 0
  let n = m.groupes * 2 + 2
  proc mot(i: int): bool = i >= 0 and i < t.len and t[i].int32 < 128 and chr(t[i].int32) in Letters + Digits + {'_'}
  var pile: seq[(int, seq[int])]
  proc ajoute(l: var seq[Fil], pc0: int, cap0: seq[int], i: int) =
    pile.setLen 0
    pile.add (pc0, cap0)
    while pile.len > 0:
      var (pc, cap) = pile.pop
      while true:
        if vu[pc] == gen: break
        vu[pc] = gen
        let q = addr m.p[pc]
        case q.k
        of rSaut: pc = q.x
        of rFourche: (pile.add (q.y, cap); pc = q.x)
        of rSauve: (cap[q.x] = i; inc pc)
        of rDebutTexte: (if i != 0: break); inc pc
        of rFinTexte: (if i != t.len: break); inc pc
        of rDebut: (if i != 0 and t[i - 1].int32 != 10: break); inc pc
        of rFin: (if i != t.len and t[i].int32 != 10: break); inc pc
        of rMot: (if mot(i - 1) == mot(i): break); inc pc
        of rPasMot: (if mot(i - 1) != mot(i): break); inc pc
        else: (l.add Fil(pc: pc, cap: cap); break)
  var i = depuis
  while true:
    inc gen
    # les fils en cours ont été posés avec la génération précédente ; un nouveau départ passe après eux
    if result.len == 0:
      var cap = newSeq[int](n)
      for x in cap.mitems: x = -1
      cap[0] = i
      for f in cl: vu[f.pc] = gen
      ajoute(cl, 0, cap, i)
    if cl.len == 0 and result.len > 0: break
    inc gen
    nl.setLen 0
    for f in cl:
      let q = addr m.p[f.pc]
      if q.k == rGagne:
        result = f.cap
        result[1] = i
        break                 # les fils suivants sont moins prioritaires
      if i >= t.len: continue
      let c = t[i].int32
      let ok = (case q.k
        of rCar: (if q.x == 1: bas(c) == q.c else: c == q.c)
        of rTout: q.x == 1 or c != 10
        of rClasse:
          if q.x == 0: q.cl.dans(c)
          elif q.cl.non: q.cl.dans(bas(c)) and q.cl.dans(Rune(c).toUpper.int32)
          else: q.cl.dans(bas(c)) or q.cl.dans(Rune(c).toUpper.int32)
        else: false)
      if ok: ajoute(nl, f.pc + 1, f.cap, i + 1)
    swap(cl, nl)
    if i >= t.len: break
    inc i
var motifs {.threadvar.}: Table[string, Motif]
proc motif*(txt, drapeaux: string): Motif =
  ## les motifs récents restent compilés
  let k = drapeaux & "\0" & txt
  if k in motifs: return motifs[k]
  result = compilerMotif(txt, drapeaux)
  if motifs.len > 200: motifs.clear
  motifs[k] = result
iterator correspondances*(m: Motif, t: seq[Rune], depuis = 0): seq[int] =
  ## une correspondance vide collée à la précédente ne compte pas (règle de RE2)
  var (i, fin) = (depuis, -1)
  while i <= t.len:
    let r = m.trouver(t, i)
    if r.len == 0: break
    if r[1] == r[0] and r[0] == fin: (inc i; continue)
    yield r
    fin = r[1]
    i = (if r[1] == r[0]: r[1] + 1 else: r[1])
proc remplacer*(m: Motif, t: seq[Rune], par: string, depuis, laquelle: int): string =
  ## laquelle = 0 : toutes ; par : \0 à \9 et \& rendent un groupe
  var fin, k = 0
  proc bout(a, b: int): string = (for i in a ..< b: result.add $t[i])
  for r in m.correspondances(t, depuis):
    inc k
    if laquelle > 0 and k != laquelle: continue
    result.add bout(fin, r[0])
    var i = 0
    while i < par.len:
      if par[i] == '\\' and i + 1 < par.len:
        if par[i + 1] in Digits + {'&'}:
          let g = (if par[i + 1] == '&': 0 else: ord(par[i + 1]) - 48)
          if g <= m.groupes and r[2 * g] >= 0: result.add bout(r[2 * g], r[2 * g + 1])
          i += 2; continue
        if par[i + 1] == '\\': (result.add '\\'; i += 2; continue)
      result.add par[i]; inc i
    fin = r[1]
    if laquelle > 0: break
  result.add bout(fin, t.len)

# ---------------------------------------------------------------- Gzip
proc gzip*(s: string): string =
  ## RFC 1952 ; répétitions cherchées dans 32 Kio, code de Huffman fixe
  var r = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x0b"
  var (tampon, nb) = (0'u64, 0)
  proc bits(v, n: int) =
    tampon = tampon or (v.uint64 shl nb); nb += n
    while nb >= 8: (r.add chr(int(tampon and 255)); tampon = tampon shr 8; nb -= 8)
  proc code(v, n: int) =      # les codes de Huffman s'écrivent en commençant par le bit fort
    var w = 0
    for k in 0 ..< n: (if ((v shr k) and 1) != 0: w = w or (1 shl (n - 1 - k)))
    bits(w, n)
  proc lit(x: int) =
    if x < 144: code(0x30 + x, 8) elif x < 256: code(0x190 + x - 144, 9) elif x < 280: code(x - 256, 7) else: code(0xC0 + x - 280, 8)
  bits(1, 1); bits(1, 2)
  var tete = newSeq[int32](1 shl 15)
  for x in tete.mitems: x = -1
  var prec = newSeq[int32](s.len)
  proc h(i: int): int = ((s[i].ord shl 10) xor (s[i + 1].ord shl 5) xor s[i + 2].ord) and 32767
  var i = 0
  while i < s.len:
    var (bl, bd) = (0, 0)
    if i + 2 < s.len:
      var j = tete[h(i)].int
      var essais = 32
      while j >= 0 and i - j <= 32768 and essais > 0:
        var l = 0
        while l < 258 and i + l < s.len and s[j + l] == s[i + l]: inc l
        if l > bl: (bl = l; bd = i - j)
        if bl == 258: break
        j = prec[j].int; dec essais
    if bl < 3: bl = 0
    if bl == 0: lit(s[i].ord)
    else:
      var k = LBase.high
      while LBase[k] > bl: dec k
      lit(257 + k); bits(bl - LBase[k], LSup[k])
      var kd = DBase.high
      while DBase[kd] > bd: dec kd
      code(kd, 5); bits(bd - DBase[kd], DSup[kd])
    for k in i ..< i + max(1, bl): (if k + 2 < s.len: (let q = h(k); prec[k] = tete[q]; tete[q] = k.int32))
    i += max(1, bl)
  lit(256)
  if nb > 0: bits(0, 8 - nb)
  let c = crc32(s)
  for k in 0 .. 3: r.add chr(int((c shr (8 * k)) and 255))
  for k in 0 .. 3: r.add chr((s.len shr (8 * k)) and 255)
  r
proc degzip*(s: string): string =
  template mal() = raise err(22102, "The data supplied to DECOMPRESS is not in Gzip format or is corrupt.")
  if s.len < 18: mal()
  var n, c = 0
  for k in 0 .. 3: (n = n or (s[s.len - 4 + k].ord shl (8 * k)); c = c or (s[s.len - 8 + k].ord shl (8 * k)))
  if n > 1040 * s.len + 1024: mal()       # aucun flux Deflate ne se détend davantage
  try: result = gunzip(s, 0, s.len, n)
  except PqErr, IndexDefect, RangeDefect: mal()
  if crc32(result).int != c: mal()

# ---------------------------------------------------------------- lecture selon une culture
const Cultures = {"fr": (',', " .", 'j'), "en": ('.', ",", 'm'), "de": (',', ".", 'j'), "es": (',', ".", 'j'), "it": (',', ".", 'j'), "pt": (',', ".", 'j'), "nl": (',', ".", 'j'), "sv": (',', " ", 'a'), "ja": ('.', ",", 'a')}
const Regions = {"en-gb": ('.', ",", 'j'), "en-au": ('.', ",", 'j'), "fr-ch": ('.', "' ", 'j'), "de-ch": ('.', "'", 'j'), "fr-ca": (',', " ", 'a'), "es-mx": ('.', ",", 'j')}
const NomsMois = [["janvier", "janv", "january", "jan", "januar", "enero", "gennaio"], ["février", "févr", "february", "feb", "februar", "febrero", "febbraio"], ["mars", "mars", "march", "mar", "märz", "marzo", "marzo"],
  ["avril", "avr", "april", "apr", "april", "abril", "aprile"], ["mai", "mai", "may", "may", "mai", "mayo", "maggio"], ["juin", "juin", "june", "jun", "juni", "junio", "giugno"], ["juillet", "juil", "july", "jul", "juli", "julio", "luglio"],
  ["août", "août", "august", "aug", "august", "agosto", "agosto"], ["septembre", "sept", "september", "sep", "september", "septiembre", "settembre"], ["octobre", "oct", "october", "oct", "oktober", "octubre", "ottobre"],
  ["novembre", "nov", "november", "nov", "november", "noviembre", "novembre"], ["décembre", "déc", "december", "dec", "dezember", "diciembre", "dicembre"]]
proc culture*(n: string): (char, string, char) =
  ## séparateur décimal, séparateurs de milliers, ordre des dates (j : jour d'abord, m : mois d'abord, a : année d'abord)
  let c = n.strip.toLowerAscii
  for (k, v) in Regions: (if k == c: return v)
  for (k, v) in Cultures: (if c == k or c.startsWith(k & "-"): return v)
  raise err(9818, "The culture parameter '" & n & "' provided in the function call is not supported.")
proc lireNombre*(x, cult: string): string =
  ## nombre écrit à la manière de la culture, rendu sous la forme 1234.5 ; vide s'il est illisible
  let (dec, mil, _) = culture(cult)
  var t = x.strip.multiReplace(("\u00A0", " "), ("\u202F", " "), ("€", ""), ("$", ""), ("£", "")).strip
  var neg = false
  if t.startsWith("(") and t.endsWith(")"): (neg = true; t = t[1 .. ^2])
  if t.endsWith("-"): (neg = true; t = t[0 .. ^2].strip)
  var vu = false
  for i, c in t:
    if c in Digits: result.add c
    elif c == dec and not vu: (result.add '.'; vu = true)
    elif c in mil and not vu and i > 0: discard
    elif c in {'+', '-'} and (i == 0 or t[i - 1] in {'e', 'E'}): result.add c
    elif c in {'e', 'E'} and i > 0: (result.add c; vu = true)
    else: return ""
  if neg: result = "-" & result
  if not result.contains(Digits): result = ""
proc lireDate*(x, cult: string): int64 =
  ## date et heure, en unités de 100 ns ; -1 si le texte est illisible
  let (_, _, ordre) = culture(cult)
  var t = unicode.toLower(x.strip).multiReplace(("\u00A0", " "), ("\u202F", " "))
  var mois, h, mi, s = 0
  var frac = 0'i64
  var nums: seq[(int, int)]       # valeur, nombre de chiffres
  var i = 0
  var pm = 0
  while i < t.len:
    if t[i] in Digits:
      let d = i
      while i < t.len and t[i] in Digits: inc i
      if i - d > 8: return -1
      let v = parseInt(t[d ..< i])
      if i < t.len and t[i] == ':' or i < t.len and t[i] == 'h' and (i + 1 >= t.len or t[i + 1] in Digits + {' '}):
        h = v; inc i
        let e = i
        while i < t.len and t[i] in Digits: inc i
        if i > e: mi = parseInt(t[e ..< i])
        if i < t.len and t[i] == ':':
          inc i
          let f = i
          while i < t.len and t[i] in Digits: inc i
          if i == f: return -1
          s = parseInt(t[f ..< i])
          if i < t.len and t[i] in {'.', ','}:
            inc i
            let g = i
            while i < t.len and t[i] in Digits: inc i
            var q = t[g ..< i]
            while q.len < 7: q.add '0'
            frac = parseInt(q[0 .. 6])
        if h > 23 or mi > 59 or s > 59: return -1
      else: nums.add (v, i - d)
    elif t[i] in Letters or t[i] >= '\x80':
      let d = i
      while i < t.len and (t[i] in Letters or t[i] >= '\x80'): inc i
      let w = t[d ..< i]
      if w == "am": pm = 1
      elif w == "pm": pm = 2
      elif w == "t" or w in ["de", "à", "er", "st", "nd", "rd", "th", "le"]: discard
      else:
        for k, l in NomsMois: (if w in l: mois = k + 1)
        if mois == 0 and w notin ["lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche", "lun", "mer", "jeu", "ven", "sam", "dim", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "mon", "tue", "wed", "thu", "fri", "sat", "sun", "montag", "dienstag", "mittwoch", "donnerstag", "freitag", "samstag", "sonntag"]: return -1
    elif t[i] in {' ', '/', '-', '.', ',', '+'}: inc i
    else: return -1
  if pm > 0: (if h > 12 or h == 0: return -1; h = h mod 12 + (if pm == 2: 12 else: 0))
  var (y, m, d) = (0, 0, 0)
  if nums.len == 0: return (if mois == 0 and t.len > 0: Day1900 * TicksDay + (h * 3600 + mi * 60 + s) * TicksSec + frac else: -1)
  if mois > 0:
    m = mois
    if nums.len == 1: (if nums[0][1] == 4: (y = nums[0][0]; d = 1) else: return -1)
    elif nums.len == 2: (if nums[0][1] == 4: (y = nums[0][0]; d = nums[1][0]) else: (d = nums[0][0]; y = nums[1][0]))
    else: return -1
  elif nums.len == 1 and nums[0][1] == 8: (y = nums[0][0] div 10000; m = nums[0][0] div 100 mod 100; d = nums[0][0] mod 100)
  elif nums.len == 3:
    if nums[0][1] == 4 or ordre == 'a': (y = nums[0][0]; m = nums[1][0]; d = nums[2][0])
    elif ordre == 'm': (m = nums[0][0]; d = nums[1][0]; y = nums[2][0])
    else: (d = nums[0][0]; m = nums[1][0]; y = nums[2][0])
  else: return -1
  if y < 100: y += (if y < 50: 2000 else: 1900)
  if y notin 1 .. 9999 or m notin 1 .. 12 or d < 1 or d > daysInMonth(y, m): return -1
  mkTicks(y, m, d) + (h * 3600 + mi * 60 + s) * TicksSec + frac

# ---------------------------------------------------------------- textes proches
proc soundex*(x: string): string =
  const T = "01230120022455012623010202"
  var prec = '0'
  for r in runes(fold(x)):
    let c = (if r.int32 < 128: chr(baseChar(r.toLower)) else: '\0')
    if c notin {'a' .. 'z'}:
      let b = baseChar(r.toLower)
      if b < 97 or b > 122:
        if result == "": return "0000"
        break
    let l = chr(baseChar(r.toLower))
    let k = T[l.ord - 97]
    if result == "": result.add l.toUpperAscii
    elif k != '0' and k != prec: (result.add k; (if result.len == 4: return))
    if l notin {'h', 'w'}: prec = k
  if result == "": return "0000"
  while result.len < 4: result.add '0'
proc distanceEdition*(a, b: string): int =
  ## Damerau-Levenshtein restreinte : insertions, suppressions, remplacements, échanges de voisins
  let (x, y) = (a.toRunes, b.toRunes)
  var (p2, p1, c) = (newSeq[int](y.len + 1), newSeq[int](y.len + 1), newSeq[int](y.len + 1))
  for j in 0 .. y.len: p1[j] = j
  for i in 1 .. x.len:
    c[0] = i
    for j in 1 .. y.len:
      c[j] = min(min(c[j - 1] + 1, p1[j] + 1), p1[j - 1] + ord(x[i - 1] != y[j - 1]))
      if i > 1 and j > 1 and x[i - 1] == y[j - 2] and x[i - 2] == y[j - 1]: c[j] = min(c[j], p2[j - 2] + 1)
    swap(p2, p1); swap(p1, c)
  p1[y.len]
