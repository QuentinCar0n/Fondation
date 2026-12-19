# Questionnaire card (2026-12-16)

Claude Code `AskUserQuestion` and Codex `item/tool/requestUserInput` now show as one laid-out
form (`FondationKit/QuestionFormCard.swift`): a section per question with its header chip,
radio or checkbox rows with descriptions, the chosen option's preview, an "Other" field, then
Skip and Submit (enabled once every question is answered). After it is answered, skipped or closed,
the timeline shows `QuestionFormSummary`.

Captures (Claude theme, light and dark), rendered off screen through a real `NSHostingView` by
`QuestionFormTests.renderQuestionnaireCards` (`FONDATION_RENDER_DIR=<dir> swift test --filter QuestionFormTests`):

- `mac-card-*`: the composer drawer with both questions answered (question 2 active, number keys shown).
- `mac-card-partial-*`: one of two answered, Submit disabled.
- `mac-summary-*`, `mac-summary-skipped-*`: the timeline record.

In these captures "Submit answers" is grey because the offscreen window is not key. In the
running app it takes the accent color.

There are no iPhone captures yet: off-screen UIKit capture in the Simulator test host rendered
blank. The iOS branch of the same test is ready and needs a host app with a window scene.
