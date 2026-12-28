# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- plans au format de SQL Server : SHOWPLAN_XML, SHOWPLAN_ALL, SHOWPLAN_TEXT, STATISTICS XML et PROFILE ----
# Chaque opérateur mesuré connaît ceux qui l'alimentent (StatNode.ent). Il suffit de parcourir cet arbre et de donner à chacun le
# nom et l'élément que SQL Server emploie. Avant exécution, les volumes viennent d'échantillons des tables ; après, ce sont les
# vrais. Les coûts suivent des formules simples : ils comparent les parties d'un plan, pas deux serveurs.
type OpPlan = ref object
  phys, logi, elem: string
  n: StatNode
  ent: seq[OpPlan]
  lignes, exe: float
  io, cpu, cout: float
  haut: string
const NsPlan = "http://schemas.microsoft.com/sqlserver/2004/07/showplan"
proc x(s: string): string =
  for c in s:
    case c
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '"': result.add "&quot;"
    of '\n': result.add "&#xa;"
    of '\r': result.add "&#xd;"
    of '\t': result.add "&#x9;"
    else: (if c >= ' ': result.add c)
proc nombrePlan(v: float): string =
  if v == floor(v) and abs(v) < 1e15: $v.int64 else: formatFloat(v, ffDefault, 6)
proc refCol(c: string): string =
  ## « base\2schéma\2table\2alias\2colonne », ou le seul nom d'une expression
  let p = c.split('\2')
  if p.len < 5: return "<ColumnReference Column=\"" & x(c) & "\"/>"
  "<ColumnReference Database=\"" & x(crochets(p[0])) & "\" Schema=\"" & x(crochets(p[1])) & "\" Table=\"" & x(crochets(p[2])) & "\"" & (if p[3] != "" and not ciEq(p[3], p[2]): " Alias=\"" & x(crochets(p[3])) & "\"" else: "") & " Column=\"" & x(p[4]) & "\"/>"
proc nomCol(c: string): string =
  let p = c.split('\2')
  if p.len < 5: "[" & c & "]" else: (if p[3] != "" and not ciEq(p[3], p[2]): crochets(p[3]) else: p[0 .. 2].mapIt(crochets(it)).join(".")) & "." & crochets(p[4])
proc convertir(n: StatNode, prof = 0): OpPlan
proc avecSous(o: OpPlan, l: seq[StatNode], prof: int): OpPlan =
  ## une sous-requête apparaît comme l'autre côté d'une boucle imbriquée
  result = o
  for k in l:
    if k.ent.len == 0: continue
    let s = convertir(k.ent[0], prof + 1)
    if s == nil: continue
    let b = OpPlan(phys: "Nested Loops", logi: "Left Semi Join", elem: "NestedLoops", n: StatNode(op: "Nested Loops", detail: "sous-requête", execs: 1, outp: o.n.outp, est: o.n.est, cols: o.n.cols, large: o.n.large), ent: @[result, s], lignes: o.lignes, exe: 1)
    b.cpu = o.lignes * 4.18e-6
    result = b
