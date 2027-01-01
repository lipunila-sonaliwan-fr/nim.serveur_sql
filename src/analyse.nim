# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Analyse lexicale et syntaxique du T-SQL.
import std/[tables, sequtils, strutils, sets]
import valeurs

type
  TokK* = enum tkId, tkQid, tkVar, tkNum, tkStr, tkHex, tkOp, tkEof
  Tok* = object
    k*: TokK
    s*, u*: string     ## texte, majuscules (tkId, tkOp)
    n*: bool           ## N'...'
    pos*, fin*, line*: int
  Ek* = enum ekLit, ekCol, ekVar, ekStar, ekBin, ekUn, ekAnd, ekOr, ekNot, ekIsNull, ekBetween, ekLike, ekInList, ekInSub,
    ekExists, ekSub, ekCase, ekCast, ekFunc, ekQuant, ekMethod, ekSlot
  OrdItem* = object
    e*: Expr
    desc*: bool
  Over* = ref object
    part*: seq[Expr]
    ord*: seq[OrdItem]
    rows*, hasFrame*: bool
    a*, b*: tuple[k: char, n: Expr]     ## k : 'U' illimité avant, 'P' n avant, 'C' courante, 'F' n après, 'V' illimité après
  Expr* = ref object
    k*: Ek
    op*, s*: string
    parts*: seq[string]
    a*: seq[Expr]
    val*: Value
    typ*: SqlType
    sel*: Select
    neg*, dist*: bool
    over*: Over
    ord*: seq[OrdItem]
    pos*, fin*, slot*: int
    src*: ref string
  SelItem* = object
    e*: Expr
    alias*, setVar*, setOp*: string
  TsK* = enum tsName, tsSub, tsJoin, tsApply, tsValues, tsFunc, tsVar, tsPivot, tsUnpivot, tsMethod
  JoinK* = enum jInner, jLeft, jRight, jFull, jCross
  JsonCol* = tuple[name: string, typ: SqlType, path: string, asJson: bool]
  Src* = ref object
    k*: TsK
    parts*: seq[string]
    alias*: string
    cols*: seq[string]
    hints*: seq[string]
    args*: seq[Expr]
    sel*: Select
    l*, r*: Src
    jk*: JoinK
    outer*: bool
    on*: Expr
    rows*: seq[seq[Expr]]
    jcols*: seq[JsonCol]
    meth*: Expr
    agg*: Expr
    forCol*, valCol*: string
    inCols*: seq[string]
    asOf*: Expr
    asOfAll*: bool
  Cte* = tuple[name: string, cols: seq[string], sel: Select]
  Select* = ref object
    setop*: string            ## "" ou UNION, UNION ALL, EXCEPT, INTERSECT
    l*, r*: Select
    ctes*: seq[Cte]
    isDist*: bool
    top*: Expr
    percent*, ties*: bool
    approx*: bool             ## TOP … WITH APPROXIMATE, VECTOR_SEARCH : un index de vecteurs peut servir
    existe*: bool             ## sous-requête d'un EXISTS : une ligne suffit
    items*: seq[SelItem]
    into*: seq[string]
    frm*: seq[Src]
    where*: Expr
    groupSets*: seq[seq[Expr]]
    group*: seq[Expr]
    having*: Expr
    ord*: seq[OrdItem]
    offset*, fetch*: Expr
    forKind*: string          ## XML / JSON
    forMode*, forRoot*, forElem*: string
    forOpts*: HashSet[string]
    xns*: seq[string]         ## WITH XMLNAMESPACES : préfixe, espace, …
    options*: string
    pos*, fin*: int
    src*: ref string
  ColDef* = ref object
    name*: string
    typ*: SqlType
    typName*: seq[string]
    nullable*, nullSet*, identity*, computed*, persisted*, rowGuid*, sparse*, jeu*: bool
    seed*, incr*: int64
    def*: Expr
    defName*: string
    gen*: string              ## START / END (période système)
    cons*: seq[Constr]
    collate*, masque*: string
  Constr* = ref object
    kind*: string             ## PK UQ CK FK DF IX
    special*: string          ## index de vecteurs, de formes ou de JSON : son genre et ses réglages
    name*: string
    cols*: seq[tuple[n: string, desc: bool]]
    incl*: seq[string]
    e*: Expr
    refT*: seq[string]
    refCols*: seq[string]
    onDel*, onUpd*: string
    clustered*, noncl*, column*, hash*: bool
    forCol*: string
    opts*: seq[tuple[k, v: string]]
    onPart*: seq[string]
    filter*: Expr
  Param* = object
    name*: string
    typ*: SqlType
    typName*: seq[string]
    def*: Expr
    output*, readonly*: bool
  Sk* = enum sSelect, sInsert, sUpdate, sDelete, sMerge, sTruncate, sDeclare, sSetVar, sSetOpt, sIf, sWhile, sBreak, sContinue,
    sReturn, sBlock, sTry, sThrow, sRaise, sPrint, sExec, sExecStr, sBegin, sCommit, sRollback, sSave, sWait, sUse,
    sCreateTable, sAlterTable, sDrop, sCreateIndex, sCreateView, sCreateProc, sCreateFunc, sCreateTrig, sCreateSchema,
    sCreateDb, sCreateType, sCreateSeq, sDeclCursor, sOpen, sFetch, sClose, sDealloc, sPartFunc, sPartScheme, sIgnore,
    sTrigState, sFulltext, sAlterDb, sCheckpoint, sSetCursorVar, sAlterIndex, sGoto, sLabel, sBackup, sRestore, sBulk, sDroit, sCreateSyn, sAudit, sXsd, sLucene
  MergeAct* = object
    matched*, bySource*: bool
    cond*: Expr
    act*: char
    sets*: seq[SelItem]
    cols*: seq[string]
    vals*: seq[Expr]
  Stmt* = ref object
    k*: Sk
    name*: seq[string]
    s*, s2*: string
    e*, e2*: Expr
    es*: seq[Expr]
    sel*: Select
    body*, els*: seq[Stmt]
    tgt*: Src
    frm*: seq[Src]
    where*: Expr
    sets*: seq[SelItem]
    cols*: seq[string]
    output*: seq[SelItem]
    outInto*: Src
    outCols*: seq[string]
    ctes*: seq[Cte]
    top*: Expr
    percent*: bool
    cdefs*: seq[ColDef]
    cons*: seq[Constr]
    con*: Constr
    params*: seq[Param]
    args*: seq[tuple[name: string, e: Expr, output: bool]]
    ret*: SqlType
    retTable*: bool
    flag*, orAlter*, alter*: bool
    opts*: seq[tuple[k, v: string]]
    names*: seq[seq[string]]
    acts*: seq[MergeAct]
    exec*: Stmt
    retNom*: seq[string]      ## fonction : type rendu, s'il porte un nom à résoudre
    vers*: string             ## audit que vise une spécification
    onPart*: seq[string]
    pos*, fin*, line*: int
    src*: ref string
    cle*: int                  ## historique : empreinte du texte sans ses valeurs ; 0 = pas encore calculée
    norme*: string
  Parser* = object
    t*: seq[Tok]
    i*: int
    src*: ref string
    essais: int              ## retours en arrière déjà faits
    zone: bool               ## on lit la zone d'un « at time zone »
    xns*: seq[string]        ## WITH XMLNAMESPACES en vigueur : préfixe, espace, préfixe, espace…

const Reserved = toHashSet(["REVERT", "USING", "BACKUP", "RESTORE", "ADD", "ALL", "ALTER", "AND", "ANY", "AS", "ASC", "BEGIN", "BETWEEN", "BREAK", "BY", "CASE", "CHECK", "CLOSE",
  "COMMIT", "CONSTRAINT", "CONTINUE", "CREATE", "CROSS", "DEALLOCATE", "DECLARE", "DEFAULT", "DELETE", "DENY", "DESC", "DISTINCT", "DROP", "ELSE",
  "END", "EXCEPT", "EXEC", "EXECUTE", "EXISTS", "FETCH", "FOR", "FROM", "FULL", "GOTO", "GRANT", "GROUP", "HAVING", "IF", "IN", "INNER",
  "INSERT", "INTERSECT", "INTO", "IS", "JOIN", "LEFT", "LIKE", "MERGE", "NOT", "NULL", "OF", "ON", "OPEN", "OPTION", "OR", "ORDER", "OUTER",
  "OVER", "PRINT", "PIVOT", "UNPIVOT", "RAISERROR", "RETURN", "REVOKE", "RIGHT", "ROLLBACK", "SAVE", "SELECT", "SET", "SOME", "TABLE", "THEN", "TO", "TOP",
  "TRUNCATE", "UNION", "UNIQUE", "UPDATE", "USE", "VALUES", "VIEW", "WAITFOR", "WHEN", "WHERE", "WHILE", "WITH", "TRAN", "TRANSACTION", "PROCEDURE", "PROC", "THROW", "OUTPUT", "COLLATE", "GO"])
const StmtStart = toHashSet(["REVERT", "SELECT", "INSERT", "UPDATE", "DELETE", "MERGE", "TRUNCATE", "DECLARE", "SET", "IF", "WHILE", "BREAK", "CONTINUE", "RETURN",
  "BEGIN", "END", "THROW", "RAISERROR", "PRINT", "EXEC", "EXECUTE", "COMMIT", "ROLLBACK", "SAVE", "WAITFOR", "USE", "CREATE", "ALTER", "DROP", "OPEN",
  "FETCH", "CLOSE", "DEALLOCATE", "GRANT", "DENY", "REVOKE", "ELSE", "GOTO", "BACKUP", "RESTORE"])

var guillemetsTexte* {.threadvar.}: bool          ## SET QUOTED_IDENTIFIER OFF : "abc" est un texte, pas un nom
proc tokenize*(src: string): seq[Tok] =
  var textuels = guillemetsTexte
  var i = 0
  var line = 1
  let n = src.len
  template at(k: int): char = (if k < n: src[k] else: '\0')
  while i < n:
    let c = src[i]
    if c == '\n': inc line; inc i; continue
    if c <= ' ': inc i; continue          # tous les caractères de contrôle séparent
    if c == '\xEF' and at(i+1) == '\xBB': i += 3; continue
    if c == '\xC2' and at(i+1) == '\xA0': i += 2; continue
    if c == '-' and at(i+1) == '-':
      while i < n and src[i] != '\n': inc i
      continue
    if c == '/' and at(i+1) == '*':
      var d = 1
      i += 2
      while i < n and d > 0:
        if src[i] == '\n': inc line
        if src[i] == '*' and at(i+1) == '/': dec d; i += 2
        elif src[i] == '/' and at(i+1) == '*': inc d; i += 2
        else: inc i
      if d > 0: raise err(113, "Missing end comment mark '*/'.", 15)
      continue
    let st = i
    var t = Tok(pos: st, line: line)
    template quoted(q: char) =
      inc i
      while true:
        if i >= n: raise err(105, "Unclosed quotation mark after the character string '" & t.s & "'.", 15)
        if src[i] == q:
          if at(i+1) == q: t.s.add q; i += 2; continue
          inc i; break
        if src[i] == '\n': inc line
        t.s.add src[i]; inc i
    if c == '\'': t.k = tkStr; quoted('\'')
    elif c in {'N', 'n'} and at(i+1) == '\'': inc i; t.k = tkStr; t.n = true; quoted('\'')
    elif c == '[': t.k = tkQid; quoted(']')
    elif c == '"': t.k = (if textuels: tkStr else: tkQid); quoted('"')
    elif c == '0' and at(i+1) in {'x', 'X'}:
      i += 2
      while at(i) in HexDigits: inc i
      t.k = tkHex; t.s = src[st+2 ..< i]
      if t.s.len mod 2 == 1: t.s = "0" & t.s
    elif c in Digits or (c == '.' and at(i+1) in Digits):
      while at(i) in Digits: inc i
      if at(i) == '.':
        inc i
        while at(i) in Digits: inc i
      if at(i) in {'e', 'E'} and (at(i+1) in Digits or (at(i+1) in {'+', '-'} and at(i+2) in Digits)):
        i += 2
        while at(i) in Digits: inc i
      t.k = tkNum; t.s = src[st ..< i]
    elif c == '$' and at(i+1) in Digits:
      inc i
      while at(i) in Digits + {'.'}: inc i
      t.k = tkNum; t.s = src[st ..< i]
    elif c in Letters + {'_', '#', '@', '$'} or c.ord >= 128:
      while at(i) in Letters + Digits + {'_', '#', '@', '$'} or (i < n and src[i].ord >= 128): inc i
      t.s = src[st ..< i]
      t.k = if c == '@' : tkVar else: tkId
      t.u = t.s.toUpperAscii
      # l'option change la lecture de ce qui la suit dans le même lot
      if t.u in ["ON", "OFF"] and result.len >= 2 and result[^1].u == "QUOTED_IDENTIFIER" and result[^2].u in ["SET", ","]: textuels = t.u == "OFF"
    else:
      var l = 1
      for o in ["<>", "!=", "<=", ">=", "!<", "!>", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "::"]:
        if src.continuesWith(o, i): l = 2
      for o in ["<<", ">>", "||"]: (if src.continuesWith(o, i): l = (if at(i + 2) == '=': 3 else: 2))
      if c notin {'{', '}', '(', ')', ',', ';', '.', '+', '-', '*', '/', '%', '=', '<', '>', '!', '&', '|', '^', '~', ':'}:
        raise err(102, "Incorrect syntax near '" & $c & "'.", 15)
      i += l
      t.k = tkOp; t.s = src[st ..< i]; t.u = t.s
    t.fin = i
    result.add t
  result.add Tok(k: tkEof, pos: n, fin: n, line: line)

proc initParser*(s: string): Parser =
  new result.src
  result.src[] = s
  result.t = tokenize(s)

{.push inline.}
proc tk(p: Parser): Tok = p.t[p.i]
proc isK(p: Parser, u: string, d = 0): bool = p.i + d < p.t.len and p.t[p.i+d].k in {tkId, tkOp} and p.t[p.i+d].u == u
{.pop.}
proc fail(p: Parser) =
  var t = p.tk
  # à la fin du texte, SQL Server cite le dernier mot ; après une accolade, l'accolade
  if p.i > 0 and (t.k == tkEof or p.t[p.i - 1].k == tkOp and p.t[p.i - 1].s == "{"):
    let av = p.t[p.i - 1]
    let e = err(102, "Incorrect syntax near '" & av.s & "'.", 15)
    e.line = av.line
    raise e
  if t.k == tkEof: raise err(102, "Incorrect syntax near 'End Of File'.", 15)
  let cle = t.k == tkId and t.u in Reserved and t.fin - t.pos == t.s.len       # un mot réservé, sans crochets ni guillemets
  let e = (if cle: err(156, "Incorrect syntax near the keyword '" & t.s & "'.", 15) else: err(102, "Incorrect syntax near '" & t.s & "'.", 15))
  e.line = t.line
  raise e
proc acc(p: var Parser, u: string): bool = (if p.isK(u): (inc p.i; true) else: false)
proc acc2(p: var Parser, a, b: string): bool = (if p.isK(a) and p.isK(b, 1): (p.i += 2; true) else: false)
proc need(p: var Parser, u: string) = (if not p.acc(u): p.fail)
proc ident(p: var Parser): string =
  let t = p.tk
  if t.k == tkQid or (t.k == tkId and t.u notin Reserved) or t.k == tkId and t.s[0] == '#': inc p.i; t.s
  else: p.fail; ""
proc anyIdent(p: var Parser): string =
  if p.tk.k in {tkId, tkQid, tkVar}: result = p.tk.s; inc p.i
  else: p.fail
proc qname*(p: var Parser): seq[string] =
  result.add (if p.tk.k == tkOp and p.tk.s == ".": "" else: p.ident)
  while p.isK("."):
    inc p.i
    result.add (if p.isK("."): "" else: p.anyIdent)
