# argv

The command-line parser of the tagline executables (`tagline serve`,
`tagline lns …`, `tagline lorawan …`, `tagline-lns-join`). It is the subset of OCaml's
Cmdliner that those commands use, with the same rules, error wording, exit
codes and plain help pages.

```sh
cd argv
zig build test
```

Describe a command tree with `Command` and `Opt`, then:

- `parse(arena, &root, args)` resolves the command and returns `.help`,
  `.usage` (with the message) or `.run` with the option `Matches`;
- `parseEnv(arena, &root, args, env)` does the same with an environment
  (`Env.fromMap`): an absent option with `Opt.env` falls back to its
  variable, and `Matches.envValue` reads variables that have no option,
  such as secrets (list them in `Command.envs` for the ENVIRONMENT section);
- `Matches.single`, `Matches.all` and `Matches.flagCount` convert the
  options of the resolved command;
- `writeHelp` and `writeUsageError` print the help page and the usage error;
  exit with `exit_ok`, `exit_usage` (124) or `exit_internal` (125).

The package depends only on `std` and does no I/O itself.
