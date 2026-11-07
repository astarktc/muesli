# fork-infra — running our own build of Muesli

We run a **personal build of Muesli**: an upstream release tag plus our patch commits plus this
directory as one `fork-infra:` commit, rebuilt whenever we absorb a newer tag. Auto-update is off by
construction, so an upstream release never replaces it. Both Macs run the same build: the MacBook
Pro (build machine) and the work Mac. Test, build, deploy, install and update go through the five
scripts here.

## The stack

```
Muesli-HQ/muesli tag vX.Y.Z[-preprod.N]  ← what upstream ships to testers (preprod) and users
patched (this repo)                      ← our patch commits, then ONE fork-infra commit
```

- **Remotes:** `upstream` = Muesli-HQ/muesli, `origin` = astarktc/muesli (backup of every branch).
- **`patched`** is the branch we build. `git log $(git describe --tags --abbrev=0 patched)..patched`
  is the whole fork.
- **We absorb at tags, never at `main` HEAD.** `main` merges several PRs a day (about 1,200 commits
  in 90 days); release and preprod tags are the states upstream itself puts in front of people. The
  newest tag of either kind is the default; `update.sh --releases-only` skips preprods.
- **Each patch also lives alone on its PR branch** (upstream `main` + that patch only), as offered or
  to be offered upstream: `auto-stop-on-meeting-end`, `auto-record-detected-meetings`,
  `aec-realign-after-mic-gap`. The PR branches
  stay on `main`, so their commit and `patched`'s differ in base but not in diff. Fix a patch on its PR
  branch first, then replay it here: `git rebase -i <base tag>`, replace that patch's `pick <old>`
  line with `pick <PR branch head>`, and confirm that
  `git range-diff upstream/main..<PR branch> <base tag>..patched` shows `=` for it.
- **Upstream stance:** the maintainer declined both behaviours as defaults (issue #650, auto-stop:
  "users reported meetings automatically ending"; issue #666, auto-record: "detection has a lot of
  false positives"). Both patches are therefore opt-in settings, off by default. Drop a patch once
  upstream ships equivalent behaviour; keep it while it serves us otherwise. Upstream has its own
  opt-in auto-stop (`meeting_auto_stop_enabled`), which watches the call app's power assertion for
  Zoom, Teams, Webex and browsers; ours is the fallback for every other tracked meeting (a Slack
  desktop huddle, FaceTime) until upstream covers those.
- **Upstream-bound fix:** `aec-realign-after-mic-gap` (issue #747) fixes a bug, filed with an offer
  of a PR. It has no setting. Drop it when upstream fixes the issue.
- **Own patches, not offered upstream:** `send-to-remote` (Send to another Mac) and `voiceprints`
  (speaker names and voiceprints), both below. Each branch sits on the base tag rather than `main` and
  holds several commits; replay them all, in order, with
  `git range-diff <base tag>..<branch> <base tag>..patched` showing `=` for each. When the base moves,
  rebase each branch onto the new tag first. Upstream names speakers from the summary, the call
  window, the calendar and Contacts (since 0.8.8), but recognizes no voices, so `voiceprints` stays.
  Drop it once upstream recognizes a voice across meetings (roadmap #638, or a successor of PR #782):
  then move the exemplars into upstream's store rather than rebase the patch.
- Commit fork-infra edits as `git commit --fixup=':/^fork-infra:'`; `update.sh` autosquashes them into
  the one fork-infra commit.

## Our settings (config.json, snake_case)

| Key | Default | Effect |
| --- | --- | --- |
| `stop_recording_when_meeting_ends` | `false` | A detected, calendar or joined recording stops when its "Meeting signal lost" warning times out unanswered: source gone 20 s, then **speech in the call** quiet 45 s, then a 30 s countdown. Speech in the call is remote (system-audio) speech, and the user's own microphone speech while another app than Muesli (the call) still holds the microphone, by Control Center's attribution; once no other app holds it, microphone speech is ignored, so talking on in the room after hang-up does not keep it recording. Speech in the call cancels the countdown, and the warning returns after another 45 s of quiet in the call. Closing the warning keeps recording. Manual recordings and "Scheduled time ended" never stop. With the setting off, speech on either side defers and closes the warning as upstream does. While upstream's `meeting_auto_stop_enabled` is on, a source its assertion observer watches (Zoom, Teams, Webex, a browser) is stopped by upstream's rule alone once the observer has seen the call's assertion: our warning stays advisory there, and a countdown of ours already running closes. A browser tab that hands its call to the Teams, Zoom or Webex app is watched through that app from then on. A watched call whose assertion never shows, and every other source, keeps this stop. Settings title: "Stop recording when the meeting signal is lost". |
| `auto_record_detected_meetings` | `false` | A strong detection starts recording without the prompt and shows "Recording started" with Stop/Discard. Needs `show_meeting_detection_notification` on. Strong: a meeting app holds the mic; a meeting link is open in the browser holding the mic; mic + camera; a call-capable app holds the mic during a calendar event. Everything else still prompts; muted apps and prompt suppressions still apply. |

Upstream's `enable_screen_context` ("Meeting Context") is off on both Macs: on, it screenshots the call
window and sends its text to the summary model. Off, the summary still names speakers, from the
transcript alone (Speaker names, below).

Both settings in the table are also in Settings → Meetings (Recording, and under Auto-detected meetings). Edit
`~/Library/Application Support/Muesli/config.json` only while Muesli is quit; it rewrites the file.

## Send to another Mac (`send-to-remote`)

Settings → Meetings → Send to Another Mac holds this Mac's name and the other Macs (an ssh
destination each); the meeting's Export menu, the list's context menu and the selection bar
send. The selection bar comes from the list header's Select button (shown once another Mac is
configured; each row becomes a checkbox until Done) or from ⌘/⇧-click on rows. Settings and the sender's record are in `meeting-transfer/` in the support directory
(`settings.json`, `sent.json`); the receiver's map from origin meetings to local ones is the
`muesli_transfer_origins` table in `muesli.db`, ours and not upstream's (`database-schema.md` has
the details).