var surLeChemin {.threadvar.}: seq[StatNode]        ## un opérateur rejoué par une CTE récursive peut s'alimenter lui-même : on s'arrête là
proc convertir(n: StatNode, prof = 0): OpPlan =
  if n == nil or prof > 100 or n in surLeChemin: return nil
  surLeChemin.add n
  defer: surLeChemin.setLen surLeChemin.len - 1
  let sous = n.kids.filterIt(it.op == "Sous-requête")
  var ent: seq[OpPlan]
  for k in n.ent: (let y = convertir(k, prof + 1); (if y != nil: ent.add y))
  let o = OpPlan(n: n, ent: ent, exe: max(1, n.execs).float, haut: n.haut)
  o.lignes = (if n.est > 0: n.est else: n.outp.float / o.exe)
  let entrees = (if ent.len > 0: ent.mapIt(it.lignes).foldl(a + b) else: 0.0)
  case n.op
  of "Projection": (if ent.len == 1 and n.haut == "": return avecSous(ent[0], sous, prof) else: (o.phys = (if ent.len == 0: "Constant Scan" else: "Compute Scalar"); o.logi = o.phys; o.elem = (if ent.len == 0: "ConstantScan" else: "ComputeScalar")))
  of "Compute Scalar": (o.phys = "Compute Scalar"; o.logi = o.phys; o.elem = (if ent.len == 0: (o.phys = "Constant Scan"; o.logi = o.phys; "ConstantScan") else: "ComputeScalar"); o.cpu = o.lignes * 1e-7)
  of "Hash Match", "Nested Loops":
    let genre = n.detail.split(" : ", 1)[0]
    o.logi = (case genre
      of "Left Outer": "Left Outer Join"
      of "Right Outer": "Right Outer Join"
      of "Full Outer": "Full Outer Join"
      else: "Inner Join")
    o.phys = n.op; o.elem = (if n.op == "Hash Match": "Hash" else: "NestedLoops")
    if n.op == "Hash Match": o.cpu = 0.0177 + entrees * 1.5e-5 else: o.cpu = o.lignes * 4.18e-6
    if n.ix != "" and n.tbl != nil:
      # recherche dans un index, une fois par ligne de l'autre côté
      let g = (if ent.len > 0: max(1.0, ent[0].lignes) else: 1.0)
      let clu = n.ixGroupe
      let i = OpPlan(phys: (if clu: "Clustered Index Seek" else: "Index Seek"), logi: (if clu: "Clustered Index Seek" else: "Index Seek"), elem: "IndexScan", exe: g, lignes: o.lignes / g,
        n: StatNode(op: "Index Seek", obj: n.obj, tbl: n.tbl, ix: n.ix, ixGroupe: clu, execs: g.int, outp: n.outp, read: n.read, est: o.lignes / g, cols: n.cols.filterIt(it.split('\2').len == 5 and ciEq(it.split('\2')[2], n.tbl.name)), large: n.large))
      i.io = min(0.003125 * g, 0.003125 + g * 0.0002); i.cpu = 0.0001581 * g
      o.ent.add i
  of "Hash Match (Semi Join)", "Hash Match (Anti Semi Join)": (o.phys = "Hash Match"; o.logi = (if "Anti" in n.op: "Left Anti Semi Join" else: "Left Semi Join"); o.elem = "Hash"; o.cpu = 0.0177 + entrees * 1.5e-5)
  of "Hash Match (Aggregate)", "Hash Match (Distinct)": (o.phys = "Hash Match"; o.logi = "Aggregate"; o.elem = "Hash"; o.cpu = 0.0177 + entrees * 1.2e-5)
  of "Hash Match (Union)": (o.phys = "Hash Match"; o.logi = "Union"; o.elem = "Hash"; o.cpu = 0.0177 + entrees * 1.2e-5)
  of "Hash Match (Left Anti Semi Join)", "Hash Match (Left Semi Join)": (o.phys = "Hash Match"; o.logi = n.op[12 .. ^2]; o.elem = "Hash"; o.cpu = 0.0177 + entrees * 1.5e-5)
  of "Stream Aggregate": (o.phys = "Stream Aggregate"; o.logi = "Aggregate"; o.elem = "StreamAggregate"; o.cpu = entrees * 5e-7)
  of "Concatenation": (o.phys = "Concatenation"; o.logi = "Concatenation"; o.elem = "Concat"; o.cpu = o.lignes * 1e-7)
  of "Filter": (o.phys = "Filter"; o.logi = "Filter"; o.elem = "Filter"; o.cpu = entrees * 4.8e-7)
  of "Sort": (o.phys = "Sort"; o.logi = (if n.haut != "": "TopN Sort" else: "Sort"); o.elem = (if n.haut != "": "TopSort" else: "Sort"); o.haut = ""; o.io = 0.0112613; o.cpu = 0.0001 + entrees * max(1.0, log2(entrees + 2)) * 1e-6)
  of "Window Aggregate": (o.phys = "Window Aggregate"; o.logi = "Window Aggregate"; o.elem = "WindowAggregate"; o.cpu = entrees * 2e-6)
  of "Apply": (o.phys = "Nested Loops"; o.logi = (if n.detail.startsWith("OUTER"): "Left Outer Join" else: "Inner Join"); o.elem = "NestedLoops"; o.cpu = o.lignes * 4.18e-6)
  of "Insertion", "Mise à jour", "Suppression", "Insertion (SELECT INTO)", "Copie en masse":
    let v = (if n.op == "Mise à jour": "Update" elif n.op == "Suppression": "Delete" else: "Insert")
    let clu = n.tbl != nil and n.tbl.ixs.anyIt(it.clustered)
    o.logi = v; o.phys = (if clu: "Clustered Index " else: "Table ") & v; o.elem = "Update"
    o.io = 0.01 + o.lignes * 0.00002; o.cpu = o.lignes * 1e-6
  of "Fonction table": (o.phys = "Table-valued function"; o.logi = o.phys; o.elem = "TableValuedFunction"; o.cpu = 1.157e-6)
  of "Lecture distante", "Requête distante": (o.phys = "Remote Query"; o.logi = o.phys; o.elem = "RemoteQuery"; o.cpu = 0.0033)
  of "CTE", "Vue", "Sous-requête": (if ent.len > 0: return avecSous(ent[0], sous, prof) else: (o.phys = "Constant Scan"; o.logi = o.phys; o.elem = "ConstantScan"))
  else:
    if n.tbl != nil:
      let pg = max(1, n.tbl.pages(n.tbl.live)).float
      let seek = "eek" in n.op or "invers" in n.op or "Lucene" in n.op
      if n.op == "Table Scan": (o.phys = "Table Scan"; o.elem = "TableScan")
      elif n.op.startsWith("Columnstore"): (o.phys = "Columnstore Index Scan"; o.elem = "IndexScan")
      elif seek: (o.phys = (if n.ixGroupe: "Clustered Index Seek" else: "Index Seek"); o.elem = "IndexScan")
      else: (o.phys = (if n.ixGroupe or n.ix == "": "Clustered Index Scan" else: "Index Scan"); o.elem = "IndexScan")
      o.logi = o.phys
      let lu = (if n.read > 0: n.read.float / o.exe elif seek: o.lignes else: n.tbl.live.float)
      o.io = 0.003125 + (if seek: max(0.0, n.tbl.pages(lu.int).float - 1) else: pg - 1) * 0.000740741
      o.cpu = 0.0001581 + max(0.0, lu - 1) * 1.1e-6
    else:
      if ent.len == 1: return avecSous(ent[0], sous, prof)
      o.phys = "Constant Scan"; o.logi = o.phys; o.elem = "ConstantScan"; o.cpu = 1.157e-6
  # le nombre d'entrées qu'attend l'élément
  if o.elem in ["Hash"] and o.logi != "Aggregate" and o.ent.len < 2: (while o.ent.len < 2: o.ent.add OpPlan(phys: "Constant Scan", logi: "Constant Scan", elem: "ConstantScan", exe: 1, lignes: 1, n: StatNode(op: "Constant Scan", execs: 1, est: -1)))
  if o.elem == "NestedLoops": (while o.ent.len < 2: o.ent.add OpPlan(phys: "Constant Scan", logi: "Constant Scan", elem: "ConstantScan", exe: 1, lignes: 1, n: StatNode(op: "Constant Scan", execs: 1, est: -1)))
  if o.elem in ["ComputeScalar", "Filter", "Sort", "TopSort", "StreamAggregate", "WindowAggregate"] and o.ent.len == 0: o.ent.add OpPlan(phys: "Constant Scan", logi: "Constant Scan", elem: "ConstantScan", exe: 1, lignes: 1, n: StatNode(op: "Constant Scan", execs: 1, est: -1))
  avecSous(o, sous, prof)
