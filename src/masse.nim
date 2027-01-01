# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- BULK INSERT et OPENROWSET(BULK …) : textes délimités, CSV et Parquet ----
type
  Champ = object
    s: string
    cite: bool                  ## entre guillemets : une chaîne vide n'est alors pas NULL
    nul, natif, faux: bool      ## fichier décrit champ par champ : absent ; valeur déjà typée ; octets illisibles
    v: Value
    t: SqlType
  Lecteur = ref object          ## fichier texte, lu par blocs
    f: File
    nom, tampon, ft, rt: string
    i, no: int                  ## place dans le tampon ; numéro de la dernière ligne rendue
    fini, csv, brutes: bool
    q: char
    code: int                   ## 65001, 1252, 1200 (UTF-16 petit-boutiste), 1201 ; 0 : UTF-8, ou Windows-1252 si ce n'en est pas
    reste, brut: string
    finN: bool                  ## fin de ligne « \n » : un « \r » qui précède en fait partie
  OptsMasse = object
    format, ft, rt, code, fichierErr, seul, ficFormat, natif: string
    prem, dern, maxErr, lot: int
    q: char
    entete, garderNul, garderId, declen, controle: bool
const Bloc1 = 1 shl 20
include formats

proc terminateur(x: string): string =
  ## '\t', '\n', '\r', '\0', '\\' ou 0x0a
  if x.len > 2 and x[0] == '0' and x[1] in {'x', 'X'} and x.len mod 2 == 0 and x[2 .. ^1].allCharsInSet(HexDigits): return parseHexStr(x[2 .. ^1])
  x.multiReplace(("\\t", "\t"), ("\\n", "\n"), ("\\r", "\r"), ("\\0", "\0"), ("\\\\", "\\"))
proc de16(l: Lecteur, s: string, dernier: bool): string =
  ## UTF-16 vers UTF-8 ; un caractère coupé entre deux blocs attend le suivant
  let x = l.reste & s
  let gros = l.code == 1201
  proc u(i: int): int = (if gros: x[i].ord * 256 + x[i + 1].ord else: x[i].ord + 256 * x[i + 1].ord)
  var i = 0
  while i + 1 < x.len:
    let a = u(i)
    if a in 0xD800 .. 0xDBFF:
      if i + 3 >= x.len:
        if dernier: (i = x.len; break)
        break
      result.add $Rune(0x10000 + ((a - 0xD800) shl 10) + (u(i + 2) - 0xDC00)); i += 4
    else: (result.add $Rune(a); i += 2)
  l.reste = x[min(i, x.len) .. ^1]
proc remplir(l: Lecteur): bool =
  ## ajoute un bloc au tampon ; faux à la fin du fichier
  if l.fini: return false
  var b = newString(Bloc1)
  let n = l.f.readBuffer(addr b[0], Bloc1)
  b.setLen n
  if n < Bloc1: l.fini = true
  if l.code in [1200, 1201]: b = l.de16(b, l.fini)
  if l.i > 0: l.tampon = l.tampon[l.i .. ^1]
  l.i = 0
  l.tampon.add b
  n > 0
proc introuvable(n: string) = raise err(4860, "Cannot bulk load. The file \"" & n & "\" does not exist or you don't have file access rights.")
proc ouvrirTexte(chemin: string, o: OptsMasse): Lecteur =
  result = Lecteur(nom: chemin, ft: o.ft, rt: o.rt, q: o.q, csv: o.format == "CSV", finN: o.rt == "\n")
  if dirExists(chemin) or not open(result.f, chemin, fmRead): introuvable(chemin)
  let c = o.code.toUpperAscii
  result.code = (case c
    of "": 0
    of "ACP", "1252": 1252
    of "65001", "UTF-8", "UTF8": 65001
    of "RAW", "OEM": 0
    of "1200", "WIDECHAR": 1200
    of "1201": 1201
    of "28591": 1252
    elif o.code.allCharsInSet(Digits) and o.code.len in 3 .. 5 and connue(parseInt(o.code)): parseInt(o.code)
    else: raise err(2775, "The code page " & o.code & " is not supported by the server."))
  var t = newString(3)
  t.setLen result.f.readBuffer(addr t[0], 3)
  let bom = (if t == "\xEF\xBB\xBF": 3 elif t.startsWith("\xFF\xFE"): 2 elif t.startsWith("\xFE\xFF"): 2 else: 0)
  if bom == 3: result.code = 65001
  elif bom == 2: result.code = (if t[0] == '\xFF': 1200 else: 1201)
  result.f.setFilePos(bom)
