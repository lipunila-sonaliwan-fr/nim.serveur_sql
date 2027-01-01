# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- curseurs de l'API : sp_cursoropen, sp_cursorfetch, sp_cursor, sp_cursoroption, sp_cursorclose, sp_cursorprepare… ----
# Ce sont ceux qu'ouvrent ODBC, OLE DB et JDBC quand un programme demande un curseur défilant ou modifiable. La liste des lignes est
# figée à l'ouverture, sauf pour un curseur DYNAMIC (voir dynamiques.nim). Un curseur KEYSET relit à chaque lecture les colonnes venues d'une table :
# il montre les modifications des autres, et signale les lignes supprimées dans une colonne de plus, ROWSTAT.
const
  opKeyset = 1
  opDynamic = 2
  opAvant = 4
  opStatic = 8
  opRapide = 0x10
  opAutoLire = 0x2000
  opAutoFermer = 0x4000
  ccLecture = 1
  ccVerrous = 2
  ccDirect = 0x2000
proc noteCurseur(c: Cursor, t: Tbl): bool = c != nil and c.open and c.tbls.anyIt(it.t == t)
tableTenue = proc(t: Tbl): bool {.nimcall, gcsafe.} =
  ## un curseur ouvert désigne des lignes par leur numéro : la table ne doit pas être renumérotée
  {.cast(gcsafe).}:
    for s in sessions:
      for a in s.apis.values: (if noteCurseur(a.c, t): return true)
      var f = s.frame
      while f != nil:
        for c in f.cursors.values: (if noteCurseur(c, t): return true)
        for b in f.vars.values: (if noteCurseur(b.cur, t): return true)
        f = f.parent
proc racineCadres(s: Sess): Frame = (result = s.frame; (while result.parent != nil: result = result.parent))
proc cadreParams(s: Sess, defs: string, vals: seq[Arg]): Frame =
  ## variables d'une requête paramétrée
  result = s.newFrame(s.frame.obj, "", s.frame)
  let ps = paramDefs(defs)
  for i, p in ps:
    var k = -1
    for j, a in vals: (if a.name == p.name or a.name == "" and j == i: k = j)
    let t = (if p.typName.len > 0: s.userType(p.typName) else: p.typ)
    if k < 0 and p.def == nil: raise err(8178, "The parameterized query expects the parameter '" & p.name & "', which was not supplied.")
    if t.id == tTable: (result.vars[p.name] = VarBox(t: t, v: Null, tbl: (if k >= 0 and vals[k].box != nil: vals[k].box.tbl else: nil)); continue)
    result.vars[p.name] = VarBox(t: t, v: (if k >= 0: convertTo(vals[k].v, vals[k].t, t) else: s.evalK(p.def)))
proc avecStat(cols: seq[RCol]): seq[RCol] =
  ## une ligne supprimée revient avec des NULL partout : aucune colonne n'est annoncée non nulle
  result = cols
  for x in result.mitems: x.nullable = true
  result = result & @[RCol(name: "ROWSTAT", typ: ty(tInt), hidden: true)]
proc nomTable(s: Sess, t: Tbl): string =
  (if t.isTemp: "" else: "[" & s.baseDe(t).name.replace("]", "]]") & "].[" & t.schema.replace("]", "]]") & "].") & "[" & t.name.replace("]", "]]") & "]"
proc ligneApi(s: Sess, a: ApiCur, i: int): Row =
  ## ligne i telle que le client doit la voir, et son état : 1 présente, 2 supprimée
  let c = a.c
  var etat = 1
  if a.vif: (result, etat) = s.ligneVive(c, i, (if (a.cc and ccVerrous) != 0 and s.tran > 0: lkU else: lkS))
  else: result = c.rel.rows[i][0 ..< c.rel.cols.len]
  result.add iv(etat)
proc envoyerApi(s: Sess, a: ApiCur, r: Rel) =
  ## avec chaque description des colonnes, le pilote attend l'origine de chacune
  s.sink.tablesDe = a.c.tbls.mapIt((it.t, s.nomTable(it.t)))
  try: s.sendRel(r) finally: s.sink.tablesDe = @[]
