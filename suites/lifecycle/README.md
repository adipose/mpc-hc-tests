# lifecycle suite

How the player's frame comes down while a modal it owns is up.

```
Invoke-Suite.ps1              deploy the player, run one launch per case, assert
Run-LifecycleCase.guest.ps1   target side: open Options, request the exit or the
                              reset, record what happened (result.json)
```

## Cases

| case | what it does | what must hold |
|---|---|---|
| `options-exit-deferred` | Options open, `ID_FILE_EXIT` posted to the frame (web interface, exit after playback, `/close`) | the sheet is destroyed before the frame is hidden, and the player exits 0 (#4257) |
| `options-sysclose-deferred` | the same with `WM_SYSCOMMAND SC_CLOSE` (the taskbar) | as above |
| `options-reentry-single-sheet` | Options open, `ID_VIEW_OPTIONS` posted to the frame again (a global hotkey, a remote, the web interface) | one sheet is up, the one first opened, and the player exits 0 (#4257, DrDump 147417607) |
| `update-dialog-exit` | Help > Check for updates (the dialog shows the error text on a guest without network), then `ID_FILE_EXIT` with it up | the dialog runs on the frame's thread, the frame stays enabled, and the player exits 0 (#4257, DrDump 1082769) |
| `update-dialog-centered` | Help > Check for updates, the frame's and the dialog's window rects read | the dialog's centre is within 2 px of the frame's. Modeless with an enabled owner, MFC no longer centred it and it opened at the frame's top left corner (#4400) |
| `firstrun-prompt-{sysclose,exit}-{classic,themed}` | no `UpdaterAutoCheck` in the ini, so `InitInstance` stops on the first-run update prompt with the frame shown; the frame is then closed by `SC_CLOSE` or `ID_FILE_EXIT` | the player exits 0. On the classic path MFC's `ShowAppMessageBox` wrote the help prompt context back into the deleted `CMainFrame` (#4257, DrDump 147447113); the themed path never did and is a guard |
| `libass-keeps-subpic-queue-size` | `RenderSSAUsingLibass=1` and `SPCSize2=10` in the ini, Options opened at Subtitles and cancelled, then `WM_CLOSE` to the frame | the player exits 0 and the ini still has `SPCSize2=10`. `GetRenderersSettings()` turned the queue off for libass by writing 0 into the field `SaveSettings` stores, so one launch lost the size. An idle player never calls it, which is why the Subtitles page is opened |
| `unopened-dialogs-keep-placement` | `WindowPlacement` stored for `Dialogs\OrganizeFavorites` and `Dialogs\SubtitleDl`, the player started and closed with `WM_CLOSE`, neither dialog opened | both values are unchanged in the ini. The two dialogs are created hidden with the frame; ResizableLib restored a placement on first show but saved it on every destroy, so an idle session wrote the default position over the stored one (#4488) |
| `favorites-opens-at-saved-placement` | the same ini, Organize Favorites opened (`ID_FAVORITES_ORGANIZE` posted) | the dialog's top left is the stored 200,150. A guard that the placement is still restored on show |
| `reparent-host-destroyed` | a generated clip with an SRT track playing (MPCVR when the build has it), the frame made a child of a window the case script creates (`SetParent`, as launchers that embed the player do), then that window destroyed, so the frame gets `WM_DESTROY` without `WM_CLOSE` | the player exits 0 and its log shows `CloseMedia - completed` and no `ThrowAndForceClose`. Unfixed, the frame threw on the destroy message (0xDEADBEEF without the crash reporter); 2.8.7 exited with the graph running and crashed in the subtitle queue (#4257, DrDump 148007015) |
| `destroy-messages-posted` | the same clip playing, `WM_DESTROY` and `WM_NCDESTROY` posted to the frame | as above |
| `options-reset-relaunches` | Reset in Options > Miscellaneous, confirmed Yes | the player exits 0, one new instance is running, and the ini no longer has the marker key |

## Why the order and not the crash

Before the fix the exit ran inside the Options sheet's modal pump: `OnClose`
deleted the frame and `ShowOptions` returned into freed memory. That crashes
only when the freed memory has been reused, about one run in twenty on the host
where it was found. The order of the windows coming down is the same every run.
An out-of-context WinEvent hook (`EVENT_OBJECT_HIDE`, `EVENT_OBJECT_DESTROY`)
records it as Windows queued it:

    unfixed  frame hide, sheet hide, sheet destroy, frame destroy
    fixed    sheet hide, sheet destroy, frame hide, frame destroy

The sheet is destroyed before the frame in both orders, because Windows
destroys owned windows before their owner. So "sheet gone before frame" alone
proves nothing. What separates the builds is whether the frame was hidden, which
`OnClose` does early, while the sheet was still up.

## The first-run cases run under page heap

The bad write in the first-run cases faults only when the heap has decommitted
the freed frame's page, which the dump showed happening in the field but not
every run. While those cases run, the suite sets `GlobalFlag=0x02000000` and
`PageHeapFlags=3` under the guest's Image File Execution Options key for
`mpc-hc64.exe`, which makes every freed block inaccessible, and removes them
afterwards. Unfixed, both classic cases die with 0xC0000005 every time.

## Traps

* **The reset relaunch comes up behind its first-run prompt.** The reset wipes
  `UpdaterAutoCheck` with everything else, so the new instance sits in
  `InitInstance` on the update question. It is counted and then killed; nothing
  waits for its window.
* **Reset is the same before and after the fix.** That case is a guard that the
  relaunch, which now happens from `ExitInstance`, still works. It is not a
  regression test for the crash.
