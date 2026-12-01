# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Blue-to-cyan StudyQuest app icon and standalone transparent logo mark.
- GPL-3.0 license.
- README in English and Simplified Chinese.
- Contributing guide and changelog.
- Native macOS app with a 10-stage roadmap, stage detail, and answering screens.
- Spaced-repetition review for flashcards and missed questions.
- Assignments, weekly quizzes, and stage exams with a pass line, cooldown, and stage unlock.
- XP, levels, study streaks, and a progress/growth page.
- Mock interviews.
- AI grading and generation through OpenAI-compatible or Anthropic providers, with API keys kept in the Keychain.
- Built-in MCP server (`studyquest-mcp`) for reading progress, creating cards, problems, assignments, and exams, and submitting grades.
- Database export and restore from Settings.
- One-click MCP connect for Claude Code, Codex, and DeepSeek Harness from Settings.
- Provider editor: pick the model from a dropdown filled from the provider's model list, or type it in.
- Terminal problems: answer in a real zsh embedded in the answer page, sandboxed to a per-problem workspace (no writes elsewhere, no network). On submit, check commands grade the actual result automatically, without AI. Stage 0 gets four seeded terminal and Git problems; MCP `create_problems` accepts `kind: "terminal"` and verifies the reference answer in the sandbox before saving.

### Changed

- Today, stage detail, exams, and growth pages now widen with the window (up to 1000 pt) instead of staying at a fixed 600 pt column.
- Settings: the MCP section no longer shows the `studyquest-mcp` path or the per-client command hints.
- Terminal problems: a "Reopen terminal" button starts a new shell after `exit` without resetting the workspace.
- Terminal problems: the "Request regrade" button is hidden for sandbox-graded answers, since the workspace is deleted after grading.
- MCP `create_problems` rejects terminal check points that are zero or negative.

### Fixed

- Terminal problems: commands typed just before submitting are no longer missing from the saved answer.
- Leftover `verify-*` sandbox directories older than an hour are cleaned up at launch, and the cleanup no longer runs on the main thread.
