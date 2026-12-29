# Changelog

## v1.4.2 · 29 Dec 2026

### Fixed
- **Quit really means gone.** The icon now goes as soon as the app leaves the real Dock.
  Noticed: WhatsApp left the Dock on my left screen but stayed on the right one. It keeps closing in the background for about 23 seconds, and the bar was waiting for that.
- **An app that is still closing counts as closed.** Its dot goes out, and clicking its icon opens it again.
  Noticed: quitting it a second time from the bar did nothing.
- **Hide, Quit and Force Quit only act on the exact app the menu was opened for,** never on a copy opened since.

### Changed
- **The Accessibility permission can survive a rebuild.** The installer signs with my own local certificate when it's on the Mac; without it, it works as before.
  Noticed: every rebuild switched the Dock lock off until I allowed it again.

## v1.0 to v1.4.1 · 29 Dec 2026

### Fixed
- **Quit apps leave at once.** An app that isn't pinned slides out the moment it quits; a pinned one just loses its dot.
  Noticed: a closed app vanished from the real Dock but stayed on the copy.
- **Follows Dock changes straight away.** Keeping an app in the Dock, removing one, or adding a folder shows up on the copy immediately (it watches the Dock's settings file, no polling).
  Noticed: Remove from Dock on the real Dock didn't carry over.

### Changed
- **A carbon copy of my Dock's layout.** Pinned apps, then the other open apps, then the divider, then recent apps (only if that Dock setting is on), my folders and stacks such as Downloads, and the Trash last.
  Noticed: an open app (ChatGPT) sat on the wrong side of the divider, and the Trash was missing.
- **The Trash.** Full or empty icon like the real one; click opens it in Finder; right-click has Open and Empty Trash, with the same warning Finder gives.
- **No resize arrow.** The pointer stays a plain arrow over the bar.
  Noticed: a double-headed arrow appeared but did nothing, and the real Dock should not be resized from the copy anyway.
- **Bounces like the real Dock.** When an app starts opening from anywhere (the Dock, Spotlight, Finder), its icon here bounces at the same time until it has opened; an app that isn't pinned slides in first.
  Noticed: the copy only showed the app once it had finished opening.
- **Smooth crossing between screens of different heights.** Moving sideways low on one screen used to stop at the edge where the other screen doesn't reach; now the pointer carries over at the same relative height.
  Noticed: at the bottom-left corner of the right screen, pushing left just stuck.
- **Feels like the real Dock.** Glass background, the Dock's own icon size and spacing, crisp icons, the name above an icon on hover (no highlight), the icon darkens while pressed, a closed app bounces while it opens, icons slide in and out, magnification when the Dock has it on, and the Dock's menu (Show in Finder, Hide, Quit, Force Quit with Option) on right-click or click-and-hold. Follows light and dark mode and Reduce Transparency.
  Noticed: next to the real Dock, the copy felt cheap: it highlighted icons and looked flat.
- **No menu bar icon, no settings.** The lock is always on.
- **Only runs with a second screen.** It quits itself when the second screen goes; a small launchd starter opens it at login and when the screens change.
- **Steps aside for maximised windows.** When a window fills the second screen down to the bottom edge (maximised, zoomed, full screen, or a virtual machine window), the bar fades out and comes back when the window goes.
  Noticed: it sat on top of the taskbar of my Windows virtual machine.
- **Same size as the real Dock.** The bar now takes its height from the space the Dock keeps free on the main screen (where maximised windows stop), and its icons from the Dock's own icon size.
  Noticed: the first version was far smaller than the Dock on the left.
- **Smooth along the bottom edge.** Only the pointer's height is held; sideways movement is untouched, and the cursor is put back at most every 50 ms and only when it really went too low.
  Noticed: with the pointer at the bottom, moving left or right felt stuck.

### Added
- **A copy of the Dock on the second screen:** Finder, pinned apps, open apps with a dot, click to open or switch, right-click for Show in Finder or Quit. Hidden in full screen. Follows screens being plugged in or out.
- **Dock lock:** the real Dock stays on the main screen. The pointer is kept 3 points above the bottom edge of the other screens, so the Dock never gets the push that moves it.
  Noticed: macOS has no setting for this, and the Dock kept jumping to the right screen.
- Menu bar icon with Lock Dock to main screen, Also on the main screen, Open at login and Quit.
