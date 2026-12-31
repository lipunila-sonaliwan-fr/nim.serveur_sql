# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- fichiers décrits champ par champ : format natif de bcp, fichiers de format (.fmt et XML) ----
type
  ChampFmt = object
    genre: char                 ## 'n' natif, 'c' texte d'un octet, 'w' UTF-16
    typ: SqlType                ## type natif
    pre, lg: int                ## octets du préfixe de longueur ; longueur fixe ou maximale
    term: string
    code: int
    csv: bool
    col: int                    ## colonne du format, -1 : champ ignoré
  ColFmt = object
    nom: string
    typ: SqlType
    nul: bool
    champ, rang: int            ## champ qui la remplit ; rang dans la table (.fmt), 0 : non donné
  Format = ref object
    champs: seq[ChampFmt]
    cols: seq[ColFmt]
    xml: bool
  LecteurFmt = ref object
    f: File
    nom, t: string
    i, no, deb: int             ## place dans le tampon ; enregistrements lus ; début du dernier
    fini: bool
    fmt: Format
    q: char
proc formatKo(f, m: string) = raise err(4862, "Cannot bulk load because the file \"" & f & "\" could not be read. (fichier de format : " & m & ")")
proc tailleNative(t: SqlType): int =
  case t.id
  of tBit, tTiny: 1
  of tSmall: 2
  of tInt, tReal, tSmallMoney, tSmallDT: 4
  of tBig, tFloat, tMoney, tDateTime, tDateTime2: 8
  of tDate: 3
  of tTime: 5
  of tDTO: 10
  of tGuid: 16
  of tDec: 19
  of tTimestamp: 8
  else: -1
proc typeHote(n: string): tuple[g: char, t: SqlType] =
  ## noms de types des fichiers de format
  case n.toUpperAscii
  of "SQLCHAR", "SQLVARYCHAR", "SQLTEXT", "CHARLOB": ('c', ty(tVarchar, 8000))
  of "SQLNCHAR", "SQLNVARCHAR", "SQLNTEXT", "SQLXML": ('w', ty(tNVarchar, 4000))
  of "SQLBIT": ('n', ty(tBit))
  of "SQLTINYINT": ('n', ty(tTiny))
  of "SQLSMALLINT": ('n', ty(tSmall))
  of "SQLINT": ('n', ty(tInt))
  of "SQLBIGINT": ('n', ty(tBig))
  of "SQLFLT4": ('n', ty(tReal))
  of "SQLFLT8": ('n', ty(tFloat))
  of "SQLMONEY": ('n', ty(tMoney))
  of "SQLMONEY4": ('n', ty(tSmallMoney))
  of "SQLDECIMAL", "SQLNUMERIC": ('n', ty(tDec, 0, 18, 0))
  of "SQLDATETIME", "SQLDATETIM8": ('n', ty(tDateTime))
  of "SQLDATETIM4": ('n', ty(tSmallDT))
  of "SQLDATE": ('n', ty(tDate))
  of "SQLTIME": ('n', ty(tTime, 0, 0, 7))
  of "SQLDATETIME2": ('n', ty(tDateTime2, 0, 0, 7))
  of "SQLDATETIMEOFFSET": ('n', ty(tDTO, 0, 0, 7))
  of "SQLUNIQUEID": ('n', ty(tGuid))
  of "SQLBINARY", "SQLVARYBIN": ('n', ty(tVarbinary, 8000))
  of "SQLIMAGE", "SQLUDT": ('n', ty(tVarbinary, -1))
  of "SQLVARIANT": ('n', ty(tVariant))
  else: ('?', ty(tNull))
proc echappe(x: string): string =
  ## terminateur d'un fichier de format : \t \n \r \0 \\ et \xHH
  var i = 0
  while i < x.len:
    if x[i] == '\\' and i + 1 < x.len:
      inc i
      case x[i]
      of 't': result.add '\t'
      of 'n': result.add '\n'
      of 'r': result.add '\r'
      of '0': result.add '\0'
      of 'x', 'X':
        if i + 2 < x.len and x[i + 1 .. i + 2].allCharsInSet(HexDigits): (result.add chr(parseHexInt(x[i + 1 .. i + 2])); i += 2)
        else: result.add x[i]
      else: result.add x[i]
    else: result.add x[i]
    inc i
