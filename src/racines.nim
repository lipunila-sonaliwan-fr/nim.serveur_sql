# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Racine des mots : « chantait », « chantez » et « chanteront » donnent tous « chant ». Écrit d'après la description publique des
## algorithmes de Martin Porter : Porter2 pour l'anglais, celui du projet Snowball pour le français.
import std/[unicode, strutils, tables, sets, algorithm]

type Langue* = enum lgFr = "fr", lgEn = "en"
type Mot = object
  s: seq[Rune]
  rv, r1, r2: int
const VoyF = "aeiouyâàëéêèïîôûù".toRunes
proc voy(r: Rune): bool = r in VoyF
proc finit(m: Mot, x: string): bool =
  let n = m.s.len
  let l = x.runeLen
  if l > n: return false
  var i = n - l
  for r in runes(x): (if m.s[i] != r: return false); inc i
  true
proc couper(m: var Mot, n: int, par = "") =
  m.s.setLen m.s.len - n
  for r in runes(par): m.s.add r
proc plusLong(m: Mot, l: openArray[string], depuis = 0): string =
  ## la plus longue terminaison présente, tout entière à partir du rang donné
  var n = 0
  for x in l:
    let k = x.runeLen
    if k > n and m.s.len - k >= depuis and m.finit(x): (result = x; n = k)

const
  F1 = ["ance", "iqUe", "isme", "able", "iste", "eux", "ances", "iqUes", "ismes", "ables", "istes"]
  F2 = ["atrice", "ateur", "ation", "atrices", "ateurs", "ations"]
  F3 = ["logie", "logies"]
  F4 = ["usion", "ution", "usions", "utions"]
  F5 = ["ence", "ences"]
  F6 = ["ement", "ements"]
  F7 = ["ité", "ités"]
  F8 = ["if", "ive", "ifs", "ives"]
  F11 = ["euse", "euses"]
  F12 = ["issement", "issements"]
  F15 = ["ment", "ments"]
  FA = ["îmes", "ît", "îtes", "i", "ie", "ies", "ir", "ira", "irai", "iraIent", "irais", "irait", "iras", "irent", "irez", "iriez", "irions", "irons", "iront", "is", "issaIent", "issais", "issait",
    "issant", "issante", "issantes", "issants", "isse", "issent", "isses", "issez", "issiez", "issions", "issons", "it"]
  FB = ["é", "ée", "ées", "és", "èrent", "er", "era", "erai", "eraIent", "erais", "erait", "eras", "erez", "eriez", "erions", "erons", "eront", "ez", "iez"]
  FC = ["âmes", "ât", "âtes", "a", "ai", "aIent", "ais", "ait", "ant", "ante", "antes", "ants", "as", "asse", "assent", "asses", "assiez", "assions"]
  FTout = @F1 & @F2 & @F3 & @F4 & @F5 & @F6 & @F7 & @F8 & @["eaux", "aux"] & @F11 & @F12 & @["amment", "emment"] & @F15
proc regions(m: var Mot, v: proc(r: Rune): bool {.nimcall.}, debut = 0) =
  let n = m.s.len
  m.r1 = n; m.r2 = n
  if debut > 0: m.r1 = debut
  else: (for i in 1 ..< n: (if not v(m.s[i]) and v(m.s[i - 1]): (m.r1 = i + 1; break)))
  for i in m.r1 + 1 ..< n: (if not v(m.s[i]) and v(m.s[i - 1]): (m.r2 = i + 1; break))