proc lireApi(s: Sess, a: ApiCur, deb, n: int) =
  ## remplit le tampon et envoie les lignes
  let nb = a.c.rel.rows.len
  a.deb = clamp(deb, -1, nb)
  a.nb = (if deb < 0: 0 else: clamp(n, 0, max(0, nb - deb)))
  a.buf = @[]
  a.c.pos = a.deb                      # WHERE CURRENT OF, si le curseur a un nom : première ligne du tampon
  let r = Rel(cols: avecStat(a.c.rel.cols), rows: newRows())
  s.atomic:
    for i in a.deb ..< a.deb + a.nb: (s.check; a.buf.add s.ligneApi(a, i); r.rows.add a.buf[^1])
  s.rowcount = a.nb
  s.envoyerApi(a, r)
proc lireVif(s: Sess, a: ApiCur, l: seq[Row]) =
  ## curseur DYNAMIC : ces lignes deviennent le tampon
  a.c.rel.rows = l
  a.deb = (if l.len > 0 or a.c.bord > 0: 0 else: -1); a.nb = l.len
  s.lireApi(a, a.deb, a.nb)
proc apiDe(s: Sess, v: Value): ApiCur =
  let h = (if v.isNull: 0 else: v.i.int)
  if h notin s.apis: raise err(16909, "sp_cursor: The cursor identifier value provided (" & toHex(h, 8).toLowerAscii & ") is not valid.")
  s.apis[h]
proc fermerApi(s: Sess, h: int) =
  let a = s.apis[h]
  a.c.open = false
  let f = s.racineCadres
  for n in [a.nom, a.alias]: (if n != "": f.cursors.del n)
  s.apis.del h
proc ouvrirApi(s: Sess, sql, defs: string, vals: seq[Arg], scroll, cc, lire: int): tuple[h, scroll, cc, n, ret: int] =
  let l = parseBatch(sql)
  let (fr, sk) = (s.frame, s.sink)
  let f = s.cadreParams(defs, vals)
  let c = Cursor(pos: -1)
  let genre = scroll and 0x1F
  let lectureSeule = (cc and ccLecture) != 0 or genre in [opStatic, opRapide]
  if genre in [opStatic, opRapide]: c.lecture = "ouvert en lecture seule"      # sinon les numéros de ligne servent encore à relire
  s.frame = f
  var direct = false
  try:
    s.hoist(l)
    let utiles = l.filterIt(it.k != sDeclare)
    if l.len == 1 and l[0].k == sSelect and l[0].sel.into.len == 0 and l[0].sel.forKind == "":
      c.sel = l[0].sel
      c.voulu = (if genre == opStatic: "STATIC" elif genre == opRapide: "RAPIDE" elif genre in [opDynamic, opAvant]: "DYNAMIC" else: "KEYSET")
      s.ouvrirCurseur(c)
      c.saute = false
      if lectureSeule and c.lecture == "": c.lecture = "ouvert en lecture seule"
    elif utiles.len == 1 and utiles[0].k in {sExec, sExecStr, sSelect}:
      # procédure, ou SELECT que rien ne relie à une table : lecture seule, sur ce qu'elle rend
      let k = CapSuivi(suite: sk)
      s.sink = k
      try: s.runStmts(l) finally: s.sink = sk
      if k.rels.len == 0:                # la procédure ne rend rien : elle a fait son travail, sans curseur
        sk.info(16954, 1, 10, "Executing SQL directly; no cursor.", 1, "")
        return (0, scroll, cc, 0, 0)
      c.rel = k.rels[0]; c.lecture = "résultat d'une procédure"
    elif (cc and ccDirect) != 0: direct = true
    else: raise err(16937, "A server cursor cannot be opened on the given statement or statements. Use a default result set or client cursor.")
    if direct:
      s.sink.info(16954, 1, 10, "Executing SQL directly; no cursor.", 1, "")
      s.runStmts(l)
      return (0, scroll, cc, 0, 0)
  finally: s.frame = fr
  c.open = true
  let seul = c.lecture != ""
  let a = ApiCur(c: c, deb: -1, vif: c.tbls.len > 0 and (genre notin [opStatic, opRapide] or c.genre == 'D'))
  a.scroll = (if genre in [opAvant, opRapide, opStatic] or c.genre == 'D': genre elif a.vif: opKeyset else: opStatic)
  a.cc = (if seul: ccLecture elif (cc and 0xF) == 0: 4 else: cc and 0xF)
  s.nextApi = (if s.nextApi == 0: 180150003 else: s.nextApi + 2)
  let h = s.nextApi
  a.nom = "\1api" & $h
  s.apis[h] = a
  s.racineCadres.cursors[a.nom] = c
  let dyn = c.genre == 'D'
  result = (h, a.scroll, a.cc, (if dyn: -1 else: c.rel.rows.len), 0)
  if (scroll and opAutoLire) != 0:
    if dyn:
      s.atomic: s.lireVif(a, s.lireDyn(c, true, max(1, lire)))
    else: s.lireApi(a, 0, max(1, lire))
    if (scroll and opAutoFermer) != 0 and (if dyn: a.nb < max(1, lire) else: a.nb >= c.rel.rows.len): (s.fermerApi(h); result.h = 0; result.ret = 0x10)
  else: s.envoyerApi(a, Rel(cols: avecStat(c.rel.cols), rows: newRows()))