proc codeDe(coll: string, code: int): int =
  let c = coll.toUpperAscii
  if c.endsWith("_UTF8"): 65001 else: code
proc lireFmt(f, s: string, code: int): Format =
  ## fichier de format d'origine : version, nombre de champs, une ligne par champ
  result = Format()
  let ls = s.replace("\r", "").split('\n')
  if ls.len < 2: formatKo(f, "vide")
  var n = 0
  try: (discard parseFloat(ls[0].strip); n = parseInt(ls[1].strip)) except ValueError: formatKo(f, "les deux premières lignes donnent la version et le nombre de champs")
  if n < 1 or n > 4096 or ls.len < n + 2: formatKo(f, $n & " champs annoncés, " & $(ls.len - 2) & " lignes")
  for k in 1 .. n:
    let l = ls[k + 1]
    var p = 0
    proc mot(): string =
      while p < l.len and l[p] in Whitespace: inc p
      if p < l.len and l[p] == '"':
        inc p
        while p < l.len and l[p] != '"': ((if l[p] == '\\' and p + 1 < l.len: (result.add l[p]; inc p)); result.add l[p]; inc p)
        inc p
      else: (while p < l.len and l[p] notin Whitespace: (result.add l[p]; inc p))
    proc ent(quoi: string): int = (let m = mot(); (try: parseInt(m) except ValueError: (formatKo(f, "champ " & $k & ", " & quoi & " : « " & m & " »"); 0)))
    discard ent("numéro")
    let tn = mot()
    let (g, t) = typeHote(tn)
    if g == '?': formatKo(f, "champ " & $k & ", type inconnu « " & tn & " »")
    var c = ChampFmt(genre: g, typ: t, pre: ent("préfixe"), lg: ent("longueur"), term: echappe(mot()), col: -1)
    if c.pre notin [0, 1, 2, 4, 8]: formatKo(f, "champ " & $k & ", préfixe de " & $c.pre & " octets")
    let rang = ent("colonne")
    # le nom peut contenir des espaces : la collation est le dernier mot
    var r = l[min(p, l.len) .. ^1].strip
    var coll = ""
    if r.endsWith("\"\""): r = r[0 ..< ^2].strip
    else:
      let e = r.rfind({' ', '\t'})
      if e >= 0: (coll = r[e + 1 .. ^1].strip(chars = {'"'}); r = r[0 ..< e].strip)
    c.code = codeDe(coll, code)
    if g == 'n' and c.pre == 0 and c.term == "" and c.lg <= 0: c.lg = tailleNative(t)
    if c.pre == 0 and c.term == "" and c.lg <= 0: formatKo(f, "champ " & $k & " sans préfixe, ni longueur, ni terminateur")
    if rang > 0:
      c.col = result.cols.len
      var tt = t
      if g == 'c': tt = ty(tVarchar, (if c.lg in 1 .. 8000: c.lg else: -1))
      elif g == 'w': tt = ty(tNVarchar, (if c.lg in 2 .. 8000: c.lg div 2 else: -1))
      elif t.id == tVarbinary: tt = ty(tVarbinary, (if c.lg in 1 .. 8000: c.lg else: -1))
      result.cols.add ColFmt(nom: (if r == "": "C" & $k else: r), typ: tt, nul: true, champ: result.champs.len, rang: rang)
    result.champs.add c