- **Transport:** `/usr/bin/ssh` in batch mode with the user's keys, agent and `~/.ssh/config`, one
  connection per meeting. The bundle streams as a `/usr/bin/tar` archive into a `mktemp` directory on
  the other Mac, and its `/Applications/Muesli.app/Contents/MacOS/muesli-cli transfer receive` (or
  `~/Applications/…`) imports it through the store. The app need not run there; a running one
  reloads on a Darwin notification. No rsync and no scp.
- **Same transfer format on both Macs:** the receiver refuses a bundle from another
  `MeetingTransfer.formatVersion`, and the sender shows the refusal; different app versions of the
  same format send fine, so the Macs need not be deployed in lockstep.
- **The other Mac** needs Remote Login and muesli in Applications; nothing is configured there.
- **Diagnose** with `ssh <host> /Applications/Muesli.app/Contents/MacOS/muesli-cli transfer hello`
  (its install id, name and version) and `… transfer inventory --origin <sender's install id>`
  (the sender's meetings it holds; the sender's id is `instanceID` in its
  `meeting-transfer/settings.json`).

## Speaker names and voiceprints (`voiceprints`)

Name a speaker once and later meetings name them by voice.

- **Name by hand:** in a meeting's Transcript, click a line's "Speaker 2" label, or right-click the
  line → **Name Speaker 2…**. The picker lists the meeting's people first, then People search, then "New person" for the
  typed name, and shows the label the transcript will use (editable). Naming rewrites that speaker's
  line prefixes in the transcript, adds the person to the meeting's People, and keeps the speaker's
  voice for the person. The same menu has Rename…, Unname and Forget <name>'s Voice…. A meeting
  still recording or processing cannot be named.
- **Recognition:** when a live meeting stops, each system-audio speaker's voice is matched against
  the people with voices: the meeting's calendar people if it has any (0.65 cosine, 0.10 lead),
  else everyone (0.75, 0.10 lead); best exemplar per person; never you. A match names the lines,
  marked **auto** until confirmed (right-click: Confirm, Undo Auto Name); a weaker one from 0.50
  is a suggestion (This Is <name>, Not <name>). Confirming or accepting adds the person to the
  meeting's People, as naming by hand does (you excepted). The **Speakers** button left of the transcript's
  Copy lists the meeting's speakers with talk time and score, and the same actions.
- **The summary names speakers too** (upstream): every summary, Re-summarize included, may replace
  "Speaker 2" with a name it is sure of, and add people it finds to the meeting. Such a name teaches
  no voice; click it and pick the person to do that, or right-click → **Not <name>** to take it
  back from that speaker. It never renames a speaker you or a voice named, one whose automatic name
  you turned down, a name it did not give itself (a meeting received with names), or a
  name shared by several segments of a resumed meeting. A label
  that is not a speaker's own (an import without timestamps, "Others") opens upstream's
  rename popover instead, which changes the label only. "You" is not clickable.
- **You:** People → a person → **This is me** (or the backfill's first question) makes them you.
  With "Identify in-room speakers" on, the microphone's "Local speaker N" voices are matched
  against yours only at stop: a match reads **You** (auto, with undo), the others stay "Local
  speaker N". Right-click an in-room speaker → **This Is Me** to enrol your voice. A resumed
  meeting numbers its new call and in-room speakers on from the earlier session's ("Speaker 3",
  "Local speaker 3"), so the earlier speakers keep their names and voices.
