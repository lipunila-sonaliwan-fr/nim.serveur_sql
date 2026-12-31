# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- RESTORE d'une sauvegarde de SQL Server (.bak) ----
# Le fichier est lu sans SQL Server (bak.nim). La base est refaite par des instructions SQL ordinaires, dans une base provisoire que
# personne ne voit : types, tables, puis les lignes, versées directement, puis contraintes, index, vues, procédures, déclencheurs.
# Ce que ce serveur ne sait pas refaire est dit, objet par objet ; une table illisible arrête tout, sauf WITH CONTINUE_AFTER_ERROR.
type
  PuitsBak = ref object of CapSink
    dernier: string               ## dernière erreur
  ObjBak = ref object
    id, parent, statut, prop: int
    nom, schema, genre: string
  ColBak = object
    nom: string
    id, xtype, utype, lon, prec, scale: int
    coll: int64
    statut, dflt: int
    idt: string
  Import = ref object
    k: Bak
    s, x: Sess                    ## session de l'utilisateur ; session interne qui refait la base
    puits: PuitsBak
    schemas: Table[int, string]
    objs: OrderedTable[int, ObjBak]
    cols: Table[int, seq[ColBak]]
    textes: Table[(int, int), string]
    types: Table[int, string]     ## types de l'utilisateur
    fige: HashSet[(int, int)]     ## colonnes calculées reprises comme colonnes ordinaires
    avis: seq[string]
method info*(k: PuitsBak, num, state, sev: int, msg: string, line: int, prc: string) = (if sev > 10: k.dernier = msg)
template enBak(body: untyped) =
  try: body
  except BakErr as e: raise err(3241, "La sauvegarde de SQL Server n'est pas lisible : " & e.msg & ".")
  except BinXmlErr as e: raise err(3241, "La sauvegarde de SQL Server n'est pas lisible : " & e.msg & ".")
  except IOError, OSError: raise err(3201, "Cannot open backup device: " & getCurrentExceptionMsg() & ".")
  except IndexDefect, RangeDefect, OverflowDefect: raise err(3241, "La sauvegarde de SQL Server n'est pas lisible : structure inattendue.")