proc lireFmtXml(f, s: string, code: int): Format =
  result = Format(xml: true)
  let d = (try: lireXml(s) except SqlErr as e: (formatKo(f, e.msg); nil))
  var rec, row: XN
  for x in d.ch:
    if x.k != xEl: continue
    if x.loc != "BCPFORMAT": formatKo(f, "l'élément BCPFORMAT est attendu")
    for y in x.ch: (if y.k == xEl: (if y.loc == "RECORD": rec = y elif y.loc == "ROW": row = y))
  if rec == nil or row == nil: formatKo(f, "RECORD ou ROW manque")
  proc at(x: XN, n: string): string = (for a in x.at: (if a.loc == n: return a.v))
  proc ent(x: XN, n: string, def = 0): int =
    let v = x.at(n)
    if v == "": return def
    try: parseInt(v) except ValueError: (formatKo(f, n & "=\"" & v & "\""); 0)
  var ids: Table[string, int]
  for x in rec.ch:
    if x.k != xEl: continue
    if x.loc != "FIELD": formatKo(f, "élément « " & x.nom & " » inattendu dans RECORD")
    let id = x.at("ID")
    if id == "" or id in ids: formatKo(f, "ID de champ absent ou répété « " & id & " »")
    let g = x.at("type")
    var c = ChampFmt(col: -1, code: codeDe(x.at("COLLATION"), code), genre: (if g.startsWith("Native"): 'n' elif g.startsWith("NChar"): 'w' else: 'c'))
    if g.endsWith("Fixed"): (c.lg = x.ent("LENGTH"); (if c.genre == 'w': c.lg *= 2))
    elif g.endsWith("Prefix"): (c.pre = x.ent("PREFIX_LENGTH"); c.lg = x.ent("MAX_LENGTH"))
    elif g.endsWith("Term"):
      c.term = echappe(x.at("TERMINATOR")); c.lg = x.ent("MAX_LENGTH")
      if c.term == "": formatKo(f, "champ " & id & " : TERMINATOR manque")
      if c.genre == 'w': c.term = u16(c.term)
    else: formatKo(f, "champ " & id & " : type « " & g & " » inconnu")
    if g.endsWith("Prefix") and c.pre notin [1, 2, 4, 8] or g.endsWith("Fixed") and c.lg <= 0: formatKo(f, "champ " & id & " : longueur incorrecte")
    ids[id] = result.champs.len
    result.champs.add c
  for x in row.ch:
    if x.k != xEl: continue
    let (src, nom) = (x.at("SOURCE"), x.at("NAME"))
    if src notin ids: formatKo(f, "colonne « " & nom & " » : le champ " & src & " n'existe pas")
    let k = ids[src]
    if result.champs[k].col >= 0: formatKo(f, "le champ " & src & " alimente deux colonnes")
    let tn = x.at("type")
    var (g, t) = (if tn == "": ('c', ty(tVarchar, 8000)) else: typeHote(tn))
    if g == '?': formatKo(f, "colonne « " & nom & " » : type « " & tn & " » inconnu")
    let lg = x.ent("LENGTH", (if result.champs[k].lg > 0: (if result.champs[k].genre == 'w': result.champs[k].lg div (if result.champs[k].pre == 0 and result.champs[k].term == "": 2 else: 1) else: result.champs[k].lg) else: 0))
    case t.id
    of tVarchar, tVarbinary: t.len = (if tn in ["SQLTEXT", "CharLOB", "SQLIMAGE", "SQLUDT"] or lg > 8000: -1 elif lg > 0: lg else: 8000)
    of tNVarchar: t.len = (if tn == "SQLNTEXT" or lg > 4000: -1 elif lg > 0: lg else: 4000)
    of tDec: (t.prec = clamp(x.ent("PRECISION", 18), 1, 38); t.scale = clamp(x.ent("SCALE", 0), 0, t.prec.int))
    of tTime, tDateTime2, tDTO: t.scale = clamp(x.ent("SCALE", 7), 0, 7)
    else: discard
    result.champs[k].typ = t
    result.champs[k].col = result.cols.len
    result.cols.add ColFmt(nom: nom, typ: t, nul: x.at("NULLABLE").toUpperAscii != "NO", champ: k)
  if result.cols.len == 0: formatKo(f, "aucune colonne")
proc lireFormat(chemin: string, code: int): Format =
  let f = (if chemin.isAbsolute: chemin else: srv.cfg.importDir / chemin)
  var s: string
  try: s = readFile(f) except IOError, OSError: raise err(4860, "Cannot bulk load. The file \"" & f & "\" does not exist or you don't have file access rights.")
  if s.startsWith("\xFF\xFE"): s = from16(s[2 .. ^1])
  if s.startsWith("\xEF\xBB\xBF"): s = s[3 .. ^1]
  if s.strip.startsWith("<"): lireFmtXml(f, s, code) else: lireFmt(f, s, code)
