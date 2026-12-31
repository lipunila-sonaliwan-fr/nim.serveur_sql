# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Boîte noire : quand le programme tombe (accès interdit, pile épuisée, tas abîmé, exception perdue dans un fil), ce fil
## note dans arret.log la date, la cause, la requête en cours et la suite des appels, puis laisse le programme finir.
## Le code qui écrit n'alloue rien : au moment où il sert, la mémoire peut être abîmée.
when defined(linux): {.localPassC: "-D_GNU_SOURCE".}
when defined(windows):
  {.localPassC: "-D_WIN32_WINNT=0x0601".}
  {.emit: """/*INCLUDESECTION*/
#include <windows.h>
#include <stdio.h>
#include <string.h>
""".}
else:
  {.emit: """/*INCLUDESECTION*/
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <fcntl.h>
#include <unistd.h>
#include <dlfcn.h>
#if defined(__GLIBC__) || defined(__APPLE__)
#include <execinfo.h>
#define PILE_LUE 1
#endif
""".}
{.emit: """/*VARSECTION*/
static char bn_chemin[1200], bn_version[40];
static volatile int bn_fait = 0;
static __thread char bn_requete[4100];
static __thread int bn_long = 0;
static void bn_noter(const char* s, int n) { bn_long = 0; if (n > 4096) n = 4096; if (n > 0) memcpy(bn_requete, s, n); bn_long = n; }
#ifdef _WIN32
static void bn_ecrire(const char* cause, void* ou) {
  static char b[9000]; void* p[60]; DWORD fait; int n, i, k; SYSTEMTIME t; HMODULE m; char nom[MAX_PATH];
  if (InterlockedExchange((volatile LONG*)&bn_fait, 1)) return;
  GetLocalTime(&t);
  n = sprintf(b, "=== %04d-%02d-%02d %02d:%02d:%02d  version %s\r\ncause : %s\r\n", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, bn_version, cause);
  k = ou == NULL ? 0 : 1; if (k) p[0] = ou;
  k += RtlCaptureStackBackTrace(0, 60 - k, p + k, NULL);
  n += sprintf(b + n, "appels :");
  for (i = 0; i < k; i++) {
    m = NULL; nom[0] = 0;
    if (GetModuleHandleExA(6, (LPCSTR)p[i], &m)) GetModuleFileNameA(m, nom, MAX_PATH);
    { char* f = strrchr(nom, '\\'); n += sprintf(b + n, " %.40s+%llx", f ? f + 1 : "?", (unsigned long long)((char*)p[i] - (char*)m)); }
  }
  n += sprintf(b + n, "\r\nrequete : ");
  { HANDLE h; WCHAR w[1200]; MultiByteToWideChar(CP_UTF8, 0, bn_chemin, -1, w, 1200);
    h = CreateFileW(w, FILE_APPEND_DATA, FILE_SHARE_READ, NULL, OPEN_ALWAYS, 0, NULL);
    if (h != INVALID_HANDLE_VALUE) { WriteFile(h, b, n, &fait, NULL); WriteFile(h, bn_requete, bn_long, &fait, NULL); WriteFile(h, "\r\n\r\n", 4, &fait, NULL); FlushFileBuffers(h); CloseHandle(h); } }
  { HANDLE e = GetStdHandle(STD_ERROR_HANDLE); WriteFile(e, b, n, &fait, NULL); WriteFile(e, bn_requete, bn_long, &fait, NULL); WriteFile(e, "\r\n", 2, &fait, NULL); }
}
static LONG CALLBACK bn_veille(EXCEPTION_POINTERS* x) {
  DWORD c = x->ExceptionRecord->ExceptionCode; char b[80];
  if (c == 0xC0000005 || c == 0xC00000FD || c == 0xC0000374 || c == 0xC000001D || c == 0xC0000094 || c == 0xC0000409 || c == 0xC0000006) {
    sprintf(b, "exception Windows %08lX%s", (unsigned long)c, c == 0xC00000FD ? ", pile epuisee" : c == 0xC0000005 ? ", acces interdit" : c == 0xC0000374 ? ", tas abime" : "");
    bn_ecrire(b, x->ExceptionRecord->ExceptionAddress);
  }
  return EXCEPTION_CONTINUE_SEARCH;
}
static void bn_fil(void) { ULONG g = 65536; SetThreadStackGuarantee(&g); }
static void bn_installer(void) { AddVectoredExceptionHandler(0, bn_veille); bn_fil(); }
#else
static void bn_ecrire(const char* cause, void* ou) {
  static char b[9000]; int n, f, i, k = 0; time_t s = time(NULL); struct tm t; ssize_t r;
  if (__sync_lock_test_and_set(&bn_fait, 1)) return;
  localtime_r(&s, &t);
  n = snprintf(b, 2000, "=== %04d-%02d-%02d %02d:%02d:%02d  version %s\ncause : %s\nappels :", t.tm_year + 1900, t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec, bn_version, cause);
#ifdef PILE_LUE
  { void* p[60]; Dl_info d; k = backtrace(p, 60);
    for (i = 0; i < k; i++) {
      if (dladdr(p[i], &d) && d.dli_fname) { const char* q = strrchr(d.dli_fname, '/'); n += snprintf(b + n, 90, " %.40s+%lx", q ? q + 1 : d.dli_fname, (unsigned long)((char*)p[i] - (char*)d.dli_fbase)); }
      else n += snprintf(b + n, 40, " ?+%lx", (unsigned long)p[i]);
    } }
#endif
  n += snprintf(b + n, 40, "\nrequete : ");
  f = open(bn_chemin, O_WRONLY | O_CREAT | O_APPEND, 0600);
  if (f >= 0) { r = write(f, b, n); r = write(f, bn_requete, bn_long); r = write(f, "\n\n", 2); fsync(f); close(f); }
  r = write(2, b, n); r = write(2, bn_requete, bn_long); r = write(2, "\n", 1); (void)r; (void)ou;
}
static void bn_signal(int g, siginfo_t* i, void* c) {
  char b[80];
  snprintf(b, 80, "signal %d%s", g, g == SIGSEGV || g == SIGBUS ? ", acces interdit ou pile epuisee" : g == SIGABRT ? ", abandon" : "");
  bn_ecrire(b, NULL);
  signal(g, SIG_DFL); raise(g); (void)i; (void)c;
}
static void bn_fil(void) {       /* une pile à part : la pile épuisée ne pourrait plus rien porter */
  stack_t p; memset(&p, 0, sizeof p); p.ss_size = 65536; p.ss_sp = malloc(p.ss_size); if (p.ss_sp) sigaltstack(&p, NULL);
}
static void bn_fil_fin(void) {
  stack_t p, v; memset(&p, 0, sizeof p); p.ss_flags = SS_DISABLE; p.ss_size = 65536; if (sigaltstack(&p, &v) == 0 && !(v.ss_flags & SS_DISABLE)) free(v.ss_sp);
}
static void bn_installer(void) {
  struct sigaction a; int g[5] = {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE}, i;
#ifdef PILE_LUE
  { void* p[2]; backtrace(p, 2); }       /* charge d'avance ce que le premier appel alloue */
#endif
  memset(&a, 0, sizeof a); a.sa_sigaction = bn_signal; a.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER; sigemptyset(&a.sa_mask);
  for (i = 0; i < 5; i++) sigaction(g[i], &a, NULL);
  bn_fil();
}
#endif
""".}
proc bnNoter(s: cstring, n: cint) {.importc: "bn_noter", nodecl.}
proc bnEcrire(cause: cstring, ou: pointer) {.importc: "bn_ecrire", nodecl.}
proc bnFil() {.importc: "bn_fil", nodecl.}
proc bnInstaller() {.importc: "bn_installer", nodecl.}
when not defined(windows):
  proc bnFin() {.importc: "bn_fil_fin", nodecl.}
