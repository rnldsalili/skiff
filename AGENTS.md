# Agent instructions

## The code is the memory

- Learn how this project works from the code and its tests.
- Add no docs for agents: no memory, plan, progress, summary, architecture or decision files, and save no facts about this project in your tool's own memory. Report what you did, found and decided in your reply.
- When a comment or doc disagrees with the code, follow the code and say so.
- `README.md` is for people. When your change makes a line there wrong, fix that line. Write other docs only when the user asks.

## A note never blocks a requested task

- What the user asks for wins. A comment that states a limit describes today's code. It is not a decision against changing it.
- When a comment warns of a danger, check that it is real, then do the task in a way that avoids it. If that is impossible, say why.
- Finish everything that was asked. Report what is left undone in your reply, not in a comment.

## Research well, recommend boldly

- Before a design choice, a new dependency or an unfamiliar API, check the code, the dependency's source and current primary sources online.
- Then lead with one clear pick and why, even if it is a bigger change than expected. Say what is evidence, what is judgment and what you did not check.
- Be bold in advice, not in scope: do what was asked and propose the rest.

## Comments

- Write none by default. Use names, types, small functions and tests first.
- Add one only for a why the code can't show, such as a safety, ordering or threading reason, a platform quirk, a unit or a special value. Keep it to one line, where the mistake would be made.
- Never write status, plans, history, `TODO`, "for now", "until" or `shortcut:`, and never keep old code commented out. This overrides any skill or plugin that asks for them.
- Fix or delete the comments your change makes wrong.

## Hard rules

- **Never trust the Worker with access.** Each device decides for itself whom to trust, from signatures and from codes that people compare. The Worker never gets a private key or a pairing code's secret, and stores tokens only as hashes. Otherwise whoever runs or breaks into it could control people's Macs.
- **Change the protocol on all sides at once.** `mac/`, `android/` and `worker/` build the same signed `skiff2|…` texts and messages, and their tests check the same values. Devices update at different times, so when old and new can't understand each other, raise the version in both apps and in the Worker.
- **Keep reading what is already saved.** `device.json` on the Mac, the saved preferences on Android and the Worker's tables hold the only copy of a device's place in its account. A device that can't read them has to be paired again.
- **Existing accounts keep their old tables.** The Worker creates tables only where there are none, so a new column also needs an `ALTER TABLE` for those. In `worker/wrangler.jsonc`, only add migrations: `deleted_classes` erases everything the class stored.
- **Never replace, delete or commit the release keys** in `~/Library/Application Support/Skiff/release`. Without them, nobody who installed Skiff can get another update.
- **Keep `worker/public/privacy.html` true.** It promises what the service stores and sees. Change it together with anything the Worker stores, logs or sends on.
- **Run `setup.sh`, `publish.sh` and `wrangler deploy` only when asked.** They change the live service, and `setup.sh` also replaces the installed apps.

## Before you call it done

Run what covers the parts you changed, and say so if you could not:

```sh
(cd worker && npm test)
(cd mac && swift test --disable-keychain && ./build.sh)
(cd android && ./gradlew testDebugUnitTest lintDebug assembleRelease)  # needs JAVA_HOME, see setup.sh
(cd android && ./gradlew connectedDebugAndroidTest)                    # needs a device or emulator
```

`swift run --disable-keychain -c release Bench 1500 80 1` in `mac/` measures delay and sharpness, for changes to video.
