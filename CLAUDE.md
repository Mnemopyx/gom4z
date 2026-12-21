# gom4z: notes for working sessions

gom4z is the Graven Object Model: a run-time type table, single-inheritance classes, references, serialization, identity, transactions, reactivity, units, functions and reflection for Zig. MIT licence. The design is in [docs/design.md](docs/design.md), kept in step with the GOM design doc (https://claude.ai/artifact/DfnVxjfSr7XRS8ad6DnWWL).

## Working with Mnemopyx

- **Always "Mnemopyx":** refer to the owner as Mnemopyx in code, comments, docs, commit messages, pull requests, issues and every other repository text. Never use any other name for them, including the name their Claude account shows.
- When a tool adds a line naming the requester (for example "Requested by …" in a pull request body), edit it to say Mnemopyx.
- Never put model identifiers in files.

## Building and checking

Zig 0.17.0 (`zig` on the path in cloud sessions).

```sh
zig build test        # all tests; "failed command" lines come from warning logs, the exit status is what counts
zig test src/root.zig # the same, run directly
```

## Git

- Work on `main` (the default branch). Graven and zparades depend on gom4z by commit; they move to a new commit at stable points, not after every change.
- Never force-push. If someone pushed first, merge their work in.