proc couter(o: OpPlan): float {.discardable.} =
  o.cout = o.io + o.cpu
  for y in o.ent: o.cout += y.couter
  o.cout
proc scalaire(t: string): string = "<ScalarOperator ScalarString=\"" & x(t) & "\"><Const ConstValue=\"" & x(t) & "\"/></ScalarOperator>"
proc objetPlan(n: StatNode, col = false): string =
  let t = n.tbl
  if t == nil: return ""
  let al = n.obj.split(" AS ")
  "<Object Database=\"" & x(crochets(t.baseDe)) & "\" Schema=\"" & x(crochets(t.schema)) & "\" Table=\"" & x(crochets(t.name)) & "\"" & (if n.ix != "": " Index=\"" & x(crochets(n.ix)) & "\"" else: "") & (if al.len > 1: " Alias=\"" & x(crochets(al[1])) & "\"" else: "") &
    " IndexKind=\"" & (if n.ix == "" and not t.ixs.anyIt(it.clustered): "Heap" elif n.ixGroupe or n.ix == "": "Clustered" else: "NonClustered") & "\" Storage=\"" & (if col: "ColumnStore" else: "RowStore") & "\"/>"
proc relOp(o: OpPlan, id: var int, reel: bool): string =
  let n = o.n
  if o.haut != "":
    # TOP : un opérateur de plus au-dessus
    let q = OpPlan(phys: "Top", logi: "Top", elem: "Top", n: StatNode(op: "Top", detail: o.haut, execs: 1, outp: n.haute, est: (if reel: -1.0 else: min(o.lignes, (try: parseFloat(o.haut) except ValueError: o.lignes))), cols: n.cols, large: n.large), ent: @[OpPlan()], exe: 1)
    q.ent[0][] = o[]
    q.ent[0].haut = ""
    q.lignes = (if q.n.est > 0: q.n.est else: q.n.outp.float)
    q.cout = o.cout
    return q.relOp(id, reel)
  let moi = id
  inc id
  result = "<RelOp NodeId=\"" & $moi & "\" PhysicalOp=\"" & o.phys & "\" LogicalOp=\"" & o.logi & "\" EstimateRows=\"" & nombrePlan(max(0.0, o.lignes)) & "\"" &
    (if n.tbl != nil and o.elem in ["IndexScan", "TableScan"]: " EstimatedRowsRead=\"" & nombrePlan(if reel: n.read.float / o.exe elif "eek" in o.phys: o.lignes else: n.tbl.live.float) & "\"" else: "") &
    " EstimateIO=\"" & nombrePlan(o.io) & "\" EstimateCPU=\"" & nombrePlan(o.cpu) & "\" AvgRowSize=\"" & $clamp(n.large, 9, 8060) & "\" EstimatedTotalSubtreeCost=\"" & nombrePlan(o.cout) & "\"" & (if n.tbl != nil and o.elem in ["IndexScan", "TableScan"]: " TableCardinality=\"" & $n.tbl.live & "\"" else: "") &
    " Parallel=\"" & (if n.par > 1: "true" else: "false") & "\" EstimateRebinds=\"0\" EstimateRewinds=\"0\" EstimatedExecutionMode=\"" & (if n.lots: "Batch" else: "Row") & "\">"
  result.add "<OutputList>" & n.cols.map(refCol).join & "</OutputList>"
  if reel: result.add "<RunTimeInformation><RunTimeCountersPerThread Thread=\"0\" ActualRows=\"" & $n.outp & "\"" & (if o.elem in ["IndexScan", "TableScan"]: " ActualRowsRead=\"" & $n.read & "\"" else: "") & " ActualEndOfScans=\"" & $max(1, n.execs) & "\" ActualExecutions=\"" & $max(1, n.execs) & "\" ActualExecutionMode=\"" & (if n.lots: "Batch" else: "Row") &
    "\" ActualElapsedms=\"" & $(n.ns div 1_000_000) & "\"" & (if o.elem in ["IndexScan", "TableScan"]: " ActualScans=\"" & $max(1, n.execs) & "\" ActualLogicalReads=\"" & $n.pages & "\" ActualPhysicalReads=\"" & $n.phys & "\" ActualReadAheads=\"0\"" else: "") & "/></RunTimeInformation>"
  let det = n.detail
  proc definis(l: seq[string]): string = "<DefinedValues>" & l.map(proc(c: string): string = "<DefinedValue>" & refCol(c) & "</DefinedValue>").join & "</DefinedValues>"
  let calcules = n.cols.filterIt('\2' notin it)
  template enfants(): string =
    var tous = ""
    for y in o.ent: tous.add y.relOp(id, reel)
    tous
  case o.elem
  of "IndexScan", "TableScan":
    var pr = det
    if pr.startsWith("[" & n.ix & "] "): pr = pr[n.ix.len + 3 .. ^1]
    pr = pr.strip
    if o.elem == "TableScan": result.add "<TableScan Ordered=\"false\" ForcedIndex=\"false\" NoExpandHint=\"false\" Storage=\"RowStore\">" & definis(n.cols) & objetPlan(n)
    else: result.add "<IndexScan Ordered=\"" & (if "eek" in o.phys: "true" else: "false") & "\"" & (if "eek" in o.phys: " ScanDirection=\"FORWARD\"" else: "") & " ForcedIndex=\"false\" ForceSeek=\"false\" ForceScan=\"false\" NoExpandHint=\"false\" Storage=\"" & (if o.phys.startsWith("Column"): "ColumnStore" else: "RowStore") & "\">" & definis(n.cols) & objetPlan(n, o.phys.startsWith("Column"))
    if pr != "": result.add "<Predicate>" & scalaire(pr) & "</Predicate>"
    result.add "</" & o.elem & ">"
  of "Hash":
    result.add "<Hash>" & definis(calcules)
    if o.logi == "Aggregate" and det.startsWith("GROUP BY "):
      result.add "<HashKeysBuild>" & det[9 .. ^1].split(" ; ")[0].split(", ").mapIt(refCol(it)).join & "</HashKeysBuild>"
    elif det != "": result.add "<ProbeResidual>" & scalaire((let p = det.split(" : ", 1); if p.len > 1: p[1].split(" ; ")[0] else: det)) & "</ProbeResidual>"
    result.add (block: enfants()) & "</Hash>"
  of "NestedLoops":
    let p = det.split(" : ", 1)
    result.add "<NestedLoops Optimized=\"false\">" & (if p.len > 1 and p[1] != "(produit cartésien)": "<Predicate>" & scalaire(p[1]) & "</Predicate>" else: "") & o.ent[0].relOp(id, reel) & o.ent[1].relOp(id, reel) & "</NestedLoops>"
  of "ComputeScalar":
    let l = (if det == "": @[] else: det.split(", "))
    result.add "<ComputeScalar><DefinedValues>"
    for i, c in calcules: result.add "<DefinedValue>" & refCol(c) & (if i < l.len: scalaire(l[i]) else: "") & "</DefinedValue>"
    result.add "</DefinedValues>" & (block: enfants()) & "</ComputeScalar>"
  of "Filter": result.add "<Filter StartupExpression=\"false\">" & (block: enfants()) & "<Predicate>" & scalaire(det) & "</Predicate></Filter>"
  of "Sort", "TopSort":
    result.add "<" & o.elem & " Distinct=\"false\"" & (if o.elem == "TopSort": " Rows=\"" & (try: $parseInt(n.haut) except ValueError: "0") & "\"" else: "") & "><OrderBy>"
    for c in det.split(" ; ")[0].split(", "): result.add "<OrderByColumn Ascending=\"" & (if c.endsWith(" DESC"): "false" else: "true") & "\">" & refCol((if c.endsWith(" DESC"): c[0 .. ^6] else: c)) & "</OrderByColumn>"
    result.add "</OrderBy>" & (block: enfants()) & "</" & o.elem & ">"
  of "Top": result.add "<Top RowCount=\"false\" IsPercent=\"" & (if det.endsWith("%"): "true" else: "false") & "\" WithTies=\"false\"><TopExpression>" & scalaire("(" & det & ")") & "</TopExpression>" & (block: enfants()) & "</Top>"
  of "StreamAggregate": result.add "<StreamAggregate>" & definis(calcules) & (block: enfants()) & "</StreamAggregate>"
  of "WindowAggregate": result.add "<WindowAggregate>" & definis(calcules) & (block: enfants()) & "</WindowAggregate>"
  of "Concat": result.add "<Concat>" & definis(n.cols) & (block: enfants()) & "</Concat>"
  of "ConstantScan": result.add "<ConstantScan/>"
  of "Update": result.add "<Update DMLRequestSort=\"false\">" & definis(@[]) & objetPlan(n) & (block: enfants()) & "</Update>"
  of "TableValuedFunction": result.add "<TableValuedFunction>" & definis(n.cols) & "<Object Table=\"" & x(crochets(n.obj)) & "\"/></TableValuedFunction>"
  of "RemoteQuery": result.add "<RemoteQuery RemoteQuery=\"" & x(if det != "": det else: n.obj) & "\"/>"
  else: discard
  result.add "</RelOp>"

