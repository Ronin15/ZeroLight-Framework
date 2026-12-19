---
name: zig-workflows
description: >-
  ZeroLight-Framework (Zig 0.17, SDL3, SDL_GPU) specialist routing: design, implement,
  debug, PR/diff review, and multi-phase review passes. Use when the user asks for
  zig-design-specialist, zig-specialist, zig-debug-specialist, or zig-review-specialist;
  when zig build, zig test, or shader compile fails; when reviewing a PR or branch diff;
  when planning ECS, DataSystem, SimulationPipeline, pathfinding, collision, AI, or
  threading changes; or when assessing emergent-gameplay architecture readiness.
  Slash: /zig-workflows.
---

# Zig Workflows

Rules, spawn, and the parent check: `AGENTS.md`. Agents: `.cursor/agents/`.
Presets: [references/module-presets.md](references/module-presets.md).
This file only routes.

## Route

Inline when all are true: one or two files, no design question, and the
user did not ask for a specialist.

| Signal | Route |
|--------|--------|
| A new slice item, an open how, or an open choice | Design, then implement |
| A stated local fix on the landing under review | Implement |
| A command failed | Debug |
| The landing's code is ready | Review, the same turn |
| The slice's programming is done | Docs |
| Pathfinder / best-practices / deep-correctness / architecture | That skill |

When unsure, design. Review a substantive diff. Debug a failing command.

## Multi-phase

Load `/pathfinder-review`, `/architecture-assessment`,
`/zig-best-practices-review`, or `/zig-deep-correctness-review`.
