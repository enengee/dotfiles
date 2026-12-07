# window-sides

A one-shot helper for the `alt-shift-comma` re-layout
(`../scripts/relayout-columns.sh`). It prints one line per on-screen window:

    <window-id> <L|R|S> <y> <x>

`L`/`R` means more than half of the window's width lies in the left/right half
of the monitor that holds the window's center; `S` means exactly half. The script
uses `y`/`x` to keep each column's top-to-bottom order.

AeroSpace cannot report window positions, and reading its layout order means
moving focus window to window, which fires `on-focus-changed` for every step and
races SketchyBar's repaints. This helper reads `CGWindowListCopyWindowInfo`
instead, which needs no permission and changes no focus. `install.sh` builds it
to `~/.local/bin/window-sides`; without it, `alt-shift-comma` does nothing.

# aerospace-state

Saves which workspace each window is on, and puts windows back with
`alt-shift-u`. `install.sh` builds it to `~/.local/bin/aerospace-state`.

    aerospace-state save               # from on-focus-changed and exec-on-workspace-change
    aerospace-state restore            # alt-shift-u
    aerospace-state restore --dry-run  # print what restore would do, change nothing

## Files

All in `~/.local/state/aerospace/` (mode 700, since titles include mail subjects
and page names):

- `state.json`: each window's app, workspace and last 10 titles, plus each
  workspace's monitor and which workspaces were visible and focused (workspaces
  with at least one window only). Closed windows stay for a day, so a relaunched
  app can still be matched.
- `restore.log`: what each restore moved, and the windows it could not match.

`AEROSPACE_STATE_DIR` points it at another directory, which is how to try
`restore --dry-run` against a hand-edited state.

## Saving

A save takes about 40ms and writes only when something changed. Focus events come
in bursts, so a save that starts after another save has already read AeroSpace
does nothing.

The state records which AeroSpace process wrote it. When AeroSpace restarts,
saving pauses until a restore, because the first save after the restart would
record every window on one workspace. The pause ends by itself after a day.

## Matching

Window ids and pids last only until the window's app or the Mac restarts, so each
window is matched by the first rule that works:

1. **Same window** (same boot, pid and id). Exact; this covers an AeroSpace restart.
2. **Same title** as a window from an earlier run of the app.
3. **An earlier title** of such a window.
4. **A similar title.** Shared words are weighted by how rare they are among the
   app's saved windows, so `installment` in `foo.ts — installment` points at the
   VS Code window for that folder, and words every window has (`Google`,
   `Chrome`, `KiRoom`) count for nothing. A tie between two workspaces is skipped.
5. **The app's only workspace**, when every saved window of the app was on one,
   such as Slack.
6. Otherwise the window stays where it is.

Leading unread counts and unsaved/active markers (`(3) `, `● `, `* `) are ignored.

When an app relaunches, its new windows open wherever AeroSpace puts them, and the
next save records them there. So a window counts as *confirmed* only once it
changes workspace or a restore matches it. An unconfirmed window that appeared
within an hour of an older window of the same app closing is treated as that
app's relaunch, and the older window's workspace wins. A window you moved after
the relaunch keeps where you put it.

Then restore puts each workspace back on its monitor (by name, then by position
among monitors that share a name), shows the saved workspace on each monitor, and
focuses the saved focused workspace. Monitors that are not connected are skipped.

Empty workspaces are not saved, and a restore never creates a workspace that has
no windows. A monitor that showed an empty workspace gets an empty one again,
named like AeroSpace's own (the lowest number not in use).

## Limits

- The tiling layout (split order and sizes) is not restored.
- Empty workspaces are not restored, since they are not saved (see above).
- After a reboot, only windows the app reopens itself can be matched. Ghostty
  reopens windows only with `window-save-state = always`; Chrome and Brave need
  "Continue where you left off".
- Two windows of one app with the same title, such as two idle terminals, may swap
  workspaces.