type InstrPlan = object
  texte, genre: string
  haut: OpPlan
  ns, cpu: int64
  par: int
  conseils: seq[string]
proc racinePlan(nd: StatNode, der: StatNode): OpPlan =
  ## l'arbre d'une instruction : son écriture s'il y en a une, sinon ce qui produit ses lignes
  for k in nd.kids:
    if k.op in ["Insertion", "Mise à jour", "Suppression", "Insertion (SELECT INTO)", "Copie en masse"]:
      if k.ent.len == 0 and der != nil: k.ent = @[der]
      result = convertir(k)
  if result == nil and der != nil: result = convertir(der)
  if result != nil:
    result = avecSous(result, nd.kids.filterIt(it.op == "Sous-requête"), 0)
    result.couter
proc instrPlan(s: Sess, st: Stmt, nd, der: StatNode): InstrPlan =
  result.texte = (st.src[][st.pos ..< min(st.fin, st.src[].len)]).sansSecret.strip
  result.genre = (case st.k
    of sSelect: (if st.sel != nil and st.sel.into.len > 0: "SELECT INTO" else: "SELECT")
    of sInsert: "INSERT"
    of sUpdate: "UPDATE"
    of sDelete: "DELETE"
    of sMerge: "MERGE"
    of sExec, sExecStr: "EXECUTE PROC"
    else: stName(st))
  result.ns = nd.ns; result.cpu = nd.cpu
  result.haut = racinePlan(nd, der)
  var par = 0
  var conseils: seq[string]
  proc go(k: StatNode) =
    par = max(par, k.par)
    for t in k.tips: (if t.startsWith("INDEX|"): conseils.add t)
    for y in k.kids: go(y)
  go(nd)
  result.par = par; result.conseils = conseils
