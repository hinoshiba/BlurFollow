# Public repository

- This repository is public. Check staged files, commit metadata, PR text, CI logs
  and artifacts for private information before publishing. Use a public author
  address or a verified GitHub noreply address.
- Use synthetic fixtures. Keep real window titles, display identifiers, mask files
  and screenshots out of commits, reports, screenshots and test output.
- Keep local paths, credentials, signing material and private settings out of the
  checkout and public logs. Avoid environment dumps. Report suspected exposure
  privately as described in [SECURITY.md](SECURITY.md).
- Keep [Xcode Cloud verification](ci_scripts/README.md) separate from
  [releases](Docs/RELEASE.md). Run `./ci_scripts/test.sh` after changing
  verification hooks. Public PR jobs need no Apple secrets.