proc nomDe*(x: string): seq[string] =
  ## nom donné dans une chaîne (OBJECT_ID, sp_rename…) : seuls le point, les crochets et les guillemets comptent, une apostrophe est une lettre
  var i = 0
  let x = x.strip
  while true:
    var m = ""
    while i < x.len and x[i] == ' ': inc i
    if i < x.len and x[i] in {'[', '"'}:
      let q = (if x[i] == '[': ']' else: '"')
      inc i
      while true:
        if i >= x.len: raise err(105, "Unclosed quotation mark after the character string '" & m & "'.", 15)
        if x[i] == q:
          if i + 1 < x.len and x[i + 1] == q: (m.add q; i += 2; continue)
          inc i; break
        m.add x[i]; inc i
      while i < x.len and x[i] == ' ': inc i
      if i < x.len and x[i] != '.': raise err(102, "Incorrect syntax near '" & x[i .. ^1] & "'.", 15)
    else:
      while i < x.len and x[i] != '.': (m.add x[i]; inc i)
      m = m.strip(leading = false)
    result.add m
    if i >= x.len: break
    inc i
  if result[^1] == "": raise err(102, "Incorrect syntax near '" & x & "'.", 15)
proc isAliasTok(p: Parser): bool =
  let t = p.tk
  t.k == tkQid or (t.k == tkId and t.u notin Reserved and not p.isK(":", 1))           # « nom : » est une étiquette de GOTO

proc expr*(p: var Parser): Expr
proc select*(p: var Parser): Select
proc source(p: var Parser): Src
proc orderList(p: var Parser): seq[OrdItem]

proc intTok(p: var Parser): int =
  let neg = p.acc("-")
  if not neg: discard p.acc("+")
  if p.tk.k != tkNum: p.fail
  let t = (if neg: "-" else: "") & p.tk.s.split('.')[0]
  try: result = parseInt(t) except ValueError: raise err(1007, "The number '" & t & "' is out of the range for numeric representation (maximum precision 38).", 15)
  inc p.i

proc typeOf*(p: var Parser, tn: var seq[string], dl = 1): SqlType =
  ## tn : nom d'un type défini par l'utilisateur
  let nm = if p.isK("TABLE"): (inc p.i; @["table"]) else: p.qname
  var b = nm[^1].toLowerAscii
  if b in ["double", "character", "national"]:
    if b == "double" and p.acc("PRECISION"): b = "float"
    elif b == "character": b = (if p.acc("VARYING"): "varchar" else: "char")
    elif b == "national":
      discard p.acc("CHAR") or p.acc("CHARACTER")
      b = (if p.acc("VARYING"): "nvarchar" else: "nchar")
  var a: seq[int]
  let kn = b in ["char", "varchar", "nchar", "nvarchar", "binary", "varbinary", "decimal", "numeric", "dec", "float", "time", "datetime2", "datetimeoffset"]
  if b == "xml" and nm.len == 1 and p.acc("("):
    # xml([CONTENT | DOCUMENT] collection) : résolu par userType
    var g = "C"
    if p.isK("DOCUMENT") and not p.isK(")", 1): (g = "D"; inc p.i) elif p.isK("CONTENT") and not p.isK(")", 1): inc p.i
    tn = @["\1xml", g] & p.qname
    p.need(")")
    return ty(tXml)
  if b == "vector" and nm.len == 1:
    p.need("(")
    let n = p.intTok
    var demi = false
    if p.acc(","):
      let q = p.anyIdent.toLowerAscii
      if q notin ["float32", "float16"]: raise err(42239, "The vector base type '" & q & "' is not valid: use float32 or float16.")
      demi = q == "float16"
    p.need(")")
    let mx = (if demi: 3996 else: 1998)
    if n < 1 or n > mx: raise err(42205, "The number of vector dimensions " & $n & " is not valid: it must be between 1 and " & $mx & ".")
    return ty(tVector, n, 0, ord(demi))
  if kn and p.acc("("):
    while true:
      if p.acc("MAX"): a.add -1
      elif p.tk.k == tkNum: a.add p.intTok
      else: inc p.i
      if not p.acc(","): break
    while not p.isK(")"): inc p.i
    p.need(")")
  proc l(d: int): int = (if a.len > 0: a[0] else: d)
  case b
  of "bit": ty(tBit)
  of "tinyint": ty(tTiny)
  of "smallint": ty(tSmall)
  of "int", "integer": ty(tInt)
  of "bigint": ty(tBig)
  of "real": ty(tReal)
  of "float": (if a.len > 0 and a[0] <= 24: ty(tReal) else: ty(tFloat))
  of "decimal", "numeric", "dec": ty(tDec, ord(b == "numeric"), l(18), (if a.len > 1: a[1] else: 0))
  of "money": ty(tMoney)
  of "smallmoney": ty(tSmallMoney)
  of "char": ty(tChar, l(dl))
  of "varchar": ty(tVarchar, l(dl))
  of "nchar": ty(tNChar, l(dl))
  of "nvarchar": ty(tNVarchar, l(dl))
  of "sysname": ty(tNVarchar, 128)
  of "text": ty(tText)
  of "ntext": ty(tNText)
  of "xml": ty(tXml)
  of "json": ty(tJson)
  of "geography": ty(tGeog)
  of "geometry": ty(tGeom)
  of "sql_variant": ty(tVariant)
  of "binary": ty(tBinary, l(dl))
  of "varbinary": ty(tVarbinary, l(dl))
  of "image": ty(tImage)
  of "timestamp", "rowversion": ty(tTimestamp)
  of "uniqueidentifier": ty(tGuid)
  of "date": ty(tDate)
  of "time": SqlType(id: tTime, scale: l(7))
  of "smalldatetime": ty(tSmallDT)
  of "datetime": ty(tDateTime)
  of "datetime2": SqlType(id: tDateTime2, scale: l(7))
  of "datetimeoffset": SqlType(id: tDTO, scale: l(7))
  of "table": ty(tTable)
  of "cursor": ty(tCursor)
  else: (tn = nm; ty(tNull))

proc mkE(p: Parser, k: Ek, st: int): Expr = Expr(k: k, pos: p.t[st].pos, src: p.src)
proc done(p: Parser, e: Expr): Expr = (e.fin = p.t[max(0, p.i-1)].fin; e)
proc litE*(v: Value, t: SqlType): Expr = Expr(k: ekLit, val: v, typ: t)

proc numLit(s: string): tuple[v: Value, t: SqlType] =
  if s[0] == '$': return (dv(parseDec(s[1..^1]).rescale(4)), ty(tMoney))
  if 'e' in s or 'E' in s: return (fv(parseFloat(s)), ty(tFloat))
  if '.' notin s:
    if s.len <= 10:
      let x = parseBiggestInt(s)
      if x <= 2147483647: return (iv(x), ty(tInt))
    let d = parseDec(s)
    return (dv(d), ty(tDec, 1, max(1, d.digits.len), 0))
  let d = parseDec(s)
  (dv(d), ty(tDec, 1, max(1, decPrec(d)), d.scale))

proc overClause(p: var Parser): Over =
  p.need("(")
  result = Over()
  if p.acc2("PARTITION", "BY"):
    while true:
      result.part.add p.expr
      if not p.acc(","): break
  if p.acc2("ORDER", "BY"): result.ord = p.orderList
  if p.isK("ROWS") or p.isK("RANGE"):
    result.hasFrame = true
    result.rows = p.isK("ROWS"); inc p.i
    proc bound(p: var Parser): tuple[k: char, n: Expr] =
      if p.acc("UNBOUNDED"): (if p.acc("PRECEDING"): ('U', nil) else: (p.need("FOLLOWING"); ('V', nil)))
      elif p.acc("CURRENT"): (p.need("ROW"); ('C', nil))
      else:
        let e = p.expr
        if p.acc("PRECEDING"): ('P', e) else: (p.need("FOLLOWING"); ('F', e))
    if p.acc("BETWEEN"): result.a = p.bound; p.need("AND"); result.b = p.bound
    else: result.a = p.bound; result.b = ('C', nil)
  p.need(")")

const DateParts = ["DATEADD", "DATEDIFF", "DATEDIFF_BIG", "DATEPART", "DATENAME", "DATETRUNC", "DATE_BUCKET"]
proc funcCall(p: var Parser, st: int, nm: seq[string]): Expr =
  result = p.mkE(ekFunc, st)
  result.parts = nm
  result.s = nm[^1].toUpperAscii
  p.need("(")
  if nm.len == 1 and result.s in ["CAST", "TRY_CAST"]:
    result.k = ekCast; result.op = result.s; result.parts = @[]
    result.a.add p.expr
    p.need("AS"); result.typ = p.typeOf(result.parts, 30)
    p.need(")"); return p.done(result)
  if nm.len == 1 and result.s in ["PARSE", "TRY_PARSE"]:
    result.a.add p.expr
    p.need("AS"); result.typ = p.typeOf(result.parts, 30)
    result.parts = nm
    if p.acc("USING"): result.a.add p.expr
    p.need(")"); return p.done(result)
  if nm.len == 1 and result.s in ["JSON_OBJECT", "JSON_ARRAY", "JSON_OBJECTAGG", "JSON_ARRAYAGG"]:
    # JSON_OBJECT('clé': valeur, …) ; op = NULL ou ABSENT ON NULL. Les agrégats deviennent STRING_AGG entre deux signes
    let objet = result.s.startsWith("JSON_OBJECT")
    let agregat = result.s.endsWith("AGG")
    result.op = (if objet: "NULL" else: "ABSENT")
    while not p.isK(")") and not (p.isK("NULL") and p.isK("ON", 1)) and not (p.isK("ABSENT") and p.isK("ON", 1)):
      let k = p.expr
      result.a.add k
      if objet:
        if p.tk.k == tkOp and p.tk.s == ":": inc p.i else: p.fail
        result.a.add p.expr
      if agregat and p.acc2("ORDER", "BY"): result.ord = p.orderList
      if not p.acc(","): break
    if p.isK("NULL") or p.isK("ABSENT"): (result.op = p.tk.u; p.i += 3)
    let retour = (if p.acc("RETURNING"): (var tn: seq[string]; p.typeOf(tn)) else: ty(tNull))
    p.need(")")
    if retour.id == tJson and not agregat:
      let f = p.done(result)
      return Expr(k: ekCast, typ: retour, a: @[f], pos: f.pos, fin: f.fin, src: p.src)
    if agregat:
      if result.a.len != (if objet: 2 else: 1): p.fail
      let f = p.mkE(ekFunc, st)
      f.s = "$JSONFRAG"; f.parts = @["$JSONFRAG"]; f.op = result.op; f.a = result.a
      let ag = p.mkE(ekFunc, st)
      ag.s = "STRING_AGG"; ag.parts = @["STRING_AGG"]; ag.ord = result.ord
      ag.a = @[p.done(f), Expr(k: ekLit, val: sv(","), typ: ty(tNVarchar, 1), pos: result.pos, src: p.src)]
      result.s = "$JSONAGG"; result.parts = @["$JSONAGG"]; result.op = (if objet: "{" else: "["); result.ord = @[]
      let nb = p.mkE(ekFunc, st)
      nb.s = "COUNT"; nb.parts = @["COUNT"]; nb.a = @[Expr(k: ekLit, val: iv(1), typ: ty(tInt), pos: result.pos, src: p.src)]
      result.a = @[p.done(ag), p.done(nb)]       # le compte distingue « que des NULL » de « aucune ligne »
      if p.acc("OVER"): raise err(50000, "JSON_ARRAYAGG et JSON_OBJECTAGG n'acceptent pas OVER ici.")
    return p.done(result)
  if nm.len == 1 and result.s in ["CONVERT", "TRY_CONVERT"]:
    result.k = ekCast; result.op = result.s; result.parts = @[]
    result.typ = p.typeOf(result.parts, 30)
    p.need(","); result.a.add p.expr
    if p.acc(","): result.a.add p.expr
    p.need(")"); return p.done(result)
  if p.acc("DISTINCT") or nm.len == 1 and result.s == "APPROX_COUNT_DISTINCT": result.dist = true
  else: discard p.acc("ALL")
  if nm.len == 1 and result.s in DateParts:
    result.op = p.anyIdent.toLowerAscii
    p.need(",")
  if nm.len == 1 and result.s in ["CONTAINS", "FREETEXT"]:
    if p.acc("("):
      while true:
        result.a.add p.expr
        if not p.acc(","): break
      p.need(")")
    else: result.a.add p.expr
    p.need(","); result.a.add p.expr
    while p.acc(","): (p.need("LANGUAGE"); let x = p.expr; result.op = (if x.k == ekLit and not x.val.isNull: toStr(x.val, x.typ) else: ""))
    p.need(")"); return p.done(result)
  if nm.len == 1 and result.s in ["JSON_VALUE", "JSON_QUERY"]:
    result.a.add p.expr
    if p.acc(","): result.a.add p.expr
    if p.acc("WITH"): (discard p.acc("ARRAY"); p.need("WRAPPER"); result.op = "\1enveloppe")
    var retour = ty(tNull)
    var tn: seq[string]
    if p.acc("RETURNING"): retour = p.typeOf(tn)
    p.need(")")
    result = p.done(result)
    if retour.id != tNull: result = Expr(k: ekCast, typ: retour, a: @[result], pos: result.pos, fin: result.fin, src: p.src)
    return
  if result.s == "ISJSON" and nm.len == 1:
    result.a.add p.expr
    if p.acc(","): result.op = p.anyIdent.toUpperAscii
    p.need(")"); return p.done(result)
  if result.s == "TRIM" and not p.isK(")"):
    if p.tk.k == tkId and p.tk.u in ["LEADING", "TRAILING", "BOTH"] and not p.isK(")", 1): (result.op = p.tk.u; inc p.i)
    let e = p.expr
    if p.acc("FROM"): result.a = @[p.expr, e] else: result.a = @[e]
  elif not p.isK(")"):
    while true:
      result.a.add p.expr
      if not p.acc(","): break
  p.need(")")
  if p.acc2("WITHIN", "GROUP"):
    p.need("("); p.need("ORDER"); p.need("BY")
    result.ord = p.orderList
    p.need(")")
  if p.isK("IGNORE") or p.isK("RESPECT"): (if p.isK("IGNORE"): result.neg = true); inc p.i; p.need("NULLS")
  if p.acc("OVER"): result.over = p.overClause
  result = p.done(result)

proc methodeGeo*(s: string): bool =
  s.toLowerAscii in ["stastext", "stasbinary", "tostring", "astextzm", "asbinaryzm", "starea", "stlength", "stdistance", "stintersects", "stdisjoint", "stcontains", "stwithin",
    "stoverlaps", "stequals", "sttouches", "stcrosses", "strelate", "stunion", "stintersection", "stdifference", "stsymdifference", "stbuffer", "bufferwithtolerance",
    "stconvexhull", "stenvelope", "stcentroid", "stboundary", "stpointonsurface", "stnumpoints", "stpointn", "ststartpoint", "stendpoint", "stnumgeometries", "stgeometryn",
    "stexteriorring", "stnuminteriorring", "stinteriorringn", "numrings", "ringn", "stgeometrytype", "stdimension", "stisempty", "stisclosed", "stissimple", "stisring", "stisvalid",
    "makevalid", "reorientobject", "reduce", "envelopecenter", "envelopeangle", "instanceof", "filter", "isvaliddetailed"]
proc proprieteGeo*(s: string): bool = s in ["Lat", "Long", "STX", "STY", "STSrid", "Z", "M", "HasZ", "HasM"]        ## casse exacte : les noms de colonnes ressemblent
proc finMethode(p: Parser, m: Expr) =
  ## les colonnes lues par sql:column("…") deviennent des arguments de plus : le reste du moteur sait ainsi qu'elles servent
  m.op = $m.a.len
  m.parts = p.xns
  if m.a.len < 2 or m.a[1].k != ekLit or m.a[1].val.kind != vStr: return
  let t = m.a[1].val.s[]
  var i = 0
  while true:
    i = t.find("sql:column", i)
    if i < 0: break
    i += 10
    let d = t.find({'"', '\''}, i)
    if d < 0: break
    let f = t.find(t[d], d + 1)
    if f < 0: break
    m.a.add Expr(k: ekCol, parts: t[d + 1 ..< f].multiReplace(("[", ""), ("]", "")).split('.'), pos: m.pos, src: p.src)
    i = f