proc planXml(s: Sess, l: seq[InstrPlan], reel: bool): string =
  result = "<ShowPlanXML xmlns=\"" & NsPlan & "\" Version=\"1.564\" Build=\"16.0.1000.6\"><BatchSequence><Batch><Statements>"
  for i, p in l:
    let k = toHex(cast[uint64](hash(p.texte.toLowerAscii)))
    result.add "<StmtSimple StatementText=\"" & x(p.texte) & "\" StatementId=\"" & $(i + 1) & "\" StatementCompId=\"" & $(i + 1) & "\" StatementType=\"" & x(p.genre) & "\""
    if p.haut == nil: (result.add "/>"; continue)
    result.add " StatementSubTreeCost=\"" & nombrePlan(p.haut.cout) & "\" StatementEstRows=\"" & nombrePlan(max(0.0, p.haut.lignes)) & "\" StatementOptmLevel=\"FULL\" QueryHash=\"0x" & k & "\" QueryPlanHash=\"0x" & k & "\" CardinalityEstimationModelVersion=\"160\">"
    result.add "<StatementSetOptions QUOTED_IDENTIFIER=\"true\" ARITHABORT=\"true\" CONCAT_NULL_YIELDS_NULL=\"" & $(not s.concatNullOff) & "\" ANSI_NULLS=\"true\" ANSI_PADDING=\"true\" ANSI_WARNINGS=\"true\" NUMERIC_ROUNDABORT=\"false\"/>"
    result.add "<QueryPlan DegreeOfParallelism=\"" & $max(1, p.par) & "\" CachedPlanSize=\"16\" CompileTime=\"0\" CompileCPU=\"0\" CompileMemory=\"64\">"
    var vus: seq[string]
    for t in p.conseils:
      # index que les conseils proposeraient
      let q = t.split('|')
      if q.len < 5 or t in vus: continue
      vus.add t
      let nm = q[1].split('.')
      result.add (if vus.len == 1: "<MissingIndexes>" else: "") & "<MissingIndexGroup Impact=\"50\"><MissingIndex Database=\"" & x(crochets(s.db.name)) & "\" Schema=\"" & x(crochets(if nm.len > 1: nm[^2] else: "dbo")) & "\" Table=\"" & x(crochets(nm[^1])) & "\">"
      for (g, c) in [("EQUALITY", q[2]), ("INEQUALITY", q[3]), ("INCLUDE", q[4])]:
        if c != "":
          result.add "<ColumnGroup Usage=\"" & g & "\">"
          for y in c.split(','): (let t = s.findTbl(nm); result.add "<Column Name=\"" & x(crochets(y)) & "\" ColumnId=\"" & $(if t == nil: 1 else: t.colIdx(y) + 1) & "\"/>")
          result.add "</ColumnGroup>"
      result.add "</MissingIndex></MissingIndexGroup>"
    if vus.len > 0: result.add "</MissingIndexes>"
    if reel: result.add "<QueryTimeStats CpuTime=\"" & $(p.cpu div 1_000_000) & "\" ElapsedTime=\"" & $(p.ns div 1_000_000) & "\"/>"
    var id = 0
    result.add p.haut.relOp(id, reel) & "</QueryPlan></StmtSimple>"
  result.add "</Statements></Batch></BatchSequence></ShowPlanXML>"
