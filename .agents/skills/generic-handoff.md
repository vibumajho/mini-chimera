# Skill (generic): write and archive a handoff

**Use it** only when the principal explicitly asks for a handoff, and only as the main agent —
never automatically ([the rule](../../agent-docs/agent-rules-generic.md#handoffs)).

## Ownership

Never delegate a handoff edit, an archive or a supposedly mechanical status update included. A
subagent may return facts or proposed wording in its report; the main agent checks that report
and writes the handoff itself.

## Replace `current.md`

1. Read `agent-docs/handoffs/current.md`.
2. **Before editing it**, save the old handoff under
   `agent-docs/handoffs/archive/YYYY-MM-DD-HHMMSSZ-<short-description>.md`:
   - `YYYY-MM-DD-HHMMSSZ` is the archiving time in UTC, to seconds. It makes the
     filenames sort in chronological order, including multiple handoffs on one
     day; do not use a commit hash as an ordering device.
   - `<short-description>` is lowercase words separated by hyphens, identifying
     the state or next task, such as `before-fifths-cleanup`.
   - Never overwrite an existing archive; make the description more specific if
     the name is already taken.
3. Keep the old text as a snapshot. Add a short archive note giving its origin
   and archiving date, and adjust relative links for the extra directory depth;
   make no substantive edits to the historical content.
4. Write `agent-docs/handoffs/current.md` as the new current handoff. Name the current
   HEAD and say what is uncommitted; do not imply that new work is in a commit
   when it is not.
5. Read both files after writing, check their relative links explicitly, and run the
   repository's active local-link checker from
   [generic-docs-and-tools.md](generic-docs-and-tools.md#check-the-links). The active checker
   deliberately excludes immutable handoff snapshots, so step 5's explicit check is what
   covers the new files.