proc positionApi(s: Sess, a: ApiCur, genre: int, k, n: int): int =
  ## sp_cursorfetch ; rend le code de retour : 2 si un recul demandé au-delà du début a été ramené à la première ligne
  let nb = a.c.rel.rows.len
  if a.scroll in [opAvant, opRapide] and (genre and 0xFF) in [4, 8, 0x10, 0x20] or (genre and 0x200) != 0 and a.scroll in [opAvant, opRapide]: raise err(16911, "fetch: The fetch type cannot be used with forward only cursors.")
  let n = (if n < 0: 0 else: n)
  if a.c.genre == 'D':
    let c = a.c
    var l: seq[Row]
    var ret = 0
    proc recule() =
      # moins de lignes que demandé avant la position : on rend le début de la table
      let q = s.lireDyn(c, false, n)
      if q.len == n or q.len == 0: (l = q; l.reverse)
      else:
        c.bord = -1
        l = s.lireDyn(c, true, (if (genre and 0x200) != 0: q.len else: n))
        ret = (if (genre and 0x200) != 0: 0 else: 2)
    s.atomic:
      case genre and 0x3FF
      of 1: (c.bord = -1; l = s.lireDyn(c, true, n))
      of 2: l = s.lireDyn(c, true, n)
      of 4, 0x200: recule()
      of 8: (c.bord = 1; l = s.lireDyn(c, false, n); l.reverse)
      of 0x20: l = s.allerDyn(c, k, n)
      of 0x10:
        if k == 0: c.bord = -1
        elif k > 0: (c.bord = -1; l = s.allerDyn(c, k, n))
        else: (c.bord = 1; l = s.allerDyn(c, k, n))
      of 0x80: (for i in 0 ..< c.rel.rows.len: l.add c.rel.rows[i][0 .. ^1])
      else: raise err(16910, "The cursor fetch type " & $genre & " is not valid.")
      s.lireVif(a, l)
    return ret
  case genre and 0x3FF
  of 1: s.lireApi(a, (if n == 0: -1 else: 0), n)
  of 2: s.lireApi(a, (if a.deb < 0: 0 else: a.deb + a.nb), n)
  of 4, 0x200:
    if a.deb <= 0: s.lireApi(a, -1, 0)
    elif a.deb >= n: s.lireApi(a, a.deb - n, n)
    elif (genre and 0x200) != 0: s.lireApi(a, 0, a.deb)
    else: (s.lireApi(a, 0, n); result = 2)
  of 8: s.lireApi(a, max(0, nb - n), n)
  of 0x10, 0x20:
    let d = (if (genre and 0x3FF) == 0x20: max(a.deb, (if a.deb < 0: -1 else: 0)) + k elif k > 0: k - 1 elif k < 0: nb + k else: -1)
    if d < 0:
      if k < 0 and n > 0 and (genre and 0x3FF) == 0x10 and -k <= n or d < 0 and (genre and 0x3FF) == 0x20 and a.deb > 0 and -k <= n: (s.lireApi(a, 0, n); result = 2)
      else: s.lireApi(a, -1, 0)
    else: s.lireApi(a, d, n)
  of 0x80: s.lireApi(a, a.deb, a.nb)
  else: raise err(16910, "The cursor fetch type " & $genre & " is not valid.")