proc codePage(o: OptsMasse): int =
  case o.code.toUpperAscii
  of "ACP", "1252", "28591": 1252
  of "65001", "UTF-8", "UTF8": 65001
  of "", "RAW", "OEM", "WIDECHAR", "1200": 0
  elif o.code.allCharsInSet(Digits) and o.code.len in 3 .. 5 and connue(parseInt(o.code)): parseInt(o.code)
  else: raise err(2775, "The code page " & o.code & " is not supported by the server.")
proc fermer(l: Lecteur) = (if l != nil and l.f != nil: (l.f.close; l.f = nil))
proc texte(l: Lecteur, a, b: int): string =
  result = l.tampon[a ..< b]
  if l.code > 0 and connue(l.code): result = deCp(result, l.code)
  elif l.code in [0, 65001] and validateUtf8(result) >= 0: result = de1252(result)
template est(t, m: string, i: int): bool = (i + m.len <= t.len and t[i] == m[0] and (m.len == 1 or t.continuesWith(m, i)))
proc suivante(l: Lecteur, r: var seq[Champ]): bool =
  ## la ligne suivante, découpée ; faux à la fin
  r.setLen 0
  while true:
    if l.i >= l.tampon.len and not l.remplir: return false
    # une ligne entière doit tenir dans le tampon
    var j = l.i
    var deb = j
    var cite, fin = false
    var c = Champ()
    var accum = ""
    var guil = false
    let ch = r.len
    template t: untyped = l.tampon
    template clore(a, b: int) =
      if guil: (c.s = accum & l.texte(a, b).strip(leading = false, chars = {' '}); c.cite = true) else: c.s = l.texte(a, b)
      r.add c; c = Champ(); accum = ""; guil = false
    while true:
      if j >= t.len or not cite and j + max(l.rt.len, l.ft.len) > t.len and not l.fini:
        if l.fini: break
        let d = l.i
        discard l.remplir
        j -= d; deb -= d
        continue
      if cite:
        if t[j] == l.q:
          if j + 1 >= t.len and not l.fini: (let d = l.i; discard l.remplir; j -= d; deb -= d; continue)
          if j + 1 < t.len and t[j + 1] == l.q: (accum.add l.texte(deb, j + 1); j += 2; deb = j; continue)
          accum.add l.texte(deb, j); cite = false; inc j; deb = j
          continue
        inc j
        continue
      if l.csv and t[j] == l.q and j == deb and not guil: (cite = true; guil = true; inc j; deb = j; continue)
      if l.rt.len > l.ft.len and l.ft.len > 0 and l.rt.startsWith(l.ft) and est(t, l.rt, j): (fin = true; break)       # « |\n » : le dernier champ finit aussi par un séparateur
      if l.ft.len > 0 and est(t, l.ft, j): (clore(deb, j); j += l.ft.len; deb = j; continue)
      if l.rt.len > 0 and est(t, l.rt, j): (fin = true; break)
      inc j
    inc l.no
    if cite: raise err(4832, "Bulk load: An unexpected end of file was encountered in the data file. (guillemet non refermé, ligne " & $l.no & ")")
    let bout = (if fin and l.finN and j > deb and t[j - 1] == '\r': j - 1 else: j)
    clore(deb, min(bout, t.len))
    if l.brutes: l.brut = l.texte(l.i, min(j, t.len))
    l.i = (if fin: j + l.rt.len else: t.len)
    if r.len == ch + 1 and r[^1].s == "" and not r[^1].cite:      # ligne vide
      r.setLen 0
      if l.i >= t.len and l.fini: return false
      continue
    return true

