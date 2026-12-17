# tagline documentation

<!-- docs-nav:start -->
[Docs](README.md) · [All contents](CONTENTS.md)
<!-- docs-nav:end -->

This folder is the project's memory. Humans and coding agents read it to learn
what the code cannot say: why things are the way they are, how to do the
recurring tasks, where the work stands, and what went wrong before.

## Choose a task

| I want to… | Start with |
| --- | --- |
| Understand how the system fits together | [architecture](architecture/README.md) |
| Know why something was decided | [decision records](adr/README.md) |
| Do a recurring task (run, test, release, debug) | [guides](guides/README.md) |
| Look up a command, setting, API, or format | [reference](reference/README.md) |
| See what is in flight and what is next | [plans](plans/README.md) |
| Recall a gotcha, a preference, or a fact from earlier work | [memory](memory/README.md) |
| Implement the shared storage decision slice by slice | [implementation queue](implementation/SLICES.md) |
| Plan the Pigeon LNS Zig rewrite (superseded by ADR-0017) | [Z0–Z8 rewrite queue](implementation/planning/pigeon-lns-zig-rewrite-adoption/SLICES.md) |
| Read the Pigeon rewrite planning package | [planning index](implementation/planning/pigeon-lns-zig-rewrite-adoption/README.md) |
| Port the OCaml LNS (`tagline-lns`) into this project | [LNS port rulebook](lns-port/PORTING.md) |

## Layout

Each document answers one kind of question, so a reader knows where to look
and a writer knows where to put it. The split follows [Diátaxis](https://diataxis.fr)
(explanation, how-to, reference), plus decisions, plans, and memory.

| Folder | Holds | Written as |
| --- | --- | --- |
| `architecture/` | How and why the system is shaped as it is | Explanation: concepts, boundaries, trade-offs |
| `adr/` | One numbered record per significant decision | Immutable: a new record supersedes an old one |
| `guides/` | Steps to reach a goal | How-to: numbered steps, no theory |
| `reference/` | Facts to look up | Dry and complete: tables, schemas, flags |
| `plans/` | Work in flight: roadmap, status, slices | Dated and revised: status words, not prose |
| `memory/` | Short notes for the next session | One topic per note, with a one-line description |

## Working with these documents

- **Start here.** Read this page and the [memory index](memory/README.md), then open only the notes and documents the task needs.
- **Search before you read.** `dokku search <words>` (or the `docs_search` tool) returns matching sections, so a whole folder never has to be read.
- **Write back what you learn.** A gotcha or a user preference becomes a memory note (`dokku memory add`). A decision becomes an ADR (`dokku adr new`). Progress goes in [plans](plans/README.md). Do not record what the code or `git log` already shows, and never record secrets.
- **Keep one source of truth.** Link to the document that owns a fact instead of repeating it. Fix or forget a note you find to be wrong.
- **Check before you finish.** `dokku check` validates links, navigation, indexes, and notes; `dokku nav` rebuilds the generated parts.

The [complete contents](CONTENTS.md) lists every document. It is generated.
