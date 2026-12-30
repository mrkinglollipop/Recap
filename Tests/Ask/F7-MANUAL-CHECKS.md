# F7 manual checks

Each app/place cell stays **not checked** until the orchestrator opens that fixture there. An automated thumbnail is not a manual open.

| Fixture | Place | Word | Excel | Pages | Numbers | Quick Look |
|---|---|---|---|---|---|---|
| doc-all-styles.docx | Mac | not checked | not checked | not checked | not checked | not checked |
| doc-all-styles.docx | phone | not checked | not checked | not checked | not checked | not checked |
| doc-limits.docx | Mac | not checked | not checked | not checked | not checked | not checked |
| doc-limits.docx | phone | not checked | not checked | not checked | not checked | not checked |
| doc-awkward-text.docx | Mac | not checked | not checked | not checked | not checked | not checked |
| doc-awkward-text.docx | phone | not checked | not checked | not checked | not checked | not checked |
| sheet-typed.xlsx | Mac | not checked | not checked | not checked | not checked | not checked |
| sheet-typed.xlsx | phone | not checked | not checked | not checked | not checked | not checked |
| sheet-limits.xlsx | Mac | not checked | not checked | not checked | not checked | not checked |
| sheet-limits.xlsx | phone | not checked | not checked | not checked | not checked | not checked |
| sheet-awkward-text.xlsx | Mac | not checked | not checked | not checked | not checked | not checked |
| sheet-awkward-text.xlsx | phone | not checked | not checked | not checked | not checked | not checked |
| sheet-no-rows.xlsx | Mac | not checked | not checked | not checked | not checked | not checked |
| sheet-no-rows.xlsx | phone | not checked | not checked | not checked | not checked | not checked |

Check for a repair prompt, heading and quote styles, numbered lists restarting, accents and non-Latin text, typed numbers, dates without shifts, and title-based share filenames. The schema-limit fixtures must remain readable.

## Automated stand-ins

Word is **offered again** after F7b: one abstract numbering definition per numbered run makes the all-styles Mac thumbnail show `1. First`, `2. Second`, then `1. Restart`. PDF remains the document preview; Excel remains offered. Manual app and phone opening are still not checked.

| Fixture | unzip -t / zipinfo | xmllint | Python ZIP/XML/relationships | textutil | qlmanage thumbnail |
|---|---|---|---|---|---|
| doc-all-styles.docx | exit 0 / 7 deflate entries | 7/7 exit 0 | passed | exit 0; body matches; list markers differ | produced; 1. First, 2. Second, 1. Restart |
| doc-awkward-text.docx | exit 0 / 7 deflate entries | 7/7 exit 0 | passed | exit 0; exact fixture text | produced; text visible (F7b) |
| doc-limits.docx | exit 0 / 7 deflate entries | 7/7 exit 0 | passed | exit 0; exact fixture text | produced; text visible (F7b) |
| sheet-awkward-text.xlsx | exit 0 / 7 deflate entries | 7/7 exit 0 | passed | not applicable | produced |
| sheet-limits.xlsx | exit 0 / 7 deflate entries | 7/7 exit 0 | passed | not applicable | produced |
| sheet-no-rows.xlsx | exit 0 / 7 deflate entries | 7/7 exit 0 | passed | not applicable | produced |
| sheet-typed.xlsx | exit 0 / 7 deflate entries | 7/7 exit 0 | passed | not applicable | produced |

All 49 XML parts parse; all relationship targets exist. Python ran with `-I` and only standard-library modules, in a different folder from the samples. Every extraction and thumbnail output used a new empty folder. All ZIP entry timestamps are 1980-01-01 00:00.

Apple textutil expresses soft breaks as U+2028 and emits bullet markers for the numbered items. The body wording matches after normalising those representations; the initial all-styles text comparison remains recorded as false and is not an acceptance pass. F7's original and both diagnostic variants showed 3 rather than 1 for the restart. F7b's single allowed variant gives each numbered run its own abstractNum, stable nsid/template and start=1, with no level override; its rendered thumbnail restarts at 1, so the Word-only fallback is lifted.

Simulator canPreview assertions passed for both formats. Earlier targeted QLThumbnailGenerator requests timed out after 30 seconds and were cancelled. In the final full oracle, both docx and xlsx produced a thumbnail with no error and completed within the bounded wait. Mac qlmanage produced seven PNGs. None of those capability/thumbnail results proves a manual app open without repair. F7b separately inspected the Mac thumbnail to confirm the numbered restart.

F7 evidence remains in the original F7 scratch copy. Current F7b raw results and PNGs are under `build/f7b-evidence/`; the accepted thumbnail is `build/f7b-evidence/final-all-styles-thumb/doc-all-styles.docx.png`. Complete reasoning and paths are in `F7B-REPORT.md`. F7b reran all seven package/XML/relationship/thumbnail checks; all 49 XML parts parsed. F7 reported no openpyxl, python-docx, LibreOffice or Open XML SDK; F7b did not recheck their availability. Nothing was installed for these standalone checks.

No Word, Excel, Pages or Numbers is launched by this slice. No screen is changed, so R154 folded/unfolded screenshot acceptance does not apply here.

## Final oracle

F7b run 1: exit 0; 1,391 tests, 4 existing hardware/signing skips, 0 failures. No F7b skip. Full result is recorded in `F7B-REPORT.md` and `build/f7b-evidence/oracle-1.log`; canonical log `build/verify.log`. No manual cell above has been changed from “not checked”.
