# Memory

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md)
<!-- docs-nav:end -->

Short notes that carry what one session learned to the next: a gotcha, a
user's preference, the state of a piece of work, a pointer to something outside
the repository. Each note is one topic with a one-line description, so this
index is enough to decide which notes to open.

Add one with `dokku memory add "Title" --type gotcha --description "..."`.
Search all documents with `dokku search <words>`.

## What to record

- **gotcha**: something that fails or surprises, and what to do instead.
- **feedback**: how the user wants work done, and why, from corrections or confirmations.
- **status**: where a piece of ongoing work stands that is not in a plan.
- **reference**: where to find something outside the repository.
- **context**: a fact about the project's goals or constraints that the code cannot show.

## What not to record

- What the code, `git log`, or another document already says: link to it.
- Task-local detail that ends with the task.
- Secrets, tokens, or personal data. `dokku check` fails on anything that looks like one.

Update a note rather than adding a duplicate, and forget a note that turns out
to be wrong (`dokku memory forget <name>`).

## Notes

<!-- memory-index:start -->
<!-- memory-index:end -->