- **Past meetings (backfill):** People → **Identify speakers in past meetings…**. It scans every
  meeting with a saved recording and generic labels, in the background (cancellable; Start again
  resumes), diarizing the saved mix only for voices and aligning them to the labels the live
  transcript already has; it never re-transcribes or re-summarizes. The review list proposes: a
  one-on-one's other invitee (an invite with one person besides you) for its remote speaker
  holding at least 75 % of the remote "Speaker N" lines, "Others" aside (checked, no voice
  needed; `SpeakerBackfillPolicy.dominantShare`), and the same invitee for each other remote
  speaker of that meeting, unchecked, under "possibly the same person" (no speaker at 75 %, no
  one-on-one proposal); Match again gives meetings scanned before this rule its proposals,
  leaving decided rows alone; your own "You" lines as your voice, and,
  after **Match again**, voice matches against the voices enrolled since (checked at the live
  auto bars, unchecked from 0.40: `SpeakerBackfillPolicy.savedRecordingThresholds`) and in-room
  speakers who sound like you as You. Accept (or **Accept all checked**) names through the
  confirm path, so the voice becomes an exemplar; Reject does not propose that person again;
  Applied → Undo puts a meeting's labels back. A ▶ plays the speaker's own voice: the longest
  stretch (2–8 s) of its diarized cluster within its lines, stored at scan time in
  `sample_start`/`sample_seconds`. A speaker with no voice has no ▶ and reads "no voice found
  in the recording; proposed from the invite"; a voiced row from a scan that stored no sample
  has no ▶ either. When those columns are first added to an existing table, each meeting
  whose rows are all `mix` and none named or decided (manual, auto, confirmed, rejected) is
  scanned once more through the failed-scan retry, which stores the samples. Then send the
  renamed meetings to the work Mac with Replace. A tick holds only for the proposal it was
  given to: when Match again proposes someone else for the speaker, or the match drops to
  unchecked, the tick goes, and Accept and Reject act only while the speaker still proposes
  the person shown. The scan stops within one window of the recording when a meeting starts
  recording and scans that meeting again once it ends; a transcript edited during a scan is
  aligned again before anything is written; a recording that fails to diarize still offers its
  one-on-one and is scanned again by the next Start (three tries), and a speaker accepted
  meanwhile gets its voice then. A meeting whose speaker rows all went stale (a Replace with
  new lines) is queued again.
- **The call's audio track:** Settings → Meetings → Recording → "Keep the call's audio track"
  (`keep_meeting_system_audio`, on): the call's own 16 kHz mono track (about 115 MB/h) is kept
  beside a saved recording as `<recording>.system.wav` in `system_audio_path`. Deleting the
  meeting or declining its recording deletes it; Send never carries it.
- **Re-transcribe** keeps names: the new speakers are matched against the people the old rows
  named (their old voices and exemplars, at most 20 per person by the cap's rule); a strong
  match gets the name back as auto, a weaker one is a suggestion.
- **Voices:** only a name given by hand or a confirmed match becomes an exemplar; at most 20 per
  person, each from at least 10 s of speech, the most redundant dropped past the cap, and a name
  given by hand never dropped for a confirmed automatic match. Two people merged in People are
  matched by the 20 the same rule keeps from both; nothing is deleted, so undoing the merge
  gives each its own voices back. **Forget <name>'s Voice…** deletes every voice stored for the
  person, merged people's included, and its dialog gives that number. Constants:
  `SpeakerVoiceprintMatcher`
  and `VoiceprintExemplars` in `MuesliCore/SpeakerVoiceprints.swift`, the backfill's in
  `MuesliCore/MeetingSpeakerBackfill.swift`.
- **Which lines are a speaker's:** a speaker row knows its lines by timestamp, a digest of the
  line's text, its occurrence and the count of lines sharing both
  (`MeetingSpeakerRewrite.LineRef`), never by label, so two speakers given one name stay apart
  even in the same second; a rename rewrites exactly those lines or fails. Delete one of two
  identical lines in one second and neither speaker keeps the one left. Edit Transcript, a Replace received from the other Mac and any other writer
  leave the rows alone; reads and every naming action check them against the transcript as it
  is (a retyped line is found again, lines that now carry another label take the speaker along
  without its name, a speaker with no line left is dropped).
- **Where names live:** in the transcript text, so Send with Replace carries them to the work Mac,
  which needs only the transcript view's name-label rule (no transfer format change). Voiceprints
  never leave this Mac: `muesli_meeting_speakers`, `muesli_voiceprints`, `muesli_speaker_self` and
  `muesli_speaker_backfill_failures`
  (`database-schema.md`, "Speaker names and voiceprints") are not in Send's bundle, CloudKit,
  exports or logs.

## Build — `fork-infra/build.sh`

```
fork-infra/build.sh [--version X.Y.Z-qm.N] [--identity <SHA-1>] [--swiftpm]
```

Runs upstream's `scripts/build_native_app.sh` (the release path: xcodebuild for App Intents metadata,
plus `muesli-cli`, LocalVQE and AutoType bundling) with our deltas, then verifies and packages:

- installs into `release/Muesli.app`, never `/Applications`;
- `SUFeedURL` empty, so `AppDelegate` never creates the Sparkle updater (no update checks at all);
- `scripts/MuesliLocalOnly.entitlements`: no iCloud/CloudKit or APNs (they need a provisioning profile);
- TelemetryDeck unconfigured, so telemetry is off;
- bundle id `com.muesli.app` and support dir `Muesli`: the same data, config and models as the
  official app;
- version from `fork-infra/VERSION` (`X.Y.Z-qm.N`; bump N for every build that gets installed). The
  script refuses an `X.Y.Z` below the base tag's, so our build never sorts below the upstream
  release it replaces;
- LocalVQE required (built on first use into the gitignored `native/MuesliNative/LocalVQE/lib/`);
- signed with our Apple team identity (next section), refusing to build without it. The app,
  `muesli-cli` and AutoType (`MuesliCotypist.app`) are re-signed with a designated requirement that pins the team, and
  verified: Team ID present, requirement exact.

Output: `release/Muesli.app`, `release/Muesli-<version>.zip` + `.sha256`, `release/BUILD-INFO.txt`
(commit, base tag, patches, signing identity, designated requirement, CDHash). `release/` is
gitignored. The script refuses a dirty tree and a `patched` that does not sit on an upstream tag.