proc francais(w: string): string =
  var m = Mot(s: w.toRunes)
  if m.s.len < 3 or w == "mauvais": return w
  let o = m.s
  for i in 0 ..< o.len:
    let (a, b) = (i > 0 and voy(m.s[i - 1]), i + 1 < o.len and voy(o[i + 1]))
    if o[i] == Rune('u') and (a and b or i > 0 and o[i - 1] == Rune('q')): m.s[i] = Rune('U')
    elif o[i] == Rune('i') and a and b: m.s[i] = Rune('I')
    elif o[i] == Rune('y') and (a or b): m.s[i] = Rune('Y')
  let n = m.s.len
  m.rv = n
  if voy(m.s[0]) and voy(m.s[1]) or n >= 3 and $m.s[0 .. 2] in ["par", "col", "tap"]: m.rv = 3
  else: (for i in 1 ..< n: (if voy(m.s[i]): (m.rv = i + 1; break)))
  m.regions(voy)
  proc dans(m: Mot, k, r: int): bool = m.s.len - k >= r            # une terminaison de k lettres commence-t-elle dans la région ?
  let avant = m.s
  var suite = true              # l'étape 2 est-elle à faire ?
  let x = m.plusLong(FTout)
  let k = x.runeLen
  if x in F1: (if m.dans(k, m.r2): (m.couper k; suite = false))
  elif x in F2:
    if m.dans(k, m.r2):
      m.couper k; suite = false
      if m.finit("ic"): (if m.dans(2, m.r2): m.couper 2 else: m.couper(2, "iqU"))
  elif x in F3: (if m.dans(k, m.r2): (m.couper(k, "log"); suite = false))
  elif x in F4: (if m.dans(k, m.r2): (m.couper(k, "u"); suite = false))
  elif x in F5: (if m.dans(k, m.r2): (m.couper(k, "ent"); suite = false))
  elif x in F6:
    if m.dans(k, m.rv):
      m.couper k; suite = false
      if m.finit("iv"):
        if m.dans(2, m.r2):
          m.couper 2
          if m.finit("at") and m.dans(2, m.r2): m.couper 2
      elif m.finit("eus"): (if m.dans(3, m.r2): m.couper 3 elif m.dans(3, m.r1): m.couper(3, "eux"))
      elif m.finit("abl") or m.finit("iqU"): (if m.dans(3, m.r2): m.couper 3)
      elif m.finit("ièr") or m.finit("Ièr"): (if m.dans(3, m.rv): m.couper(3, "i"))
  elif x in F7:
    if m.dans(k, m.r2):
      m.couper k; suite = false
      if m.finit("abil"): (if m.dans(4, m.r2): m.couper 4 else: m.couper(4, "abl"))
      elif m.finit("ic"): (if m.dans(2, m.r2): m.couper 2 else: m.couper(2, "iqU"))
      elif m.finit("iv"): (if m.dans(2, m.r2): m.couper 2)
  elif x in F8:
    if m.dans(k, m.r2):
      m.couper k; suite = false
      if m.finit("at") and m.dans(2, m.r2):
        m.couper 2
        if m.finit("ic"): (if m.dans(2, m.r2): m.couper 2 else: m.couper(2, "iqU"))
  elif x == "eaux": (m.couper(4, "eau"); suite = false)
  elif x == "aux": (if m.dans(3, m.r1): (m.couper(3, "al"); suite = false))
  elif x in F11:
    if m.dans(k, m.r2): (m.couper k; suite = false)
    elif m.dans(k, m.r1): (m.couper(k, "eux"); suite = false)
  elif x in F12: (if m.dans(k, m.r1) and m.s.len > k and not voy(m.s[m.s.len - k - 1]): (m.couper k; suite = false))
  elif x == "amment": (if m.dans(6, m.rv): m.couper(6, "ant"))
  elif x == "emment": (if m.dans(6, m.rv): m.couper(6, "ent"))
  elif x in F15: (if m.dans(k + 1, m.rv) and voy(m.s[m.s.len - k - 1]): m.couper k)
  if suite:
    let a = m.plusLong(FA, m.rv)
    let ka = a.runeLen
    var fait = false
    if a != "" and m.s.len - ka - 1 >= m.rv and not voy(m.s[m.s.len - ka - 1]): (m.couper ka; fait = true)
    if not fait:
      let b = m.plusLong(@FB & @FC & @["ions"], m.rv)
      let kb = b.runeLen
      if b == "ions": (if m.dans(4, m.r2): m.couper 4)
      elif b in FB: m.couper kb
      elif b in FC:
        m.couper kb
        if m.finit("e") and m.dans(1, m.rv): m.couper 1
  if m.s != avant:
    if m.finit("Y"): m.couper(1, "i") elif m.finit("ç"): m.couper(1, "c")
  else:
    if m.finit("s") and m.s.len > 1 and m.s[^2] notin "aiouès".toRunes: m.couper 1
    let q = m.plusLong(["ion", "ier", "ière", "Ier", "Ière", "e"], m.rv)
    if q == "ion": (if m.dans(3, m.r2) and m.dans(4, m.rv) and m.s[^4] in [Rune('s'), Rune('t')]: m.couper 3)
    elif q == "e": m.couper 1
    elif q != "": m.couper(q.runeLen, "i")
  if m.finit("enn") or m.finit("onn") or m.finit("ett") or m.finit("ell") or m.finit("eill"): m.couper 1
  var i = m.s.high
  while i > 0 and not voy(m.s[i]): dec i
  if i >= 0 and i < m.s.high and m.s[i] in "éè".toRunes: m.s[i] = Rune('e')
  toLower($m.s)