proc argument(o: OpPlan): string =
  let n = o.n
  let d = n.detail
  case o.elem
  of "IndexScan", "TableScan":
    let al = n.obj.split(" AS ")
    "OBJECT:(" & [n.tbl.baseDe, n.tbl.schema, n.tbl.name].mapIt(crochets(it)).join(".") & (if n.ix != "": "." & crochets(n.ix) else: "") & (if al.len > 1: " AS " & crochets(al[1]) else: "") & ")" & (if d.strip != "": (if "eek" in o.phys: ", SEEK:(" else: ", WHERE:(") & d.strip & ")" & (if "eek" in o.phys: " ORDERED FORWARD" else: "") else: "")
  of "Hash": (if d.startsWith("GROUP BY "): "HASH:(" & d[9 .. ^1].split(" ; ")[0] & ")" elif d != "": "RESIDUAL:(" & (let p = d.split(" : ", 1); p[^1].split(" ; ")[0]) & ")" else: "")
  of "NestedLoops": (let p = d.split(" : ", 1); if p.len > 1: "WHERE:(" & p[1] & ")" else: "")
  of "Filter": "WHERE:(" & d & ")"
  of "Sort", "TopSort": (if o.elem == "TopSort": "TOP " & n.haut & ", " else: "") & "ORDER BY:(" & d.split(" ; ")[0].split(", ").mapIt(if it.endsWith(" DESC"): it else: it & " ASC").join(", ") & ")"
  of "Top": "TOP EXPRESSION:((" & d & "))"
  of "ComputeScalar", "StreamAggregate", "WindowAggregate": (if d == "": "" else: "DEFINE:(" & d & ")")
  of "Update": (if n.tbl == nil: "" else: "OBJECT:(" & [n.tbl.baseDe, n.tbl.schema, n.tbl.name].mapIt(crochets(it)).join(".") & ")")
  else: n.obj