# ---------------------------------------------------------------- options
proc optionsMasse(s: Sess, os: seq[SelItem]): OptsMasse =
  result = OptsMasse(prem: 1, dern: 0, maxErr: 10, q: '"', lot: 0)
  var ftVu, rtVu = false
  for x0 in os:
    let x = x0
    var v = ""
    if x.e != nil:
      let ce = s.compile(x.e, nil)
      let w = ce.f(newCtx(s))
      if not w.isNull: v = toStr(w, ce.t)
    proc ent(): int = (try: parseInt(v.strip) except ValueError: raise err(102, "Incorrect syntax near '" & v & "'.", 15))
    proc oui(): bool = x.e == nil or v.toUpperAscii in ["TRUE", "ON", "1"]
    case x.alias
    of "FORMAT":
      result.format = v.toUpperAscii
      if result.format notin ["CSV", "PARQUET"]: raise err(4870, "FORMAT = '" & v & "' n'est pas pris en charge : CSV ou PARQUET.")
    of "FIELDTERMINATOR", "FIELD_TERMINATOR": (result.ft = terminateur(v); ftVu = true)
    of "ROWTERMINATOR", "ROW_TERMINATOR": (result.rt = terminateur(v); rtVu = true)
    of "FIELDQUOTE", "FIELD_QUOTE": (if v.len != 1: raise err(4870, "FIELDQUOTE attend un seul caractère."); result.q = v[0])
    of "FIRSTROW", "FIRST_ROW": result.prem = max(1, ent())
    of "LASTROW": result.dern = ent()
    of "MAXERRORS": result.maxErr = ent()
    of "BATCHSIZE": result.lot = ent()
    of "CODEPAGE": result.code = v
    of "DATAFILETYPE":
      case v.toLowerAscii
      of "native", "widenative": result.natif = v.toLowerAscii
      of "widechar": result.code = "WIDECHAR"
      of "char": discard
      else: raise err(4870, "DATAFILETYPE = '" & v & "' : char, widechar, native ou widenative.")
    of "FORMATFILE": result.ficFormat = v
    of "ERRORFILE": result.fichierErr = v
    of "HEADER_ROW": result.entete = oui()
    of "KEEPNULLS": result.garderNul = true
    of "KEEPIDENTITY": result.garderId = true
    of "FIRE_TRIGGERS": result.declen = true
    of "SINGLE_BLOB", "SINGLE_CLOB", "SINGLE_NCLOB": result.seul = x.alias
    of "CHECK_CONSTRAINTS": result.controle = true          # sinon, ni CHECK ni clé étrangère ne sont vérifiés
    of "TABLOCK", "ORDER", "ROWS_PER_BATCH", "KILOBYTES_PER_BATCH", "PARSER_VERSION": discard       # de simples conseils
    of "DATA_SOURCE", "FORMATFILE_DATA_SOURCE", "ERRORFILE_DATA_SOURCE", "DATA_COMPRESSION": raise err(4870, "L'option " & x.alias & " n'est pas prise en charge.")
    else: raise err(155, "'" & x.alias & "' is not a recognized BULK option.", 15)
  if not ftVu or result.ft == "": result.ft = (if result.format == "CSV": "," else: "\t")
  if not rtVu or result.rt == "": result.rt = "\n"
proc cheminMasse(s: Sess, e: Expr): seq[string] =
  ## un fichier, ou plusieurs si le nom contient * ; un chemin relatif part du dossier des imports
  let ce = s.compile(e, nil)
  let v = ce.f(newCtx(s))
  var c = (if v.isNull: "" else: toStr(v, ce.t).strip)
  if c == "" or '\0' in c: introuvable(c)
  if c.toLowerAscii.startsWith("http:") or c.toLowerAscii.startsWith("https:") or c.toLowerAscii.startsWith("abfss:"): raise err(4870, "Seuls les fichiers du serveur peuvent être lus : « " & c & " » est une adresse.")
  if not c.isAbsolute: c = srv.cfg.importDir / c
  if '*' in c or '?' in c:
    for f in walkFiles(c): result.add f
    result.sort
    if result.len == 0: introuvable(c)
  else: result.add c