proc ecrireApi(s: Sess, a: ApiCur, h, op, rang: int, table: string, vals: seq[Arg]) =
  ## sp_cursor : UPDATE, DELETE, INSERT, REFRESH, LOCK sur une ligne du tampon, ou sur toutes (rang 0)
  let c = a.c
  if (op and 0x40) != 0:                 # ABSOLUTE : rang dans tout le résultat
    if rang notin 1 .. c.rel.rows.len: raise err(16930, "The requested row is not in the fetch buffer.")
    a.deb = rang - 1; a.nb = 1
    a.buf = @[]
    s.atomic: a.buf.add s.ligneApi(a, a.deb)
  let rang = (if (op and 0x40) != 0: 1 else: rang)
  let acte = op and 0xF
  if acte in [1, 2, 4]:
    if c.lecture != "": raise err(16929, "The cursor is READ ONLY. (" & c.lecture & ")")
  proc cible(): string =
    if table.strip != "": return table
    if c.tbls.len != 1: raise err(16933, "Le curseur porte sur plusieurs tables : nommez celle à modifier.")
    s.nomTable(c.tbls[0].t)
  # un seul argument sans nom : un morceau d'instruction ; sinon une valeur par colonne
  let brut = (if vals.len == 1 and vals[0].name == "" and vals[0].v.kind == vStr: vals[0].v.s[].strip else: "")
  let f = s.newFrame(s.frame.obj, "", s.frame)
  var cols, pars: seq[string]
  if brut == "":
    for i, x in vals:
      if x.name == "": raise err(16902, "sp_cursor: The value of the parameter 'value' is invalid.")
      cols.add "[" & x.name[1 .. ^1].strip(chars = {'[', ']'}).replace("]", "]]") & "]"
      pars.add "@p" & $i
      f.vars["@p" & $i] = VarBox(t: x.t, v: x.v)
  proc fais(sql: string) =
    let fr = s.frame
    s.frame = f
    try: (let l = parseBatch(sql); s.hoist(l); s.runStmts(l)) finally: s.frame = fr
  if acte == 4:
    let u = brut.toUpperAscii
    fais(if u.startsWith("INSERT"): brut elif brut != "": "insert " & cible() & " " & brut elif cols.len == 0: "insert " & cible() & " default values" else: "insert " & cible() & " (" & cols.join(", ") & ") values (" & pars.join(", ") & ")")
    return
  if rang < 0 or rang > a.nb: raise err(16930, "The requested row is not in the fetch buffer.")
  var refaits: seq[Row]
  for i in max(0, rang - 1) ..< (if rang == 0: a.nb else: rang):
    c.pos = a.deb + i
    if acte in [1, 2]:
      if (a.cc and ccVerrous) == 0:      # la ligne a-t-elle changé depuis sa lecture ?
        s.atomic:
          let q = s.ligneApi(a, c.pos)
          if q[^1].i == 2: raise err(16947, "No rows were updated or deleted.")
          for j in 0 ..< q.len: (if q[j].isNull != a.buf[i][j].isNull or not q[j].isNull and compare(q[j], a.buf[i][j]) != 0: raise err(16934, "Optimistic concurrency check failed. The row was modified outside of this cursor."))
      let ou = " where current of [" & a.nom & "]"
      if acte == 2: fais("delete " & cible() & ou)
      else:
        let u = brut.toUpperAscii
        if brut == "" and cols.len == 0: raise err(16902, "sp_cursor: The value of the parameter 'value' is invalid.")
        var l: seq[string]
        for j, x in cols: l.add x & " = " & pars[j]
        fais((if u.startsWith("UPDATE"): brut elif u.startsWith("SET"): "update " & cible() & " " & brut elif brut != "": "update " & cible() & " set " & brut else: "update " & cible() & " set " & l.join(", ")) & ou)
      s.atomic: a.buf[i] = s.ligneApi(a, c.pos)
    elif acte == 8 or (op and 0x10) != 0:
      s.atomic:
        if (op and 0x10) != 0 and s.tran > 0: (for k, x in c.tbls: (let v = c.rel.rows[c.pos][c.rel.cols.len + k]; (if not v.isNull and not x.t.prive: s.lockRow(x.t, v.i.int, lkU))))
        a.buf[i] = s.ligneApi(a, c.pos)
      refaits.add a.buf[i]
  if acte == 8: s.envoyerApi(a, Rel(cols: avecStat(c.rel.cols), rows: refaits))