# ---------------------------------------------------------------- anglais
proc voyE(r: Rune): bool = r in [Rune('a'), Rune('e'), Rune('i'), Rune('o'), Rune('u'), Rune('y')]
const
  EFixes = {"skis": "ski", "skies": "sky", "idly": "idl", "gently": "gentl", "ugly": "ugli", "early": "earli", "only": "onli", "singly": "singl"}.toTable
  EInvar = ["sky", "news", "howe", "atlas", "cosmos", "bias", "andes"].toHashSet
  E1a = ["inning", "outing", "canning", "herring", "earring", "proceed", "exceed", "succeed"].toHashSet
  E2 = {"tional": "tion", "enci": "ence", "anci": "ance", "abli": "able", "entli": "ent", "izer": "ize", "ization": "ize", "ational": "ate", "ation": "ate", "ator": "ate", "alism": "al", "aliti": "al",
    "alli": "al", "fulness": "ful", "ousli": "ous", "ousness": "ous", "iveness": "ive", "iviti": "ive", "biliti": "ble", "bli": "ble", "fulli": "ful", "lessli": "less", "ogi": "\1og", "li": "\1"}
  E3 = {"tional": "tion", "ational": "ate", "alize": "al", "icate": "ic", "iciti": "ic", "ical": "ic", "ful": "", "ness": "", "ative": "\1"}
  E4 = ["al", "ance", "ence", "er", "ic", "able", "ible", "ant", "ement", "ment", "ent", "ism", "ate", "iti", "ous", "ive", "ize", "ion"]
proc anglais(w0: string): string =
  var w = w0
  if w.runeLen < 3: return w
  if w in EFixes: return EFixes[w]
  if w in EInvar: return w
  var m = Mot(s: w.toRunes)
  if m.s[0] == Rune('\''): m.s.delete 0
  for i in 0 ..< m.s.len: (if m.s[i] == Rune('y') and (i == 0 or voyE(m.s[i - 1])): m.s[i] = Rune('Y'))
  let t = $m.s
  var d = 0
  for x in ["gener", "commun", "arsen", "inter", "univers", "past", "organ"]: (if t.startsWith(x): d = x.len)
  m.regions(voyE, d)
  proc courte(m: Mot): bool =
    ## la dernière syllabe est-elle courte ?
    let n = m.s.len
    if n == 2: return voyE(m.s[0]) and not voyE(m.s[1])
    n > 2 and not voyE(m.s[n - 3]) and voyE(m.s[n - 2]) and not voyE(m.s[n - 1]) and m.s[n - 1] notin [Rune('w'), Rune('x'), Rune('Y')]
  proc aVoyelle(m: Mot, k: int): bool = (for i in 0 ..< m.s.len - k: (if voyE(m.s[i]): return true))
  for x in ["'s'", "'s", "'"]: (if m.finit(x): (m.couper x.len; break))
  # pluriels
  if m.finit("sses"): m.couper(4, "ss")
  elif m.finit("ied") or m.finit("ies"): m.couper(3, (if m.s.len > 4: "i" else: "ie"))
  elif m.finit("us") or m.finit("ss"): discard
  elif m.finit("s"): (if m.aVoyelle(2): m.couper 1)
  if $m.s in E1a: return toLower($m.s)
  # -ed, -ing
  let x = m.plusLong(["eed", "eedly", "ed", "edly", "ing", "ingly"])
  if x == "ing" and m.s.len == 5 and m.s[1] == Rune('y'): (m.s.setLen 1; m.couper(0, "ie"))              # lying, dying
  elif x in ["eed", "eedly"]: (if m.s.len - x.len >= m.r1: m.couper(x.len, "ee"))
  elif x != "" and m.aVoyelle(x.len):
    m.couper x.len
    if m.finit("at") or m.finit("bl") or m.finit("iz"): m.couper(0, "e")
    elif m.s.len > 1 and m.s[^1] == m.s[^2] and m.s[^1] in "bdfgmnprt".toRunes: (if m.s.len > 3 or m.s[0] notin "aeo".toRunes: m.couper 1)
    elif m.courte and m.r1 >= m.s.len: m.couper(0, "e")
  if m.s.len > 2 and m.s[^1] in [Rune('y'), Rune('Y')] and not voyE(m.s[^2]): m.couper(1, "i")
  # suffixes
  var (q, par, l) = ("", "", 0)
  for (a, b) in E2: (if a.len > l and m.finit(a): (q = a; par = b; l = a.len))
  if q != "" and m.s.len - l >= m.r1:
    if q == "ogi": (if m.s.len > 3 and m.s[^4] == Rune('l'): m.couper(3, "og"))
    elif q == "li": (if m.s.len > 2 and m.s[^3] in "cdeghkmnrt".toRunes: m.couper 2)
    else: m.couper(l, par)
  (q, par, l) = ("", "", 0)
  for (a, b) in E3: (if a.len > l and m.finit(a): (q = a; par = b; l = a.len))
  if q != "" and m.s.len - l >= m.r1:
    if q == "ative": (if m.s.len - l >= m.r2: m.couper l) else: m.couper(l, par)
  let z = m.plusLong(E4)
  if z != "" and m.s.len - z.len >= m.r2: (if z != "ion" or m.s.len > 3 and m.s[^4] in [Rune('s'), Rune('t')]: m.couper z.len)
  if m.finit("e"):
    let n = m.s.len
    if n - 1 >= m.r2: m.couper 1
    elif n - 1 >= m.r1: (var y = m; y.couper 1; (if not y.courte: m = y))
  elif m.finit("ll") and m.s.len - 1 >= m.r2: m.couper 1
  toLower($m.s)