proc planRel(s: Sess, l: seq[InstrPlan], forme: char, reel = false): Rel =
  ## 'T' : SHOWPLAN_TEXT ; 'A' : SHOWPLAN_ALL ; reel : STATISTICS PROFILE, précédé des lignes et des exécutions
  result = (if forme == 'T': mkRel("StmtText x") else: mkRel((if reel: "Rows B;Executes B;" else: "") & "StmtText x;StmtId i;NodeId i;Parent i?;PhysicalOp n?;LogicalOp n?;Argument x?;DefinedValues x?;EstimateRows f?;EstimateIO f?;EstimateCPU f?;AvgRowSize i?;TotalSubtreeCost f?;OutputList x?;Warnings n?;Type n?;Parallel b?;EstimateExecutions f?"))
  let r = result
  var id = 0
  for i, p in l:
    inc id
    let me = id
    if forme == 'A': r.rows.add (if reel: @[iv(if p.haut == nil: 0 else: p.haut.n.outp), iv(1)] else: @[]) & @[sv(p.texte), iv(i + 1), iv(me), iv(0), Null, Null, Null, Null, (if p.haut == nil: Null else: fv(p.haut.lignes)), Null, Null, Null, (if p.haut == nil: Null else: fv(p.haut.cout)), Null, Null, sv(p.genre), bv(false), Null]
    proc go(o0: OpPlan, par, niv: int) =
      var o = o0
      inc id
      let moi = id
      if o.haut != "":
        let q = OpPlan(phys: "Top", logi: "Top", elem: "Top", n: StatNode(op: "Top", detail: o.haut, execs: 1, outp: o.n.haute, est: o.lignes, cols: o.n.cols, large: o.n.large), exe: 1, lignes: (if reel: o.n.haute.float else: o.lignes), cout: o.cout)
        let y = OpPlan()
        y[] = o[]
        y.haut = ""
        q.ent = @[y]
        o = q
      let a = o.argument
      let t = repeat("  ", niv) & "|--" & o.phys & "(" & (if o.logi != o.phys: o.logi & (if a != "": ", " else: "") else: "") & a & ")"
      if forme == 'T': r.rows.add @[sv(t)]
      else: r.rows.add (if reel: @[iv(o.n.outp), iv(o.exe.int)] else: @[]) & @[sv(t), iv(i + 1), iv(moi), iv(par), sv(o.phys), sv(o.logi), sN(a), sN(o.n.cols.filterIt('\2' notin it).mapIt("[" & it & "]").join(", ")), fv(o.lignes), fv(o.io), fv(o.cpu), iv(clamp(o.n.large, 9, 8060)), fv(o.cout), sN(o.n.cols.map(nomCol).join(", ")), Null, sv("PLAN_ROW"), bv(o.n.par > 1), fv(o.exe)]
      for y in o.ent: go(y, moi, niv + 1)
    if p.haut != nil: go(p.haut, me, 1)
proc relXml(txt: string): Rel =
  result = relOf(@[RCol(name: "Microsoft SQL Server 2005 XML Showplan", typ: ty(tXml), nullable: true)])
  result.rows.add @[sv(txt)]

