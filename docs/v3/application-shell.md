# Application shell (v3)

The window, tab, and menu structure is the v1 shell described in
`docs/v1/application-shell.md`. This note records the native menu behavior that
the macOS platform adds on top of it.

## Native menus and document focus

A reader window owns the native menu bar: File, Edit, View, Go, and Window, with
Close Tab (Cmd+W), Close Window (Cmd+Shift+W), and the rest of the reader
commands. While no reader window is focused, AppKit shows the window-independent
fallback menu from `ApplicationController::defaultMenu_` instead, which keeps New
Window, Open, and Quit reachable after the last window closes.

Which one AppKit shows is decided by Qt, not by the controller. Qt installs a
window's menu bar only for the window it considers focused, and its cocoa
plugin claims that focus only while Qt's own view is the window's first
responder: `QCocoaWindow::windowDidBecomeKey` returns early when another view
holds it. The page does hold the keyboard, because PDFKit needs the key events.

`MacPdfView` therefore lends the responder to the Qt view for one turn whenever
the page takes focus or its window becomes key, then takes it back. Both entry
points matter: `focusDocument()` covers a click or tab switch in an already key
window, and the `NSWindowDidBecomeKeyNotification` observer covers a window that
already had the page focused before AppKit made it key, which is the ordering a
document opened in the background produces. Skipping the handshake leaves the
fallback menu bar in place, so Close Tab and Close Window have neither a menu
item nor a shortcut.

`nativeMenuFollowsDocumentFocus` in the interactive suite guards this: it gives
the page the keyboard while its window is not key, lets AppKit make the window
key without asking Qt to activate it, and requires the focused window, the Close
Tab and Close Window items, and the Cmd+W shortcut to all arrive.