Prerequisites on the build Mac: Xcode with Swift ≥ 6.3, the Metal Toolchain component
(`xcodebuild -downloadComponent MetalToolchain`), `brew install xcodegen cmake`, and the signing
identity. One SwiftPM cache serves builds and tests: `~/Library/Caches/muesli-spm/qm-release/`
(`swiftpm/` for SwiftPM, `xcodebuild/` for DerivedData). A cold build takes minutes; later ones are
incremental.

## Signing identity — Apple Development, team N66437Y9GD

| | |
| --- | --- |
| Identity | the newest valid `Apple Development: …` certificate in the build Mac's login keychain whose OU is team `N66437Y9GD` (the operator's free personal team); `build.sh` picks it by team, `--identity <SHA-1>` overrides |
| Designated requirement | `identifier "com.muesli.app" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.1] exists and certificate leaf[subject.OU] = "N66437Y9GD"`; `muesli-cli` and AutoType the same with their own identifiers |
| Renewal | before 2027-11-08 in Xcode → Settings → Accounts → Manage Certificates (QM-356, shared with T3 Code and Skills Hub). A renewed certificate of the same team satisfies the same requirement, so nothing is re-granted |
| Hardened runtime | none: nothing is notarized, so neither it nor library validation is needed |

Why the team: Muesli keeps its credentials (the ChatGPT login, API keys) in **legacy** login-Keychain
items (`KeychainCredentialVault`: a `SecAccess` with trusted applications, not the data-protection
keychain). Such an item also has a partition list, which admits code by Team ID, or, for code without
one, by each build's cdhash. A self-signed identity never carries a Team ID, so every rebuild raised a
login-keychain password prompt; with the team, the partition is `teamid:N66437Y9GD` and rebuilds pass
silently (QM ADR-0017). Privacy (TCC) grants and the items' ACLs record the designated requirement,
which pins the team rather than one certificate.

The work Mac needs no identity: it installs the zip built here, with the same signature.

## Signature costs — read before the first install

The official app is signed with the maintainer's Developer ID (team 58W55QJ567). Ours is signed with
our team, so macOS treats it as a different program for everything keyed to the code signature.
Switching a Mac to our build costs the following once; our rebuilds and certificate renewals keep
the same designated requirement and cost nothing again:

1. **Privacy (TCC) grants** — microphone, system audio capture, screen recording, accessibility,
   input monitoring, calendar, contacts, automation — must be granted again. Run the first install
   with `--reset-privacy` (`tccutil reset All com.muesli.app`), or macOS may silently deny grants it
   recorded for the old signature (Accessibility can show "on" while the app is not trusted).
   TCC records the designated requirement, so grants survive our rebuilds.
2. **Keychain.** Since 0.8.6 (preprod) upstream moves credentials into the login Keychain on first
   launch: the ChatGPT login (`chatgpt-auth.json`, then deleted), API keys and custom headers (removed
   from `config.json`), OpenRouter and Google Calendar tokens. Each item's ACL lists the app and
   `muesli-cli` by designated requirement, and its partition list admits our team. An item created
   under another signature raises one login-keychain password prompt for the new one: answer
   **Always Allow**, which adds our requirement and `teamid:N66437Y9GD`. If a build reads "signed
   out", sign in again and re-enter keys. Going back to the official app may not read items our
   build created. Stale items are
   `com.muesli.credentials.<sha256 of the support dir path>` in Keychain Access; delete them there if a
   save keeps failing.
3. **iCloud/CloudKit and push** are absent from this build. iCloud Sync must stay off (it is off in our
   config); turning it on cannot work here.
4. **AutoType** (experimental, off by default) is signed with our team like the app; it was not
   tried with this build.
5. **Launch at login** registered by the official app may need re-enabling in Settings.
6. **Gatekeeper**: a locally built app carries no quarantine flag and launches. The zip copied to
   another Mac does: `install.sh` clears `com.apple.quarantine` on the installed copy.

## Deploy — `fork-infra/deploy.sh` (both Macs, every build)

```
fork-infra/deploy.sh --remote mac-uni-auto [--reset-privacy]   # work Mac first
fork-infra/deploy.sh --local [--reset-privacy]                 # MacBook Pro last
```

Every build that gets installed goes to **both Macs**, the same artifact, the same way: the work Mac
first, then the MacBook Pro. `deploy.sh` takes `release/Muesli-<VERSION>.zip` and refuses it unless
it matches its `.sha256`, carries `fork-infra/VERSION` and is signed with our team (Team ID and the
exact designated requirement). `--remote` copies the zip, its `.sha256` and `install.sh` to
`~/.local/share/muesli-qm/` on the host, re-checks the hash there and runs `install.sh --quit
--launch` on it; `--local` runs the same on this Mac. Both then check the installed version,
signature, Team ID and that Muesli is running again, and print `DEPLOY OK`. The remote keeps its
rollback copies in `~/.local/share/muesli-qm/release/previous/`. Pass `--reset-privacy` when a Mac
switches signature (from the official app or another identity); its operator then grants the
privacy prompts on that Mac's screen. A recording in progress on either Mac stops the deploy there.

## Install — `fork-infra/install.sh`

```
fork-infra/install.sh [--app <Muesli.app>] [--quit] [--reset-privacy] [--accept-adhoc] [--launch] [--dry-run]
fork-infra/install.sh --rollback [--quit] [--reset-privacy] [--launch]
```