proc quiRemplit(x: string, t: SqlType): Value =
  ## un champ de texte devient une valeur du type demandé
  let x = (if x == "\0": "" else: x)         # bcp écrit ainsi une chaîne vide
  if t.id in Bins: return convertTo(sv(if x.startsWith("0x"): x else: "0x" & x), ty(tNVarchar, -1), t, 1)
  if t.id in Strs:
    if t.len > 0 and x.len > t.len and charLen(trimEnd(x)) > t.len: raise err(4863, "truncation")
    return convertTo(sv(x), ty(tNVarchar, -1), t)
  if t.id notin Strs and x.strip == "": raise err(4864, "vide")
  convertTo(sv(x.strip), ty(tNVarchar, -1), t)

proc valeurDe(c: Champ, t: SqlType): Value =
  if c.faux: raise err(4864, "illisible")
  if not c.natif: return quiRemplit(c.s, t)
  if t.id in Strs + {tBinary, tVarbinary} and c.v.kind in {vStr, vBin} and t.len > 0:
    let n = (if c.v.kind == vBin: c.v.s[].len else: charLen(trimEnd(c.v.s[])))
    if n > t.len: raise err(4863, "truncation")
  convertTo(c.v, c.t, t)
proc natifDecimal(l: LecteurFmt, cols: var seq[RCol]) =
  ## le fichier porte la précision et l'échelle de chaque décimal ; un .fmt ne les dit pas
  var ch: seq[Champ]
  var n = 0
  while n < 200 and l.suivante(ch):
    inc n
    for j, c in ch: (if c.natif and c.t.id == tDec: cols[j].typ = ty(tDec, 0, 38, (if n == 1: c.t.scale.int else: max(cols[j].typ.scale.int, c.t.scale.int))))

# ---------------------------------------------------------------- Parquet
template pourMasse(nom: string, body: untyped) =
  try: body
  except PqErr as e: raise err(4870, "Cannot bulk load because the file \"" & nom & "\" could not be read: " & e.msg & ".")
  except IOError, OSError: introuvable(nom)
  except IndexDefect, RangeDefect: raise err(4870, "Cannot bulk load because the file \"" & nom & "\" is damaged.")
proc typeDe(c: PqCol): SqlType =
  case c.t
  of pBool: ty(tBit)
  of pF32: ty(tReal)
  of pF64: ty(tFloat)
  of pI96: ty(tDateTime2, 0, 0, 7)
  of pI32, pI64:
    case c.l
    of lDecimal: ty(tDec, 0, max(1, c.prec), c.scale)
    of lDate: ty(tDate)
    of lTime: ty(tTime, 0, 0, (if c.unit == uMs: 3 elif c.unit == uUs: 6 else: 7))
    of lTimestamp: ty(tDateTime2, 0, 0, (if c.unit == uMs: 3 elif c.unit == uUs: 6 else: 7))
    else:
      let b = (if c.t == pI32: min(c.bits, 32) else: c.bits)
      if b <= 8 and not c.signed: ty(tTiny) elif b < 16 or b == 16 and c.signed: ty(tSmall) elif b < 32 or b == 32 and c.signed: ty(tInt) else: ty(tBig)
  of pFixed, pBytes:
    case c.l
    of lString: ty(tNVarchar, -1)
    of lDecimal: ty(tDec, 0, clamp(c.prec, 1, 38), c.scale)
    of lUuid: ty(tGuid)
    else: ty(tVarbinary, -1)
proc typesDe(p: PqLu): seq[SqlType] =
  ## types des colonnes ; un fichier écrit par ce serveur porte ses types SQL exacts
  for c in p.cols: result.add typeDe(c)
  for (k, v) in p.kv:
    if k != "sonaliwan.colonnes": continue
    var i = 0
    for j, c in p.cols:
      if not v.continuesWith(c.name & " ", i): return
      i += c.name.len + 1
      let f = (if j < p.cols.high: v.find(", " & p.cols[j + 1].name & " ", i) else: v.len)
      if f < 0: return
      try: result[j] = parseType(v[i ..< f]) except SqlErr: return
      i = f + 2
