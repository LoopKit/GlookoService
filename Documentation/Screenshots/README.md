# Screenshot provenance

Nine images were captured on **29 October 2026**; `status.png`, `status-dark.png` and `insulin-on.png` were recaptured on **31 October 2026**, `insulin-on.png` and `sending.png` again on **22 November 2026**, and `setup.png` and `account.png` on **28 November 2026** (see below). All were captured on the existing Device Hub simulator **loop** (iPhone 18 Pro, iOS 27.0), using `xcrun simctl io … screenshot` at native resolution (1206 × 2622). They are real GlookoService screens inside Loop. They replace the earlier set, which predated the redesigned settings screens.

The 29 October images were built with Xcode 27.1 from GlookoService **`4a664db`**, a clean build. The repository history was rewritten on 31 October 2026 to remove work logs; before that this commit was `785b753`, which is what the Help → Build row in the images shows, with no `.dirty` suffix. The host source was Loop `415926dd`, a commit from the separate Loop redesign PR (#2621), plus the [documented next-dev host patch](../Loop/next-dev-host-integration.patch). A strip of that PR's Now-screen buttons shows at the top edge behind the sheet; it is not part of this service. The simulator uses the Pump Simulator, the CGM Simulator and synthetic Loop history. The signed-in screens use an isolated Glooko test account, with its password saved on the simulator.

### 31 October 2026 recapture

The status header used to show a Loop app icon that had been copied by mistake from the Loop redesign PR. GlookoService now has no Loop artwork, and the four images that showed the header were recaptured on the same simulator. That build was GlookoService `f3fbc05` (`3d0ec3f` before the history rewrite) plus this uncommitted icon removal, so the build was marked `.dirty`. The change was then committed unchanged; the Build row is not visible in these four images. The host was plain upstream Loop `next-dev` `e0eb9856` plus the documented host patch, with no redesign code. The other nine images contain no Loop icon and were left unchanged.

### 22 November 2026 recapture

GlookoService now raises far fewer alerts, holds pump insulin quietly when there's no real pump, and no longer has the **Alert after** picker. So `alert.png` was removed, because that alert no longer exists, and `insulin-on.png` and `sending.png` were recaptured on the same simulator. The build was GlookoService `459dc9d` plus these uncommitted alert changes (marked `.dirty`; the Build row isn't visible in either image). The host was plain upstream Loop `next-dev` `698fb063` plus the documented host patch, with no redesign code. It was a Debug build with Loop's debug features on, so `sending.png` shows **Send a test alert**, which other builds hide.

### 28 November 2026 recapture

GlookoService now asks which Glooko region the account is in, so `setup.png` (the new **Region** picker) and `account.png` (the new **Region** row) were recaptured on the same simulator. Both older images were also out of date: `setup.png` had the earlier footer and `account.png` still showed the removed **Alert after** picker. The build was GlookoService `8349aa0` plus the uncommitted region changes, so the Build row in `account.png` reads `8349aa0.dirty`. The host was plain upstream Loop `next-dev` `698fb063` plus the documented host patch, with no redesign code. The red corners behind the sheet are Loop's own "Alarms are turned OFF" banner on the simulator, not part of this service.

## Edits

Only one edit was made. In `status.png`, `status-dark.png` and `insulin-on.png`, the test account's email address in the status header is covered by a plain rounded bar. Nothing else is composited, redrawn, cropped or retouched. The sign-in screens show empty fields because the email was cleared before capture and then cancelled. No password, session cookie or credential appears in any image.

## What the images do and don't show

- Simulator insulin is excluded by design. `insulin-on.png` shows insulin switched on only to demonstrate that guard, and the quiet note that replaced its warning and alert. Insulin was switched off again straight after capture.
- CGM Simulator readings are also excluded, so the glucose rows read *Not yet* and the diagnostics show zero expected readings. Positive glucose and insulin transfers are recorded under Verification in the [README](../../README.md).
- The live check in `diagnostics.png` (20:11:09) compared **zero** confirmed insulin entries. It shows that authenticated readback works, not that clinical insulin was transferred.
- These are plugin screens. They do not show or certify Glooko's own Daily log layout.

| Image | Shows | SHA-256 |
|---|---|---|
| [services.png](services.png) | Glooko listed under Loop Settings → Services | `7244e933926f2a947ff8ea956d7b706207086fe868f41766881e3f4abd68d20f` |
| [setup.png](setup.png) | Sign-in: region, account fields, saved-password option and what to send | `fad5052c8bd60fe73d9c7c91549e47c20ea87b0ce3c7bc4a1b93f0939e7aaccc` |
| [setup-options.png](setup-options.png) | Sign-in: mobile data, Sign in and Cancel | `4ff9641e9c580f20333ba19db4c3422ded9c369893e154ccbcccba03f070413d` |
| [status.png](status.png) | Status header *Up to date*, insulin off, glucose on | `8354b9ae2c3b21b9fe681201ce0eb71af08463458608022fb2c3b6325e528eb5` |
| [status-dark.png](status-dark.png) | The same screen in dark mode | `4e924d579bb27b1c65ba924fdf9d53522125afe2559f3032c01d72542383685e` |
| [insulin-on.png](insulin-on.png) | Insulin rows with the quiet no-real-pump note | `912f7181dd5436f016b5df34cca5901397715ee20c53bba2901075564f25f9a2` |
| [sending.png](sending.png) | Sending (Send now, mobile data, debug-only test alert) and when Loop alerts | `daed8119f7b28b6451fcc2ca777144fa5fe51d68250c267e291ac214f785d05a` |
| [account.png](account.png) | Account (region, history start, password), Help (diagnostics, build) and Delete | `dd88c5a2ab22e6ba19ea59766f937afbced989324fcbdd12c6031ef35dd70d28` |
| [delete.png](delete.png) | The delete choice: keep or erase local history | `d5567f6a676157228823afd6fe97d83e394297e346c6581ddd9e2016a09dc99b` |
| [diagnostics.png](diagnostics.png) | Check Glooko now result and the Insulin section | `b68af790dbc1584a62b007f2bdd2cf0c550baad889ed884475e80aab8f81770b` |
| [diagnostics-glucose.png](diagnostics-glucose.png) | Glucose readback counts, Carbs and settings | `f25506bff75a8603c094046025d012b11423a6d7d8d3c0df93b6927998721608` |
| [diagnostics-activity.png](diagnostics-activity.png) | Finding data in Glooko and Recent activity | `4a3a54eace9a536f4b8f29e6229a1e69f40f6f8737c8def57060e2c54b7bcff2` |