With the operator present (privacy prompts follow the first launch). The script:

1. refuses an artifact with a Sparkle feed, and an ad-hoc build without `--accept-adhoc`;
2. refuses while Muesli runs unless `--quit`, and never quits during a recording (a meeting row
   with `meeting_status = 'recording'` and no `deleted_at`: discarding a recording soft-deletes its
   row and leaves that status behind, so deleted rows do not count);
3. backs up in place, in `~/Library/Application Support/Muesli/`: `muesli.db` through SQLite's backup
   API, and `config.json` without its credential fields;
4. moves the replaced app to `release/previous/Muesli-<version>-<ts>.app`, installs with `ditto`,
   verifies version and signature;
5. with `--reset-privacy`, resets the bundle's privacy grants; with `--launch`, opens the app with a
   scrubbed environment.

Logs go to `/tmp/muesli-qm-install-<ts>.log` on the Mac being installed. `deploy.sh` is the normal
way in; run `install.sh` directly only for a one-off. Rollback: `install.sh --rollback` reinstalls the newest app in
`release/previous/`; then sign in again (point 2) and, if needed, restore the database backup.

**Data direction.** A newer upstream base migrates the database and config forward on first launch
(the schema changes since 0.8.5 checked so far are additive: new tables and columns). An older official
release may not understand everything; the in-place backups are the way back.

## Update — `fork-infra/update.sh`

```
fork-infra/update.sh [--tag vX.Y.Z[-preprod.N]] [--releases-only] [--old-base <ref>]
                     [--no-push] [--no-build] [--version X.Y.Z-qm.N]
```

Fetches upstream tags, picks the newest release or preprod tag (`--tag` names one;
`--releases-only` skips preprods), replays exactly our commits from the current base tag onto it
(`rebase --autosquash --onto`), pushes `patched` to `origin` (force-with-lease), then runs
`build.sh`. It stops at a rebase conflict: resolve, continue, then push, test and build by hand. The
PR branches stay on `upstream/main`; rebase one only when offering it upstream. Then:

1. **Triage each patch against the new base by invariant, not by conflict** (below). A clean replay
   does not prove a patch still covers its concept; a conflict does not mean its intent is obsolete.
2. **Test**: `fork-infra/test.sh` on `patched`, and on the pure tag through a copy (the tag has no
   `fork-infra/`: `cp fork-infra/test.sh /tmp/ && git checkout <tag> && /tmp/test.sh`). It runs
   the three CI shards and any legacy-unsharded suites (`scripts/ci_unsharded_test_suites.txt`, empty at v0.8.8, which
   no shard runs) with build.sh's SwiftPM cache and prints
   one count line per run. Upstream can ship red tests: a failure on the pure tag is upstream's, not a
   patch's. Two `QoLTests` indicator-hover tests and `MeetingNotificationControllerTests`' reconnect-feedback
   test are timing-sensitive under load and fail now and then; rerun before triaging.
3. Bump `fork-infra/VERSION` (fixup commit; `build.sh` refuses a version below the base tag), build,
   then deploy to both Macs with the operator (Deploy, above).

### Per-patch invariants to grep on every new base