proc formatNatif(t: Tbl, large: bool, code: int): Format =
  ## ce qu'écrit « bcp … out -n » (-N : large, textes en UTF-16) : toutes les colonnes, dans l'ordre de la table
  result = Format()
  for i, c in t.cols:
    let y = c.typ
    var f = ChampFmt(genre: 'n', typ: y, code: code, col: result.cols.len)
    case y.id
    of tChar, tVarchar: (f.genre = (if large: 'w' else: 'c'); f.pre = (if y.len < 0: 8 else: 2))
    of tNChar, tNVarchar: (f.genre = 'w'; f.pre = (if y.len < 0: 8 else: 2))
    of tXml, tJson: (f.genre = 'w'; f.pre = 8)
    of tVector, tGeog, tGeom: raise err(4866, "Le format natif ne convient pas à la colonne " & c.name & " (" & y.baseName & ") : employez un fichier CSV ou Parquet.")
    of tText: (f.genre = (if large: 'w' else: 'c'); f.pre = 4)
    of tNText: (f.genre = 'w'; f.pre = 4)
    of tBinary, tTimestamp: f.pre = 2
    of tVarbinary: f.pre = (if y.len < 0: 8 else: 2)
    of tImage, tVariant: f.pre = 4
    of tDec, tGuid: f.pre = 1
    else: (f.lg = tailleNative(y); f.pre = (if c.nullable: 1 else: 0))
    result.cols.add ColFmt(nom: c.name, typ: y, nul: true, champ: result.champs.len, rang: i + 1)
    result.champs.add f

# ---------------------------------------------------------------- lecture
proc ouvrirFmt(chemin: string, fmt: Format, csv: bool, q: char): LecteurFmt =
  result = LecteurFmt(nom: chemin, fmt: fmt, q: q)
  if csv: (for c in fmt.champs.mitems: c.csv = c.genre == 'c' and c.term != "")
  if dirExists(chemin) or not open(result.f, chemin, fmRead): raise err(4860, "Cannot bulk load. The file \"" & chemin & "\" does not exist or you don't have file access rights.")
  # une marque d'ordre des octets n'a de sens que devant du texte
  var t = newString(3)
  t.setLen result.f.readBuffer(addr t[0], 3)
  let g = fmt.champs[0]
  result.f.setFilePos(if g.pre == 0 and g.genre == 'c' and t == "\xEF\xBB\xBF": 3 elif g.pre == 0 and g.genre == 'w' and t.startsWith("\xFF\xFE"): 2 else: 0)
proc fermer(l: LecteurFmt) = (if l != nil and l.f != nil: (l.f.close; l.f = nil))
proc avoir(l: LecteurFmt, n: int): bool =
  ## n octets à partir de l.i sont-ils dans le tampon ?
  while l.t.len - l.i < n:
    if l.fini: return false
    if l.deb > 1 shl 20: (l.t = l.t[l.deb .. ^1]; l.i -= l.deb; l.deb = 0)
    let o = l.t.len
    let m = max(1 shl 20, min(n, 1 shl 28))
    l.t.setLen o + m
    let k = l.f.readBuffer(addr l.t[o], m)
    l.t.setLen o + k
    if k < m: l.fini = true
  true
proc tronque(l: LecteurFmt, k: int) = raise err(4832, "Bulk load: An unexpected end of file was encountered in the data file. (enregistrement " & $l.no & ", champ " & $(k + 1) & " de \"" & l.nom & "\")")
proc decoder(l: LecteurFmt, c: ChampFmt, k: int, b: string, r: var Champ) =
  ## octets d'un champ -> valeur native ou texte
  case c.genre
  of 'c': r.s = (if connue(c.code): deCp(b, c.code) elif c.code in [0, 65001] and validateUtf8(b) >= 0: de1252(b) else: b)
  of 'w':
    if b.len mod 2 != 0: raise err(4864, "impair")
    r.s = from16(b)
    if r.s.startsWith("\xEF\xBB\xBF") and c.pre > 0: r.s = r.s[3 .. ^1]
  else:
    let z = tailleNative(c.typ)
    r.natif = true
    r.t = c.typ
    if z > 0 and b.len != z and not (c.typ.id == tDec and b.len in 3 .. 18) and not (c.typ.id in {tTiny, tSmall, tInt, tBig} and b.len in [1, 2, 4, 8]):
      raise err(4832, "Bulk load: " & $b.len & " octets au lieu de " & $z & " (enregistrement " & $l.no & ", champ " & $(k + 1) & " de \"" & l.nom & "\") : le fichier n'est pas au format annoncé.")
    case c.typ.id
    of tDec:
      if b[0].ord notin 1 .. 38 or b[1].ord > b[0].ord or b[2].ord > 1: raise err(4864, "décimal")
      r.t = ty(tDec, 0, b[0].ord, b[1].ord)
      r.v = rdRaw(b[2 .. ^1], r.t)
    of tVariant:
      var x = ""
      x.le b.len, 4
      r.v = rdVal(Rdr(b: x & b), r.t, false)
    of tTime, tDateTime2, tDTO: (r.t.scale = 7; r.v = rdRaw(b, r.t))
    else: r.v = rdRaw(b, r.t)
