# Automations: proofs

- `sample-report.pdf` (+ `sample-report-page1.png`, `sample-report.html`): one real report from a fake
  night. Real runner, report and PDF helper (`apple/Tools/FondationReportPDF`); fake issues, agent,
  git and GitHub. `sample-pr-body.md` and `sample-issue-comment.md` are what the fake GitHub writer
  received. The before/after screenshots are illustrative HTML screens rendered by the same helper.
  Regenerate:

  ```sh
  (cd apple/Tools/FondationReportPDF && swift build -c release)
  FONDATION_REPORT_PDF_HELPER=$PWD/apple/Tools/FondationReportPDF/.build/release/fondation-report-pdf \
  AUTOMATIONS_SAMPLE_SHOTS=<dir with before-*.png / after-*.png> \
  AUTOMATIONS_SAMPLE_OUT=$PWD/docs/automations/proofs \
  cargo test -p fondation-automations sample_report -- --ignored
  ```

- `mac-automation-<tab>-<light|dark>.png`, `mac-automation-gallery-*.png`: the Mac sidebar section and
  Automation page from `AutomationsSample.store()`, rendered offscreen by the Debug app (no daemon):

  ```sh
  FONDATION_AUTOMATIONS_SNAPSHOT=$PWD/docs/automations/proofs <Debug build>/FondationMac.app/Contents/MacOS/FondationMac
  ```