# ---------------------------------------------------------------- plan sans exécution
proc estimer(s: Sess, st: Stmt, l: var seq[InstrPlan]) =
  ## l'instruction est analysée comme pour l'exécuter, mais aucune table n'est lue en entier et rien n'est modifié
  case st.k
  of sBlock, sTry: (for x in st.body: s.estimer(x, l)); (for x in st.els: s.estimer(x, l)); return
  of sIf, sWhile:
    l.add InstrPlan(texte: st.src[][st.pos ..< min(st.e.fin, st.src[].len)].strip, genre: "COND")
    for x in st.body: s.estimer(x, l)
    for x in st.els: s.estimer(x, l)
    return
  of sDeclare:
    # la valeur d'une variable oriente les estimations
    discard s.runOne(st)
    return
  of sSetOpt: return
  of sSelect, sInsert, sUpdate, sDelete, sMerge: discard
  else:
    l.add InstrPlan(texte: st.src[][st.pos ..< min(st.fin, st.src[].len)].sansSecret.strip, genre: stName(st)); return
  let nd = StatNode(op: stName(st), execs: 1, est: -1)
  let (n0, r0, on0) = (s.node, s.root, s.statsOn)
  s.root = nd; s.node = nd; s.statsOn = true; s.estime = true; inc s.dry
  s.dernierNd = nil
  try:
    let valeurs = (if st.k == sInsert and st.sel != nil and st.sel.setop == "" and st.sel.frm.len == 1 and st.sel.frm[0].k == tsValues: st.sel.frm[0].rows.len else: 0)
    if st.sel != nil and valeurs == 0 and not (st.k == sInsert and st.flag): discard s.execSelect(st.sel, nil, newCtx(s))
    if st.k in {sInsert, sUpdate, sDelete, sMerge}:
      let nm = (if st.tgt != nil: st.tgt.parts else: @[])
      var cible = nm
      if st.k in {sUpdate, sDelete}:
        # UPDATE alias … FROM table alias : la cible est cherchée parmi les sources
        proc voir(x: Src) = (if x != nil: ((if x.k == tsName and nm.len == 1 and ciEq(x.alias, nm[0]): cible = x.parts); voir(x.l); voir(x.r)))
        for x in st.frm: voir(x)
      if st.k != sInsert and st.tgt != nil:
        discard s.execSelect(Select(items: @[SelItem(e: Expr(k: ekStar))], frm: (if st.k == sMerge: @[st.tgt] & st.frm elif st.frm.len > 0: st.frm else: @[st.tgt]), where: st.where, src: st.src, pos: st.pos), nil, newCtx(s))
      let t = (if cible.len == 0: nil elif st.tgt.k == tsVar: s.findVar(cible[0]).tbl else: s.findTbl(cible))
      if t == nil and (cible.len == 0 or s.findObj(cible) == nil): raise err(208, "Invalid object name '" & cible.join(".") & "'.")
      let der = s.dernierNd
      nd.kids.add StatNode(op: (if st.k == sUpdate or st.k == sMerge: "Mise à jour" elif st.k == sDelete: "Suppression" else: "Insertion"), obj: (if t == nil: "" else: t.fullName), tbl: t, execs: 1, est: (if der != nil: der.est else: max(1, valeurs).float), ent: (if der != nil: @[der] else: @[]))
    l.add s.instrPlan(st, nd, s.dernierNd)
  finally:
    dec s.dry; s.estime = false; s.root = r0; s.node = n0; s.statsOn = on0
proc rendrePlan(s: Sess, l: seq[InstrPlan]) =
  if l.len == 0: return
  let so = s.statsOn
  s.statsOn = false
  case s.planMontre
  of 'X': s.sendRel(relXml(s.planXml(l, false)))
  of 'T':
    # d'abord le texte des instructions, puis leurs opérateurs
    for p in l:
      let r = mkRel("StmtText x")
      r.rows.add @[sv(p.texte)]
      s.sendRel(r)
      if p.haut != nil: s.sendRel(s.planRel(@[p], 'T'))
  of 'A': s.sendRel(s.planRel(l, 'A'))
  else: discard
  s.statsOn = so
proc montrerPlan(s: Sess, l: seq[Stmt]) =
  ## SET SHOWPLAN_… ON : le lot entier est montré au lieu d'être exécuté
  var p: seq[InstrPlan]
  for x in l: s.estimer(x, p)
  s.rendrePlan(p)
proc planReel(s: Sess, st: Stmt, nd: StatNode) =
  ## SET STATISTICS XML | PROFILE ON : après l'instruction, son plan et ses vrais volumes
  if st.k notin {sSelect, sInsert, sUpdate, sDelete, sMerge} or s.dernierNd == nil and nd.kids.len == 0: return
  let p = s.instrPlan(st, nd, s.dernierNd)
  if p.haut == nil: return
  let so = s.statsOn
  s.statsOn = false
  s.sendRel(if s.planVrai == 'X': relXml(s.planXml(@[p], true)) else: s.planRel(@[p], 'A', true))
  s.statsOn = so
proc planDeTexte(s: Sess, texte: string, base: string): Value =
  ## sys.dm_exec_query_plan : le plan qu'aurait aujourd'hui une requête déjà vue
  let db0 = s.db
  let fr = s.frame
  try:
    let d = findDb(base)
    if d != nil: s.db = d
    s.frame = s.newFrame(nil, "", nil)
    var p: seq[InstrPlan]
    let l = parseBatch(texte)
    s.hoist(l)
    for x in l: s.estimer(x, p)
    if p.len > 0: return sv(s.planXml(p, false))
  except SqlErr, Defect: discard
  finally: (s.db = db0; s.frame = fr)
  Null