proc suivante(l: LecteurFmt, r: var seq[Champ]): bool =
  ## l'enregistrement suivant ; un champ pour chaque colonne du format. Faux à la fin du fichier
  l.deb = l.i
  if not l.avoir(1): return false
  inc l.no
  r.setLen 0
  r.setLen l.fmt.cols.len
  for k, c in l.fmt.champs:
    var b: string
    var nul, guil = false
    if c.pre > 0:
      if not l.avoir(c.pre): l.tronque(k)
      var n = 0'i64
      for j in 0 ..< c.pre: n = n or (l.t[l.i + j].int64 shl (8 * j))
      let aucun = (if c.pre == 8: -1'i64 else: (1'i64 shl (8 * c.pre)) - 1)
      l.i += c.pre
      if n == aucun: nul = true
      elif n < 0 or n > 1 shl 31: raise err(4832, "Bulk load: longueur " & $n & " impossible (enregistrement " & $l.no & ", champ " & $(k + 1) & " de \"" & l.nom & "\") : le fichier n'est pas au format annoncé.")
      else:
        if not l.avoir(n.int): l.tronque(k)
        b = l.t[l.i ..< l.i + n.int]
        l.i += n.int
        if n == 0 and c.typ.id == tVariant and c.genre == 'n': nul = true
      if c.term != "":
        if l.avoir(c.term.len) and l.t.continuesWith(c.term, l.i): l.i += c.term.len
        elif k < l.fmt.champs.high or l.avoir(1): raise err(4832, "Bulk load: terminateur absent (enregistrement " & $l.no & ", champ " & $(k + 1) & " de \"" & l.nom & "\").")
      elif false: discard
    elif c.term != "":
      let pas = (if c.genre == 'w': 2 else: 1)
      var j = 0
      if c.csv and l.avoir(1) and l.t[l.i] == l.q:
        guil = true
        j = 1
        while true:
          if not l.avoir(j + 1): l.tronque(k)
          if l.t[l.i + j] == l.q:
            if l.avoir(j + 2) and l.t[l.i + j + 1] == l.q: (b.add l.q; j += 2; continue)
            inc j
            break
          b.add l.t[l.i + j]
          inc j
        while l.avoir(j + 1) and l.t[l.i + j] == ' ': inc j
      let d = j
      while true:
        if not l.avoir(j + c.term.len):
          if k == l.fmt.champs.high: (j = l.t.len - l.i; break)       # la dernière ligne peut se passer de terminateur
          l.tronque(k)
        if l.t[l.i + j] == c.term[0] and l.t.continuesWith(c.term, l.i + j): break
        j += pas
      if guil: (if j > d: raise err(4832, "Bulk load: texte après un guillemet fermant (enregistrement " & $l.no & ", champ " & $(k + 1) & " de \"" & l.nom & "\")."))
      else: b = l.t[l.i ..< l.i + j]
      l.i = min(l.t.len, l.i + j + c.term.len)
      nul = b.len == 0 and not guil
      if b == "\0" and c.genre == 'c' or b == "\0\0" and c.genre == 'w': b = ""       # bcp écrit ainsi une chaîne vide
    else:
      if not l.avoir(c.lg): l.tronque(k)
      b = l.t[l.i ..< l.i + c.lg]
      l.i += c.lg
      if c.genre != 'n': nul = b.allCharsInSet({' ', '\0'})
    if c.col >= 0:
      r[c.col].nul = nul
      r[c.col].cite = not nul
      if not nul:
        try: l.decoder(c, k, b, r[c.col])
        except SqlErr as e:
          if e.num != 4864: raise e
          r[c.col].faux = true
  true
proc brut(l: LecteurFmt): string = l.t[l.deb ..< l.i]