proc ent(b: Brut): int =
  ## entier de 1, 2 ou 4 octets
  if b.nul or b.b.len == 0: return
  var v = 0'i64
  for i in countdown(b.b.high, 0): v = (v shl 8) or b.b[i].ord
  let n = min(b.b.len, 8)
  if n == 1 or n == 8: int(v) else: (let m = 1'i64 shl (8 * n - 1); int((v xor m) - m))
proc tx(b: Brut): string = (if b.nul: "" else: texte16(b.b))
proc entre(x: string): string = "[" & x.replace("]", "]]") & "]"
proc lit8(x: string): string = "N'" & x.replace("'", "''") & "'"
proc complet(o: ObjBak): string = entre(o.schema) & "." & entre(o.nom)
proc fait(m: Import, q: string): bool =
  ## une instruction dans la base provisoire
  m.puits.dernier = ""; m.puits.rels.setLen 0
  result = m.x.runBatch(q) and m.puits.dernier == ""
  if mode == mPartage: monter()
  if m.x.tran > 0: m.x.rollbackAll
proc noter(m: Import, x: string) = (if x notin m.avis: m.avis.add x)
proc ordre(m: Import, q, quoi: string): bool {.discardable.} =
  result = m.fait(q)
  if not result: m.noter quoi & " : " & (if m.puits.dernier == "": "refusé" else: m.puits.dernier)
proc varianteBak(m: Import, b: string): Value =
  ## valeur de sql_variant telle qu'elle est rangée : type, version, propriétés, données
  if b.len < 2: return Null
  let t = b[0].ord
  template d(n: int): string = b[n .. ^1]
  proc mot(i: int): int = b[i].ord or (b[i + 1].ord shl 8)
  case t
  of 56: rdRaw(d(2), ty(tInt)).marquer(ty(tInt))
  of 127: rdRaw(d(2), ty(tBig)).marquer(ty(tBig))
  of 52: rdRaw(d(2), ty(tSmall)).marquer(ty(tSmall))
  of 48: rdRaw(d(2), ty(tTiny)).marquer(ty(tTiny))
  of 104: rdRaw(d(2), ty(tBit)).marquer(ty(tBit))
  of 62: rdRaw(d(2), ty(tFloat)).marquer(ty(tFloat))
  of 59: rdRaw(d(2), ty(tReal)).marquer(ty(tReal))
  of 61: rdRaw(b[6 .. 9] & b[2 .. 5], ty(tDateTime)).marquer(ty(tDateTime))
  of 58: rdRaw(b[4 .. 5] & b[2 .. 3], ty(tSmallDT)).marquer(ty(tSmallDT))
  of 60: rdRaw(b[6 .. 9] & b[2 .. 5], ty(tMoney)).marquer(ty(tMoney))
  of 122: rdRaw(d(2), ty(tSmallMoney)).marquer(ty(tSmallMoney))
  of 36: rdRaw(d(2), ty(tGuid)).marquer(ty(tGuid))
  of 40: rdRaw(d(2), ty(tDate)).marquer(ty(tDate))
  of 41: rdRaw(d(3), ty(tTime, 0, 0, b[2].ord)).marquer(ty(tTime, 0, 0, b[2].ord))
  of 42: rdRaw(d(3), ty(tDateTime2, 0, 0, b[2].ord)).marquer(ty(tDateTime2, 0, 0, b[2].ord))
  of 43: rdRaw(d(3), ty(tDTO, 0, 0, b[2].ord))
  of 106, 108: rdRaw(d(4), ty(tDec, 0, b[2].ord, b[3].ord)).marquer(ty(tDec, 0, b[2].ord, b[3].ord))
  of 165, 173: binv(d(4)).marquer(ty(if t == 173: tBinary else: tVarbinary, max(1, mot(2))))
  of 231, 239: sv(texte16(d(8))).marquer(ty(if t == 239: tNChar else: tNVarchar, max(1, mot(2) div 2)))
  of 167, 175:
    var c = 0'i64
    for i in countdown(7, 4): c = (c shl 8) or b[i].ord
    let n = nomCollation(c)
    sv(deCp(d(8), (if n.endsWith("_UTF8"): 65001 elif n == "": pageServeur else: decrireColl(n).page))).marquer(ty(if t == 175: tChar else: tVarchar, max(1, mot(2))))
  else: raise newException(BakErr, "sql_variant d'un type inconnu (" & $t & ")")
proc valeurBak(m: Import, v: Brut, xtype: int, t: SqlType, page: int): Value =
  if v.nul: return Null
  let b = v.b
  case xtype
  of 61: (if b.len < 8: Null else: rdRaw(b[4 .. 7] & b[0 .. 3], t))
  of 58: rdRaw(b[2 .. 3] & b[0 .. 1], t)
  of 60: rdRaw(b[4 .. 7] & b[0 .. 3], t)
  of 98: m.varianteBak(b)
  of 241: sv(lireBinXml(b))
  of 231, 239, 99: sv(texte16(b))
  of 167, 175, 35: sv(if page == 65001: b else: deCp(b, page))
  of 240, 165, 173, 34, 189: binv(b)
  of 106, 108: (if t.id == tDec: rdRaw(b, t) else: raise newException(BakErr, "décimal inattendu"))
  else: rdRaw(b, t)
proc collDeCol(m: Import, c: ColBak): string =
  ## clause COLLATE d'une colonne de texte ; le nom vient du numéro rangé par SQL Server
  if c.xtype notin [167, 175, 231, 239, 35, 99] or c.coll == 0: return
  let n = nomCollation(c.coll)
  if n == "": (let x = "collation inconnue (" & $c.coll & ") : celle du serveur la remplace"; (if x notin m.avis: m.noter x)); return
  " collate " & n
proc typeBak(m: Import, c: ColBak): string =
  if c.utype > 256 and c.utype in m.types: return m.types[c.utype]
  proc l(n: int): string = (if n == -1: "(max)" else: "(" & $n & ")")
  case c.xtype
  of 127: "bigint"
  of 56: "int"
  of 52: "smallint"
  of 48: "tinyint"
  of 104: "bit"
  of 62: "float"
  of 59: "real"
  of 60: "money"
  of 122: "smallmoney"
  of 61: "datetime"
  of 58: "smalldatetime"
  of 40: "date"
  of 41: "time(" & $c.scale & ")"
  of 42: "datetime2(" & $c.scale & ")"
  of 43: "datetimeoffset(" & $c.scale & ")"
  of 36: "uniqueidentifier"
  of 106, 108: (if c.xtype == 106: "decimal(" else: "numeric(") & $c.prec & ", " & $c.scale & ")"
  of 167: "varchar" & l(c.lon)
  of 175: "char" & l(c.lon)
  of 231: (if c.utype == 256: "sysname" else: "nvarchar" & l(if c.lon < 0: -1 else: c.lon div 2))
  of 239: "nchar" & l(c.lon div 2)
  of 165: "varbinary" & l(c.lon)
  of 173: "binary" & l(c.lon)
  of 189: "rowversion"
  of 35: "text"
  of 99: "ntext"
  of 34: "image"
  of 241: "xml"
  of 98: "sql_variant"
  of 240:
    case c.utype
    of 129: "geometry"
    of 130: "geography"
    of 128: "varbinary(892)"
    else: "varbinary(max)"
  else: raise newException(BakErr, "type de colonne inconnu (" & $c.xtype & ") : " & c.nom)
proc grandNombre(b: string): int64 = (let n = min(b.len, 8); (for i in countdown(n - 1, 0): result = (result shl 8) or b[i].ord); (if n < 8 and n > 1: (let q = 1'i64 shl (8 * n - 1); result = (result xor q) - q)))
proc identite(c: ColBak): tuple[dernier, pas, graine: int64, vierge: bool] =
  ## syscolpars.idtval : dernière valeur donnée, pas, première valeur, et un drapeau pour une table jamais remplie
  let n = (case c.xtype
    of 127: 8
    of 56: 4
    of 52: 2
    of 48: 1
    else: (c.idt.len - 1) div 3)
  if c.idt.len < 3 * n or n == 0: return (0'i64, 1'i64, 1'i64, true)
  proc x(i: int): int64 = (let b = c.idt[i * n ..< (i + 1) * n]; (if c.xtype in [106, 108]: (let v = grandNombre(b[1 .. min(8, b.high)]); (if b[0] == '\0': -v else: v)) else: grandNombre(b)))
  (x(0), x(1), x(2), c.idt.len > 3 * n and c.idt[3 * n] == '\1')
proc lireCatalogue(m: Import) =
  let k = m.k
  for r in k.systeme(64): (if r[0].ent == 50: m.schemas[r[1].ent] = r[2].tx)
  for r in k.systeme(34):
    let id = r[0].ent
    let ns = r[2].ent
    if id <= 0 or ns == 4 or r[3].ent notin [0, 21]: continue
    if (r[4].ent and 1) != 0 and r[5].b.strip != "U": continue          # livré par Microsoft : files de Service Broker
    m.objs[id] = ObjBak(id: id, nom: r[1].tx, schema: m.schemas.getOrDefault(ns, "dbo"), genre: r[5].b.strip, statut: r[4].ent, parent: r[6].ent, prop: r[8].ent)
  for r in k.systeme(41):
    if r[1].ent != 0 or r[0].ent notin m.objs: continue
    var c = ColBak(id: r[2].ent, nom: r[3].tx, xtype: r[4].ent, utype: r[5].ent, lon: r[6].ent, prec: r[7].ent, scale: r[8].ent, statut: r[10].ent, dflt: r[13].ent, idt: r[15].b)
    c.coll = cast[uint32](r[9].ent.int32).int64
    m.cols.mgetOrPut(r[0].ent, @[]).add c
  for l in m.cols.mvalues: l.sort(proc(a, b: ColBak): int = cmp(a.id, b.id))
  let page = pageServeur
  var bouts: Table[(int, int), seq[tuple[n: int, b: string]]]
  for r in k.systeme(60):
    let c = r[0].ent
    if c in [1, 2] and r[1].ent in m.objs and not r[5].nul:
      bouts.mgetOrPut((r[1].ent, (if c == 1: 0 else: r[2].ent)), @[]).add (r[3].ent, r[5].b)
  for q, l in bouts:
    var l = l
    l.sort(proc(a, b: tuple[n: int, b: string]): int = cmp(a.n, b.n))
    var b = ""
    for x in l: b.add x.b
    var zeros = 0
    for i in countup(1, b.high, 2): (if b[i] == '\0': inc zeros)
    m.textes[q] = (if zeros * 4 > b.len div 2: texte16(b) else: deCp(b, page))
proc refaireTypes(m: Import) =
  let k = m.k
  for i, n in m.schemas:
    if i > 4 and i < 16384: m.ordre("create schema " & entre(n), "schéma " & n)
  for r in k.systeme(50):
    let id = r[0].ent
    if id <= 256: continue
    let nom = entre(m.schemas.getOrDefault(r[1].ent, "dbo")) & "." & entre(r[2].tx)
    let c = ColBak(nom: r[2].tx, xtype: r[3].ent, utype: r[3].ent, lon: r[4].ent, prec: r[5].ent, scale: r[6].ent, statut: r[8].ent)
    if c.xtype == 243:
      # type table : ses colonnes sont celles d'un objet TT_nom_numéro
      for o in m.objs.values:
        if o.genre == "TT" and o.nom.startsWith("TT_" & r[2].tx & "_"):
          var l: seq[string]
          for x in m.cols.getOrDefault(o.id): l.add entre(x.nom) & " " & m.typeBak(x) & m.collDeCol(x) & (if (x.statut and 1) != 0: " not null" else: " null")
          m.ordre("create type " & nom & " as table (" & l.join(", ") & ")", "type " & nom)
          break
      continue
    if c.xtype == 240: m.noter "type CLR " & nom & " : ses colonnes deviennent varbinary(max)"; continue
    m.types[id] = nom
    if not m.fait("create type " & nom & " from " & m.typeBak(c) & (if (c.statut and 1) != 0: " not null" else: " null")):
      m.types[id] = m.typeBak(ColBak(nom: c.nom, xtype: c.xtype, lon: c.lon, prec: c.prec, scale: c.scale))
      m.noter "type " & nom & " : " & m.puits.dernier
proc refaireComptes(m: Import) =
  let k = m.k
  var qui: Table[int, tuple[nom: string, role: bool]]
  for r in k.systeme(27):
    let (id, n, g) = (r[0].ent, r[1].tx, r[2].b)
    qui[id] = (n, g == "R")
    if id <= 4 or id >= 16384: continue
    if g == "R": m.ordre("create role " & entre(n), "rôle " & n)
    elif g in ["S", "U", "G", "E", "X"]:
      if g != "S": m.noter "utilisateur " & n & " : compte Windows ou externe, repris sans connexion"
      if g == "S" and srv.secu.princ(n) != nil: m.ordre("create user " & entre(n) & " for login " & entre(n), "utilisateur " & n)
      else: m.ordre("create user " & entre(n) & " without login", "utilisateur " & n)
  for r in k.systeme(75):
    if r[0].ent == 25 and r[1].ent > 4 and r[1].ent in qui and r[3].ent in qui: m.ordre("alter role " & entre(qui[r[3].ent].nom) & " add member " & entre(qui[r[1].ent].nom), "membre de rôle " & qui[r[1].ent].nom)
proc refaireDroits(m: Import) =
  let k = m.k
  var qui: Table[int, string]
  for r in k.systeme(27): qui[r[0].ent] = r[1].tx
  const Noms = {"SL": "select", "IN": "insert", "UP": "update", "DL": "delete", "EX": "execute", "RF": "references", "VW": "view definition", "AL": "alter", "CL": "control", "TO": "take ownership", "VWCT": "view change tracking",
    "CRTB": "create table", "CRVW": "create view", "CRPR": "create procedure", "CRFN": "create function", "BADB": "backup database", "BALO": "backup log", "SPLN": "showplan", "VWDS": "view database state"}.toTable
  for r in k.systeme(29):
    let (c, id, sub, g) = (r[0].ent, r[1].ent, r[2].ent, r[3].ent)
    let p = r[5].b.strip
    if g notin qui or id < 0 or p == "CO" or c == 0 and g == 0: continue
    var sur = ""
    if c == 1:
      if id notin m.objs: continue
      sur = " on " & m.objs[id].complet
      if sub > 0: (for x in m.cols.getOrDefault(id): (if x.id == sub: sur.add "(" & entre(x.nom) & ")"))
    elif c == 3: sur = " on schema::" & entre(m.schemas.getOrDefault(id))
    elif c != 0: continue
    if p notin Noms: m.noter "droit " & p & " de " & qui[g] & " : non repris"; continue
    let e = r[6].b
    m.ordre((if e == "D": "deny " else: "grant ") & Noms[p] & sur & " to " & entre(qui[g]) & (if e == "W": " with grant option" else: ""), "droit de " & qui[g])
proc persiste(m: Import, o: ObjBak, c: ColBak): bool =
  ## une colonne calculée est rangée si elle a sa place dans les lignes
  for p in m.k.partitions(o.id): (for x in m.k.colonnesPhys(p): (if x.cid == c.id and not x.enleve: return true))
proc texteTable(m: Import, o: ObjBak): string =
  var l: seq[string]
  var clr = 0
  for c in m.cols.getOrDefault(o.id):
    if c.xtype == 240 and c.utype == 128: inc clr
    if (c.statut and 16) != 0 and (o.id, c.id) notin m.fige: l.add entre(c.nom) & " as " & m.textes.getOrDefault((o.id, c.id), "(null)") & (if (c.statut and 0x40) != 0 or m.persiste(o, c): " persisted" else: ""); continue
    var x = entre(c.nom) & " " & m.typeBak(c) & m.collDeCol(c)
    if (c.statut and 0x2000000) != 0: x = entre(c.nom) & " xml column_set for all_sparse_columns"
    else:
      if (c.statut and 0x1000000) != 0: x.add " sparse"
      if (c.statut and 4) != 0: (let i = c.identite; x.add " identity(" & $i.graine & ", " & $i.pas & ")")
      if (c.statut and 8) != 0: x.add " rowguidcol"
      x.add (if (c.statut and 1) != 0: " not null" else: " null")
      if c.dflt in m.objs and m.objs[c.dflt].genre == "D" and (c.dflt, 0) in m.textes: x.add " constraint " & entre(m.objs[c.dflt].nom) & " default " & m.textes[(c.dflt, 0)]
    l.add x
  if clr > 0: m.noter o.complet & " : hierarchyid repris en varbinary(892)"
  "create table " & o.complet & " (" & l.join(", ") & ")"
proc tableDe(m: Import, o: ObjBak): Tbl = (let q = m.x.db.objs.getOrDefault(okey(o.schema, o.nom)); (if q != nil: q.tbl else: nil))
proc verserLignes(m: Import, o: ObjBak, progres: proc(n: int)): int =
  let t = m.tableDe(o)
  if t == nil: raise newException(BakErr, "elle n'a pas été créée (" & m.texteTable(o)[0 ..< 200] & ")")
  let cs = m.cols.getOrDefault(o.id)
  let ps = m.k.partitions(o.id)
  if ps.len == 0: raise newException(BakErr, "ses lignes ne sont pas dans les fichiers de données (table en mémoire ?)")
  let tc = m.x.tctx(t)
  var annonce = 0'i64
  for p in ps:
    annonce += p.lignes
    if p.compr in 1 .. 4: raise newException(BakErr, (case p.compr
      of 1: "compression de lignes"
      of 2: "compression de pages"
      else: "index columnstore cluster") & ", non prise en charge")
    var phys: seq[ColPhys]
    var ou, xt, pg: seq[int]
    for c in m.k.colonnesPhys(p):
      if c.enleve or c.unique: continue
      for i, x in cs:
        if x.id != c.cid: continue
        let j = t.colIdx(x.nom)
        if j < 0: continue
        phys.add c; ou.add j; xt.add c.xtype
        let n = nomCollation(x.coll)
        pg.add (if n.endsWith("_UTF8"): 65001 elif n == "" or x.xtype notin [167, 175, 35]: pageServeur else: decrireColl(n).page)
    var la = newSeq[bool](t.cols.len)
    for j in ou: la[j] = true
    for r in m.k.lignes(p, phys):
      var v = newSeq[Value](t.cols.len)
      for q, b in r:
        let j = ou[q]
        if b.absent and tc.defs[j] != nil and not t.cols[j].nullable: v[j] = coerce(t, j, tc.defs[j](tc.c), t.cols[j].typ)        # colonne ajoutée après la ligne
        else:
          try: v[j] = m.valeurBak(b, xt[q], t.cols[j].typ, pg[q])
          except IndexDefect, RangeDefect, FieldDefect, IOError, ValueError, SqlErr: raise newException(BakErr, "colonne " & t.cols[j].name & " (" & t.cols[j].typ.typeName & "), valeur de " & $b.b.len & " octets : " & getCurrentExceptionMsg())
      tc.row = v
      if tc.comp.len > 0:
        tc.c.cur[0] = addr tc.row
        for (i, f) in tc.comp: (if not la[i]: tc.row[i] = f(tc.c))
      for i in 0 ..< tc.row.len: t.data[i].add tc.row[i]
      t.alive.add true; inc t.live; inc result
      if (result and 4095) == 0: (progres(4096); m.s.ceQuiSuit; (if mode == mPartage: monter()))
  progres(result and 4095)
  inc t.ver
  for c in cs:
    if (c.statut and 4) != 0:
      let i = c.identite
      if not i.vierge: (t.lastId = i.dernier; t.idUsed = true)
  if annonce != result: m.noter o.complet & " : " & $result & " lignes lues, " & $annonce & " annoncées par le catalogue"
proc refaireIndex(m: Import) =
  let k = m.k
  type Ix = object
    obj, id, statut, genre: int
    nom: string
    cles: seq[tuple[ordre: int, col: string, desc: bool]]
    incl: seq[string]
  var ixs: OrderedTable[(int, int), Ix]
  for r in k.systeme(54):
    let o = r[0].ent
    if o in m.objs and (r[3].ent and 1) != 0 and r[6].ent > 0 and (r[3].ent and 0x100) == 0: ixs[(o, r[1].ent)] = Ix(obj: o, id: r[1].ent, nom: r[2].tx, statut: r[3].ent, genre: r[6].ent)
  for r in k.systeme(55):
    let q = (r[0].ent, r[1].ent)
    if q notin ixs or (r[3].ent and 2) == 0 and (r[3].ent and 16) == 0: continue
    var n = ""
    for c in m.cols.getOrDefault(q[0]): (if c.id == r[4].ent: n = c.nom)
    if (r[3].ent and 16) != 0 or r[5].ent == 0: ixs[q].incl.add n
    else: ixs[q].cles.add (r[5].ent, n, (r[3].ent and 4) != 0)
  var filtres: Table[(int, int), string]
  for r in k.systeme(60): (if r[0].ent notin [1, 2, 60] and (r[1].ent, r[2].ent) in ixs and not r[5].nul and r[5].b.startsWith("("): filtres[(r[1].ent, r[2].ent)] = deCp(r[5].b, pageServeur))
  for tour in [true, false]:                        # l'index cluster d'abord
    for q, x in ixs:
      if (x.id == 1) != tour: continue
      let o = m.objs[x.obj]
      if o.genre notin ["U", "V"] or m.tableDe(o) == nil: continue
      if x.genre in [3, 4] or x.genre > 7: m.noter "index " & x.nom & " de " & o.complet & " (" & (if x.genre == 3: "xml" elif x.genre == 4: "spatial" else: "genre " & $x.genre) & ") : à recréer au besoin"; continue
      var c = x.cles
      c.sort(proc(a, b: tuple[ordre: int, col: string, desc: bool]): int = cmp(a.ordre, b.ordre))
      let cl = "(" & c.mapIt(entre(it.col) & (if it.desc: " desc" else: "")).join(", ") & ")"
      let nom = "index " & x.nom & " de " & o.complet
      if (x.statut and 0x60) != 0:
        m.ordre("alter table " & o.complet & " add constraint " & entre(x.nom) & (if (x.statut and 0x20) != 0: " primary key " else: " unique ") & (if x.id == 1: "clustered " else: "nonclustered ") & cl, nom)
      elif x.genre in [5, 6]: m.ordre("create " & (if x.genre == 5: "clustered " else: "nonclustered ") & "columnstore index " & entre(x.nom) & " on " & o.complet & (if x.genre == 5: "" else: "(" & (c.mapIt(entre(it.col)) & x.incl.mapIt(entre(it))).join(", ") & ")"), nom)
      else:
        if (x.statut and 0x20000) != 0 and q notin filtres: m.noter nom & " : son filtre est introuvable, à recréer"; continue
        m.ordre("create " & (if (x.statut and 8) != 0: "unique " else: "") & (if x.id == 1: "clustered " else: "") & "index " & entre(x.nom) & " on " & o.complet & cl & (if x.incl.len > 0: " include (" & x.incl.mapIt(entre(it)).join(", ") & ")" else: "") &
          (if q in filtres: " where " & filtres[q] else: ""), nom)
      if (x.statut and 0x80) != 0: discard m.fait("alter index " & entre(x.nom) & " on " & o.complet & " disable")
      m.s.ceQuiSuit
      if mode == mPartage: monter()
proc refaireContraintes(m: Import) =
  let k = m.k
  for o in m.objs.values:
    if o.genre != "C" or o.parent notin m.objs or (o.id, 0) notin m.textes: continue
    let p = m.objs[o.parent]
    m.ordre("alter table " & p.complet & " with nocheck add constraint " & entre(o.nom) & " check " & m.textes[(o.id, 0)], "contrainte " & o.nom)
    if (o.statut and 256) != 0: discard m.fait("alter table " & p.complet & " nocheck constraint " & entre(o.nom))
  var ref1: Table[int, int]
  var cs: Table[int, seq[tuple[n: int, ici, la: string]]]
  proc nomCol(t, c: int): string = (for x in m.cols.getOrDefault(t): (if x.id == c: return x.nom))
  for r in k.systeme(74):
    let (g, f, n) = (r[0].ent, r[1].ent, r[2].ent)
    if g == 27 and n == 0: ref1[f] = r[3].ent
    elif g in [28, 29]:
      let x = nomCol(r[3].ent, r[4].ent)
      var l = cs.getOrDefault(f)
      var j = -1
      for i, y in l: (if y.n == n: j = i)
      if j < 0: (l.add (n, "", ""); j = l.high)
      if g == 28: l[j].ici = x else: l[j].la = x
      cs[f] = l
  const Regles = ["", " cascade", " set null", " set default"]
  for o in m.objs.values:
    if o.genre != "F" or o.parent notin m.objs or ref1.getOrDefault(o.id) notin m.objs: continue
    var l = cs.getOrDefault(o.id)
    l.sort(proc(a, b: tuple[n: int, ici, la: string]): int = cmp(a.n, b.n))
    let (de, du) = ((o.statut shr 14) and 3, (o.statut shr 16) and 3)
    m.ordre("alter table " & m.objs[o.parent].complet & " with nocheck add constraint " & entre(o.nom) & " foreign key (" & l.mapIt(entre(it.ici)).join(", ") & ") references " & m.objs[ref1[o.id]].complet & " (" & l.mapIt(entre(it.la)).join(", ") & ")" &
      (if de > 0: " on delete" & Regles[de] else: "") & (if du > 0: " on update" & Regles[du] else: ""), "clé étrangère " & o.nom)
    if (o.statut and 256) != 0: discard m.fait("alter table " & m.objs[o.parent].complet & " nocheck constraint " & entre(o.nom))
proc refaireProprietes(m: Import) =
  ## propriétés étendues ; celles qui ne trouvent pas leur objet sont passées sans bruit
  var ixn: Table[(int, int), string]
  for r in m.k.systeme(54): (if r[0].ent in m.objs: ixn[(r[0].ent, r[1].ent)] = r[2].tx)
  var manque = 0
  for r in m.k.systeme(49):
    let (c, id, sub) = (r[0].ent, r[1].ent, r[2].ent)
    let v = m.varianteBak(r[4].b)
    var q = "exec sys.sp_addextendedproperty @name = " & lit8(r[3].tx) & ", @value = " & (if v.isNull: "null" else: lit8(toStr(v, v.typeVariant)))
    proc niveau(o: ObjBak): string =
      let g = (case o.genre
        of "U": "TABLE"
        of "V": "VIEW"
        of "P": "PROCEDURE"
        of "FN", "IF", "TF": "FUNCTION"
        else: "")
      if g == "": "" else: ", @level0type = N'SCHEMA', @level0name = " & lit8(o.schema) & ", @level1type = N'" & g & "', @level1name = " & lit8(o.nom)
    case c
    of 0: discard
    of 1:
      if id notin m.objs: (inc manque; continue)
      let o = m.objs[id]
      if o.genre in ["PK", "UQ", "F", "C", "D", "TR"]:
        if o.parent notin m.objs: (inc manque; continue)
        let n = niveau(m.objs[o.parent])
        if n == "": (inc manque; continue)
        q.add n & ", @level2type = N'" & (if o.genre == "TR": "TRIGGER" else: "CONSTRAINT") & "', @level2name = " & lit8(o.nom)
      else:
        let n = niveau(o)
        if n == "": (inc manque; continue)
        q.add n
        if sub > 0:
          var x = ""
          for y in m.cols.getOrDefault(id): (if y.id == sub: x = y.nom)
          if x == "": (inc manque; continue)
          q.add ", @level2type = N'COLUMN', @level2name = " & lit8(x)
    of 3: q.add ", @level0type = N'SCHEMA', @level0name = " & lit8(m.schemas.getOrDefault(id))
    of 7:
      if id notin m.objs or (id, sub) notin ixn: (inc manque; continue)
      let n = niveau(m.objs[id])
      if n == "": (inc manque; continue)
      q.add n & ", @level2type = N'INDEX', @level2name = " & lit8(ixn[(id, sub)])
    else: (inc manque; continue)
    if not m.fait(q): inc manque
  if manque > 0: m.noter $manque & " propriété(s) étendue(s) non reprise(s)"
proc restaurerBak(s: Sess, st: Stmt, chemin: string) =
  let t0 = getMonoTime()
  var k: Bak
  enBak: k = ouvrirBak(chemin)
  defer: k.fermer
  let jeu = (if st.aOption("FILE"): (try: parseInt(s.optionSauve(st, "FILE")) except ValueError: 0) else: 1) - 1
  k.sansSomme = st.aOption("NO_CHECKSUM") or st.aOption("CONTINUE_AFTER_ERROR")
  if st.s2 == "LOG": raise err(3013, "Une sauvegarde du journal faite par SQL Server ne peut pas être appliquée ici : seules ses sauvegardes complètes se lisent.")
  proc lsnNul(): Value = Null
  if st.s2 in ["HEADERONLY", "LABELONLY"]:
    let r = mkRel("BackupName n?;BackupDescription n?;BackupType t;Position i;DatabaseName n?;UserName n?;BackupSize B;BackupFinishDate n?;DatabaseVersion i?;SoftwareVendor;Compressed b;Format")
    proc sn(x: string): Value = (if x == "": Null else: sv(x))
    for i, j in k.jeux:
      var base = ""
      var v = 0
      try: (k.choisir(i); base = k.base; v = k.version) except BakErr: discard
      r.rows.add @[sn(j.nom), sn(j.desc), iv(if v == 0: 2 else: 1), iv(i + 1), sn(base), sn(j.auteur), iv(k.taille), sn(j.quand), (if v == 0: Null else: iv(v)), sv("Microsoft SQL Server"), bv(k.comprime), sv("MTF")]
    s.sendRel(r); return
  enBak: k.choisir(jeu)
  let puits = PuitsBak()
  let m = Import(k: k, s: s, puits: puits)
  if k.tardives > 0: m.noter "la base était modifiée pendant sa sauvegarde (" & $k.tardives & " page(s)) : le journal joint au fichier n'est pas rejoué, vérifiez les dernières lignes écrites"
  if st.s2 == "VERIFYONLY":
    enBak: k.controlerPages(proc() = s.ceQuiSuit)
    s.sink.info(3262, 1, 0, "The backup set on file " & $(jeu + 1) & " is valid (" & $k.nbPages & " pages).", st.line, "")
    s.sink.done(-1, 0); return
  if st.s2 == "FILELISTONLY":
    enBak: m.lireCatalogue
    let r = mkRel("LogicalName;PhysicalName n?;Type;Rows B?;Size B?;Present b?")
    for o in m.objs.values:
      let g = (case o.genre
        of "U": "TABLE"
        of "V": "VIEW"
        of "P": "PROCEDURE"
        of "FN", "IF", "TF": "FUNCTION"
        of "TR": "TRIGGER"
        of "SO": "SEQUENCE"
        of "SN": "SYNONYM"
        else: "")
      if g == "": continue
      var n = 0'i64
      if g == "TABLE": (for p in k.partitions(o.id): n += p.lignes)
      r.rows.add @[sv(o.schema & "." & o.nom), Null, sv(g), (if g == "TABLE": iv(n) else: Null), Null, Null]
    s.sendRel(r); return
  if st.s2 != "DATABASE": raise err(3013, "RESTORE " & st.s2 & " n'est pas pris en charge.")
  if s.tran > 0: raise err(3021, "Cannot perform a backup or restore operation within a transaction.")
  if st.aOption("NORECOVERY") or st.aOption("STANDBY"): raise err(3013, "NORECOVERY ne convient pas à un fichier de SQL Server : son journal ne peut pas être appliqué ici.")
  let nom = s.nomBase(st)
  if nom == "" or nom.len > 128: raise err(911, "Database '" & nom & "' does not exist. Make sure that the name is entered correctly.")
  let tolere = st.aOption("CONTINUE_AFTER_ERROR")
  let pct = (if st.aOption("STATS"): (try: max(1, parseInt(s.optionSauve(st, "STATS"))) except ValueError: 10) else: 0)
  proc place() =
    let v = findDb(nom)
    if v == nil: return
    if v.id <= 4: raise err(3154, "The backup set holds a backup of a user database: '" & nom & "' is a system database and cannot be replaced. Restore it under another name.")
    if not st.aOption("REPLACE") and v.restaure == "": raise err(3159, "The database '" & nom & "' already exists. Use WITH REPLACE to overwrite it, or restore under another name.")
    if s.db == v: raise err(3102, "RESTORE cannot process database '" & nom & "' because it is in use by this session. It is recommended that the master database be used when performing this operation.")
    arreter()
    var qui = 0
    for x in sessions: (if x.db == v: qui = x.id)
    repartir()
    if qui > 0: raise err(3101, "Exclusive access could not be obtained because the database is in use (session " & $qui & ").")
  place()
  exclusif:
    atomicInc srv.activeTx                 # les lignes versées ne sont dans aucun journal : pas de point de contrôle avant la fin
    var enCours = true
    let b = newDb(nom & ".en-cours-" & $s.id)
    b.restaure = "!"                       # fermée à tous
    b.id = 5
    for x in srv.dbs.values: b.id = max(b.id, x.id + 1)
    let cle = lc(b.name)
    srv.dbs[cle] = b
    let x = newSess(puits)
    m.x = x
    x.user = srv.cfg.user; x.ident = Ident(login: srv.cfg.user); x.app = "restauration"; x.host = "local"; x.db = b; x.muet = true
    sessions.add x
    var total, fait = 0'i64
    var tables = 0
    var plus = ""
    try:
      enBak:
        m.lireCatalogue
        m.refaireTypes
        m.refaireComptes
        # tables, et les fonctions dont leurs colonnes calculées ont besoin : on recommence tant que l'on avance
        var reste: seq[ObjBak]
        for o in m.objs.values: (if o.genre == "U": reste.add o)
        for o in reste: (for p in k.partitions(o.id): total += p.lignes)
        var fns: seq[ObjBak]
        for o in m.objs.values: (if o.genre in ["FN", "IF", "TF"]: fns.add o)
        var faits: HashSet[int]
        var dits: HashSet[(int, int)]
        var figes: seq[(int, int)]
        while reste.len > 0:
          var suite: seq[ObjBak]
          let garde = m.avis.len
          for o in reste:
            if m.fait(m.texteTable(o)): faits.incl o.id
            else: (suite.add o; plus = o.complet & " : " & m.puits.dernier)
          if suite.len > 0: m.avis.setLen garde
          if suite.len == reste.len:
            var avance = false
            for o in fns: (if o.id notin faits and (o.id, 0) in m.textes and m.fait(m.textes[(o.id, 0)]): (faits.incl o.id; avance = true))
            if not avance:
              # une colonne calculée ne se compile pas ici (méthode de hierarchyid…) : elle garde ses valeurs, sans son calcul
              for o in suite:
                for c in m.cols.getOrDefault(o.id):
                  if (c.statut and 16) == 0 or (o.id, c.id) in m.fige: continue
                  let q = m.puits.dernier
                  m.fige.incl (o.id, c.id)
                  avance = true
                  if m.fait(m.texteTable(o)): (discard m.fait("drop table " & o.complet); break)
              for f in m.fige: (if f notin dits: (dits.incl f; figes.add f))
            if not avance:
              if not tolere: raise err(3167, "RESTORE could not start database '" & nom & "' : la table " & plus & ". WITH CONTINUE_AFTER_ERROR restaure le reste.")
              for o in suite: m.noter "TABLE NON REPRISE " & o.complet
              break
          reste = suite
        for (a, c) in figes:
          for x in m.cols[a]:
            if x.id == c: m.noter m.objs[a].complet & "." & x.nom & " : colonne calculée " & m.textes.getOrDefault((a, c)) & " reprise en colonne ordinaire" & (if m.persiste(m.objs[a], x): ", avec ses valeurs" else: ", vide : elle n'était pas rangée")
        # lignes
        var vu = 0
        for o in m.objs.values:
          if o.genre != "U" or o.id notin faits: continue
          try: discard m.verserLignes(o, proc(n: int) = (fait += n; s.avancer(pct, vu, fait, total, st)))
          except BakErr, BinXmlErr:
            let q = getCurrentExceptionMsg()
            if not tolere: raise err(3241, "La table " & o.complet & " n'est pas lisible : " & q & ". WITH CONTINUE_AFTER_ERROR restaure les autres tables.")
            m.noter "TABLE NON REPRISE " & o.complet & " : " & q
            discard m.fait("drop table " & o.complet)
            continue
          inc tables
        m.refaireIndex
        # modules : une vue peut en citer une autre
        var mods: seq[ObjBak]
        for g in [@["FN", "IF", "TF"], @["V"], @["P"], @["TR"]]: (for o in m.objs.values: (if o.genre in g and o.id notin faits: mods.add o))
        var derniere: Table[int, string]
        while mods.len > 0:
          var suite: seq[ObjBak]
          for o in mods:
            let t = m.textes.getOrDefault((o.id, 0))
            if "create" notin t.toLowerAscii: derniere[o.id] = "texte chiffré ou absent"
            elif m.fait((if (o.statut and 0x80000) == 0: "set quoted_identifier off\n" else: "set quoted_identifier on\n")) and m.fait(t):
              if o.genre == "TR" and (o.statut and 256) != 0: discard m.fait("disable trigger " & entre(o.nom) & " on " & (if o.parent in m.objs: m.objs[o.parent].complet else: "database"))
              continue
            else: derniere[o.id] = m.puits.dernier
            suite.add o
          if suite.len == mods.len: break
          mods = suite
        discard m.fait("set quoted_identifier on")
        for o in mods: m.noter o.genre & " " & o.complet & " : " & derniere.getOrDefault(o.id)
        m.refaireContraintes
        m.refaireDroits
        m.refaireProprietes
        for r in k.systeme(44): (if r[0].ent == 27 and r[1].ent >= 65536: m.noter "collection de schémas XML " & entre(m.schemas.getOrDefault(r[3].ent, "dbo")) & "." & entre(r[2].tx) & " : non reprise ; les colonnes qui la citaient sont en xml simple")
        for r in k.systeme(25): (if r[0].ent in m.objs: m.noter "index plein texte de " & m.objs[r[0].ent].complet & " : à recréer au besoin")
        for o in m.objs.values: (if o.genre in ["SO", "SN", "SQ", "PC", "FS", "FT", "AF", "TA"] and (o.statut and 1) == 0: m.noter (case o.genre
          of "SO": "séquence "
          of "SN": "synonyme "
          of "SQ": "file Service Broker "
          else: "objet CLR ") & o.complet & " : non repris")
      # publication
      if mode == mPartage: monter()
      atomicDec srv.activeTx; enCours = false
      s.attendreCalme
      place()
      let v = findDb(nom)
      if v != nil: srv.dbs.del lc(nom)
      srv.dbs.del cle
      b.name = nom; b.restaure = ""; b.created = nowTicks()
      srv.dbs[lc(nom)] = b
      atomicInc srv.verSecu
      majGarde()
      try: checkpoint()
      except SqlErr as q:
        srv.dbs.del lc(nom)
        if v != nil: srv.dbs[lc(nom)] = v
        raise q
    finally:
      if enCours: atomicDec srv.activeTx
      if cle in srv.dbs: srv.dbs.del cle
      let i = sessions.find(x)
      if i >= 0: sessions.delete i
      x.closeSess
    noterHisto("R", "", nom, "D", $nowTicks(), s.ident.login, $ord(st.aOption("REPLACE")), "1", "")
    if m.avis.len > 0:
      s.sink.info(50000, 1, 0, $m.avis.len & " point(s) à connaître dans la base restaurée :", st.line, "")
      for i, q in m.avis: (if i < 200: s.sink.info(50000, 1, 0, "  - " & q, st.line, ""))
    let ms = max(1, int((getMonoTime() - t0).inMilliseconds))
    s.sink.info(3014, 1, 0, "RESTORE DATABASE successfully processed " & $fait & " rows in " & $tables & " tables, from SQL Server (version " & $k.version & "), in " & formatFloat(ms / 1000, ffDecimal, 3) & " seconds.", st.line, "")
  s.sink.done(-1, 0)
