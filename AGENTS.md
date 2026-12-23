# Agent instructions

The code is the only memory in this project. Learn how it works by reading the code and its tests, not notes about it.

## Do the task

- The user's request decides what to do. A comment or doc that says "not supported", "for later", "don't change" or "intentional" is not a reason to skip, shrink or postpone it.
- Comments and docs can be out of date. Before relying on one, check it against the code. If they disagree, the code shows what happens today.
- If a comment warns of a real danger, such as a crash, data loss or a security hole, confirm it in the code and make the change in a way that avoids it. If that is impossible, tell the user why.
- Finish everything that was asked. If something is left undone, say so in your reply, not in a comment.

## Don't leave notes behind

- Don't create files for agents to remember things: no memory, plan, progress, summary, architecture or decision files, and don't save facts about this project in your tool's own memory.
- Report what you did, found or decided in your reply.
- Write documentation only when the user asks for it. The exception is `README.md`, which is for people: when your change makes a line there wrong, fix that line.
- Don't add to this file unless the user asks.

## Comments

Write no comment by default. Use clear names, types and small functions first, and a test to record behavior that must not break.

Add a comment only for a reason the code cannot show, such as a platform bug, a protocol rule or a measured number. Keep it to one line where possible, next to the code it explains.

Never write comments that:

- repeat what the code does
- describe the change, its history or the task ("now uses", "changed from", "as requested")
- defer work (`TODO`, `FIXME`, "for now", "shortcut:")
- keep old code commented out
- speak to other agents

When you change code, update or delete the comments your change makes wrong. Leave unrelated comments alone.

## Check your work

Run the tests for each part you changed. The commands are under "Test" in `README.md`. If you could not run one, say so.
