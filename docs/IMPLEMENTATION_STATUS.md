# Rebuild implementation status — 2026-12-18

This is a live status record for the draft rebuild. Nothing here authorizes merging or replacing the installed app.

## Implemented in the rebuild branch
- Removed the standalone matching tab and dashboard shortcut.
- Matching is exposed only inside file and customer cards; owner section has no customer/file matching.
- Matching cache is built once and updated for the changed client or file; deletion and restore paths update or reset it.
- Follow-up navigation badge counts only unfinished tasks that are actually due by the current Tehran date/time.
- Removed phone alarm scheduling, ringtone playback, exact-alarm permission requests, full-screen alarm UI, test alarm controls, and local-notification dependency.
- Removed persistent foreground contact watcher and its notification. Contacts are read on app open after permission is granted.
- Contact names tagged with «مالک» are stored in the separate owners list; «مشتری» and «خرید» are stored as client drafts; untagged contacts are ignored.
- Owners and daily journal entries are included in app storage and backup/restore. Old backups without these optional lists remain readable.
- Added 60-day automatic file archive, active/archive filter, and manual restore.
- Added a daily journal entry editor and history inside the follow-up section.
- Corrected neighborhood card colors: Hamila/City Homa gold, Jannat Abad green, Shahrak Naft/Four Divari orange.
- Removed the app's INTERNET permission in the generated Android manifest.
- Added regression tests for budget matching, Persian voice grade parsing, contact category rules, and neighborhood colors.
- Added a stable application ID and Release signing configuration in CI using existing repository secrets; no signing secret values are written to the repository.

## CI evidence
- Workflow run 50274290448 checked commit 272222881ae822225d1890657b58ce7e1441da92.
- Regression tests: passed.
- Flutter analyze: passed.
- Release APK build: was still running at the last status check.
- This run predates later daily-journal, archive, and color refinements. Those later changes still require a fresh CI run.

## Not yet complete / must not be claimed as done
1. Application-level encryption for the local database and media.
2. Encrypted export and daily backups.
3. Full migration test using a copy of the real v39 data set, including all media.
4. Verification that the signing certificate exactly matches the installed v39 app.
5. Verification of package ID and in-place update on the user's actual phone.
6. Real-device tests on Realme C61 for contact permission, voice, photos/videos, archive, backup/restore, and navigation badge.
7. Full test coverage for new daily journal, archive, contact import, and incremental matching changes.
8. Complete review of all form fields, voice parsing, and card previews against the approved requirements.
9. Optional Google Drive flow; it must remain explicit and user-initiated until privacy design is approved.
10. Final APK build and artifact verification from the latest branch head.

## Safety rules
- Do not merge this draft PR into main yet.
- Do not uninstall the existing app or clear its data.
- Do not rotate or replace the existing signing key.
- Do not claim that a CI build proves successful update or preserves the user's data.