proc groupeEnLignes(p: PqLu, g: int, quelles: seq[int], ts: seq[SqlType], rows: var Rows) =
  var cs: seq[ColData]
  for i in quelles:
    let c = newCol(ts[i])
    c.duLot(ts[i], p.cols[i], p.lireColonne(g, i))
    cs.add c
  for r in 0 ..< p.lignesDe(g):
    var x = newSeqOfCap[Value](cs.len)
    for c in cs: x.add c.get(r)
    rows.add x

# ---------------------------------------------------------------- OPENROWSET(BULK …)
proc optsDe(src: Src): seq[SelItem] =
  var k = 1
  while k < src.args.len: (result.add SelItem(alias: src.args[k].val.s[], e: (if src.args[k + 1].k == ekSlot: nil else: src.args[k + 1])); k += 2)
proc ouvrirMasse(s: Sess, src: Src): Rel =
  let o = s.optionsMasse(optsDe(src))
  let fs = s.cheminMasse(src.args[0])
  result = relOf(@[])
  if o.seul != "":
    let t = (case o.seul
      of "SINGLE_BLOB": ty(tVarbinary, -1)
      of "SINGLE_CLOB": ty(tVarchar, -1)
      else: ty(tNVarchar, -1))
    result.cols.add RCol(name: "BulkColumn", typ: t, nullable: true)
    if s.dry > 0: return
    for f in fs:
      var x: string
      try: x = readFile(f) except IOError, OSError: introuvable(f)
      if o.seul == "SINGLE_BLOB": result.rows.add @[binv(x)]
      else:
        let l = Lecteur(code: (if o.seul == "SINGLE_NCLOB" or x.startsWith("\xFF\xFE"): 1200 else: 0))
        if x.startsWith("\xEF\xBB\xBF"): x = x[3 .. ^1]
        elif l.code == 1200: x = l.de16((if x.startsWith("\xFF\xFE"): x[2 .. ^1] else: x), true)
        if l.code != 1200 and validateUtf8(x) >= 0: x = de1252(x)
        result.rows.add @[sv(x)]
    return
  if o.format == "PARQUET":
    for k, f in fs:
      pourMasse(f):
        if not fileExists(f): introuvable(f)
        let p = ouvrir(f)
        let ts = typesDe(p)
        var qs: seq[int]
        if src.jcols.len == 0: (for i in 0 ..< p.cols.len: qs.add i)
        else:
          for j, c in src.jcols:
            let nom = (if c.path == "" or c.path.allCharsInSet(Digits): c.name else: c.path.strip(chars = {'$', '.'}))
            var q = -1
            if c.path != "" and c.path.allCharsInSet(Digits): q = parseInt(c.path) - 1
            else: (for i, x in p.cols: (if ciEq(x.name, nom): q = i))
            if q < 0 or q >= p.cols.len: raise err(207, "Invalid column name '" & nom & "'.")
            qs.add q
        if k == 0: (for j, q in qs: result.cols.add RCol(name: (if src.jcols.len > 0: src.jcols[j].name else: p.cols[q].name), typ: (if src.jcols.len > 0: src.jcols[j].typ else: ts[q]), nullable: true))
        elif qs.len != result.cols.len: raise err(4870, "Le fichier \"" & f & "\" n'a pas les mêmes colonnes que le premier.")
        if s.dry > 0: return
        for g in 0 ..< p.nbGroupes:
          s.check
          var r = newRows()
          p.groupeEnLignes(g, qs, ts, r)
          for i in 0 ..< r.len:
            var x = r[i]
            for j in 0 ..< x.len: (if not same(ts[qs[j]], result.cols[j].typ): x[j] = convertTo(x[j], ts[qs[j]], result.cols[j].typ))
            result.rows.add x
    return
  if o.natif != "": raise err(4870, "OPENROWSET lit le format natif à travers un fichier de format (FORMATFILE).")
  if o.ficFormat != "":
    let fm = lireFormat(o.ficFormat, o.codePage)
    var qs: seq[int]
    if src.jcols.len == 0: (for i, c in fm.cols: (qs.add i; result.cols.add RCol(name: c.nom, typ: c.typ, nullable: true)))
    else:
      for c in src.jcols:
        var q = -1
        if c.path != "" and c.path.allCharsInSet(Digits): q = parseInt(c.path) - 1
        else: (for i, x in fm.cols: (if ciEq(x.nom, c.name): q = i))
        if q < 0 or q >= fm.cols.len: raise err(207, "Invalid column name '" & c.name & "'.")
        qs.add q
        result.cols.add RCol(name: c.name, typ: c.typ, nullable: true)
    if not fm.xml and src.jcols.len == 0 and fm.champs.anyIt(it.genre == 'n' and it.typ.id == tDec):
      let l = ouvrirFmt(fs[0], fm, o.format == "CSV", o.q)
      defer: l.fermer
      l.natifDecimal(result.cols)
    if s.dry > 0: return
    for f in fs:
      let l = ouvrirFmt(f, fm, o.format == "CSV", o.q)
      defer: l.fermer
      var ch: seq[Champ]
      var saute = o.prem - 1 + ord(o.entete)
      while l.suivante(ch):
        if saute > 0: (dec saute; continue)
        if o.dern > 0 and l.no > o.dern: break
        s.check
        var x = newSeq[Value](qs.len)
        for j, q in qs:
          if ch[q].nul:
            if fm.xml and not fm.cols[q].nul: raise err(4869, "The bulk load failed. Unexpected NULL value in data file row " & $l.no & ", column " & $(q + 1) & ". The destination column (" & fm.cols[q].nom & ") is defined as NOT NULL.")
            x[j] = Null
          else:
            try: x[j] = valeurDe(ch[q], result.cols[j].typ)
            except SqlErr as e: raise err((if e.num == 4863: 4863 else: 4864), "Bulk load data conversion error (" & (if e.num == 4863: "truncation" else: "type mismatch or invalid character for the specified codepage") & ") for row " & $l.no & ", column " & $(q + 1) & " (" & fm.cols[q].nom & ").")
        result.rows.add x
    return
  # texte
  var ords: seq[int]
  for j, c in src.jcols:
    result.cols.add RCol(name: c.name, typ: c.typ, nullable: true)
    ords.add (if c.path != "" and c.path.allCharsInSet(Digits): parseInt(c.path) - 1 else: j)
  for k, f in fs:
    let l = ouvrirTexte(f, o)
    defer: l.fermer
    var ch: seq[Champ]
    var reste = o.prem - 1
    if o.entete:
      if l.suivante(ch) and result.cols.len == 0: (for x in ch: result.cols.add RCol(name: x.s.strip, typ: ty(tNVarchar, 4000), nullable: true))
    while reste > 0 and l.suivante(ch): dec reste
    var vu = l.suivante(ch)
    if result.cols.len == 0: (for i in 1 .. ch.len: result.cols.add RCol(name: "C" & $i, typ: ty(tNVarchar, 4000), nullable: true))
    if s.dry > 0: return
    while vu:
      if o.dern > 0 and l.no > o.dern: break
      s.check
      var x = newSeq[Value](result.cols.len)
      for j in 0 ..< x.len:
        let q = (if ords.len > 0: ords[j] else: j)
        if q >= ch.len:
          if ords.len == 0: raise err(4832, "Bulk load: ligne " & $l.no & " de \"" & f & "\" : " & $ch.len & " champs au lieu de " & $x.len & ".")
          x[j] = Null
        elif ch[q].s == "" and not ch[q].cite: x[j] = Null
        else:
          try: x[j] = quiRemplit(ch[q].s, result.cols[j].typ)
          except SqlErr as e: raise err((if e.num == 4863: 4863 else: 4864), "Bulk load data conversion error (" & (if e.num == 4863: "truncation" else: "type mismatch or invalid character for the specified codepage") & ") for row " & $l.no & ", column " & $(q + 1) & " (" & result.cols[j].name & ").")
      if ords.len == 0 and ch.len > x.len: raise err(4832, "Bulk load: ligne " & $l.no & " de \"" & f & "\" : " & $ch.len & " champs au lieu de " & $x.len & ".")
      result.rows.add x
      vu = l.suivante(ch)