var dejaVus {.threadvar.}: array[Langue, Table[string, string]]
proc racine*(w: string, l: Langue): string =
  ## racine d'un mot en minuscules
  result = dejaVus[l].getOrDefault(w)
  if result.len > 0: return
  result = (case l
    of lgFr: francais(w)
    of lgEn: anglais(w))
  if result == "": result = w
  if dejaVus[l].len > 60_000: dejaVus[l].clear
  dejaVus[l][w] = result
proc debutCommun*(r: string): string =
  ## début que partagent les mots de racine r : les dernières lettres de la racine peuvent changer (joli, joy…)
  let n = r.runeLen
  r.runeSubStr(0, max(1, min(3, n - 1)))
const Vides: array[Langue, HashSet[string]] = [
  "au aux avec ce ces cet cette dans de des du elle elles en est et eux il ils je la le les leur leurs lui ma mais me mes moi mon ne nos notre nous on ont ou où par pas plus pour qu que qui sa sans se ses si son sont sur ta te tes toi ton tu un une vos votre vous c d j l m n s t y été être avait".split(' ').toHashSet,
  "a an and are as at be been but by can for from had has have he her him his if in into is it its me my no not of on or our she so that the their them then there these they this to was we were what when which who will with would you your".split(' ').toHashSet]
proc motVide*(w: string, l: Langue): bool = w in Vides[l]
proc languesDe*(x: string): tuple[ok: bool, l: seq[Langue]] =
  ## d'un nom ou d'un numéro (LCID). Inconnue de ce serveur : aucune langue, donc le mot exact
  let y = x.strip.toLowerAscii
  let n = (try: parseInt(y) except ValueError: -1)
  if n >= 0:
    return (n < 65536 and (n and 0x3FF) <= 0x92, (case n and 0x3FF
      of 0x0C: @[lgFr]
      of 0x09: @[lgEn]
      else: @[]))
  if y in ["french", "français", "francais", "fr"]: (true, @[lgFr])
  elif y in ["english", "british english", "us_english", "us english", "en", "anglais"]: (true, @[lgEn])
  elif y in ["neutral", "neutre"]: (true, @[])
  else: (y in ["german", "deutsch", "spanish", "español", "italian", "italiano", "portuguese", "dutch", "japanese", "russian", "brazilian", "swedish", "danish", "norwegian", "polish", "arabic", "korean", "turkish"], @[])