proc primary(p: var Parser): Expr
proc odbc(p: var Parser, st: int): Expr =
  ## échappements ODBC, que SQL Server comprend lui-même : {d '…'} {t '…'} {ts '…'} {guid '…'} {fn …}
  p.need("{")
  let q = p.tk.u
  if q in ["D", "T", "TS", "GUID"] and p.t[p.i + 1].k == tkStr:
    inc p.i
    let v = p.primary
    if q == "GUID": result = Expr(k: ekCast, op: "CAST", a: @[v], typ: ty(tGuid), pos: v.pos, src: p.src)
    else:
      if q == "T": v.val = sv(dtStyle(nowTicks(), tDate, 0, 23, 0) & " " & v.val.s[])
      result = Expr(k: ekCast, op: "CAST", a: @[v], typ: ty(tDateTime), pos: v.pos, src: p.src)
    p.need("}")
    return p.done(result)
  p.need("FN")
  let nm = p.anyIdent
  let u = nm.toUpperAscii
  var a: seq[Expr]
  var mot = ""
  if p.acc("("):
    while not p.isK(")"):
      if u in ["TIMESTAMPADD", "TIMESTAMPDIFF"] and a.len == 0 and mot == "": mot = p.anyIdent.toUpperAscii
      elif u == "EXTRACT" and mot == "": (mot = p.anyIdent.toUpperAscii; p.need("FROM"); a.add p.expr)
      elif u == "CONVERT" and a.len == 1: mot = p.anyIdent.toUpperAscii
      else: a.add p.expr
      if not p.acc(","): break
    p.need(")")
  p.need("}")
  let sr = p.src
  proc lit(v: Value, t: SqlType): Expr = Expr(k: ekLit, val: v, typ: t, src: sr)
  proc f(n: string, l: varargs[Expr]): Expr = Expr(k: ekFunc, s: n, parts: @[n], a: @l, src: sr)
  proc partie(n: string, e: Expr): Expr = Expr(k: ekFunc, s: "DATEPART", parts: @["DATEPART"], op: n.toLowerAscii, a: @[e], src: sr)
  result = case u
    of "UCASE": f("UPPER", a)
    of "LCASE": f("LOWER", a)
    of "LENGTH": f("LEN", a)
    of "OCTET_LENGTH": f("DATALENGTH", a)
    of "BIT_LENGTH": Expr(k: ekBin, op: "*", a: @[f("DATALENGTH", a), lit(iv(8), ty(tInt))], src: sr)
    of "CHARACTER_LENGTH", "CHAR_LENGTH": f("LEN", a)
    of "INSERT": f("STUFF", a)
    of "REPEAT": f("REPLICATE", a)
    of "LOCATE": f("CHARINDEX", a)
    of "POSITION": f("CHARINDEX", a)
    of "IFNULL": f("ISNULL", a)
    of "MOD": Expr(k: ekBin, op: "%", a: a, src: sr)
    of "TRUNCATE": f("ROUND", a & @[lit(iv(1), ty(tInt))])
    of "ATAN2": f("ATN2", a)
    of "NOW": f("GETDATE")
    of "CURRENT_TIMESTAMP": f("GETDATE")
    of "CURDATE", "CURRENT_DATE": f("CONVERT_ODBC_DATE")
    of "CURTIME", "CURRENT_TIME": f("CONVERT_ODBC_TIME")
    of "DATABASE": f("DB_NAME")
    of "USER": f("USER_NAME")
    of "DAYOFMONTH": partie("day", a[0])
    of "DAYOFYEAR": partie("dayofyear", a[0])
    of "DAYOFWEEK": partie("weekday", a[0])
    of "WEEK": partie("week", a[0])
    of "QUARTER": partie("quarter", a[0])
    of "HOUR": partie("hour", a[0])
    of "MINUTE": partie("minute", a[0])
    of "SECOND": partie("second", a[0])
    of "EXTRACT": partie(mot, a[0])
    of "DAYNAME": Expr(k: ekFunc, s: "DATENAME", parts: @["DATENAME"], op: "weekday", a: a, src: sr)
    of "MONTHNAME": Expr(k: ekFunc, s: "DATENAME", parts: @["DATENAME"], op: "month", a: a, src: sr)
    of "TIMESTAMPADD", "TIMESTAMPDIFF": Expr(k: ekFunc, s: (if u == "TIMESTAMPADD": "DATEADD" else: "DATEDIFF"), parts: @[u], op: mot.replace("SQL_TSI_", "").replace("FRAC_SECOND", "NANOSECOND").toLowerAscii, a: a, src: sr)
    of "CONVERT": (block:
      let t = (case mot
        of "SQL_INTEGER": ty(tInt)
        of "SQL_BIGINT": ty(tBig)
        of "SQL_SMALLINT": ty(tSmall)
        of "SQL_TINYINT": ty(tTiny)
        of "SQL_BIT": ty(tBit)
        of "SQL_DOUBLE", "SQL_FLOAT": ty(tFloat)
        of "SQL_REAL": ty(tReal)
        of "SQL_DECIMAL", "SQL_NUMERIC": ty(tDec, 0, 18, 0)
        of "SQL_CHAR", "SQL_VARCHAR": ty(tVarchar, 30)
        of "SQL_LONGVARCHAR": ty(tVarchar, -1)
        of "SQL_WCHAR", "SQL_WVARCHAR": ty(tNVarchar, 30)
        of "SQL_WLONGVARCHAR": ty(tNVarchar, -1)
        of "SQL_BINARY", "SQL_VARBINARY": ty(tVarbinary, 30)
        of "SQL_GUID": ty(tGuid)
        of "SQL_DATE", "SQL_TYPE_DATE", "SQL_TIMESTAMP", "SQL_TYPE_TIMESTAMP", "SQL_TIME", "SQL_TYPE_TIME": ty(tDateTime)
        else: raise err(102, "Incorrect syntax near '" & mot & "'.", 15))
      Expr(k: ekCast, op: "CAST", a: a, typ: t, src: sr))
    else: f(u, a)
  result.pos = p.t[st].pos; result.src = p.src
  result = p.done(result)
proc primary(p: var Parser): Expr =
  gardePile()
  let st = p.i
  let t = p.tk
  case t.k
  of tkNum:
    inc p.i
    result = p.mkE(ekLit, st); (result.val, result.typ) = numLit(t.s)
  of tkStr:
    inc p.i
    result = p.mkE(ekLit, st); result.val = sv(t.s)
    var n = charLen(t.s)
    if t.n: (for ch in t.s: (if ch.ord >= 0xF0: inc n))     # paires UTF-16
    n = max(1, n)
    result.typ = if t.n: ty(tNVarchar, (if n > 4000: -1 else: n)) else: ty(tVarchar, (if n > 8000: -1 else: n))
  of tkHex:
    inc p.i
    result = p.mkE(ekLit, st); result.val = binv(parseHexStr(t.s)); result.typ = ty(tVarbinary, max(1, t.s.len div 2))
  of tkVar:
    inc p.i
    result = p.mkE(ekVar, st); result.s = t.s.toLowerAscii
    if p.isK(".") and p.t[p.i+1].k in {tkId, tkQid}: discard
  of tkOp:
    case t.s
    of "(":
      inc p.i
      if p.isK("SELECT") or p.isK("WITH"):
        result = p.mkE(ekSub, st); result.sel = p.select
      else:
        result = p.expr
        # ((select ...) union ...) : non géré dans une expression
      p.need(")")
    of "*": inc p.i; result = p.mkE(ekStar, st)
    of "{": result = p.odbc(st)
    of "-", "+", "~":
      inc p.i
      let x = p.primary
      if t.s == "+": result = x
      elif t.s == "-" and x.k == ekLit and x.val.kind == vDec and x.typ.id == tDec and x.typ.scale == 0 and $x.val.d == "2147483648":
        result = p.mkE(ekLit, st); result.typ = ty(tInt); result.val = iv(-2147483648)          # le plus petit int
      elif t.s == "-" and x.k == ekLit and x.val.kind in {vInt, vFloat, vDec}:
        result = p.mkE(ekLit, st); result.typ = x.typ
        result.val = case x.val.kind
          of vInt: iv(-x.val.i)
          of vFloat: fv(-x.val.f)
          else: dv(Dec(neg: not x.val.d.neg and not x.val.d.isZero, hi: x.val.d.hi, lo: x.val.d.lo, scale: x.val.d.scale))
      else: result = p.mkE(ekUn, st); result.op = t.s; result.a = @[x]
    else: p.fail
  of tkId, tkQid:
    if t.k == tkId:
      case t.u
      of "NULL": inc p.i; result = p.mkE(ekLit, st); return p.done(result)
      of "CASE":
        inc p.i
        result = p.mkE(ekCase, st)
        var base: Expr
        if not p.isK("WHEN"): base = p.expr
        while p.acc("WHEN"):
          var c = p.expr
          if base != nil: c = Expr(k: ekBin, op: "=", a: @[base, c], pos: c.pos, fin: c.fin, src: c.src)
          p.need("THEN")
          result.a.add c; result.a.add p.expr
        if p.acc("ELSE"): result.a.add p.expr
        p.need("END"); return p.done(result)
      of "EXISTS":
        inc p.i; p.need("(")
        result = p.mkE(ekExists, st); result.sel = p.select
        let q = result.sel
        # exists(select * …) : aucune colonne n'est rendue, inutile de toutes les lire
        if q.setop == "" and q.frm.len > 0 and q.items.len == 1 and q.items[0].e.k == ekStar and q.items[0].e.parts.len == 0 and q.group.len == 0 and q.groupSets.len == 0 and q.having == nil and not q.isDist:
          q.items[0] = SelItem(e: Expr(k: ekLit, val: iv(1), typ: ty(tInt)))
        p.need(")"); return p.done(result)
      of "LEFT", "RIGHT", "UPDATE":
        if p.isK("(", 1): inc p.i; return p.funcCall(st, @[t.s])
      of "CURRENT_TIMESTAMP", "CURRENT_DATE", "SYSTEM_USER", "SESSION_USER", "CURRENT_USER", "USER":
        if not p.isK("(", 1) and not p.isK(".", 1):
          inc p.i; result = p.mkE(ekFunc, st); result.s = t.u; result.parts = @[t.s]; return p.done(result)
      else: discard
    if t.u == "NEXT" and p.isK("VALUE", 1) and p.isK("FOR", 2):
      p.i += 3
      result = p.mkE(ekFunc, st); result.s = "NEXT_VALUE"; result.parts = p.qname
      if p.acc("OVER"): discard p.overClause
      return p.done(result)
    var nm: seq[string]
    if t.k == tkId and t.u in Reserved and t.s[0] != '#': p.fail
    nm.add t.s; inc p.i
    while p.isK("."):
      if p.isK("*", 1): p.i += 2; result = p.mkE(ekStar, st); result.parts = nm; return p.done(result)
      inc p.i
      if p.isK("."): nm.add "" else: nm.add p.anyIdent
    if p.isK("::") and nm[^1].toLowerAscii in ["geography", "geometry"]:
      # geography::Point(…), geometry::STGeomFromText(…), geography::[Null]
      inc p.i
      let m = p.anyIdent
      result = p.mkE(ekFunc, st)
      result.s = "GEO::" & m.toUpperAscii; result.parts = @["GEO::" & m]; result.op = nm[^1].toLowerAscii
      if p.acc("("):
        while not p.isK(")"):
          result.a.add p.expr
          if not p.acc(","): break
        p.need(")")
      if m.toUpperAscii.endsWith("AGGREGATE"): (result.s = m.toUpperAscii; result.parts = @[result.s])
    elif p.isK("("):
      if nm.len >= 2 and nm[^1].methodeGeo:
        result = p.mkE(ekMethod, st); result.s = nm[^1]; result.op = "\1g"
        var c = p.mkE(ekCol, st); c.parts = nm[0 ..< ^1]; c.fin = p.t[p.i - 3].fin
        result.a.add c
        inc p.i
        while not p.isK(")"):
          result.a.add p.expr
          if not p.acc(","): break
        p.need(")")
      elif nm.len >= 2 and nm[^1].toLowerAscii in ["value", "query", "exist", "nodes", "modify"]:
        result = p.mkE(ekMethod, st); result.s = nm[^1].toLowerAscii
        var c = p.mkE(ekCol, st); c.parts = nm[0 ..< ^1]
        result.a.add p.done(c)
        inc p.i
        while true:
          result.a.add p.expr
          if not p.acc(","): break
        p.need(")")
        p.finMethode(result)
      else: result = p.funcCall(st, nm)
    else: result = p.mkE(ekCol, st); result.parts = nm
  of tkEof: p.fail
  while true:
    if p.isK(".") and p.t[p.i+1].k == tkId and (p.isK("(", 2) and p.t[p.i+1].s.methodeGeo or not p.isK("(", 2) and p.t[p.i+1].s.proprieteGeo):
      var m = p.mkE(ekMethod, st)
      inc p.i
      m.s = p.tk.s; m.op = "\1g"; inc p.i
      m.a.add result
      if p.acc("("):
        while not p.isK(")"):
          m.a.add p.expr
          if not p.acc(","): break
        p.need(")")
      result = m
    elif p.isK(".") and p.t[p.i+1].k == tkId and p.t[p.i+1].u in ["VALUE", "QUERY", "EXIST", "NODES", "MODIFY"] and p.isK("(", 2):
      var m = p.mkE(ekMethod, st)
      inc p.i
      m.s = p.tk.s.toLowerAscii; p.i += 2
      m.a.add result
      while true:
        m.a.add p.expr
        if not p.acc(","): break
      p.need(")")
      p.finMethode(m)
      result = m
    elif p.isK("COLLATE"):
      inc p.i
      result = Expr(k: ekFunc, s: "COLLATE", parts: @["COLLATE"], a: @[result, Expr(k: ekLit, val: sv(p.anyIdent), typ: ty(tNVarchar, 128), pos: p.tk.pos, src: p.src)], pos: result.pos, src: p.src)
    elif p.isK("AT") and p.isK("TIME", 1) and not p.zone:
      # x at time zone a at time zone b : de gauche à droite, donc la zone lue ici s'arrête au « at » suivant
      p.i += 3
      let av = p.zone
      p.zone = true
      let z = p.primary
      p.zone = av
      result = Expr(k: ekFunc, s: "AT_TIME_ZONE", parts: @["AT_TIME_ZONE"], a: @[result, z], pos: result.pos, src: p.src)
    else: break
  result = p.done(result)

proc bin(p: var Parser, op: string, l, r: Expr): Expr = Expr(k: ekBin, op: op, a: @[l, r], pos: l.pos, fin: r.fin, src: p.src)
proc mul(p: var Parser): Expr =
  result = p.primary
  var n = 0
  while p.tk.k == tkOp and p.tk.s in ["*", "/", "%"]:
    let o = p.tk.s; inc p.i
    inc n; (if n > TermesMax: tropProfond())
    result = p.bin(o, result, p.primary)
proc add(p: var Parser): Expr =
  result = p.mul
  var n = 0
  while p.tk.k == tkOp and p.tk.s in ["+", "-", "&", "|", "^", "<<", ">>", "||"]:
    let o = p.tk.s; inc p.i
    inc n; (if n > TermesMax: tropProfond())
    result = p.bin(o, result, p.mul)
