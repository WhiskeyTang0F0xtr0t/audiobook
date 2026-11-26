---
disclosure-default: ai-generated
models-used:
  - claude-sonnet
providers:
  - Anthropic
scope: |
  book_builder.sh: the live dashboard UI and the parallel --jobs / job-control
  code (introduced in v4.0) were largely written by Claude Sonnet, from my
  prompts, and reviewed and tested by me. The v4.1 fixes were AI-assisted.
  The rest of the script is hand-written. The exact Sonnet version was not
  recorded.
  Versions before v4.0 (see Archive/) were written without AI involvement.
  README and documentation are human-written.
last-updated: 2026-11-26
---

# AI Disclosure

This repository follows the [ai-disclosure convention](https://github.com/ggfevans/ai-disclosure).

See the `SPDX-AI-Disclosure:` header in `book_builder.sh` for the file-level declaration.

Future AI-assisted commits name the model and version in a `Co-Authored-By:` trailer.
