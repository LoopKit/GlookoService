# GlookoService — Loop → Glooko

GlookoService is a reporting plugin for [Loop](https://loopkit.github.io/loopdocs/). It sends your **sensor glucose**, **delivered pump insulin** and **carbs** from Loop to your Glooko account, so they appear alongside the rest of your diabetes data in Glooko and for your clinic.

- **Reporting only.** It never delivers insulin, changes therapy settings or accepts remote commands.
- **Checked, not assumed.** Every entry is read back from Glooko before Loop counts it as sent.
- **You choose what goes.** Insulin and glucose each have their own switch. Carbs entered in Loop are always sent.
- **Unofficial.** It uses Glooko's patient-app session API. It is not Glooko's own uploader, and Glooko can change that API at any time.

**Use this repository's `main` branch with Loop and LoopKit `next-dev`.**

<table>
<tr><th>Status at a glance</th><th>Dark mode</th></tr>
<tr>
<td><img src="Documentation/Screenshots/status.png" width="300" alt="Glooko settings in Loop: the header says Up to date, insulin sending is off and glucose sending is on"></td>
<td><img src="Documentation/Screenshots/status-dark.png" width="300" alt="The same Glooko settings screen in dark mode"></td>
</tr>
</table>

## Contents

- [What it sends](#what-it-sends)
- [Build and install](#build-and-install)
- [Connect your account](#connect-your-account)
- [The Glooko screen, section by section](#the-glooko-screen-section-by-section)
- [Diagnostics and Check Glooko now](#diagnostics-and-check-glooko-now)
- [Alerts](#alerts)
- [Languages](#languages)
- [How uploads work](#how-uploads-work)
- [Insulin names and Loop attribution](#insulin-names-and-loop-attribution)
- [When data appears](#when-data-appears)
- [Find your data in Glooko](#find-your-data-in-glooko)
- [Troubleshooting](#troubleshooting)
- [Credentials, privacy and removal](#credentials-privacy-and-removal)
- [Limits and historical uploads](#limits-and-historical-uploads)
- [Developer reference](#developer-reference)
- [Verification](#verification)

## What it sends

| Loop data | What Glooko receives | What is left out |
|---|---|---|
| Finished pump bolus | One delivered bolus entry, using delivered units when available | Automatic/manual distinction, recommendation details and the original programmed amount |
| Dose logged in Loop, such as a pen injection | One bolus entry that Glooko shows as manual, not device-delivered | Its link to Glooko's pen and medication catalogues |
| Insulin other apps saved to Apple Health | The same basal or bolus entries as pump delivery. Loop counts this insulin too, so Glooko shows what Loop doses against | Which app it came from: Loop's dose query doesn't include the source |
| Basal and temporary basal delivery | Delivered units totalled for each local clock hour | Basal-rate profiles, temporary-basal intervals, suspensions and zero-delivery hours |
| Carb entered in Loop | A standalone food entry with grams and time | Meal type, food description, absorption time and other nutrition |
| Insulin selection | A text name such as `Bolus · Fiasp via Loop`, attached to each delivery | A link to Glooko's medication catalogue |
| Sensor glucose, including direct Dexcom and Libre connections | CGM readings through Glooko's LibreView CSV importer, to the minute and 0.01 mg/dL | Native sensor attribution, trend arrows, and manual, display-only, qualified and simulator readings |
| Therapy settings and pump status | Used locally to identify the source, timing and insulin | Nothing: settings are not uploaded and no pump is registered in Glooko |

What is never sent:
- **Excluded from insulin:** the Pump Simulator and sources without an identifiable real pump, meaning one Loop names by maker and model. Doses logged in Loop are the exception, because they don't depend on a pump.
- **Excluded from glucose:** CGM Simulator readings.
- **Excluded from carbs:** carbs other apps wrote to Apple Health.

Carbs and glucose don't depend on having a real pump. Glucose comes from the readings Loop already has, so you don't need the manufacturer's app. Glooko labels these readings **Abbott/CSV**, even when they came from a Dexcom; the setup and status screens say so.

## Build and install

This repository builds a plugin, not a standalone app. It must be included in a compatible Loop workspace.

Requirements:

- Loop, LoopKit and their dependencies from a matching **next-dev** workspace.
- A Glooko account in the United States, Canada, Europe and UK, or Germany and France region. Two-step sign-in isn't supported.
- A real pump that Loop can identify, for insulin reporting. A simulator is enough for the screens, carbs and the connection check.
- iOS **17.6 or later**. The documented builds used Xcode **27.1**.

Start with [Loop's build instructions](https://loopkit.github.io/loopdocs/build/overview/) for signing and device setup, then follow the [workspace and host integration guide](Documentation/Loop/README.md).

A typical layout:

```text
Loop development/
├── LoopWorkspace/
│   ├── LoopWorkspace.xcworkspace
│   ├── Loop/
│   ├── LoopKit/
│   └── …
└── GlookoService/
    └── GlookoService.xcodeproj
```

1. Add `GlookoService.xcodeproj` to the workspace.
2. Add `GlookoServiceKitPlugin` to the **LoopWorkspace** scheme's Build action.
3. Build that scheme, so the matching LoopKit products and the plugin are built together.

The host must query restored services and publish restored device metadata. The integration guide includes a current Loop patch. Its older `dev` patch is historical.

Once installed, **Glooko** appears under Loop **Settings → Services → Add Service**. If it doesn't, check the workspace, the scheme and that the plugin is embedded before trying to sign in.

<img src="Documentation/Screenshots/services.png" width="300" alt="Loop Settings with Glooko listed under Services, above Add Service">

## Connect your account

Open **Settings → Add Service → Glooko** and work down the screen:

1. **Glooko account:** choose the **Region** your account was created in, then enter the email and password you use for Glooko.
   - Glooko keeps each region's accounts on separate servers, and the other regions refuse the sign-in as if the password were wrong. The region starts on the phone's region: United States for the US and its territories, Canada for Canada, and Europe and UK everywhere else.
   - If Glooko refuses the sign-in, the message names the region tried. Loop also asks Glooko which region it lists the email in, sending only a SHA-256 hash of the address, and names that region when it's a different one. Glooko gave a made-up address the same Europe answer as a real European account, so a Europe answer is ignored. Loop never tries the password in another region.
2. **Save password on this iPhone** (off by default). Off, Loop keeps only the Glooko session and asks you to sign in again when it expires. On, the password is kept in this iPhone's Keychain and used to sign in again for you.
3. **What to send:**
   - **Insulin** is off by default for a new installation.
   - **Glucose** is on by default, including when upgrading from a version without it. Turn it off if something else already sends your glucose to Glooko.
   - Carbs entered in Loop are always sent.
4. **Use mobile data** is off by default, so Loop waits for Wi-Fi. Low Data Mode networks are never used.
5. **Send history from** defaults to now and goes back up to seven days, as far as Loop still has history. This option only appears on first setup.
6. Tap **Sign in**.

If you reconnect an account that still has local history, sending carries on from where it stopped. Choosing a new date doesn't discard or restart that history.

<table>
<tr><th>Account and what to send</th><th>Mobile data and sign in</th></tr>
<tr>
<td><img src="Documentation/Screenshots/setup.png" width="300" alt="Glooko sign-in with the Region picker set to Europe and UK, empty email and password fields, the Save password switch and Insulin and Glucose switches"></td>
<td><img src="Documentation/Screenshots/setup-options.png" width="300" alt="Lower part of the Glooko sign-in screen: Use mobile data, Sign in and Cancel"></td>
</tr>
</table>

## The Glooko screen, section by section

Open **Settings → Glooko** at any time. Insulin, glucose and carbs are laid out the same way: the switch first, then when data was last confirmed, how far it has been sent, and what is still waiting.

### Status header

The top line answers "is it working?":

| Header | Meaning |
|---|---|
| ✅ **Up to date** | Nothing is waiting and nothing has failed |
| 🕒 **N waiting to send** | Data is queued and will go on the next send. This is normal for a few minutes, longer on Wi-Fi only |
| ⚠️ **Some data can't be sent** | A switched-on stream has an error. The warning sits in that stream's section |
| ⚠️ **Sign in needed** | The Glooko session expired. The reason and a **Sign in** button appear in the header |

The account email is shown underneath.

### Insulin

- **Send insulin:** sends pump-delivered boluses and hourly basal totals. While it's off, the section shows a single line saying what turning it on would send.
- **Pump:** the pump Loop is reporting from, such as *Omnipod 5*.
- **Last confirmed:** when Glooko last returned an entry exactly as sent.
- **Basal sent through:** the end of the latest confirmed basal hour.
- **Waiting to send:** entries prepared but not yet confirmed. Doses that are still settling and not eligible yet aren't counted.
- **Entries in Glooko:** confirmed entries for this account.
- **Last send:** the result of the most recent batch, for example *1 of 1 insulin entries confirmed in Glooko*. This counts one batch, not the total.

Insulin from the Pump Simulator or an unidentifiable pump is never sent. Between pumps, before a pump is set up, or on a simulator, pump insulin is held quietly: the section says so in plain grey text, with no warning and no alert. Doses you log in Loop still send.

<img src="Documentation/Screenshots/insulin-on.png" width="300" alt="Insulin switched on with the Pump Simulator: the section notes in grey that Loop isn't using a real pump, so there's no pump insulin to send">

### Glucose

- **Send glucose:** sends readings from the CGM connected to Loop.
- **Last confirmed**, **Readings sent through** and **Waiting to send** work as they do for insulin.
- A **Last send** line reports the latest batch, for example *91 of 91 readings verified in Glooko records and graphs*.

Turning glucose off:
- cancels its active request and retries, and keeps queued readings;
- leaves insulin and carbs alone;
- is remembered when Loop restarts.

Turning it back on resumes the retained work. It can't take back a reading Glooko has already accepted.

### Carbs

Carbs you enter in Loop are always sent, soon after you save them. Carbs other apps wrote to Apple Health aren't sent, because they may already reach Glooko another way. **Last confirmed** and **Waiting to send** show their state. Editing a carb entry in Loop updates the same Glooko food entry, and deleting it deletes that entry.

### Sending

<img src="Documentation/Screenshots/sending.png" width="300" alt="Sending: Send now, Use mobile data and Send a test alert, with a footer saying when Loop alerts">

- **Send now:** sends everything that's ready, without waiting for the 15-minute cycle. It still respects settling times and source checks, and it retries carbs and glucose even when insulin is off or blocked.
- **Use mobile data:** without it, sending waits for Wi-Fi.
- **Send a test alert:** only in builds with Loop's debug features on. It shows a sample Glooko alert, so you can check notifications work.

### Account, Help and Delete

<table>
<tr><th>Account, Help and Delete</th><th>Delete choices</th></tr>
<tr>
<td><img src="Documentation/Screenshots/account.png" width="300" alt="Account section with Region, Sending history from, Password saved on this iPhone, Forget saved password and Change account or sign-in options, then Help with diagnostics and the build"></td>
<td><img src="Documentation/Screenshots/delete.png" width="300" alt="Delete the Glooko service dialogue with Delete and keep local history, Delete and erase local data, and Cancel"></td>
</tr>
</table>

**Account:**
- **Region:** the Glooko servers this account signs in to and sends to. To change it, use **Change account or sign-in options**.
- **Sending history from:** when reporting started for this account.
- **Password:** *Saved on this iPhone* or *Not saved*. **Forget saved password** removes a saved one.
- **Change account or sign-in options:** opens the sign-in screen to switch account or change the options. **Cancel** returns without changing anything.

**Help:**
- **Diagnostics and Glooko check:** see [below](#diagnostics-and-check-glooko-now).
- **Build:** the plugin's Git commit and build time. A `.dirty` suffix means it was built from uncommitted changes.

**Delete Glooko service** offers two ways to delete. See [Credentials, privacy and removal](#credentials-privacy-and-removal).

## Diagnostics and Check Glooko now

<table>
<tr><th>Check and insulin</th><th>Glucose, carbs and settings</th><th>Recent activity</th></tr>
<tr>
<td><img src="Documentation/Screenshots/diagnostics.png" width="250" alt="Diagnostics: Check Glooko now, last check time, a green result saying all insulin sent by Loop matches Glooko, and the Insulin section"></td>
<td><img src="Documentation/Screenshots/diagnostics-glucose.png" width="250" alt="Diagnostics glucose counts (expected, stored, on graphs, duplicate minutes), then carbs and settings"></td>
<td><img src="Documentation/Screenshots/diagnostics-activity.png" width="250" alt="Finding data in Glooko and a list of recent events with times and categories"></td>
</tr>
</table>

**Check Glooko now** reads back what Glooko has stored and compares it with what Loop sent. It doesn't send, change or acknowledge anything. If a check fails, a warning says so and the counts below are from the previous successful check.

Diagnostics are grouped by data type:

- **Insulin:**
  - From Loop: the latest dose in Loop, when Loop last delivered doses, and whether Loop's dose history has finished loading.
  - Sending: how far basal is ready, last sent, last confirmed and waiting.
  - From the last check: entries **matched**, **missing** or **different** in Glooko.
- **Glucose:**
  - From Loop: when readings last arrived from Loop, and whether its history has finished loading.
  - Sending: last confirmed, waiting, and readings **skipped** in the last 14 days because Glooko can't represent them.
  - From the last check: readings **expected**, **stored** and **shown on Glooko graphs**, plus **duplicate minutes**.
- **Carbs and settings:** the last carb confirmed, carbs waiting, and when Loop last delivered therapy settings and finished loading them.
- **Recent activity:** the last 250 events, kept for up to 48 hours. Requests record only the address, result, time taken and size. Headers, query parameters, bodies, passwords and cookies are never recorded.

Read the counts, not just the tick. *All insulin sent by Loop matches Glooko* with **0 matched** only shows the connection works; it isn't evidence that a dose was sent. The same goes for zero expected glucose readings. A good check also doesn't prove every Glooko dashboard or clinic report uses the same data.

The share button exports a diagnostic report. It contains health-data times, counts and errors, so check it before you share it.

### Detailed log

GlookoService also keeps a detailed log while Loop runs. It records each step of signing in, every request and its result, Glooko's answer to any request that fails, account checks, uploads and alerts. Email addresses are masked, and passwords, session cookies, request contents and successful answers are never logged.

- **Sign-in fails:** tap **Share sign-in log** under the error, even during first setup.
- **After sign-in:** the Diagnostics share button adds the log to the report.
- **With Xcode or Console:** every line also goes to the system log, subsystem `com.loopkit.GlookoService`, and starts with `Glooko`.

The log is kept in memory only, so share it before quitting Loop.

## Alerts

Loop stores every alert, and other services such as Tidepool may upload them, so Glooko raises as few as it can. There are three:

| Alert | When | Level |
|---|---|---|
| **Sign in to Glooko** | The Glooko session needs you to sign in again | Time sensitive, like Tidepool's sign-in alert |
| **Glooko is refusing some data** | Glooko still refuses some insulin entries or glucose readings after its hourly retry, about two hours after the first refusal | Active, so it waits out Focus modes |
| **Nothing sent to Glooko for a day** | Data has been waiting, or storage won't load, and nothing has reached Glooko for 24 hours | Active |

Everything else shows only in the status screen. A stream that has waited over an hour says *Waiting to send since…* or *Glooko hasn't shown everything sent since…*, and the header reads **Sending is delayed**. Waiting for Loop's history, or for a pump, is shown in grey. Nothing is lost in any of these cases.

Settling data and streams you've switched off don't count. Alerts aren't repeated, and they're withdrawn when the problem clears or the service is removed. Alerts raised by earlier versions are withdrawn the first time this version runs. Background delivery depends on Loop, iOS and your notification settings.

## Languages

Alerts, the settings and diagnostics screens, and the status and error messages they show use `LocalizedString(…, comment:)`, and dates follow the phone's language and region. The project sets `LOCALIZED_STRING_MACRO_NAMES` so Loop's Lokalise export (`xcodebuild -exportLocalizations`) finds them. No translations are included yet. These stay in English: the Diagnostics activity log, the detailed log and the shared report, which are for support, and anything sent to Glooko, such as insulin names.

## How uploads work

```mermaid
flowchart LR
    A["Loop doses + settings"] --> B["Saved insulin queue"]
    C["Loop carb changes"] --> D["Saved carb queue"]
    H["Loop sensor readings"] --> I["Saved glucose queue"]
    B --> E["Account-bound Glooko session"]
    D --> E
    I --> E
    E --> F["Glooko insulin, food and CGM entries"]
    F --> G["Read back exact records"]
    G --> B
    G --> D
    G --> I
```

The service saves each change from Loop before acknowledging it. Nothing is lost if Loop is suspended or restarted.

**Insulin:**
- **Waits for history:** preparation waits until Loop has finished delivering **both** dose and settings history. A page containing data doesn't count as finished.
- **Boluses and basal:** finished boluses become individual entries. Basal delivery is totalled per local clock hour in Loop's therapy time zone, using measured delivered volume when available. In a half-hour zone such as India the hours run 10:00-11:00 local time, not 10:30-11:30. After travel to a zone with a different half-hour offset, one hour is shortened to reach the new local clock. Hours sent by earlier versions, which followed UTC, are left as they are. A running or still-changing delivery holds back an unfinished hour.
- **Confirmation:** an entry stays queued until Glooko returns it with the expected identity, amount, time, delivery kind, flags and name. An accepted HTTP request alone is not confirmation.
- **Stable identities:** a retry updates the same entry rather than creating a copy. Changes and deletions in Loop are applied to those entries. If a deleted entry is needed again, it gets a new revision, because Glooko doesn't revive a deleted ID.
- **Source checks:** simulator and unidentified pumps are excluded. Otherwise every dose Loop holds is sent, including insulin other apps saved to Apple Health, so Glooko matches the insulin Loop counts. Loop's dose query doesn't say which app a dose came from, so the service can't label or deduplicate that insulin: if the other app also sends to Glooko, it appears twice, and it's marked device-delivered.
- **Retention:** complete local days (UTC days for hours sent by earlier versions) and their source intervals are retained together, because each day's hours are rounded from one running total. A saved recomputation boundary prevents an older hour being recreated from partial delivery evidence.

**Carbs** have their own queue and retries. An edit updates the same food entry, and a deletion soft-deletes it. A failed carb upload retries without needing another change in Loop.

If Glooko refuses a batch of insulin entries, the batch is split until the refused entry is alone. The rest are sent, and that entry is named in **Recent activity**, kept on the phone and tried again every hour, or when you tap **Send now**.

Basal hours from 7 November 2026 19:00 UTC have an ID that includes a hash of the Glooko account. Earlier hours used an ID every account shared, and they keep it so that nothing already in Glooko is sent twice. If Glooko refuses a basal hour on the shared ID and doesn't hold it, that hour moves to the account's own ID.

Insulin and carb confirmations fall back to a complete read when an already accepted retry falls outside the recent-update cursor. Temporary account-check failures remain retryable. Signing in again resumes retained work without requiring a new source event.

**Glucose** has its own saved queue:
1. It waits for Loop's glucose history to finish loading.
2. It checks which readings Glooko already has.
3. It sends the missing ones as a LibreView-format CSV, with year-first dates. Glooko rejects a day-month file when every row falls on one day from the 1st to the 12th.
4. A reading is confirmed only when it appears in **both** Glooko's stored CGM records and its graph data.

If Glooko refuses a file, readings it already holds are still confirmed and the refused ones stay on the phone. They're tried again every hour, or when you tap **Send now**, and are never sent in the same file as newer readings, so newer readings keep going. A server error or a lost connection isn't a refusal: the queue waits and retries. A refused file that holds one reading Glooko will never take keeps being refused as a whole, because Glooko doesn't say which row it objects to.

Replaying an accepted reading doesn't create another copy. A reading that can't be represented is skipped, logged in **Recent activity** and counted in Diagnostics; the readings around it carry on. That covers the repeated hour when clocks go back (the first reading at each minute is kept), a changed value for a reading already queued, and a minute where Glooko already holds a different reading, which is never overwritten.

Before a glucose request starts, its readings are marked as potentially submitted in the saved queue. A later direct-sensor copy can replace a manufacturer-app copy only before submission. Once submission is possible, the original value is retained, including after cancellation or restart.

## Insulin names and Loop attribution

Each name says what kind of dose it is, then the insulin. Glooko gives every bolus the same icon, so the kind is how you tell Loop's automatic boluses from your own.

| What Loop recorded | Name in Glooko |
|---|---|
| A bolus Loop gave automatically | `Automatic bolus · Novolog via Loop` |
| Any other bolus from the pump | `Bolus · Novolog via Loop` |
| A dose logged by hand in Loop | `Logged dose · Novolog via Loop` |
| An hour's basal total | `Basal hour · Novolog via Loop` |

A bolus that Loop doesn't mark as automatic is named `Bolus`, never guessed.

The insulin is the one recorded on the original dose. If that's missing, it uses the settings that applied at the time. It never applies today's selection to old doses.

| What Loop recorded | Insulin in the name |
|---|---|
| Fiasp | `Fiasp via Loop` |
| Humalog | `Humalog via Loop` |
| Novolog | `Novolog via Loop` |
| Two known insulins in one basal hour | `Fiasp / Humalog via Loop` |
| A known and an unknown insulin in one hour | `Fiasp / unknown insulin via Loop` |
| No recoverable name | `Insulin via Loop` |

Names follow Loop's selection. The service doesn't guess regional brands or concentrations. A settings fallback that spans a change of insulin stays unknown.

The name is **text**, not a Glooko catalogue medication. Linking to catalogue rapid-acting insulins made Glooko reclassify test basal entries as bolus, so the medication link is deliberately left empty. A **synthetic** delivered-basal record looks like this:

```json
{
  "name": "Basal hour · Fiasp via Loop",
  "insulinType": "basal",
  "medicationGuid": null,
  "deviceDelivered": 1,
  "value": 0.73
}
```

The external identifier is namespaced to Loop as well. Neither the name nor the identifier registers a Loop device in Glooko's device catalogue. The **Pump** row on the status screen is Loop's description of the source, not a Glooko registration.

Glooko controls its own row layout and punctuation; the plugin only supplies the name. Older generic entries held locally are queued for name updates under their existing IDs, amounts and times. Names that were never recorded stay unknown. This is not a rewrite of every older record in the account.

## When data appears

| Data | Earliest it can be sent | Also needs |
|---|---|---|
| Bolus | 10 minutes after it finishes | Final, within the reporting period, from an eligible pump |
| Basal hour | 15 minutes after the hour ends | Delivery evidence up to the hour's end; changing data can delay it |
| Carbs | As soon as Loop delivers the saved change | A connection; retries if needed |
| Glucose | After Loop's glucose history has loaded | **Send glucose** on; the reading passes source and conflict checks |

Automatic insulin sends run at most every **15 minutes** and are driven by Loop's activity, so they don't happen at exact clock times. **Send now** skips that wait, but not the settling and source checks.

Glucose has no settling delay or 15-minute limit. Readings go in batches of up to 500. Failed attempts retry after 30 seconds, backing off to at most 15 minutes, while Loop is running.

Example: reporting starts at **08:20** and a bolus finishes at **08:25**. The bolus can be sent from **08:35**. The partial basal hour **08:20–09:00** can be sent from **09:15**, once its delivery is final.

iOS can suspend Loop. Network, the Wi-Fi-only setting, sign-in state and Loop's own activity can all add delay. Keep Loop running normally; this plugin doesn't replace Loop's background requirements or not-running alerts.

## Find your data in Glooko

- **Insulin and carbs:** open **Daily log**. Carb-only entries are standalone foods, so the web **Diet** panel can stay empty for them.
- **Glucose:** appears on the glucose graphs. Include the **Abbott/CSV** source when filtering. That label comes from Glooko's LibreView importer and doesn't identify the actual sensor.
- **Avoid duplicate glucose:** if a separate CGM connection already sends your readings to Glooko, turn off **Send glucose**.

Glooko [distinguishes device-delivered from manually entered insulin](https://support.glooko.com/hc/en-gb/articles/360001739738-How-is-my-insulin-data-displayed-in-the-Glooko-app), and these entries are marked device-delivered, apart from doses logged in Loop, which are marked manual. That still doesn't make them a full pump timeline, a settings report or an official Loop integration.

## Troubleshooting

| What you see | What it means and what to do |
|---|---|
| Glooko missing from Add Service | Recheck the workspace project, the scheme's build target and plugin embedding |
| Sign-in refused | The error quotes Glooko's own reason and says what to do. **Open my.glooko.com** (or your region's site) checks the email and password on Glooko's website, where you can reset the password. If the website accepts them but Loop doesn't, tap **Share sign-in log** |
| **Sign in needed** | The session expired. Tap **Sign in** in the header. A saved password can't get past every account or sign-in challenge |
| **Some data can't be sent** | Read the warning in the stream's section; Diagnostics shows the detail |
| Insulin note: *Loop isn't using a real pump* | Expected between pumps, before setup and with the Pump Simulator. Pump insulin sends once a real pump is set up. Logged doses, carbs and glucose still work |
| That note appeared although your pump is real, such as a Medtrum | Update Loop, then delete the Glooko service, choose **Delete and keep local history** and add it again. Loop sends its history again, and insulin it still holds from your reporting start is sent without duplicating what's already in Glooko |
| **Pump: Waiting for a pump** after relaunch | Check the host integration's restored-device snapshot. Don't disguise the source by changing a manufacturer string |
| Signed in, but zero entries | Check **Sending history from**, settling times and the *history loaded* rows in Diagnostics, and whether there is any eligible delivery |
| Diagnostics: *Loop history loaded: No* | The host must finish both queries, including their empty final callbacks. See the host integration guide |
| On Wi-Fi only and nothing moves | Wait for Wi-Fi or turn on **Use mobile data**. Low Data Mode is never used |
| Sent but not confirmed | The entry stays waiting. Check Recent activity; an HTTP success alone isn't enough |
| Glucose shows as Abbott/CSV with a Dexcom | Expected: the CSV route can't keep the native sensor identity |
| Glucose waiting, or readings skipped | Check history loading, network and Diagnostics. Skipped readings are listed in Recent activity. A different reading already in Glooko isn't overwritten; check for other uploaders |
| Food visible but Diet empty | Standalone carb foods appear in Daily log and graphs without filling the Diet panel |
| Older summaries differ | Check the date range and older imported sources. This plugin doesn't certify or repair historical Glooko summaries |

## Credentials, privacy and removal

**Sign-in and passwords:**
- New sign-ins save a session. Saving the password is opt-in through **Save password on this iPhone**, and existing installations keep their previous choice.
- **Forget saved password** removes a saved password.
- Credentials are stored per account in the iOS Keychain. They are available after first unlock, kept on this device only and never synced through iCloud.
- A saved password can be read by this app and sent to Glooko again to restore a session.
- There is no registered OAuth client. Sign-in uses Glooko's patient-app session API.
- A rejected password, the wrong region, account restrictions, two-step sign-in or a missing saved password all require you to sign in yourself.
- Automatic password retries are rate-limited and shared between the insulin, glucose and carb senders.

**Local storage:** upload history and diagnostics are kept in the app's protected, per-account storage. A new account gets separate history. If storage can't be read, Loop says so; confirmed history is never silently replaced with an empty queue.

**Delete Glooko service** offers:

- **Delete and keep local history:** stops the service and removes its credentials, but keeps Loop's record of what was sent. You can reconnect later without sending everything again.
- **Delete and erase local data:** after a second confirmation, erases this plugin's history, archives, diagnostics and saved sign-in from the app. It can't be undone.

Neither option touches data in Glooko or Loop's own records. Turning off **Send insulin** or **Send glucose** keeps that stream's queued data.

## Limits and historical uploads

- **Delivered doses only:** this reports delivered doses. It is not a full copy of Loop or a pump download. Glooko gets no basal-rate, temporary-basal, suspension, automation or settings timeline this way.
- **Bolus and basal detail:** zero-delivery hours are left out. Manual and automatic boluses are both ordinary bolus entries.
- **Rounding:** amounts are sent to three decimal places. Glooko may round graphs and summaries further, so confirmed records and displayed totals can differ slightly.
- **Travel and clock changes:** queued insulin and carbs retain their original reporting offsets through retries, edits and restarts. Older queued entries recover their existing Glooko timestamps before an edit or resend; a failed migration leaves them unchanged. Travel before Loop recorded a time-zone context, and repeated CSV clock minutes, cannot be fully reconstructed.
- **How far back:** only history Loop still holds, plus locally kept upload records, can be recovered. The insulin and glucose queues keep about 14 days and protect unconfirmed work. On upgrading an older pruned insulin cache, the partial day at its previous retention boundary is preserved as recorded rather than recomputed from possibly missing doses. Earlier incorrect remote data cannot be reconstructed from source intervals that were already discarded.
- **Other uploaders:** records already imported stay in Glooko. Data from separately connected uploaders isn't deduplicated against these entries.
- **No real pump:** Loop's dose query doesn't identify the source of a dose, so without an identifiable real pump only doses logged in Loop are sent. Other apps' insulin waits with the rest.
- **Long-acting insulin from other apps:** an entry saved as basal is added to the basal total for its hour, not shown as its own injection.
- **Glucose CSV:** times are to the minute. Corrections, and repeated clock minutes with different offsets, can't be represented safely, so those readings are skipped and recorded rather than blocking the page. Values are sent to 0.01 mg/dL, and the originals stay in local storage.
- **Glucose source label:** glucose shows as Abbott/CSV in Glooko, even for Dexcom. No route that keeps the native source has been found: the patient API's CGM PUT route returned "Not available".
- **Not uploaded:** meal descriptions, insulin concentrations and catalogue medication links.
- **Regions:** each region's hosts are the ones Glooko's own web app for that region uses (`<region>.api.glooko.com`). Only Europe has been tested with a real account. United States, Canada and Germany and France sign-in and sending haven't been tested with real accounts yet.
- **Not supported:** two-step sign-in and a supported public OAuth write route.

Earlier versions sent insulin through a virtual Omnipod pump-file route. **The current service doesn't use that route,** and its file encoder, ingestion checks and repair code have been removed. What remains (`PumpHistoryLog`, `LegacyPumpHistory.swift`) only decodes old stored history so existing installations can migrate:

- Insulin cut-over starts where the old route stopped, or at its unsent history start, so the same delivery isn't counted twice.
- Older native pump records keep their original labels and may appear in Glooko under *Insulet Omnipod System*.
- Glucose uses a new protected queue, separate from the retired glucose cache.

## Developer reference

| Path | Role |
|---|---|
| `GlookoKit/InsulinOutbox.swift` | Delivered-volume totals, saved insulin queue, names, amendments and exact readback |
| `GlookoKit/GlucoseOutbox.swift` | Saved CGM queue, replay checks, skipped readings, CSV sending, record and graph readback |
| `GlookoKit/CarbOutbox.swift` | Food identities, changes, deletion, confirmation and older meal migration |
| `GlookoKit/GlookoClient.swift`, `SyncReader.swift` | Session transport and complete paginated reads |
| `GlookoKit/SyncHealth.swift`, `SyncDiagnostics.swift` | Alert state and bounded diagnostic history |
| `GlookoKit/PumpHistoryLog.swift`, `LegacyPumpHistory.swift` | Account record and the retired route's saved history, decoded for the one-time insulin cut-over |
| `GlookoServiceKit/ReportingContext.swift` | LoopKit dose and settings adapter, source identity and recorded insulin name |
| `GlookoServiceKit/GlookoService.swift` | Lifecycle, account binding, history loading, send scheduling and credential recovery |
| `GlookoServiceKitUI/GlookoService+UI.swift` | Sign-in, status screen, status header and the shared warning style |
| `GlookoServiceKitUI/DiagnosticsView.swift` | Diagnostics, Check Glooko now and the shareable report |
| `GlookoServiceKitPlugin/` | Loop plugin discovery and principal class |
| `Tests/GlookoKitTests/` | Standalone core tests |
| `Tests/GlookoServiceKitTests/` | iOS service, persistence, Keychain and intercepted-transport tests |
| `Documentation/Loop/` | Current next-dev host integration and the historical dev patch |

### UI conventions

- The screens are a native grouped form that matches Loop's other services.
- Every problem uses one `GlookoWarning` view: a red triangle with plain text. Red means a warning only. Orange is avoided because Loop uses it for insulin.
- Accessibility identifiers (`glooko-health`, `glooko-insulin-enabled`, `glooko-glucose-enabled`, `glooko-upload-now`, `glooko-live-check` and so on) are kept stable for UI automation.

### Request identity

Requests identify this project honestly:

```http
User-Agent: Loop-GlookoService (+https://github.com/Nutcasey/GlookoService)
```

What the client never sends:
- a `deviceInformation` header or login-body field;
- a made-up device ID or serial;
- a Glooko app version, build number or Git hash;
- the Glooko website's `Origin` or `Referer`, including on glucose CSV uploads.

The login body carries the account credentials under the endpoint's `user` or `userLogin` key.

Write routes:
- `PUT /api/v2/insulins`
- `PUT /api/v2/foods`
- `POST /api/v3/device/file/upload?extractorName=LibreviewCSV` for glucose

A sync-complete request follows each submission. Legacy meal records can be retired during carb migration.

### Building and testing

For the standalone core:

```sh
swift test
```

For the iOS adapter:
1. Build the matching workspace products first.
2. Run the **GlookoServiceTests** scheme on a simulator. Its host intercepts HTTP and never contacts a real Glooko account.

Simulated Keychain access needs a suitably signed test host; ad hoc simulator signing was used for the documented runs.

`project.yml` is the XcodeGen source. After adding source files, regenerate `GlookoService.xcodeproj` and include it in the change. The UI framework records its own Git commit, dirty flag and build date, which appear under **Help → Build**.

## Verification

The **7 November 2026** insulin changes were driven on a simulator built from upstream `next-dev` (Loop `f161c29e`, LoopKit `c6192c6e`, host patch only) against a Glooko test account. A logged dose arrived as manual, Apple Health doses reached the service, and with the pump check temporarily forced open in a throwaway build they arrived as device entries, including a deletion and an instant basal counted in its hour. **35 core tests** passed in the same four time zones. **23 iOS service integration tests** passed on one full run and had one failure on another: `testGlucoseDefaultsOnSupportsDexcomLibreAndPersistsOffWithoutLosingPendingReadings` is intermittent, including on the unchanged code.

The **31 October 2026** review fixes passed **34 core tests** (in London, India, Nepal and Newfoundland time) and **22 iOS service integration tests** on two consecutive runs. New cases cover the repeated hour when clocks go back and a conflicting reading already in Glooko (both skipped without stalling glucose), carbs from other apps, local basal hours in a half-hour zone, the cut-over for queues saved by earlier versions, and saved pump-file histories loading as before. On the `loop` simulator, the build installed over existing saved state reported *Up to date*, showed the skipped-readings count, and sent, confirmed and deleted a Loop carb.

The **30 October 2026** review repairs passed **46 core tests, 19 iOS service integration tests and eight LoopKit dose-query tests**. Coverage includes pruning and old-cache upgrades, in-flight glucose replacement, transient authentication failures, re-sign-in recovery, historical clocks, disabled-stream alerts, diagnostic redaction and source filtering. Four portable regression cases also failed against the original revision for the intended reasons.

Earlier acceptance and deployment evidence, recorded on **29 October 2026**:

| Area | Evidence |
|---|---|
| Core | 42 passing tests: request identity, names, original amounts, persistence and old-cache upgrades |
| iOS service | 14 passing integration tests: default-on glucose, disabling and restart persistence, Dexcom/Libre units, source filtering, history loading, cancellation, retry and damaged storage, alongside insulin and carbs. Rerun after the settings redesign with 0 failures |
| Isolated live API | Names added to existing entries, replay without duplicates, a synthetic name corrected and cleanup verified |
| Simulator workflow | Sign-in, cancellation, alerts, carb create/edit/delete, repeated sending, restart recovery and simulator-insulin exclusion |
| Settings redesign | Every screen exercised on the `loop` simulator: insulin on/off with the pump guard, live check, expired-session header, delete dialogue (cancelled), sign-in, light and dark mode |
| Device | A real iPhone (Omnipod 5, Dexcom G7): 91 glucose readings matched stored records and graphs with no duplicates, and all 21 insulin entries matched. After the redesign: *Up to date*, 22 insulin entries, glucose current, closed loop unaffected |
| Glucose live API | Two synthetic readings matched in raw CGM records and graphs; replay made no duplicates and all 12 existing readings were unchanged |

The two synthetic CGM points stay in the isolated test account, because deleting individual CGM points through this importer isn't established. No synthetic glucose is sent to the clinical account.

Further detail from those runs:
- Simulator: the carb cycle reused one Glooko food ID through 27 g → 34 g → deletion, and all 227 existing insulin and 14 food records were unchanged.
- Phone: the honest request identity, with all 20 existing insulin entries matched.
- Glucose on the phone: at 18:07:39 GMT a read-only check matched 91 real readings in records and graphs, with 0 duplicate minutes, and 21 insulin entries.

Tests with catalogue-linked rapid-acting insulin showed unwanted basal-to-bolus reclassification. Text-only names with no medication link kept both delivery kinds correct in raw records, graphs and the tested statistics.

These checks don't certify every pump, region, background state, historical date or Glooko report. Glooko controls its own row layout; what the plugin verifies is the uploaded name and delivery data.

See the [screenshot provenance](Documentation/Screenshots/README.md) for capture details.

## Licence and artwork

Code is available under the [MIT licence](LICENSE). Glooko and Loop names belong to their owners. The service icon comes from Glooko's [App Store listing](https://apps.apple.com/gb/app/glooko-track-diabetes-data/id471942748).