proc pred(p: var Parser): Expr =
  gardePile()
  let st = p.i
  if p.acc("NOT"):
    result = p.mkE(ekNot, st); result.a = @[p.pred]; return p.done(result)
  result = p.add
  while true:
    let t = p.tk
    if t.k == tkOp and t.s in ["=", "<>", "!=", "<", ">", "<=", ">=", "!<", "!>"]:
      inc p.i
      let o = (case t.s
        of "!=": "<>"
        of "!<": ">="
        of "!>": "<="
        else: t.s)
      if p.isK("ALL") or p.isK("ANY") or p.isK("SOME"):
        let all = p.isK("ALL"); inc p.i
        p.need("(")
        let s = p.select
        p.need(")")
        result = Expr(k: ekQuant, op: o, neg: all, a: @[result], sel: s, pos: result.pos, src: p.src)
      else: result = p.bin(o, result, p.add)
    elif p.isK("IS"):
      inc p.i
      let n = p.acc("NOT")
      if p.acc("NULL"): result = Expr(k: ekIsNull, neg: n, a: @[result], pos: result.pos, src: p.src)
      else:
        p.need("DISTINCT"); p.need("FROM")
        result = Expr(k: ekBin, op: (if n: "<=>" else: "<!>"), a: @[result, p.add], pos: result.pos, src: p.src)
    else:
      let n = p.isK("NOT") and (p.isK("IN", 1) or p.isK("LIKE", 1) or p.isK("BETWEEN", 1))
      if n: inc p.i
      if p.acc("IN"):
        p.need("(")
        if p.isK("SELECT") or p.isK("WITH"):
          result = Expr(k: ekInSub, neg: n, a: @[result], sel: p.select, pos: result.pos, src: p.src)
        else:
          result = Expr(k: ekInList, neg: n, a: @[result], pos: result.pos, src: p.src)
          while true:
            result.a.add p.expr
            if not p.acc(","): break
        p.need(")")
      elif p.acc("LIKE"):
        result = Expr(k: ekLike, neg: n, a: @[result, p.add], pos: result.pos, src: p.src)
        if p.acc("ESCAPE"): result.a.add p.primary
      elif p.acc("BETWEEN"):
        result = Expr(k: ekBetween, neg: n, a: @[result, p.add], pos: result.pos, src: p.src)
        p.need("AND"); result.a.add p.add
      else: break
    result = p.done(result)
  result = p.done(result)
proc andE(p: var Parser): Expr =
  result = p.pred
  var n = 0
  while p.acc("AND"): (inc n; (if n > TermesMax: tropProfond()); let r = p.pred; result = Expr(k: ekAnd, a: @[result, r], pos: result.pos, fin: r.fin, src: p.src))
proc expr*(p: var Parser): Expr =
  let zone = p.zone
  p.zone = false
  result = p.andE
  var n = 0
  while p.acc("OR"): (inc n; (if n > TermesMax: tropProfond()); let r = p.andE; result = Expr(k: ekOr, a: @[result, r], pos: result.pos, fin: r.fin, src: p.src))
  p.zone = zone

proc orderList(p: var Parser): seq[OrdItem] =
  while true:
    var o = OrdItem(e: p.expr)
    if p.acc("DESC"): o.desc = true
    else: discard p.acc("ASC")
    result.add o
    if not p.acc(","): break

# ---------------------------------------------------------------- FROM
const TblHints = ["NOLOCK", "TABLOCK", "READUNCOMMITTED", "HOLDLOCK", "UPDLOCK", "ROWLOCK", "TABLOCKX", "READPAST", "XLOCK", "PAGLOCK", "NOWAIT", "SERIALIZABLE", "REPEATABLEREAD", "READCOMMITTED", "READCOMMITTEDLOCK", "NOEXPAND", "SNAPSHOT"]
proc hints(p: var Parser, s: Src) =
  if p.isK("WITH") and p.isK("(", 1): inc p.i
  elif not (p.isK("(") and p.t[p.i+1].k == tkId and p.t[p.i+1].u in TblHints): return
  p.need("(")
  var d = 1
  while d > 0:
    if p.tk.k == tkEof: p.fail
    if p.isK("("): inc d
    elif p.isK(")"): dec d
    elif p.tk.k == tkId: s.hints.add p.tk.u
    inc p.i
proc aliasOf(p: var Parser, s: Src) =
  if p.acc("AS"): s.alias = p.anyIdent
  elif p.isAliasTok and not (p.tk.k == tkId and p.tk.u in ["TABLESAMPLE", "CONTAINED"]): s.alias = p.ident
  if s.alias != "" and p.isK("(") and not (p.t[p.i+1].k == tkId and p.t[p.i+1].u in TblHints):
    inc p.i
    while true:
      s.cols.add p.anyIdent
      if not p.acc(","): break
    p.need(")")
proc valuesRows(p: var Parser): seq[seq[Expr]] =
  while true:
    p.need("(")
    var r: seq[Expr]
    while true:
      if p.acc("DEFAULT"): r.add Expr(k: ekSlot, slot: -1)
      else: r.add p.expr
      if not p.acc(","): break
    p.need(")")
    result.add r
    if not p.acc(","): break
proc optMasse(p: var Parser): seq[SelItem] =
  ## une option de BULK INSERT ou d'OPENROWSET(BULK) : NOM, NOM = valeur, ORDER (…)
  var it = SelItem(alias: p.anyIdent.toUpperAscii)
  if p.acc("="): it.e = (if p.tk.k == tkId: (let t = p.tk; inc p.i; Expr(k: ekLit, val: sv(t.s), typ: ty(tNVarchar, 128))) else: p.primary)
  elif p.isK("("):
    var d = 0
    while true:
      if p.isK("("): inc d
      elif p.isK(")"): dec d
      elif p.tk.k == tkEof: p.fail
      inc p.i
      if d == 0: break
  result.add it
proc tablePrimary(p: var Parser): Src =
  gardePile()
  if p.acc("("):
    # deux parenthèses : une sous-requête (elle-même entre parenthèses, ou une UNION), sinon une jointure. On essaie dans cet ordre
    if p.isK("(") and p.essais < 200:
      inc p.essais
      let i0 = p.i
      try:
        let q = p.select
        p.need(")")
        result = Src(k: tsSub, sel: q); p.aliasOf(result)
        return
      except SqlErr as e:
        p.i = i0
        try:
          result = p.source; p.need(")")
          return
        except SqlErr: raise e
    if p.isK("SELECT") or p.isK("WITH") or (p.isK("(") and p.isK("SELECT", 1)):
      result = Src(k: tsSub, sel: p.select); p.need(")"); p.aliasOf(result)
    elif p.acc("VALUES"):
      result = Src(k: tsValues, rows: p.valuesRows); p.need(")"); p.aliasOf(result)
    else:
      result = p.source; p.need(")")
    return
  if p.tk.k == tkVar:
    let nm = p.tk.s.toLowerAscii
    if p.isK(".", 1):
      let m = p.primary
      result = Src(k: tsMethod, meth: m)
    else: inc p.i; result = Src(k: tsVar, parts: @[nm])
    p.aliasOf(result); p.hints(result)
    if result.alias == "": result.alias = nm
    return
  if p.isK("VECTOR_SEARCH") and p.isK("(", 1):
    # recherche exacte : (select top (k) *, distance from table order by distance), dont la distance se lit par l'alias du résultat
    let d = p.i
    p.i += 2
    p.need("TABLE"); p.need("=")
    let src = Src(k: tsName, parts: p.qname)
    src.alias = (if p.acc("AS"): p.anyIdent elif p.tk.k in {tkId, tkQid} and not p.isK(","): p.anyIdent else: src.parts[^1])
    p.need(","); p.need("COLUMN"); p.need("=")
    let col = p.mkE(ekCol, p.i)
    col.parts = @[src.alias, p.anyIdent]
    p.need(","); p.need("SIMILAR_TO"); p.need("=")
    let v = p.expr
    p.need(","); p.need("METRIC"); p.need("=")
    let m = p.expr
    var k: Expr
    if p.acc(","): (p.need("TOP_N"); p.need("="); k = p.expr)
    p.need(")")
    let dist = p.mkE(ekFunc, d)
    dist.s = "VECTOR_DISTANCE"; dist.parts = @["VECTOR_DISTANCE"]; dist.a = @[m, v, p.done(col)]
    let nn = Expr(k: ekIsNull, neg: true, a: @[col], pos: col.pos, fin: col.fin, src: p.src)
    let q = Select(items: @[SelItem(e: p.mkE(ekStar, d)), SelItem(e: p.done(dist), alias: "$distance")], frm: @[src], where: nn, top: k, src: p.src, pos: p.t[d].pos, approx: true)
    if k != nil: q.ord.add OrdItem(e: dist)
    result = Src(k: tsSub, sel: q, alias: src.alias)
    if p.acc("AS") or p.isAliasTok:
      let al = p.anyIdent
      let r = p.mkE(ekCol, d)
      r.parts = @[src.alias, "$distance"]
      result = Src(k: tsApply, l: result, r: Src(k: tsSub, alias: al, sel: Select(items: @[SelItem(e: r, alias: "distance")], src: p.src, pos: p.t[d].pos)))
    return
  let st = p.i
  let nm = p.qname
  if nm.len >= 2 and nm[^1].ciEq("nodes") and p.isK("("):
    p.i = st
    result = Src(k: tsMethod, meth: p.primary); p.aliasOf(result); return
  result = Src(k: tsName, parts: nm)
  if p.isK("(") and not (p.t[p.i+1].k == tkId and p.t[p.i+1].u in TblHints):
    result.k = tsFunc
    inc p.i
    let masse = nm.len == 1 and nm[0].ciEq("openrowset")
    if masse:
      # OPENROWSET(BULK 'fichier', option [= valeur], …) : args = chemin, puis nom et valeur de chaque option
      if not p.acc("BULK"): raise err(50000, "OPENROWSET n'accepte que la forme OPENROWSET(BULK 'fichier', …) ; pour un autre serveur, définissez un serveur lié et utilisez OPENQUERY.")
      result.args.add p.primary
      while p.acc(","): (for x in p.optMasse: (result.args.add Expr(k: ekLit, val: sv(x.alias), typ: ty(tNVarchar, 128)); result.args.add (if x.e == nil: Expr(k: ekSlot, slot: -1) else: x.e)))
    elif nm.len == 1 and nm[0].ciEq("openquery"):
      let q = p.anyIdent
      result.args.add Expr(k: ekLit, val: sv(q), typ: ty(tNVarchar, 128), src: p.src)
      p.need(",")
      let t = p.primary
      if t.k != ekLit or t.val.kind != vStr: raise err(102, "Incorrect syntax near 'OPENQUERY'. (la requête doit être un littéral)", 15)
      result.args.add t
    elif nm.len == 1 and nm[0].ciEq("lucene"):
      # nom de l'index, en clair ou entre apostrophes ; expression ; 1 pour la colonne score
      let n = (if p.tk.k == tkStr: (inc p.i; p.t[p.i - 1].s) else: p.qname.mapIt("[" & it.replace("]", "]]") & "]").join("."))
      result.args.add Expr(k: ekLit, val: sv(n), typ: ty(tNVarchar, 776), src: p.src)
      while p.acc(","): result.args.add p.expr
    elif nm.len == 1 and nm[0].toLowerAscii in ["containstable", "freetexttable"]:
      # args : table, colonnes, condition, nombre de lignes
      let q = p.mkE(ekCol, p.i)
      q.parts = p.qname
      p.need(",")
      let cs = p.mkE(ekInList, p.i)
      if p.acc("("):
        while true:
          cs.a.add (if p.acc("*"): Expr(k: ekStar) else: p.expr)
          if not p.acc(","): break
        p.need(")")
      elif p.acc("*"): cs.a.add Expr(k: ekStar)
      else: cs.a.add p.expr
      p.need(",")
      result.args = @[q, cs, p.expr]
      while p.acc(","):
        if p.acc("LANGUAGE"): (let x = p.primary; q.op = (if x.k == ekLit and not x.val.isNull: toStr(x.val, x.typ) else: "")) else: result.args.add p.expr
    elif not p.isK(")"):
      while true:
        if p.isK("*"): inc p.i; result.args.add Expr(k: ekStar)
        elif p.acc("DEFAULT"): result.args.add Expr(k: ekSlot, slot: -1)
        else: result.args.add p.expr
        if not p.acc(","): break
    p.need(")")
    if masse and p.isK("WITH") and p.isK("(", 1):
      p.i += 2
      while true:
        var j: JsonCol
        j.name = p.anyIdent
        var tn: seq[string]
        j.typ = p.typeOf(tn)
        if p.acc("COLLATE"): j.typ = j.typ.avecColl(p.anyIdent)
        if p.tk.k == tkStr or p.tk.k == tkNum: (j.path = p.tk.s; inc p.i)
        result.jcols.add j
        if not p.acc(","): break
      p.need(")")
    if nm.len == 1 and nm[0].ciEq("openjson") and p.isK("WITH"):
      inc p.i; p.need("(")
      while true:
        var j: JsonCol
        j.name = p.anyIdent
        var tn: seq[string]
        j.typ = p.typeOf(tn)
        if p.tk.k == tkStr: j.path = p.tk.s; inc p.i
        if p.acc("AS"): p.need("JSON"); j.asJson = true
        result.jcols.add j
        if not p.acc(","): break
      p.need(")")
  if p.isK("FOR") and p.isK("SYSTEM_TIME", 1):
    p.i += 2
    if p.acc("ALL"): result.asOfAll = true
    else: p.need("AS"); p.need("OF"); result.asOf = p.primary
  p.aliasOf(result)
  p.hints(result)
  if result.alias == "": p.aliasOf(result)
  if result.alias == "": result.alias = nm[^1]
proc source(p: var Parser): Src =
  if p.isK("{") and p.isK("OJ", 1):          # jointure externe au format ODBC
    p.i += 2
    result = p.source
    p.need("}")
    return
  result = p.tablePrimary
  while true:
    if p.isK("PIVOT") or p.isK("UNPIVOT"):
      let pv = p.isK("PIVOT"); inc p.i
      p.need("(")
      let s = Src(k: (if pv: tsPivot else: tsUnpivot), l: result)
      if pv: s.agg = p.primary else: s.valCol = p.ident
      p.need("FOR"); s.forCol = p.qname[^1]; p.need("IN"); p.need("(")
      while true:
        s.inCols.add p.anyIdent
        if not p.acc(","): break
      p.need(")"); p.need(")"); p.aliasOf(s)
      result = s
      continue
    var jk = jInner
    if p.isK("CROSS") and p.isK("JOIN", 1): p.i += 2; result = Src(k: tsJoin, jk: jCross, l: result, r: p.tablePrimary); continue
    if (p.isK("CROSS") or p.isK("OUTER")) and p.isK("APPLY", 1):
      let o = p.isK("OUTER"); p.i += 2
      result = Src(k: tsApply, outer: o, l: result, r: p.tablePrimary); continue
    if p.isK("JOIN"): inc p.i
    elif p.isK("INNER"): inc p.i
    elif p.isK("LEFT") or p.isK("RIGHT") or p.isK("FULL"):
      jk = (if p.isK("LEFT"): jLeft elif p.isK("RIGHT"): jRight else: jFull)
      inc p.i; discard p.acc("OUTER")
    else: break
    if p.t[p.i-1].u != "JOIN":
      discard p.acc("HASH") or p.acc("LOOP") or p.acc("MERGE") or p.acc("REMOTE")
      p.need("JOIN")
    var r = p.tablePrimary
    if not p.isK("ON"):   # jointures imbriquées : a join b join c on .. on ..
      while true:
        var jk2 = jInner
        if p.isK("JOIN"): inc p.i
        elif p.isK("INNER"): p.i += 2
        elif p.isK("LEFT"): inc p.i; discard p.acc("OUTER"); p.need("JOIN"); jk2 = jLeft
        else: break
        let r2 = p.tablePrimary
        p.need("ON")
        r = Src(k: tsJoin, jk: jk2, l: r, r: r2, on: p.expr)
        if p.isK("ON"): break
    p.need("ON")
    result = Src(k: tsJoin, jk: jk, l: result, r: r, on: p.expr)

proc optionClause(p: var Parser): string =
  if p.isK("OPTION") and p.isK("(", 1):
    inc p.i
    var d = 0
    while true:
      if p.isK("("): inc d
      elif p.isK(")"): dec d
      elif p.tk.k == tkEof: p.fail
      result.add p.tk.u & " "
      inc p.i
      if d == 0: break