proc fermerApis(s: Sess) = (for h in toSeq(s.apis.keys): s.fermerApi(h))
proc curseurApi(s: Sess, nm: string, args: seq[Arg]): int =
  ## une procédure sp_cursor… ; low(int) si ce nom n'en est pas une
  proc v(i: int): Value = (if i < args.len: args[i].v else: Null)
  proc n(i: int, defaut = 0): int = (if v(i).isNull: defaut else: convertTo(v(i), args[i].t, ty(tInt)).i.int)
  proc t(i: int): string = (if v(i).isNull: "" else: toStr(v(i), args[i].t))
  proc rend(i, x: int) = (if i < args.len and args[i].box != nil: (args[i].box.v = iv(x); args[i].box.t = ty(tInt)))
  proc exige(k: int) = (if args.len < k: raise err(201, "Procedure or function '" & nm & "' expects parameters, which were not supplied.", 16, 4))
  proc prepare(defs, sql: string, scroll, cc: int): int =
    discard parseBatch(sql)
    inc s.nextPrep
    s.prepared[s.nextPrep] = (defs, sql)
    s.prepCur[s.nextPrep] = (scroll, cc)
    s.nextPrep
  if nm.startsWith("sp_cursor") and mode == mPartage:
    s.apiEnCours = true
    besoins = Besoins(toutes: true)
    changer()
  defer: s.apiEnCours = false
  case nm
  of "sp_cursoropen":
    exige(2)
    s.lastSql = t(1)
    let r = s.ouvrirApi(t(1), t(5), (if args.len > 6: args[6 .. ^1] else: @[]), n(2, opKeyset), n(3, 4), n(4))
    rend(0, r.h); rend(2, r.scroll); rend(3, r.cc); rend(4, r.n)
    r.ret
  of "sp_cursorprepare":
    exige(3)
    rend(0, prepare(t(1), t(2), n(4, opKeyset), n(5, 4))); rend(4, n(4, opKeyset)); rend(5, n(5, 4))
    0
  of "sp_cursorexecute":
    exige(2)
    let h = n(0)
    if h notin s.prepared: raise err(8179, "Could not find prepared statement with handle " & $h & ".")
    let p = s.prepared[h]
    s.lastSql = p.sql
    let d = s.prepCur.getOrDefault(h, (opKeyset, 4))
    let r = s.ouvrirApi(p.sql, p.params, (if args.len > 5: args[5 .. ^1] else: @[]), n(2, d[0]), n(3, d[1]), n(4))
    rend(1, r.h); rend(2, r.scroll); rend(3, r.cc); rend(4, r.n)
    r.ret
  of "sp_cursorprepexec":
    exige(4)
    if n(0) in s.prepared: (s.prepared.del n(0); s.prepCur.del n(0))
    s.lastSql = t(3)
    let h = prepare(t(2), t(3), n(4, opKeyset), n(5, 4))
    let r = s.ouvrirApi(t(3), t(2), (if args.len > 7: args[7 .. ^1] else: @[]), n(4, opKeyset), n(5, 4), n(6))
    rend(0, h); rend(1, r.h); rend(4, r.scroll); rend(5, r.cc); rend(6, r.n)
    r.ret
  of "sp_cursorunprepare": (s.prepared.del n(0); s.prepCur.del n(0); 0)
  of "sp_cursorfetch":
    let a = s.apiDe(v(0))
    let g = n(1, 2)
    if (g and 0x3FF) == 0x100:           # INFO : position et taille
      rend(2, (if a.deb < 0: 0 else: a.deb + 1)); rend(3, (if a.c.genre == 'D': -1 else: a.c.rel.rows.len))
      return 0
    s.positionApi(a, g, n(2), n(3, 20))
  of "sp_cursor":
    exige(3)
    s.ecrireApi(s.apiDe(v(0)), n(0), n(1), n(2), t(3), (if args.len > 4: args[4 .. ^1] else: @[]))
    0
  of "sp_cursoroption":
    let a = s.apiDe(v(0))
    case n(1)
    of 2:                                # nom, pour WHERE CURRENT OF
      let f = s.racineCadres
      if a.alias != "": f.cursors.del a.alias
      a.alias = lc(t(2))
      if a.alias in f.cursors: raise err(16915, "A cursor with the name '" & t(2) & "' already exists.")
      f.cursors[a.alias] = a.c
    of 4: rend(2, a.scroll)
    of 5: rend(2, a.cc)
    of 6: rend(2, (if a.c.genre == 'D': -1 else: a.c.rel.rows.len))
    else: discard                        # 1 et 3 : pointeurs de texte, sans objet ici
    0
  of "sp_cursorclose":
    if n(0) == -1: s.fermerApis
    else: (discard s.apiDe(v(0)); s.fermerApi(n(0)))
    0
  else: low(int)