- **Stop recording when the meeting ends** (`auto-stop-on-meeting-end`). `MeetingAutoStopPolicy.swift`:
  `MeetingSignalLossResponse.stopAfterWarning` and `stoppingWhenMeetingEnds(_:)` (only `.warnOnly`
  becomes a stop; `.transcriptInactivity` and `.none` never do); `MeetingSignalLossPromptState`
  `isStopPending`, set only by `markPromptPresented(response:)` and cleared by user dismissal, source
  recovery, speech in the call, `markAutoDismissed` and `resetForRecording`; `markTimedOut()`.
  Channels: `noteTranscriptActivity(now:channel:otherAppHoldsMicrophone:)` counts as speech in the
  call remote (`.system`) activity and microphone activity with `otherAppHoldsMicrophone`; it returns
  false (warning stays, stop stays pending) for any other or unattributed activity during a pending
  stop, and re-arms the warning on speech in the call; `hasRecentTranscriptActivity(now:quietPeriod:response:)`
  reads only speech in the call (`lastCallSpeechAt`) for `.stopAfterWarning`. `MuesliController`: both
  live transcript callbacks (`onChunkTranscribed`, `onPartialTranscript`) pass
  `MeetingTranscriptChannel(liveSpeaker:)`, which relies on `MeetingSession` labelling microphone text
  "You" (grep it); `noteMeetingTranscriptActivity` passes `MeetingMonitor.otherAppHoldsMicrophone`
  (Control Center's mic attribution without Muesli's own bundle; the monitor runs while the stop is
  armed) for microphone speech, and closes the warning only when the state says so; `presentMeetingSignalLossPromptIfNeeded` computes the
  response from `config.stopRecordingWhenMeetingEnds` once, uses it for the quiet check and
  `markPromptPresented`, and stops only from `onAutoDismiss` via `markTimedOut()`;
  `showMeetingEndNotification` must not replace a warning with a pending stop. The fallback to
  upstream's assertion auto-stop: `MeetingAutoStopPolicy.meetingEndStopper` (`MeetingEndStopper`
  `.assertion` exactly when `meeting_auto_stop_enabled` is on, `MeetingAutoStopSource.assertionTarget`
  is non-nil, the condition `syncMeetingAssertionAutoStop` arms the observer on, and the observer has
  seen the call's assertion, `MeetingAutoStopObserver.hasObservedAssertion`), read through
  `activeMeetingEndStopper` both when the warning is shown and again in `onAutoDismiss` before
  stopping. The hand-off: the observer's `start(…onAssertionObserved:…)` fires when
  `hasObservedAssertion` turns true (first sight, and again after `resetObservation`), and the
  controller's `handOffMeetingSignalLossStop` then asks `MeetingSignalLossPromptState.noteMeetingEndStopper`,
  which cancels a pending stop on `.assertion` without a user dismissal, and closes the warning.
  That sight is the only way into `.assertion`, because switching the setting on or refining the
  source starts a fresh observer that has not seen it; if upstream ever lets an observer start
  already observed, or makes `.assertion` reachable another way, hook that path too.
  If upstream changes when its observer arms (`assertionTarget`, `syncMeetingAssertionAutoStop`),
  keep `meetingEndStopper` equal to it. A recording of a meeting link (calendar, Join) starts with
  a URL-only source that must first be seen before it can be lost: in `MeetingCandidateResolver`'s
  calendar branch, a meeting app holding the mic (`bestCalendarMeetingAudioProcess`) beats a browser
  tab that does not show the event's own room (Teams' launcher page left behind by opening a Teams
  link while the Teams app runs the call); if upstream reorders that branch, keep the app winning.
  A recording bound to a browser tab on a Teams, Zoom or Webex room follows the provider's own app
  once it holds the mic with no room URL (`MeetingAutoStopPolicy.isNativeAppHandoff`, provider from
  the source's room URL or candidate id), and `MeetingAutoStopSource.refined(with:)` rebinds
  `sourceBundleID` to it. That includes a source with `requiresExactRoomMatch` (Join & Record, the
  calendar recording switches) once a tab showed its exact room, since nothing else binds it to a
  browser; before that, the provider's app on the mic never binds such a source (`matches`' URL-only
  branch), as it may still be the previous call. After the rebind `assertionTarget` becomes the app's and upstream's stop watches the
  app's call assertion; another provider's app or a conflicting room never matches. If upstream
  adds a provider app to its desktop-refine table (`providerApps`) or an assertion target, keep
  the two in step.
  Decisions go to the unified log, category `MeetingAutoStop` (below). If upstream adds another
  end-of-meeting warning, another path that closes that warning, another live transcript callback, a
  new speaker label, or a new source-tracking start origin, the patch must cover it.
- **Keep meeting AEC aligned across mic capture gaps** (`aec-realign-after-mic-gap`).
  `MeetingNeuralAec.processStreamingMic(_:capturedAt:)` inserts silence before a mic block that starts
  at least `minimumMicGapFrames` (200 ms) after the previous block's host-clock end, bounded by the
  system lead (`systemAbsoluteEndSample - micSamplesReceived`, itself at least 200 ms);
  `resetForStreaming()` clears `lastMicCaptureEndFrame`. `MeetingSession.enqueueRealtimeMicSamples`
  is the only mic feed into the AEC and calls that overload with `audio.startFrame`, adding the padded
  span to `screenMicSpans` before the block's span. If upstream adds another mic path into the AEC,
  or moves the AEC timelines to host time, re-check or drop the patch. Diagnostics:
  `aec.micGapCount` / `aec.micGapPaddedFrames` in `diagnostics.json`.
- **Signing path**: `build.sh` relies on upstream's local-signing path in
  `scripts/build_native_app.sh` (`MUESLI_SKIP_SIGN=1` + `MUESLI_SIGN_IDENTITY`: signs every nested
  binary, framework and the app with the given identity, no hardened runtime) and then re-pins the
  app, `muesli-cli` and AutoType. If upstream reworks that path or bundles new nested code that
  reads the Keychain, extend the re-pin.
