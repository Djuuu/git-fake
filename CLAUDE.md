# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Read the docs first

**[DESIGN.md](DESIGN.md)** carries the purpose, the architecture, every design decision and its rationale,
the house style, and the non-obvious hazards
(`$RANDOM` in subshells breaking `--seed`, `shift 2` looping forever, completion value lists corrupting typed input).
Read it before touching `git-fake` — most "why is it done this way" questions are answered there,
and this file deliberately does not repeat it.

When a change alters a design decision, update DESIGN.md in the same pass.

## Verification

Every change should keep all of these passing:

```bash
bash -n git-fake && bash -n git-fake-completion.bash
shellcheck git-fake git-fake-completion.bash

git submodule update --init                    # once: bats-support, bats-assert
bats test/git-fake.bats
bats test/git-fake.bats --filter 'Topology'    # single test or group
```

Never freeze a generated message, branch name or SHA into an assertion — see DESIGN.md § Testing
for the standard new tests have to meet.
