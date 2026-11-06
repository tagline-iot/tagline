# ADR-0001: Keep project knowledge in Markdown under docs/

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Accepted  
**Date:** 2026-11-06  

## Context

Coding agents start every session without memory. What one session learns (a
gotcha, a decision, the state of a plan) is lost unless it is written down
where the next session will read it. Chat history and tool-specific memory
are private to one tool and one person; the repository is shared.

## Decision

Project knowledge that cannot be derived from the code lives as Markdown under
`docs/`, in version control, in the layout `docs/README.md` describes.
Agents read the index first, search before opening files, and write what they
learn back as a memory note, an ADR, or a plan update. `dokku check` keeps the
links, the navigation, and the indexes true.

Out of scope: copying what the code or `git log` already says, and storing
secrets.

## Consequences

- A new session starts from `docs/README.md` and the memory index, not from scratch.
- Documents are reviewed in pull requests like code.
- Notes go stale unless someone deletes them; `dokku check` flags broken links,
  not wrong facts, so an agent that finds a wrong note fixes or forgets it.