- **Send to another Mac** (`send-to-remote`). New files only, apart from hooks: `MeetingTransfer*.swift`
  and `DictationStore+MeetingTransfer.swift` in MuesliCore, `TransferCommand.swift` in the CLI,
  `MeetingTransferCenter.swift`/`MeetingTransferViews.swift` in the app. The receiver writes the
  `meetings` row through `withChatDatabase` with its own column list (`transferMeetingColumns`), and
  the sender reads the same columns. Participants go through the store's own path
  (`upsertMeetingParticipants`, `suppressMeetingParticipant`, `resolveMeetingPerson`,
  `MeetingParticipantSource`, made internal in `DictationStore.swift`: the one upstream-file hook),
  so each resolves into upstream's People model (`meeting_people`, `person_id`); if upstream
  renames or splits that path, follow it. Only `email:` and `calendar:` identifiers travel as is
  (`MeetingTransfer.isPortableIdentifier`); every other one becomes an opaque id of its own
  snapshot (keeping an `ocr:` prefix, which upstream reads as "found by a summary: suppress, never
  delete"), so several sources of one person keep a row each and a replace upserts the same rows.
  Each participant's `person` is an opaque id of the sender's person, which the receiver registers
  as one more identifier of its own person (`resolveMeetingPerson`) so later meetings join it. The
  bundle never carries person ids, merges or Contacts identifiers. The notes travel with their layout
  (`notes_layout_version`, `previous_notes`) and `MeetingTransferNoteImages` carries the files they
  show, by the app's own rule (`MeetingNoteImages`: the reference pattern, the folder and the
  `.image`/`.jpg` names); if upstream changes that rule, or keeps another file per meeting, follow
  it. `meeting_speaker_attributions` never travels, and a replace deletes the receiver's rows. A new identifier kind that
  means the same person on every Mac goes into `isPortableIdentifier`. When upstream adds a `meetings` column that belongs to the
  meeting's record, or a table hanging off a meeting (like `meeting_participants`), add it to the
  snapshot, the manifest and `MeetingTransfer.formatVersion`. **`muesli_transfer_origins` is our
  table**, not upstream's: created lazily (`CREATE TABLE IF NOT EXISTS`) inside the receive's
  transaction in `DictationStore+MeetingTransfer.swift`, never by `migrateIfNeeded`, with no foreign
  key. Keep it out of upstream's migrations; if upstream ever adds a table of that name, or starts
  rebuilding or enumerating all tables (a reset, a copy, a schema check), re-check it. A replace
  reads `meetings.meeting_status` to refuse a meeting that is `recording` or `processing`; if
  upstream adds another in-progress status, include it. Hooks to re-check: `MuesliController`
  starts `MeetingTransferCenter.shared` beside the `dataDidChange` observer;
  `SettingsView.meetingsSettingsPane` holds the section; `DashboardRootView` owns the picker, the
  replace question and the progress banner for every page and puts the center in the environment;
  `MeetingsView` adds the selection, the header's Select button (`MeetingTransferSelectButton`, select
  mode in `MeetingTransferRowSelection`) and the sent/received badges; `MeetingListItemView` has the
  `accessoryBadge` slot; `MeetingDetailView`'s Export menu and metadata rows;
  `MeetingTransferTests` and `MeetingTransferPresentationTests` in the meetings shard.
