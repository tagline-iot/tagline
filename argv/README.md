# argv

The command-line parser of the tagline executables (`tagline lns …`,
`tagline lorawan …`, `tagline-lns-join`). It is the subset of OCaml's
Cmdliner that those commands use, with the same rules, error wording, exit
codes and plain help pages.

```sh
cd argv
zig build test
```

Describe a command tree with `Command` and `Opt`, then:

- `parse(arena, &root, args)` resolves the command and returns `.help`,
  `.usage` (with the message) or `.run` with the option `Matches`;
- `Matches.single`, `Matches.all` and `Matches.flagCount` convert the
  options of the resolved command;
- `writeHelp` and `writeUsageError` print the help page and the usage error;
  exit with `exit_ok`, `exit_usage` (124) or `exit_internal` (125).

The package depends only on `std` and does no I/O itself.
