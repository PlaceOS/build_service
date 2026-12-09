// Minimal `uname` for the scratch runtime image.
//
// Crystal macros in driver dependencies run `{{ system("uname") }}` at compile
// time, so the image needs a `uname` binary. Using this instead of busybox or
// coreutils avoids shipping a multi-call binary full of other tools.
//
// Supports the flags used in practice: -s (default), -n, -r, -v, -m, -a.
#include <stdio.h>
#include <string.h>
#include <sys/utsname.h>

int main(int argc, char **argv) {
  struct utsname u;
  if (uname(&u) != 0) {
    perror("uname");
    return 1;
  }

  int s = 0, n = 0, r = 0, v = 0, m = 0;
  for (int i = 1; i < argc; i++) {
    const char *arg = argv[i];
    if (arg[0] != '-' || arg[1] == '\0') goto usage;
    for (const char *c = arg + 1; *c; c++) {
      switch (*c) {
        case 'a': s = n = r = v = m = 1; break;
        case 's': s = 1; break;
        case 'n': n = 1; break;
        case 'r': r = 1; break;
        case 'v': v = 1; break;
        case 'm': case 'p': case 'i': m = 1; break;
        case 'o': s = 1; break;
        default: goto usage;
      }
    }
  }
  if (!(s || n || r || v || m)) s = 1;

  const char *fields[5];
  int count = 0;
  if (s) fields[count++] = u.sysname;
  if (n) fields[count++] = u.nodename;
  if (r) fields[count++] = u.release;
  if (v) fields[count++] = u.version;
  if (m) fields[count++] = u.machine;
  for (int i = 0; i < count; i++) {
    fputs(fields[i], stdout);
    fputc(i + 1 < count ? ' ' : '\n', stdout);
  }
  return 0;

usage:
  fprintf(stderr, "usage: uname [-asnrvm]\n");
  return 1;
}