- **Speaker names and voiceprints** (`voiceprints`). New files: `MeetingSpeakerLabels.swift`,
  `SpeakerVoiceprints.swift`, `MeetingSpeakerBackfill.swift` and `DictationStore+Voiceprints.swift`,
  `+SpeakerBackfill.swift`, `+SpeakerRetranscription.swift`, `+SystemAudioTrack.swift` in
  MuesliCore; `MeetingSpeakerCapture.swift`, `MeetingSpeakerNamingViews.swift`,
  `MeetingSpeakerBackfillViews.swift` and `MuesliController+SpeakerNames.swift`,
  `+SpeakerBackfill.swift`, `+SystemAudioTrack.swift` in the app. Hooks: `RecordedAudioDiarizationSession.process`
  calls `accumulateCentroids` before `clippedSegments` blanks the embeddings, so the embedding must
  still arrive on `TimedSpeakerSegment` (re-check when FluidAudio or the diarizer changes, and whether
  `wespeaker_v2` changed: a new embedder means `DictationStore.speakerEmbedder` changes and old
  exemplars stop matching until re-embedded); `TranscriptionCoordinator.diarizeRecordedAudioWithCentroids`
  and `diarizeSystemAudioWithCentroids`; `TranscriptFormatter.speakerLabels(for:)` must number
  speakers exactly as `merge` does; `MeetingSession.stop` diarizes the mic track with
  `diarizeRecordedAudioWithCentroids` and calls `meetingSpeakersRecorder` (system and mic
  observations) on the transcript as it will be saved: after `TranscriptFormatter.merge` and
  `applyingVocabulary` (a row knows its lines by their text), before the title and summary (if
  upstream moves diarization, merge, the summary or another text change, keep that order;
  `TranscriptFormatter.localSpeakerLabels` must number "Local speaker N" exactly as `merge` does);
  `MuesliController` sets the recorder beside `participantNamesProvider`, runs
  `purgeOrphanedVoiceData` at launch, after `deleteMeeting` and after `clearMeetings`, keeps the
  diarization of a re-transcription (`diarizeRecordedAudioWithCentroids` inside
  `RecordedTranscriptDiarization.apply`'s closure) and passes it to `meetingWasRetranscribed` after
  it saves (its labels come from the same `speakerLabels`, as `formatTranscriptWithSpeakers` merges),
  writes `system_audio_path` in `persistCompletedMeetingResult` (`keepMeetingSystemAudio`), deletes
  it in `deleteMeeting` and in the deferred recording decision's decline, and exposes
  `speakerNamesDatabaseURL`; `MeetingsView`'s People directory hosts `SpeakerBackfillEntry` and
  `SpeakerSelfBadge`; `SettingsView` and `MuesliSettingsDefinitions` hold `keep_system_audio`; `MeetingDetailView`: `MeetingTranscriptView`'s naming model, the label's click
  (`TranscriptChatBubble.onNameSpeaker`, before upstream's popover) and bubble menu with each bubble's
  line (`speakerLines`, kept with `displayedTranscript`; `MeetingSpeakerRewrite.linesByMessage` counts non-blank lines exactly as
  `TranscriptChatMessage.messages` numbers its ids; if upstream changes that numbering, follow
  it), and `MeetingSpeakersButton` in `contentToolbar`. The labels it rewrites are the formatter's
  `[HH:mm:ss] <label>:` lines; if upstream changes that line format, or adds a built-in label,
  update `MeetingSpeakerLabels` (`isBuiltInLabel` mirrors `isBuiltInSpeakerLabel`; a name label must
  also pass `SpeakerTranscriptRewriter.isLikelySpeakerLabel`, the parser's rule). **Upstream's own
  names** (`meeting_speaker_attributions`): every path that applies the summary's names must pass
  `closedLabels` to `MeetingSpeakerAttributionPipeline` (`applySegmentLLMAttribution` at stop, with
  the names recognized voices just gave; `applyLLMAttribution` in the re-summary, with
  `speakerLabelsClosedToSummary`), or it renames a speaker named by hand; grep both calls and any
  new one. `relabel` moves upstream's row along (`followRelabel`). `revertSummaryName` is our "Not
  <name>": upstream's own revert and rename rewrite every speaker with that
  name, so `MuesliController` calls `requireNoNamedSpeaker` before both. `deleteMeetingPerson` calls
  `deleteVoices(ofPersonBeingDeleted:)` before it drops the merge journal. Muesli Lite as the meeting model diarizes without voice
  embeddings, so its speakers get no voice. Rows are
  reconciled against `raw_transcript` on read and before each mutation, never hooked into the
  writers, so a new upstream writer needs nothing; but the rows of a meeting `recording` or
  `processing` are left as stored (the stop path records them before the transcript is saved):
  if upstream adds another in-progress status, add it to `settledTranscript`. Participants go
  through the public `attachMeetingParticipant`, on naming and on every confirmation. **The five tables are ours** (`muesli_speaker_self`, `muesli_speaker_backfill_failures` and
  `muesli_speaker_sample_rescans` too), created lazily, never by
  `migrateIfNeeded`, with no foreign keys; if upstream adds a speakers table, re-identification or
  starts enumerating all tables, re-check them, and if upstream ships speaker identity, retire the
  patch (above). None of them may ever join Send's bundle. Suites: `MeetingSpeakerNamingTests`,
  `MeetingVoiceprintStoreTests`, `VoiceprintExemplarPolicyTests`, `SpeakerVoiceprintMatcherTests`,
  `MeetingSpeakerAlignerTests`, `SpeakerBackfillOneOnOneTests`, `SpeakerBackfillVoiceProposalTests`,
  `SpeakerBackfillStoreTests`, `SpeakerBackfillChecksTests`, `SpeakerBackfillRunnerTests`, `MeetingSpeakerOwnVoiceTests`,
  `MeetingSpeakerSummaryNamingTests`, `MeetingSystemAudioTrackTests` in
  the meetings shard; `TranscriptChatMessageTests` (unsharded) and
  `MeetingRecordingTranscriberTests` extended.
- **Auto-record detected meetings** (`auto-record-detected-meetings`). `MeetingAutoRecordPolicy.swift`
  (`isStrongDetection`, `shouldAutoRecord` = strong + `MeetingPromptStateMachine.
  recordingStartedSuppressesSession`); `MuesliController.presentMeetingDetection` calls
  `autoRecordDetectedMeetingIfStrong` first, which starts through `startRecordingDetectedMeeting`, the
  prompt's own start path (`startOrigin: .detectedPrompt`); `MeetingNotificationController.show`'s
  `secondaryActionLabel`/`onSecondaryAction`, drawn by `notificationCard` only: the notch prompt
  (`atNotch`) has one button, so the "Recording started" notice never asks for it. The strength rules read `MeetingCandidate.evidence`
  from `MeetingCandidateResolver`: when upstream adds an evidence kind, a candidate branch or a
  meeting app, re-check that dictation in another app still cannot qualify (the policy tests encode
  this). `MeetingDetector.swift` is legacy and unused by the live path.

## When something is wrong

- Muesli's diagnostics go to stderr, visible only when it is started from Terminal
  (`/Applications/Muesli.app/Contents/MacOS/Muesli`); meeting detection also logs to the unified log
  (`log stream --predicate 'subsystem == "com.muesli.native"'`). The signal-loss stop logs there too,
  category `MeetingAutoStop`: `source_observed app=<bundle id>` (the recording has seen its call;
  without it, it can never be lost), `source_rebound from=<browser> app=<bundle id>` (a tab's call
  moved to the provider's app, whose assertion now decides the stop), `warning_shown stops_on_timeout=<bool>`, `warning_timed_out`
  and `warning_handed_off`. A shown warning is also `notification_panel_shown
  promptID=meeting-signal-lost:<meeting id>` (category `MeetingNotification`); "Scheduled time
  ended" is `promptID=nil` at the event's end. Check a past meeting with
  `log show --last 1d --predicate 'subsystem == "com.muesli.native" AND (category == "MeetingAutoStop" OR category == "MeetingNotification")'`.
  The auto-record patch prints `auto-recording detected meeting platform=<id>` to stderr.
- "Signed out" after an install or rebuild is point 2 of the signature costs, not a bug.
- `build.sh: no valid Apple Development identity of team N66437Y9GD`: see Signing identity (renew
  or re-create it in Xcode); never fall back to ad-hoc or self-signed for a build that gets installed.
- A login-keychain password prompt after an install means an item was created under another
  signature (Signature costs, point 2): Always Allow, once.
- A permission that shows as granted but does not work is point 1: reset privacy and grant again.
