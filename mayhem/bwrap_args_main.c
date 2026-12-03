/*
 * File-input driver for bwrap's own command line (AFL / Mayhem `@@` target).
 *
 * bwrap reads untrusted option lists through `--args FD`: a NUL-separated argument file that
 * parse_args_recurse() parses exactly like argv. This driver opens the fuzz input and runs bwrap's
 * real main() (bubblewrap.c compiled with -Dmain=bwrap_main) as
 *
 *     bwrap --args <fd-of-input> /bin/true
 *
 * so every option, its numeric/permission/size/capability parsing and the post-parse consistency
 * checks in main() see attacker-controlled data, while the command bwrap would run stays fixed.
 * Non-option words in an args file end option parsing inside the file, so the input cannot
 * replace /bin/true. bwrap die()s (exit 1) on invalid options: that is normal rejection, not a bug.
 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int bwrap_main (int argc, char **argv);

int
main (int argc, char **argv)
{
  char fdbuf[16];
  int fd;

  if (argc != 2)
    {
      fprintf (stderr, "usage: %s ARGS-FILE\n", argv[0]);
      return 2;
    }

  fd = open (argv[1], O_RDONLY | O_CLOEXEC);
  if (fd < 0)
    {
      perror (argv[1]);
      return 2;
    }

  snprintf (fdbuf, sizeof fdbuf, "%d", fd);
  {
    char *bwrap_argv[] = { (char *) "bwrap", (char *) "--args", fdbuf, (char *) "/bin/true", NULL };
    return bwrap_main (4, bwrap_argv);
  }
}