proc enCours*(q: string) =
  ## la requête que ce fil exécute ; celles qui portent un secret ne sont pas gardées
  let n = min(q.len, 4096)
  const mots = ["password", "passphrase", "secret"]
  for i in 0 ..< n:
    if q[i] in {'p', 'P', 's', 'S'}:
      for m in mots:
        if i + m.len <= n:
          var k = 0
          while k < m.len and (q[i + k].ord or 32) == m[k].ord: inc k
          if k == m.len: (bnNoter("(porte un secret : non notee)", 29); return)
  bnNoter(cstring(q), cint(n))
proc proteger*() = bnFil()                                              ## à appeler au début de chaque fil
proc delier*() = (when not defined(windows): bnFin())                   ## et à sa fin
proc noterArret*(cause: string) = bnEcrire(cstring(cause[0 ..< min(cause.len, 1500)]), nil)
proc noterFaute*(cause: string) =
  ## une erreur imprévue que le programme surmonte : notée de même, sans fermer la boîte
  noterArret(cause)
  {.emit: "bn_fait = 0;".}
proc surveiller*(chemin, version: string) =
  ## à appeler une fois, au démarrage
  let (c, v) = (chemin[0 ..< min(chemin.len, 1190)], version[0 ..< min(version.len, 39)])
  {.emit: ["strcpy(bn_chemin, ", cstring(c), "); strcpy(bn_version, ", cstring(v), ");"].}
  bnInstaller()
  onUnhandledException = proc(m: string) {.nimcall, gcsafe, raises: [].} =
    try: noterArret("exception non rattrapee : " & m) except CatchableError: discard
    try: stderr.writeLine m except CatchableError: discard