proc selectCore(p: var Parser): Select =
  let st = p.i
  if p.acc("("):
    result = p.select; p.need(")"); return
  if p.acc("VALUES"): # insert ... values géré ailleurs
    p.fail
  p.need("SELECT")
  result = Select(pos: p.t[st].pos, src: p.src)
  if p.acc("DISTINCT"): result.isDist = true
  else: discard p.acc("ALL")
  if p.acc("TOP"):
    if p.acc("("): result.top = p.expr; p.need(")")
    else: result.top = p.primary
    if p.acc("PERCENT"): result.percent = true
    if p.isK("WITH") and p.isK("TIES", 1): p.i += 2; result.ties = true
    elif p.isK("WITH") and p.isK("APPROXIMATE", 1): (p.i += 2; result.approx = true)
    elif p.isK("APPROXIMATE"): (inc p.i; result.approx = true)
  while true:
    var it: SelItem
    if p.tk.k == tkVar and p.t[p.i+1].k == tkOp and p.t[p.i+1].s in ["=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "||="]:
      it.setVar = p.tk.s.toLowerAscii
      it.setOp = p.t[p.i+1].s
      p.i += 2
      it.e = p.expr
    elif p.tk.k in {tkId, tkQid} and p.isK("=", 1) and (p.tk.k == tkQid or p.tk.u notin Reserved):
      it.alias = p.tk.s; p.i += 2; it.e = p.expr
    else:
      it.e = p.expr
      if p.acc("AS"):
        if p.tk.k == tkStr: it.alias = p.tk.s; inc p.i
        else: it.alias = p.anyIdent
      elif p.isAliasTok: it.alias = p.ident
      elif p.tk.k == tkStr: it.alias = p.tk.s; inc p.i
    result.items.add it
    if not p.acc(","): break
  if p.acc("INTO"): result.into = p.qname; (if p.acc("ON"): discard p.anyIdent)
  if p.acc("FROM"):
    while true:
      result.frm.add p.source
      if not p.acc(","): break
  if p.acc("WHERE"): result.where = p.expr
  if p.acc("GROUP"):
    p.need("BY")
    proc combos(p: var Parser): seq[seq[Expr]] =
      if p.isK("ROLLUP") or p.isK("CUBE"):
        let cube = p.isK("CUBE"); inc p.i; p.need("(")
        var gs: seq[seq[Expr]]
        while true:
          if p.isK("("):
            inc p.i
            var g: seq[Expr]
            while true:
              g.add p.expr
              if not p.acc(","): break
            p.need(")"); gs.add g
          else: gs.add @[p.expr]
          if not p.acc(","): break
        p.need(")")
        if cube:
          for m in countdown((1 shl gs.len) - 1, 0):
            var g: seq[Expr]
            for k in 0 ..< gs.len: (if ((m shr (gs.len - 1 - k)) and 1) == 1: g.add gs[k])
            result.add g
        else:
          for n in countdown(gs.len, 0):
            var g: seq[Expr]
            for k in 0 ..< n: g.add gs[k]
            result.add g
      elif p.isK("GROUPING") and p.isK("SETS", 1):
        p.i += 2; p.need("(")
        while true:
          if p.acc("("):
            var g: seq[Expr]
            while not p.isK(")"):
              g.add p.expr
              discard p.acc(",")
            p.need(")"); result.add g
          elif p.isK("ROLLUP") or p.isK("CUBE"): result.add p.combos
          else: result.add @[p.expr]
          if not p.acc(","): break
        p.need(")")
      else: result.add @[p.expr]
    var sets: seq[seq[Expr]] = @[newSeq[Expr]()]
    var multi = false
    while true:
      let c = p.combos
      if c.len > 1 or c.len == 1 and c[0].len != 1: multi = true
      var n: seq[seq[Expr]]
      for a in sets: (for b in c: n.add a & b)
      sets = n
      if not p.acc(","): break
    if multi: result.groupSets = sets
    var seen: seq[string]
    for g in sets:
      for e in g:
        let t = p.src[][e.pos ..< e.fin].toLowerAscii
        if t notin seen: seen.add t; result.group.add e
  if p.acc("HAVING"): result.having = p.expr
  result.fin = p.t[p.i-1].fin

proc selectTerm(p: var Parser): Select =
  result = p.selectCore
  while p.isK("INTERSECT"):
    inc p.i
    result = Select(setop: "INTERSECT", l: result, r: p.selectCore, src: p.src, pos: result.pos, fin: p.t[p.i-1].fin)
proc ctesOf(p: var Parser): seq[Cte] =
  if p.isK("XMLNAMESPACES") and p.isK("(", 1):
    p.i += 2
    while true:
      let def = p.acc("DEFAULT")
      if p.tk.k != tkStr: p.fail
      let u = p.tk.s
      inc p.i
      if def: p.xns.add ["", u] else: (p.need("AS"); let n = p.anyIdent; p.xns.add [n, u])
      if not p.acc(","): break
    p.need(")")
    if not p.acc(","): return
  while true:
    var c: Cte
    c.name = p.ident
    if p.acc("("):
      while true:
        c.cols.add p.anyIdent
        if not p.acc(","): break
      p.need(")")
    p.need("AS"); p.need("("); c.sel = p.select; p.need(")")
    result.add c
    if not p.acc(","): break
proc select*(p: var Parser): Select =
  gardePile()
  var ctes: seq[Cte]
  let xns0 = p.xns
  defer: p.xns = xns0
  if p.isK("WITH"): inc p.i; ctes = p.ctesOf
  let st = p.i
  result = p.selectTerm
  var nu = 0
  while p.isK("UNION") or p.isK("EXCEPT"):
    inc nu; (if nu > 5000: tropProfond())
    var o = p.tk.u; inc p.i
    if o == "UNION" and p.acc("ALL"): o = "UNION ALL"
    result = Select(setop: o, l: result, r: p.selectTerm, src: p.src)
  result.ctes = ctes & result.ctes
  if result.setop != "":
    var l = result
    while l.setop != "": l = l.l
    if l.into.len > 0: result.into = l.into; l.into = @[]
  if result.src == nil: result.src = p.src
  if p.acc2("ORDER", "BY"):
    result.ord = p.orderList
    if p.acc("OFFSET"):
      result.offset = p.expr
      discard p.acc("ROWS") or p.acc("ROW")
      if p.acc("FETCH"):
        discard p.acc("NEXT") or p.acc("FIRST")
        result.fetch = p.expr
        discard p.acc("ROWS") or p.acc("ROW")
        p.need("ONLY")
  if p.isK("FOR") and (p.isK("XML", 1) or p.isK("JSON", 1)):
    result.forKind = p.t[p.i+1].u; p.i += 2
    result.xns = p.xns
    result.forMode = p.anyIdent.toUpperAscii
    if p.acc("("): (if p.tk.k == tkStr: (result.forElem = p.tk.s; inc p.i)); p.need(")")
    while p.acc(","):
      let o = p.anyIdent.toUpperAscii
      result.forOpts.incl o
      if o == "ELEMENTS" and (p.isK("XSINIL") or p.isK("ABSENT")): result.forOpts.incl p.anyIdent.toUpperAscii
      if p.acc("("):
        if p.tk.k == tkStr: (if o == "ROOT": result.forRoot = p.tk.s); inc p.i
        p.need(")")
      elif o == "ROOT": result.forRoot = "root"
  elif p.isK("FOR") and p.isK("BROWSE", 1): p.i += 2
  result.options = p.optionClause
  result.pos = p.t[st].pos
  result.fin = p.t[p.i-1].fin

# ---------------------------------------------------------------- DDL
proc withOpts(p: var Parser): seq[tuple[k, v: string]] =
  ## WITH ( a = b, c = ON (...) )
  p.need("(")
  while not p.isK(")"):
    var k = p.anyIdent.toUpperAscii
    var v = ""
    if p.acc("="):
      if p.acc("("): (while not p.isK(")"): (v.add p.tk.s & " "; inc p.i)); p.need(")")
      else: v = (if p.tk.k == tkOp: (inc p.i; "-" & p.tk.s) else: p.tk.s); inc p.i
    if p.isK("("):
      var d = 0
      while true:
        if p.isK("("): inc d
        elif p.isK(")"): dec d
        elif p.tk.k == tkEof: p.fail
        v.add p.tk.s
        inc p.i
        if d == 0: break
    while p.tk.k in {tkId, tkNum} : v.add " " & p.tk.s; inc p.i
    result.add (k, v)
    if not p.acc(","): break
  p.need(")")
proc keyCols(p: var Parser): seq[tuple[n: string, desc: bool]] =
  p.need("(")
  while true:
    let n = p.anyIdent
    let d = p.acc("DESC")
    if not d: discard p.acc("ASC")
    result.add (n, d)
    if not p.acc(","): break
  p.need(")")
proc onClause(p: var Parser): seq[string] =
  while true:
    if p.isK("ON") : inc p.i; result.add p.anyIdent; (if p.acc("("): (result.add p.anyIdent; p.need(")")))
    elif p.isK("TEXTIMAGE_ON") or p.isK("FILESTREAM_ON"): p.i += 2
    else: break
proc constr(p: var Parser): Constr =
  result = Constr()
  if p.acc("CONSTRAINT"): result.name = p.ident
  if p.acc("PRIMARY"): p.need("KEY"); result.kind = "PK"
  elif p.acc("UNIQUE"): result.kind = "UQ"
  elif p.acc("CHECK"):
    if p.acc("NOT"): p.i += 2
    result.kind = "CK"; p.need("("); result.e = p.expr; p.need(")"); return
  elif p.isK("FOREIGN") or p.isK("REFERENCES"):
    result.kind = "FK"
    if p.acc("FOREIGN"): p.need("KEY"); (if p.isK("("): result.cols = p.keyCols)
    p.need("REFERENCES"); result.refT = p.qname
    if p.isK("("): (for c in p.keyCols: result.refCols.add c.n)
    while p.isK("ON"):
      let d = p.isK("DELETE", 1); p.i += 2
      var a = p.anyIdent.toUpperAscii
      if a == "NO": inc p.i; a = "NO ACTION"
      elif a == "SET": a = "SET " & p.anyIdent.toUpperAscii
      if d: result.onDel = a else: result.onUpd = a
    if p.acc("NOT"): p.i += 2
    return
  elif p.acc("DEFAULT"):
    result.kind = "DF"; result.e = p.add
    if p.acc("FOR"): result.forCol = p.anyIdent
    discard p.acc2("WITH", "VALUES")
    return
  elif p.acc("INDEX"): result.kind = "IX"; result.name = p.ident; (if p.acc("UNIQUE"): result.kind = "UQ")
  else: p.fail
  if p.acc("CLUSTERED"): result.clustered = true
  elif p.acc("NONCLUSTERED"): result.noncl = true
  if p.acc("COLUMNSTORE"): result.column = true
  if p.acc("HASH"): result.hash = true
  if p.isK("("): result.cols = p.keyCols
  if p.acc("INCLUDE"): (for c in p.keyCols: result.incl.add c.n)
  if p.isK("WHERE"): inc p.i; result.filter = p.expr
  if p.isK("WITH") and p.isK("(", 1): inc p.i; result.opts = p.withOpts
  elif p.isK("WITH") and p.isK("FILLFACTOR", 1): p.i += 4
  result.onPart = p.onClause
proc masque(p: var Parser): string =
  ## MASKED WITH (FUNCTION = 'default()')
  p.need("MASKED"); p.need("WITH"); p.need("("); p.need("FUNCTION"); p.need("=")
  if p.tk.k != tkStr: p.fail
  result = p.tk.s.strip
  inc p.i; p.need(")")
  let u = result.toLowerAscii
  if not (u in ["default()", "email()"] or u.startsWith("random(") and u.endsWith(")") or u.startsWith("partial(") and u.endsWith(")")): raise err(16003, "The data type or function of the mask '" & result & "' is not supported. (default(), email(), random(a, b) et partial(a, 'x', b) le sont)")
proc colDef(p: var Parser): ColDef =
  result = ColDef(name: p.anyIdent, nullable: true)
  if p.acc("AS"):
    result.computed = true; result.def = p.expr
    if p.acc("PERSISTED"): result.persisted = true
    if p.acc("NOT"): p.need("NULL"); result.nullable = false
    return
  result.typ = p.typeOf(result.typName)
  if result.typ.id == tTimestamp: result.nullable = false
  while true:
    if p.acc("NOT"):
      if p.acc("FOR"): inc p.i
      else: p.need("NULL"); result.nullable = false; result.nullSet = true
    elif p.acc("NULL"): result.nullable = true; result.nullSet = true
    elif p.acc("IDENTITY"):
      result.identity = true; result.nullable = false; (result.seed, result.incr) = (1'i64, 1'i64)
      if p.acc("("): result.seed = p.intTok; p.need(","); result.incr = p.intTok; p.need(")")
    elif p.acc("COLLATE"):
      result.collate = p.anyIdent
      if result.typ.id in Strs and result.collate.toUpperAscii notin ["DATABASE_DEFAULT", "CATALOG_DEFAULT"]: result.typ = result.typ.avecColl(result.collate)
    elif p.acc("ROWGUIDCOL"): result.rowGuid = true
    elif p.acc("SPARSE"): result.sparse = true
    elif p.isK("COLUMN_SET"):
      # vue XML de toutes les colonnes SPARSE de la table : calculée, et pourtant modifiable
      p.i += 2; p.need("ALL_SPARSE_COLUMNS")
      if result.typ.id != tXml: raise err(1731, "Cannot create the sparse column '" & result.name & "' : a column set must be of type xml.")
      result.jeu = true; result.computed = true
      (var q = initParser("cast(null as xml)"); result.def = q.expr)
    elif p.acc("HIDDEN"): discard
    elif p.isK("GENERATED"):
      p.i += 4   # generated always as row
      result.gen = p.anyIdent.toUpperAscii; result.nullable = false
    elif p.isK("MASKED"): result.masque = p.masque
    elif p.isK("DEFAULT") or p.isK("CONSTRAINT") and p.isK("DEFAULT", 2):
      let c = p.constr
      result.def = c.e; result.defName = c.name
    elif p.isK("CONSTRAINT") or p.isK("PRIMARY") or p.isK("UNIQUE") or p.isK("CHECK") or p.isK("REFERENCES") or p.isK("FOREIGN") or p.isK("INDEX"):
      let c = p.constr
      if c.cols.len == 0 and c.kind != "CK": c.cols = @[(result.name, false)]
      if c.kind == "PK": result.nullable = false
      result.cons.add c
    else: break
proc tableBody(p: var Parser, s: Stmt) =
  p.need("(")
  while not p.isK(")"):
    if p.isK("PERIOD") and p.isK("FOR", 1):
      p.i += 3
      let c = p.keyCols
      s.opts.add ("PERIOD", c[0].n & "," & c[1].n)
    elif p.isK("CONSTRAINT") or p.isK("PRIMARY") or p.isK("UNIQUE") or p.isK("CHECK") or p.isK("FOREIGN") or (p.isK("INDEX") and p.t[p.i+1].k in {tkId, tkQid} and not p.isK("(", 2) or p.isK("INDEX") and p.isK("(", 2)):
      s.cons.add p.constr
    else: s.cdefs.add p.colDef
    if not p.acc(","): break
  p.need(")")

proc stmt*(p: var Parser): Stmt
proc stmts*(p: var Parser, stop: openArray[string] = []): seq[Stmt] =
  while p.tk.k != tkEof:
    if p.acc(";"): continue
    var s = false
    for x in stop: (if p.isK(x): s = true)
    if s: break
    result.add p.stmt
proc paramList*(p: var Parser): seq[Param] =
  while p.tk.k == tkVar:
    var a = Param(name: p.tk.s.toLowerAscii)
    inc p.i
    discard p.acc("AS")
    a.typ = p.typeOf(a.typName)
    if p.acc("NOT"): p.need("NULL")
    elif p.acc("NULL"): discard
    if p.acc("="): a.def = p.expr
    if p.acc("OUTPUT") or p.acc("OUT"): a.output = true
    if p.acc("READONLY"): a.readonly = true
    result.add a
    if not p.acc(","): break
proc moduleOpts(p: var Parser): seq[tuple[k, v: string]] =
  if p.isK("WITH") and not p.isK("(", 1):
    inc p.i
    while true:
      let k = p.anyIdent.toUpperAscii
      if k in ["EXECUTE", "EXEC"]:
        p.need("AS")
        result.add ("EXECUTE AS", (if p.tk.k == tkStr: "'" & p.tk.s else: p.tk.u))
        inc p.i
      elif k == "RETURNS": (while not p.isK("INPUT"): inc p.i); inc p.i
      result.add (k, "ON")
      if not p.acc(","): break
proc skipStmt(p: var Parser): string =
  let a = p.i
  var d = 0
  while p.tk.k != tkEof and not (d == 0 and (p.isK(";") or (p.i > a + 1 and p.tk.k == tkId and p.tk.u in StmtStart and p.t[p.i-1].u notin ["ON", "TO", ",", "GRANT", "DENY", "REVOKE", "(", "FOR", "WITH", "ADD"]))):
    if p.isK("("): inc d
    elif p.isK(")"): dec d
    inc p.i
  p.src[][p.t[a].pos ..< p.t[max(a, p.i-1)].fin]
proc outputClause(p: var Parser, s: Stmt) =
  if p.acc("OUTPUT"):
    while true:
      var it = SelItem(e: p.expr)
      if p.acc("AS"): it.alias = p.anyIdent
      elif p.isAliasTok: it.alias = p.ident
      s.output.add it
      if not p.acc(","): break
    if p.acc("INTO"):
      s.outInto = (if p.tk.k == tkVar: (inc p.i; Src(k: tsVar, parts: @[p.t[p.i-1].s.toLowerAscii])) else: Src(k: tsName, parts: p.qname))
      if p.isK("("): (for c in p.keyCols: s.outCols.add c.n)
proc target(p: var Parser): Src =
  if p.tk.k == tkVar: result = Src(k: tsVar, parts: @[p.tk.s.toLowerAscii]); inc p.i
  else: result = Src(k: tsName, parts: p.qname)
  p.hints(result)
proc setList(p: var Parser): seq[SelItem] =
  while true:
    var it: SelItem
    if p.tk.k == tkVar:
      it.setVar = p.tk.s.toLowerAscii; inc p.i
      it.setOp = p.tk.s; inc p.i
      if p.tk.k in {tkId, tkQid} and p.isK("=", 1): it.alias = p.ident; inc p.i
      it.e = p.expr
    else:
      let q = p.qname
      if q.len >= 2 and ciEq(q[^1], "modify") and p.isK("("):        # SET colonne.modify('…')
        inc p.i
        let c = p.mkE(ekCol, p.i)
        c.parts = q[0 ..< ^1]
        let m = p.mkE(ekMethod, p.i)
        m.s = "modify"; m.a = @[c, p.expr]
        while p.acc(","): m.a.add p.expr
        p.finMethode(m)
        p.need(")")
        it.alias = q[^2]; it.setOp = "="; it.e = m
        result.add it
        if not p.acc(","): break
        continue
      it.alias = q[^1]
      if p.tk.k != tkOp or p.tk.s notin ["=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "||="]: p.fail
      it.setOp = p.tk.s; inc p.i
      if p.acc("DEFAULT"): it.e = Expr(k: ekSlot, slot: -1)
      else: it.e = p.expr
    result.add it
    if not p.acc(","): break
proc porteeDdl(p: var Parser): string =
  ## ON DATABASE, ON ALL SERVER ; vide pour une table
  if p.isK("DATABASE") and not p.isK(".", 1): (inc p.i; "DATABASE") elif p.acc2("ALL", "SERVER"): "SERVER" else: ""
proc optionsCurseur(p: var Parser, s: Stmt) =
  ## options, requête, FOR READ ONLY ou FOR UPDATE [OF colonnes] ; opts retient ce qui rend le curseur non modifiable
  while not p.acc("FOR"):
    if p.tk.k == tkEof: p.fail
    if p.tk.u in ["READ_ONLY", "STATIC", "INSENSITIVE", "FAST_FORWARD"]: s.opts.add ("LECTURE", p.tk.u)
    if p.tk.u in ["STATIC", "INSENSITIVE", "KEYSET", "DYNAMIC", "FAST_FORWARD", "SCROLL", "FORWARD_ONLY"]: s.opts.add ("GENRE", p.tk.u)
    inc p.i
  s.sel = p.select
  if p.acc("FOR"):
    if p.acc2("READ", "ONLY"): s.opts.add ("LECTURE", "READ ONLY")
    else:
      p.need("UPDATE")
      if p.acc("OF"):
        while true:
          s.opts.add ("OF", p.anyIdent)
          if not p.acc(","): break
proc execArgs(p: var Parser, s: Stmt) =
  if p.isK("*"): p.fail
  if p.tk.k == tkEof or p.isK(";") or (p.tk.k == tkId and p.tk.u in Reserved and p.tk.u notin ["NULL", "DEFAULT"]) : return
  while true:
    var a: tuple[name: string, e: Expr, output: bool]
    if p.tk.k == tkVar and p.isK("=", 1): a.name = p.tk.s.toLowerAscii; p.i += 2
    if p.acc("DEFAULT"): a.e = Expr(k: ekSlot, slot: -1)
    elif p.tk.k in {tkId, tkQid} and p.tk.u != "NULL": a.e = litE(sv(p.tk.s), ty(tVarchar, max(1, p.tk.s.len))); inc p.i
    else: a.e = p.primary
    if p.acc("OUTPUT") or p.acc("OUT"): a.output = true
    s.args.add a
    if not p.acc(","): break
proc block1(p: var Parser): seq[Stmt] =
  while p.acc(";"): discard
  let s = p.stmt
  while p.isK(";") and not p.isK("ELSE", 1): (if p.isK(";", 1): inc p.i else: break)
  @[s]

proc compte(p: var Parser, s: Stmt, alter: bool)
proc stmtAudit(p: var Parser, s: Stmt, verbe: string) =
  ## SERVER AUDIT, SERVER AUDIT SPECIFICATION, DATABASE AUDIT SPECIFICATION
  s.k = sAudit; s.s = verbe; s.s2 = p.tk.u & " AUDIT"; p.i += 2
  if p.acc("SPECIFICATION"): s.s2.add " SPECIFICATION"
  if verbe == "DROP" and p.acc2("IF", "EXISTS"): s.flag = true
  s.name = @[p.anyIdent]
  if verbe == "DROP": return
  if s.s2.endsWith("SPECIFICATION"):
    if p.acc2("FOR", "SERVER"): (p.need("AUDIT"); s.vers = p.anyIdent)
    elif verbe == "CREATE": p.fail
    while p.isK("ADD") or p.isK("DROP"):
      let sens = p.tk.u
      inc p.i
      p.need("(")
      var actions: seq[string]
      while true:
        actions.add p.anyIdent.toUpperAscii
        if not p.acc(","): break
      if p.acc("ON"):
        var cls = "OBJECT"
        if p.t[p.i + 1].k == tkOp and p.t[p.i + 1].s == "::": (cls = p.tk.u; p.i += 2)
        let n = p.qname
        p.need("BY")
        while true:
          let q = p.anyIdent
          for a in actions: s.cols.add [sens, a, cls, (if cls == "OBJECT": n.mapIt("[" & it.replace("]", "]]") & "]").join(".") else: n[^1]), q].join("\1")
          if not p.acc(","): break
      else: (for a in actions: s.cols.add [sens, a, "", "", ""].join("\1"))
      p.need(")")
      if not p.acc(","): break
    if p.acc("WITH"): s.opts = p.withOpts
  else:
    if p.acc("TO"):
      s.vers = p.anyIdent.toUpperAscii
      s.opts.add ("DEST", s.vers)
      if p.isK("("): s.opts.add p.withOpts
    elif verbe == "CREATE": p.fail
    if p.acc("WITH"): s.opts.add p.withOpts
    if p.acc2("REMOVE", "WHERE"): s.percent = true
    elif p.acc("WHERE"): s.e = p.expr
    if p.acc2("MODIFY", "NAME"): (p.need("="); s.opts.add ("NAME", p.anyIdent))
proc createStmt(p: var Parser, s: Stmt, alter: bool) =
  s.alter = alter
  if p.acc2("OR", "ALTER"): s.orAlter = true
  let t = p.tk.u
  if t in ["LOGIN", "USER", "ROLE"] or t == "SERVER" and p.isK("ROLE", 1): (p.compte(s, alter); return)
  if t in ["SERVER", "DATABASE"] and p.isK("AUDIT", 1): (p.stmtAudit(s, (if alter: "ALTER" else: "CREATE")); return)
  case t
  of "TABLE":
    inc p.i
    s.name = p.qname
    if alter:
      s.k = sAlterTable
      if p.isK("WITH") and (p.isK("CHECK", 1) or p.isK("NOCHECK", 1)): p.i += 2
      if p.acc("ADD"):
        s.s = "ADD"
        while true:
          if p.isK("PERIOD"):
            p.i += 3
            let c = p.keyCols
            s.opts.add ("PERIOD", c[0].n & "," & c[1].n)
          elif p.isK("CONSTRAINT") or p.isK("PRIMARY") or p.isK("UNIQUE") or p.isK("CHECK") or p.isK("FOREIGN") or p.isK("DEFAULT") or p.isK("INDEX"): s.cons.add p.constr
          else: s.cdefs.add p.colDef
          if not p.acc(","): break
      elif p.acc("DROP"):
        s.s = "DROPCOL"
        if p.isK("PERIOD"): p.i += 3; s.s = "NOP"; return
        while true:
          if p.acc("COLUMN"): s.s2 = "C"
          elif p.acc("CONSTRAINT"): s.s2 = "K"
          if p.acc2("IF", "EXISTS"): s.flag = true
          s.names.add @[s.s2, p.anyIdent]
          if not p.acc(","): break
      elif p.acc2("ALTER", "COLUMN"):
        s.s = "ALTERCOL"
        if p.isK("ADD", 1) and p.isK("MASKED", 2) or p.isK("DROP", 1) and p.isK("MASKED", 2):
          s.s = "MASQUE"
          s.cols.add p.anyIdent
          let ajoute = p.isK("ADD")
          inc p.i
          if ajoute: s.s2 = p.masque else: inc p.i
        else: s.cdefs.add p.colDef
      elif p.isK("CHECK") or p.isK("NOCHECK"): s.s = p.tk.u & "CON"; p.i += 2; s.cols.add p.anyIdent
      elif p.isK("ENABLE") or p.isK("DISABLE"):
        s.k = sTrigState; s.flag = p.isK("ENABLE"); p.i += 2
        s.names.add s.name; s.name = p.qname
      elif p.acc("SET"): s.s = "SET"; s.opts = p.withOpts
      elif p.acc("REBUILD"): s.s = "REBUILD"; (if p.isK("PARTITION"): p.i += 3); (if p.acc("WITH"): s.opts = p.withOpts)
      elif p.acc("SWITCH"): s.s = "SWITCH"; (while not p.acc("TO"): (s.s2.add p.tk.s & " "; inc p.i)); s.names.add p.qname; (if p.acc("PARTITION"): s.e = p.primary)
      else: s.s = "NOP"; discard p.skipStmt
    else:
      s.k = sCreateTable
      p.tableBody(s)
      s.onPart = p.onClause
      if p.isK("WITH") and p.isK("(", 1): inc p.i; s.opts.add p.withOpts
      let o2 = p.onClause
      if o2.len > 0: s.onPart = o2
  of "VIEW":
    inc p.i; s.k = sCreateView; s.name = p.qname
    if p.isK("("): (for c in p.keyCols: s.cols.add c.n)
    s.opts = p.moduleOpts
    p.need("AS"); s.sel = p.select
    if p.isK("WITH") and p.isK("CHECK", 1): (p.i += 3; s.s2 = "CHECK")
  of "PROC", "PROCEDURE":
    inc p.i; s.k = sCreateProc; s.name = p.qname
    let par = p.acc("(")
    s.params = p.paramList
    if par: p.need(")")
    s.opts = p.moduleOpts
    if p.acc2("FOR", "REPLICATION"): discard
    p.need("AS"); s.body = p.stmts
  of "FUNCTION":
    inc p.i; s.k = sCreateFunc; s.name = p.qname
    p.need("("); s.params = p.paramList; p.need(")"); p.need("RETURNS")
    if p.tk.k == tkVar:
      s.s = "TF"; s.s2 = p.tk.s.toLowerAscii; inc p.i; p.need("TABLE")
      p.tableBody(s)
      s.opts = p.moduleOpts
      discard p.acc("AS"); s.body = p.stmts
    elif p.isK("TABLE"):
      inc p.i; s.s = "IF"
      s.opts = p.moduleOpts
      discard p.acc("AS"); p.need("RETURN")
      let par = p.isK("(")
      if par: inc p.i
      s.sel = p.select
      if par: p.need(")")
    else:
      s.s = "FN"
      var tn: seq[string]
      s.ret = p.typeOf(tn)
      if tn.len > 0 and tn[0] == "\1xml": s.retNom = tn
      s.opts = p.moduleOpts
      discard p.acc("AS"); s.body = p.stmts
  of "TRIGGER":
    inc p.i; s.k = sCreateTrig; s.name = p.qname
    p.need("ON")
    s.s2 = p.porteeDdl
    if s.s2 == "": s.names.add p.qname
    s.opts = p.moduleOpts
    if p.acc("AFTER") or p.acc("FOR"): s.s = "AFTER"
    else: p.need("INSTEAD"); p.need("OF"); s.s = "INSTEAD"
    while true:
      s.cols.add p.tk.u; inc p.i
      if not p.acc(","): break
    if p.acc("NOT"): p.i += 2
    p.need("AS"); s.body = p.stmts
  of "LUCENE":
    if alter: p.fail
    inc p.i; p.need("INDEX")
    s.k = sLucene; s.s = "CREATE"; s.name = p.qname; p.need("ON"); s.names.add p.qname
    for c in p.keyCols: s.cols.add c.n
    if p.isK("WITH"): (inc p.i; s.opts = p.withOpts)
  of "XML":
    if p.isK("SCHEMA", 1):
      p.i += 2
      p.need("COLLECTION")
      s.k = sXsd; s.s = (if alter: "ALTER" else: "CREATE"); s.name = p.qname
      p.need(if alter: "ADD" else: "AS")
      s.e = p.expr
    else: (s.s = (if alter: "ALTER " else: "CREATE ") & p.skipStmt; s.k = sIgnore)
  of "SYNONYM":
    if alter: p.fail
    inc p.i; s.k = sCreateSyn; s.name = p.qname; p.need("FOR"); s.cols = p.qname
  of "SCHEMA": inc p.i; s.k = sCreateSchema; s.name = p.qname; (if p.acc("AUTHORIZATION"): s.s2 = p.anyIdent)
  of "DATABASE":
    inc p.i
    if alter and p.isK("SCOPED") and p.isK("CONFIGURATION", 1):
      # ALTER DATABASE SCOPED CONFIGURATION [FOR SECONDARY] SET option = valeur
      p.i += 2; s.k = sAlterDb; s.name = @[""]; s.s = "SCOPED CONFIGURATION"
      if p.acc("FOR"): (p.need("SECONDARY"); s.s.add " SECONDARY")
      if p.acc("CLEAR"): s.s.add " " & p.anyIdent
      else:
        p.need("SET"); s.s.add " " & p.anyIdent.toUpperAscii
        discard p.acc("=")
        discard p.acc("-")
        s.s.add " " & p.tk.s; inc p.i
    elif alter: s.k = sAlterDb; s.name = (if p.acc("CURRENT"): @[""] else: @[p.anyIdent]); s.s = p.skipStmt
    else:
      s.k = sCreateDb; s.name = p.qname
      if p.acc("COLLATE"): s.s2 = p.anyIdent
      let d0 = p.i
      while p.tk.k != tkEof and not p.isK(";") and not (p.tk.k == tkId and p.tk.u in StmtStart and p.i > d0):
        if p.isK("SNAPSHOT") and p.t[p.i - 1].u == "AS": s.flag = true        # AS SNAPSHOT OF : une copie figée, non une base vide
        inc p.i
      p.i = d0
      if not (p.tk.k == tkEof or p.isK(";") or (p.tk.k == tkId and p.tk.u in StmtStart)): discard p.skipStmt
  of "TYPE":
    inc p.i; s.k = sCreateType; s.name = p.qname
    if p.acc("FROM"):
      var tn: seq[string]
      s.ret = p.typeOf(tn)
      if p.acc("NOT"): (p.need("NULL"); s.flag = true) else: discard p.acc("NULL")
    else: p.need("AS"); p.need("TABLE"); s.retTable = true; p.tableBody(s); (if p.isK("WITH"): (inc p.i; s.opts.add p.withOpts))
  of "SEQUENCE":
    inc p.i; s.k = sCreateSeq; s.name = p.qname; s.ret = ty(tBig)
    while true:
      if p.acc("AS"): (var tn: seq[string]; s.ret = p.typeOf(tn))
      elif p.acc("START") or p.acc("RESTART"): (if p.acc("WITH"): s.opts.add ("START", $p.intTok) else: s.opts.add ("START", ""))
      elif p.acc("INCREMENT"): p.need("BY"); s.opts.add ("INC", $p.intTok)
      elif p.isK("MINVALUE") or p.isK("MAXVALUE"): (let k = p.tk.u; inc p.i; s.opts.add (k, $p.intTok))
      elif p.acc("CYCLE"): s.opts.add ("CYCLE", "1")
      elif p.acc("NO"): inc p.i
      elif p.acc("CACHE"): (if p.tk.k == tkNum: inc p.i)
      else: break
  of "PARTITION":
    inc p.i
    if p.acc("FUNCTION"):
      s.k = sPartFunc; s.name = p.qname
      if alter:
        p.need("("); p.need(")")
        s.s = p.tk.u; inc p.i; p.need("RANGE"); p.need("("); s.es.add p.expr; p.need(")"); return
      p.need("(")
      var tn: seq[string]
      s.ret = p.typeOf(tn); p.need(")"); p.need("AS"); p.need("RANGE")
      s.flag = p.acc("RIGHT")
      if not s.flag: discard p.acc("LEFT")
      p.need("FOR"); p.need("VALUES"); p.need("(")
      while not p.isK(")"):
        s.es.add p.expr
        discard p.acc(",")
      p.need(")")
    else:
      p.need("SCHEME"); s.k = sPartScheme; s.name = p.qname
      if alter: s.k = sIgnore; s.s = p.skipStmt; return
      p.need("AS"); p.need("PARTITION"); s.names.add p.qname
      discard p.acc("ALL"); p.need("TO"); discard p.keyCols
  of "FULLTEXT":
    inc p.i; s.k = sFulltext
    if p.acc("INDEX"):
      p.need("ON"); s.name = p.qname
      if p.isK("("):
        inc p.i
        while true:
          s.cols.add p.anyIdent
          while not p.isK(",") and not p.isK(")"):
            if p.isK("LANGUAGE"): s.opts.add (s.cols[^1], p.t[p.i + 1].s)
            inc p.i
          if not p.acc(","): break
        p.need(")")
      if p.tk.k != tkEof: s.s = p.skipStmt
    else: s.s = p.skipStmt; s.k = sIgnore
  else:
    if alter and t == "INDEX":
      inc p.i; s.k = sAlterIndex
      s.s = p.anyIdent; p.need("ON"); s.name = p.qname; s.s2 = p.anyIdent.toUpperAscii
      if p.isK("PARTITION"): p.i += 3
      if p.isK("WITH"): inc p.i; s.opts = p.withOpts
      return
    if not alter and p.tk.k == tkId and p.tk.u in ["VECTOR", "SPATIAL", "JSON"] and p.isK("INDEX", 1):
      # index particulier : son genre et ses réglages tiennent dans les options
      let g = p.tk.u
      p.i += 2
      s.k = sCreateIndex
      let c = Constr(kind: "IX", column: true)
      c.name = p.ident; p.need("ON"); s.name = p.qname
      c.cols = p.keyCols
      var x = "\1" & (if g == "VECTOR": "V" elif g == "SPATIAL": "G" else: "J")
      var l: seq[string]
      if g == "SPATIAL": (if p.acc("USING"): l.add p.anyIdent.toUpperAscii else: l.add "")
      if g == "JSON" and p.acc("FOR"):
        p.need("(")
        while true:
          if p.tk.k != tkStr: p.fail
          l.add p.tk.s; inc p.i
          if not p.acc(","): break
        p.need(")")
      if p.acc("WITH"):
        # METRIC = 'cosine', TYPE = 'DiskANN', BOUNDING_BOX = (…), CELLS_PER_OBJECT = 16…
        p.need("(")
        var (nom, val, n) = ("", "", 0)
        while true:
          if p.tk.k == tkEof: p.fail
          if n == 0 and (p.isK(",") or p.isK(")")):
            if g == "VECTOR": (if nom in ["METRIC", "TYPE"]: l.add nom & "=" & val)
            (nom, val) = ("", "")
            if p.isK(")"): (inc p.i; break)
            inc p.i; continue
          if p.isK("("): inc n elif p.isK(")"): dec n
          if nom == "": nom = p.tk.u elif not p.isK("="): val.add (if p.tk.k == tkStr: p.tk.s else: p.tk.u)
          inc p.i
      c.onPart = p.onClause
      c.special = x & l.join("\2")
      s.con = c
      return
    let st = p.i
    var c = Constr(kind: "IX")
    if p.acc("UNIQUE"): c.kind = "UQ"
    if p.acc("CLUSTERED"): c.clustered = true
    elif p.acc("NONCLUSTERED"): c.noncl = true
    if p.acc("COLUMNSTORE"): c.column = true
    if p.acc("INDEX"):
      s.k = sCreateIndex; c.name = p.ident; p.need("ON"); s.name = p.qname
      if p.isK("("): c.cols = p.keyCols
      if p.acc("INCLUDE"): (for x in p.keyCols: c.incl.add x.n)
      if p.acc("WHERE"): c.filter = p.expr
      if p.isK("WITH"): inc p.i; (if p.isK("("): c.opts = p.withOpts else: p.i += 3)
      c.onPart = p.onClause
      s.con = c
    else:
      p.i = st; s.k = sIgnore; s.s = (if alter: "ALTER " else: "CREATE ") & p.skipStmt

proc droits(p: var Parser, s: Stmt) =
  ## GRANT, DENY, REVOKE : cols = permissions, suivies de leurs colonnes (« SELECT\1a\1b ») ; s2 = classe ; name = objet ; names = bénéficiaires
  s.k = sDroit; s.s = p.tk.u; inc p.i
  if s.s == "REVOKE" and p.isK("GRANT") and p.isK("OPTION", 1): (p.i += 3; s.percent = true)
  while true:
    var n = ""
    while p.tk.k == tkId and p.tk.u notin ["ON", "TO", "FROM"]: (n.add (if n == "": "" else: " ") & p.tk.u; inc p.i)
    if n == "": p.fail
    if n == "ALL PRIVILEGES": n = "ALL"
    if n == "EXEC": n = "EXECUTE"
    if p.isK("("): (for c in p.keyCols: n.add "\1" & c.n)
    s.cols.add n
    if not p.acc(","): break
  if p.acc("ON"):
    var k = p.i
    var cl = ""
    while p.t[k].k == tkId and not (p.t[k].k == tkOp): (cl.add (if cl == "": "" else: " ") & p.t[k].u; inc k)
    if p.t[k].k == tkOp and p.t[k].s == "::": (p.i = k + 1; s.s2 = cl)
    else: s.s2 = "OBJECT"
    s.name = p.qname
    if p.isK("("): (for c in p.keyCols: s.outCols.add c.n)
  if not (p.acc("TO") or p.acc("FROM")): p.fail
  while true:
    s.names.add @[p.anyIdent]
    if not p.acc(","): break
  if p.isK("WITH") and p.isK("GRANT", 1): (p.i += 3; s.flag = true)
  if p.acc("CASCADE"): s.retTable = true
  if p.acc("AS"): discard p.anyIdent
proc optsCompte(p: var Parser, s: Stmt) =
  ## NOM = valeur [, …] ; PASSWORD = '…' [HASHED] [MUST_CHANGE]
  while true:
    if s.s == "ALTER LOGIN" and p.acc("UNLOCK"):         # sans changer le mot de passe : propre à ce serveur
      s.s2 = "UNLOCK"
      if not p.acc(","): break
      continue
    var it = SelItem(alias: p.anyIdent.toUpperAscii)
    p.need("=")
    if p.tk.k in {tkStr, tkHex, tkNum}: it.e = p.primary
    else: it.e = Expr(k: ekLit, val: sv(p.anyIdent), typ: ty(tNVarchar, 128))
    if it.alias == "PASSWORD":
      if p.acc("HASHED"): it.setOp = "HASHED"
      if p.acc("MUST_CHANGE"): it.setOp = "MUST_CHANGE"
      if p.acc("UNLOCK"): s.s2 = "UNLOCK"
    s.sets.add it
    if p.isK("OLD_PASSWORD"): continue
    if not p.acc(","): break
proc compte(p: var Parser, s: Stmt, alter: bool) =
  ## CREATE | ALTER LOGIN, USER, ROLE, SERVER ROLE
  var q = p.tk.u
  inc p.i
  if q == "SERVER": (p.need("ROLE"); q = "SERVER ROLE")
  s.k = sDroit; s.s = (if alter: "ALTER " else: "CREATE ") & q; s.name = @[p.anyIdent]
  case q
  of "LOGIN":
    if p.acc("ENABLE"): s.s2 = "ENABLE"
    elif p.acc("DISABLE"): s.s2 = "DISABLE"
    elif p.acc("FROM"): raise err(15407, "Seuls les comptes à mot de passe sont pris en charge : ni Windows, ni certificat, ni fournisseur externe.")
    else: (p.need("WITH"); p.optsCompte(s))
  of "USER":
    if p.acc("WITHOUT"): (p.need("LOGIN"); s.s2 = "WITHOUT")
    elif p.acc("FOR") or p.acc("FROM"):
      if p.acc("LOGIN"): s.cols.add p.anyIdent
      else: raise err(15407, "CREATE USER : seule la forme FOR LOGIN est prise en charge.")
    if p.acc("WITH"): p.optsCompte(s)
  else:
    if p.acc("AUTHORIZATION"): s.s2 = p.anyIdent
    elif alter:
      if p.acc2("ADD", "MEMBER"): (s.s2 = "ADD"; s.cols.add p.anyIdent)
      elif p.acc2("DROP", "MEMBER"): (s.s2 = "DROP"; s.cols.add p.anyIdent)
      else: (p.need("WITH"); p.optsCompte(s))
proc stmt*(p: var Parser): Stmt =
  gardePile()
  let st = p.i
  let xns0 = p.xns
  defer: p.xns = xns0
  let t = p.tk
  var s = Stmt(pos: t.pos, line: t.line, src: p.src)
  result = s
  template fin() = s.fin = p.t[max(st, p.i-1)].fin
  if t.k == tkOp and t.s == "(" :
    s.k = sSelect; s.sel = p.select; fin(); return
  if p.isK("{"):
    # {call p(…)} et {? = call p(…)} : appel de procédure au format ODBC
    inc p.i
    p.need("CALL")
    s.k = sExec; s.name = p.qname
    if p.acc("("):
      while not p.isK(")"):
        s.args.add ("", p.expr, false)
        if p.acc("OUTPUT") or p.acc("OUT"): s.args[^1].output = true
        if not p.acc(","): break
      p.need(")")
    p.need("}"); fin(); return
  if t.k == tkQid or (t.k == tkId and st == 0 and t.u notin StmtStart and t.u notin Reserved and t.u notin ["ENABLE", "DISABLE", "CHECKPOINT", "KILL", "DBCC", "BACKUP", "RESTORE", "RECONFIGURE", "BULK", "SHUTDOWN"] and not p.isK(":", 1)):
    # appel de procédure sans EXEC en tête de lot
    s.k = sExec; s.name = p.qname; p.execArgs(s); fin(); return
  if t.k != tkId: p.fail
  if p.isK(":", 1): s.k = sLabel; s.s = t.u; p.i += 2; fin(); return
  case t.u
  of "WITH":
    inc p.i
    let c = p.ctesOf
    let x = p.stmt
    if x.k == sSelect: x.sel.ctes = c & x.sel.ctes else: x.ctes = c
    x.pos = t.pos; return x
  of "SELECT": s.k = sSelect; s.sel = p.select
  of "INSERT":
    inc p.i; s.k = sInsert
    if p.acc("TOP"): p.need("("); s.top = p.expr; p.need(")")
    if p.isK("BULK"):
      s.k = sIgnore; s.s = "INSERT BULK"; inc p.i; s.name = p.qname; discard p.skipStmt; fin(); return
    discard p.acc("INTO"); s.tgt = p.target
    if p.isK("(") and not p.isK("SELECT", 1): (for c in p.keyCols: s.cols.add c.n)
    p.outputClause(s)
    if p.acc("VALUES"): s.sel = Select(frm: @[Src(k: tsValues, rows: p.valuesRows)], src: p.src)
    elif p.acc2("DEFAULT", "VALUES"): s.flag = true
    elif p.isK("EXEC") or p.isK("EXECUTE"): s.exec = p.stmt
    else: s.sel = p.select
    discard p.optionClause
  of "UPDATE":
    inc p.i
    if p.acc("STATISTICS"): s.k = sIgnore; s.s = "UPDATE STATISTICS " & p.skipStmt; fin(); return
    s.k = sUpdate
    if p.acc("TOP"): p.need("("); s.top = p.expr; p.need(")"); s.percent = p.acc("PERCENT")
    s.tgt = p.target
    p.need("SET"); s.sets = p.setList
    p.outputClause(s)
    if p.acc("FROM"):
      while true:
        s.frm.add p.source
        if not p.acc(","): break
    if p.acc("WHERE"):
      if p.acc2("CURRENT", "OF"): (discard p.acc("GLOBAL"); s.s = p.anyIdent.toLowerAscii)
      else: s.where = p.expr
    discard p.optionClause
  of "DELETE":
    inc p.i; s.k = sDelete
    if p.acc("TOP"): p.need("("); s.top = p.expr; p.need(")"); s.percent = p.acc("PERCENT")
    discard p.acc("FROM"); s.tgt = p.target
    p.outputClause(s)
    if p.acc("FROM"):
      while true:
        s.frm.add p.source
        if not p.acc(","): break
    if p.acc("WHERE"):
      if p.acc2("CURRENT", "OF"): (discard p.acc("GLOBAL"); s.s = p.anyIdent.toLowerAscii)
      else: s.where = p.expr
    discard p.optionClause
  of "MERGE":
    inc p.i; s.k = sMerge
    if p.acc("TOP"): p.need("("); s.top = p.expr; p.need(")")
    discard p.acc("INTO"); s.tgt = p.tablePrimary
    p.need("USING"); s.frm.add p.tablePrimary; p.need("ON"); s.where = p.expr
    while p.acc("WHEN"):
      var a: MergeAct
      if p.acc("NOT"):
        p.need("MATCHED")
        if p.acc("BY"): (if p.acc("SOURCE"): a.bySource = true else: p.need("TARGET"))
      else: p.need("MATCHED"); a.matched = true
      if p.acc("AND"): a.cond = p.expr
      p.need("THEN")
      if p.acc("UPDATE"): p.need("SET"); a.act = 'U'; a.sets = p.setList
      elif p.acc("DELETE"): a.act = 'D'
      else:
        p.need("INSERT"); a.act = 'I'
        if p.isK("("): (for c in p.keyCols: a.cols.add c.n)
        if p.acc2("DEFAULT", "VALUES"): discard
        else: p.need("VALUES"); a.vals = p.valuesRows[0]
      s.acts.add a
    p.outputClause(s)
    discard p.optionClause
  of "TRUNCATE": p.i += 2; s.k = sTruncate; s.name = p.qname; (if p.acc("WITH"): s.opts = p.withOpts)
  of "DECLARE":
    inc p.i; s.k = sDeclare
    if p.tk.k != tkVar:
      s.k = sDeclCursor; s.s = p.ident.toLowerAscii
      p.optionsCurseur(s)
      fin(); return
    while true:
      var a = Param(name: p.tk.s.toLowerAscii)
      if p.tk.k != tkVar: p.fail
      inc p.i; discard p.acc("AS")
      a.typ = p.typeOf(a.typName)
      s.params.add a
      if a.typ.id == tTable:
        let sub = Stmt(k: sCreateTable, name: @[a.name], src: p.src)
        p.tableBody(sub)
        s.body.add sub
      elif p.acc("="): s.params[^1].def = p.expr
      if not p.acc(","): break
  of "SET":
    inc p.i
    if p.tk.k == tkVar:
      s.k = sSetVar
      s.s = p.tk.s.toLowerAscii; inc p.i
      s.s2 = p.tk.s; inc p.i
      if s.s2 == ".":           # SET @x.modify('…') : la variable reçoit le document modifié
        if not p.isK("MODIFY"): p.fail
        inc p.i; p.need("(")
        let v = p.mkE(ekVar, p.i)
        v.s = s.s
        let m = p.mkE(ekMethod, p.i)
        m.s = "modify"; m.a = @[v, p.expr]
        while p.acc(","): m.a.add p.expr
        p.finMethode(m)
        p.need(")")
        s.e = m; s.s2 = "="
        fin(); return
      if p.acc("CURSOR"):
        s.k = sSetCursorVar
        p.optionsCurseur(s)
      else: s.e = p.expr
    else:
      s.k = sSetOpt
      while true:
        var nm = p.anyIdent.toUpperAscii
        if nm == "TRANSACTION": p.i += 2; nm = "ISOLATION"
        elif nm == "STATISTICS": nm = "STATISTICS " & p.anyIdent.toUpperAscii
        elif nm == "IDENTITY_INSERT": s.name = p.qname
        s.names.add @[nm]
        if not p.acc(","): break
      if s.names[0][0] == "CONTEXT_INFO": (s.e = p.primary; fin(); return)
      if p.tk.k == tkOp and p.tk.s == "-": inc p.i; s.s2 = "-" & p.tk.s
      else: s.s2 = p.tk.s
      if s.names[0][0] == "ISOLATION": (while p.tk.k == tkId and p.tk.u in ["READ", "UNCOMMITTED", "COMMITTED", "REPEATABLE", "SERIALIZABLE", "SNAPSHOT"]: (s.s.add p.tk.u & " "; inc p.i))
      else: inc p.i
  of "IF":
    inc p.i; s.k = sIf; s.e = p.expr; s.body = p.block1
    let sv0 = p.i
    while p.acc(";"): discard
    if p.acc("ELSE"): s.els = p.block1 else: p.i = sv0
  of "WHILE": inc p.i; s.k = sWhile; s.e = p.expr; s.body = p.block1
  of "BREAK": inc p.i; s.k = sBreak
  of "CONTINUE": inc p.i; s.k = sContinue
  of "GOTO": inc p.i; s.k = sGoto; s.s = p.anyIdent.toUpperAscii
  of "RETURN":
    inc p.i; s.k = sReturn
    if not (p.tk.k == tkEof or p.isK(";") or (p.tk.k == tkId and p.tk.u in StmtStart)): s.e = p.expr
  of "BEGIN":
    inc p.i
    if p.isK("DISTRIBUTED"): (inc p.i; s.flag = true; (if not (p.isK("TRAN") or p.isK("TRANSACTION")): p.fail))
    if p.isK("TRAN") or p.isK("TRANSACTION"):
      inc p.i; s.k = sBegin
      if p.tk.k == tkVar or p.isAliasTok: s.s = p.anyIdent
      if p.isK("WITH") and p.isK("MARK", 1): (p.i += 2; s.s2 = "MARK"; (if p.tk.k in {tkStr, tkVar}: discard p.primary))
    elif p.acc("TRY"):
      s.k = sTry; s.body = p.stmts(["END"]); p.need("END"); p.need("TRY")
      while p.acc(";"): discard
      p.need("BEGIN"); p.need("CATCH"); s.els = p.stmts(["END"]); p.need("END"); p.need("CATCH")
    else:
      if p.isK("ATOMIC"): (while not p.isK(")"): inc p.i); inc p.i
      s.k = sBlock; s.body = p.stmts(["END"]); p.need("END")
  of "THROW":
    inc p.i; s.k = sThrow
    if p.tk.k in {tkNum, tkVar}:
      s.es.add p.primary; p.need(","); s.es.add p.primary; p.need(","); s.es.add p.primary
  of "RAISERROR":
    inc p.i; s.k = sRaise; p.need("(")
    while true:
      s.es.add p.expr
      if not p.acc(","): break
    p.need(")")
    if p.acc("WITH"): (while p.tk.k == tkId and p.tk.u in ["NOWAIT", "LOG", "SETERROR"]: (s.s.add p.tk.u; inc p.i; discard p.acc(",")))
  of "PRINT": inc p.i; s.k = sPrint; s.e = p.expr
  of "REVERT":
    inc p.i; s.k = sDroit; s.s = "REVERT"
    if p.acc("WITH"): discard p.skipStmt
  of "EXEC", "EXECUTE":
    inc p.i
    if p.isK("AS") and (p.isK("USER", 1) or p.isK("LOGIN", 1) or p.isK("CALLER", 1)):
      inc p.i; s.k = sDroit; s.s = "EXECUTE AS"; s.s2 = p.tk.u; inc p.i
      if s.s2 != "CALLER": (p.need("="); s.e = p.primary)
      if p.acc("WITH"):
        if p.acc2("NO", "REVERT"): s.flag = true
        else: p.fail
    elif p.acc("("):
      s.k = sExecStr; s.e = p.expr
      while p.acc(","): s.es.add p.expr
      p.need(")")
      if p.acc("AT"): s.name = @[p.anyIdent]
      elif s.es.len > 0: p.fail
    else:
      s.k = sExec
      if p.tk.k == tkVar and p.isK("=", 1): s.s = p.tk.s.toLowerAscii; p.i += 2
      if p.tk.k == tkVar: s.e = p.primary
      else: s.name = p.qname
      p.execArgs(s)
      if p.isK("WITH") and (p.isK("RECOMPILE", 1)): p.i += 2
  of "COMMIT", "ROLLBACK":
    inc p.i; s.k = (if t.u == "COMMIT": sCommit else: sRollback)
    discard p.acc("TRAN") or p.acc("TRANSACTION") or p.acc("WORK")
    if p.tk.k == tkVar or p.isAliasTok: s.s = p.anyIdent
  of "SAVE": p.i += 2; s.k = sSave; s.s = p.anyIdent
  of "WAITFOR": inc p.i; s.k = sWait; s.s = p.anyIdent.toUpperAscii; s.e = p.primary
  of "USE": inc p.i; s.k = sUse; s.s = p.anyIdent
  of "CREATE": inc p.i; p.createStmt(s, false)
  of "ALTER": inc p.i; p.createStmt(s, true)
  of "DROP":
    inc p.i
    if (p.isK("SERVER") or p.isK("DATABASE")) and p.isK("AUDIT", 1): (p.stmtAudit(s, "DROP"); fin(); return)
    if p.isK("LUCENE") and p.isK("INDEX", 1):
      p.i += 2; s.k = sLucene; s.s = "DROP"
      if p.acc2("IF", "EXISTS"): s.flag = true
      s.name = p.qname; p.need("ON"); s.names.add p.qname; fin(); return
    if p.isK("XML") and p.isK("SCHEMA", 1): (p.i += 2; p.need("COLLECTION"); s.k = sXsd; s.s = "DROP"; (if p.acc2("IF", "EXISTS"): s.flag = true); s.name = p.qname; fin(); return)
    s.k = sDrop; s.s = p.tk.u; inc p.i
    if s.s in ["PARTITION", "FULLTEXT"]: s.s.add " " & p.tk.u; inc p.i
    if s.s == "SERVER" and p.acc("ROLE"): s.s = "SERVER ROLE"
    if s.s in ["USER", "LOGIN", "ROLE", "SERVER ROLE"]:
      s.k = sDroit; s.s = "DROP " & s.s
      if p.acc2("IF", "EXISTS"): s.flag = true
      s.name = @[p.anyIdent]; fin(); return
    if s.s in ["STATISTICS", "FULLTEXT CATALOG", "FULLTEXT INDEX"]: s.k = sIgnore; s.s = "DROP " & s.s & " " & p.skipStmt; fin(); return
    if p.acc2("IF", "EXISTS"): s.flag = true
    while true:
      var n = p.qname
      if s.s == "INDEX":
        if p.acc("ON"): (let tn = p.qname; n = @[n[0]] & tn)
        else: n = @[n[^1]] & n[0 ..< ^1]
        if p.isK("WITH"): inc p.i; discard p.withOpts
      s.names.add n
      if not p.acc(","): break
    if s.s == "TRIGGER" and p.acc("ON"): (s.s2 = p.porteeDdl; (if s.s2 == "": discard p.qname))
  of "ENABLE", "DISABLE":
    s.k = sTrigState; s.flag = t.u == "ENABLE"; p.i += 2
    s.name = (if p.isK("ALL"): (inc p.i; @["ALL"]) else: p.qname); p.need("ON"); s.s2 = p.porteeDdl; (if s.s2 == "": s.names.add p.qname)
  of "OPEN": inc p.i; discard p.acc("GLOBAL"); s.k = sOpen; s.s = p.anyIdent.toLowerAscii
  of "FETCH":
    inc p.i; s.k = sFetch; s.s2 = "NEXT"
    if p.isK("NEXT") or p.isK("PRIOR") or p.isK("FIRST") or p.isK("LAST"): s.s2 = p.tk.u; inc p.i
    elif p.isK("ABSOLUTE") or p.isK("RELATIVE"): s.s2 = p.tk.u; inc p.i; s.e = p.primary
    discard p.acc("FROM"); discard p.acc("GLOBAL"); s.s = p.anyIdent.toLowerAscii
    if p.acc("INTO"):
      while true:
        s.cols.add p.tk.s.toLowerAscii; inc p.i
        if not p.acc(","): break
  of "CLOSE": inc p.i; s.k = sClose; s.s = p.anyIdent.toLowerAscii
  of "DEALLOCATE": inc p.i; s.k = sDealloc; s.s = p.anyIdent.toLowerAscii
  of "CHECKPOINT": inc p.i; s.k = sCheckpoint
  of "BACKUP", "RESTORE":
    # s2 : genre ; s ou e : base ; es : emplacements ; sets : options
    inc p.i
    let res = t.u == "RESTORE"
    s.k = (if res: sRestore else: sBackup)
    s.s2 = p.anyIdent.toUpperAscii
    if s.s2 in ["DATABASE", "LOG", "CERTIFICATE"]:
      if p.tk.k == tkVar: s.e = p.primary else: s.s = p.anyIdent
    if p.acc(if res: "FROM" else: "TO"):
      while true:
        if not (p.acc("DISK") or p.acc("URL")): p.fail
        p.need("="); s.es.add p.primary
        if not p.acc(","): break
    if p.acc("WITH"):
      while true:
        var it = SelItem(alias: p.anyIdent.toUpperAscii)
        if it.alias == "MOVE": (discard p.primary; p.need("TO"); discard p.primary)
        elif p.acc("="): it.e = p.primary
        elif p.isK("("):
          var d = 0
          while true:
            if p.isK("("): inc d elif p.isK(")"): dec d elif p.tk.k == tkEof: p.fail
            inc p.i
            if d == 0: break
        s.sets.add it
        if not p.acc(","): break
  of "GRANT", "DENY", "REVOKE": p.droits(s)
  of "DBCC", "RECONFIGURE", "KILL": s.k = sIgnore; s.s2 = t.u; s.s = p.skipStmt
  of "BULK":
    inc p.i; p.need("INSERT")
    s.k = sBulk; s.name = p.qname; p.need("FROM"); s.e = p.primary
    if p.acc("WITH"):
      p.need("(")
      while true:
        s.sets.add p.optMasse
        if not p.acc(","): break
      p.need(")")
  else:
    if t.u in Reserved: p.fail
    p.fail
  fin()

proc parseBatch*(src: string): seq[Stmt] =
  var p = initParser(src)
  p.stmts
proc parseType*(s: string): SqlType =
  var p = initParser(s)
  var tn: seq[string]
  p.typeOf(tn)
proc parseExprStr*(s: string): Expr =
  var p = initParser(s)
  p.expr
proc text*(e: Expr): string =
  if e == nil: return ""
  if e.src != nil and e.fin > e.pos: return e.src[][e.pos ..< min(e.fin, e.src[].len)]
  case e.k
  of ekLit: (if e.val.kind == vStr: "'" & e.val.s[] & "'" else: toStr(e.val, e.typ))
  of ekCol: e.parts.join(".")
  of ekVar: e.s
  of ekBin: e.a[0].text & " " & e.op & " " & e.a[1].text
  of ekAnd: e.a[0].text & " AND " & e.a[1].text
  of ekOr: "(" & e.a[0].text & " OR " & e.a[1].text & ")"
  else: "expr"
proc splitGo*(s: string): seq[string] =
  ## découpe sur les lignes GO, hors chaînes et commentaires
  var cur = ""
  var inStr = false
  var com = 0
  for ln in s.splitLines(keepEol = true):
    if not inStr and com == 0 and ln.strip.toUpperAscii.strip(chars = {';'}) == "GO":
      result.add cur; cur = ""; continue
    var i = 0
    while i < ln.len:
      if inStr: (if ln[i] == '\'': inStr = false)
      elif com > 0:
        if ln[i] == '*' and i + 1 < ln.len and ln[i+1] == '/': dec com; inc i
      elif ln[i] == '\'': inStr = true
      elif ln[i] == '-' and i + 1 < ln.len and ln[i+1] == '-': break
      elif ln[i] == '/' and i + 1 < ln.len and ln[i+1] == '*': inc com; inc i
      inc i
    cur.add ln
  if cur.strip != "": result.add cur
proc argsIdentite*(texte: string): tuple[nom: seq[string], mode: string, neuf: int64] =
  ## arguments de DBCC CHECKIDENT ; neuf = low(int64) : aucune valeur donnée
  var p = initParser(texte)
  if p.tk.k == tkStr:
    var q = initParser(p.tk.s)
    inc p.i
    result.nom = q.qname
  else: result.nom = p.qname
  result.mode = "RESEED"
  result.neuf = low(int64)
  if p.acc(","):
    if p.acc("NORESEED"): result.mode = "NORESEED"
    else:
      p.need("RESEED")
      if p.acc(","): result.neuf = p.intTok
  if p.tk.k != tkEof: p.fail

proc lireInsertBulk*(sql: string): tuple[nom: seq[string], longs: Table[string, int], options: HashSet[string]] =
  ## suite de INSERT BULK, l'annonce d'une copie en masse par un pilote : table (colonne type, …) WITH (options)
  var p = initParser(sql)
  result.nom = p.qname
  if p.acc("("):
    while true:
      let nom = p.anyIdent.toLowerAscii
      var tn: seq[string]
      result.longs[nom] = p.typeOf(tn).len
      while p.tk.k != tkEof and not p.isK(",") and not p.isK(")"): inc p.i          # COLLATE, NULL…
      if not p.acc(","): break
    discard p.acc(")")
  if p.acc("WITH"): (while p.tk.k != tkEof: (result.options.incl p.tk.u; inc p.i))
