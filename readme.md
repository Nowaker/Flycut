# Flycut
<a href="https://github.com/TermiT/Flycut/releases"><img src="http://a3.mzstatic.com/us/r1000/047/Purple/fb/53/f2/mzi.mcaxwyjm.175x175-75.png" /></a>
<a href="https://macdownload.informer.com/flycut/"><img src="award-2021.png" /></a>
<a href="https://macdownload.informer.com/flycut/"><img src="award-2022.png" /></a>
<br />
**Description:**
Flycut is a clean and simple clipboard manager for developers. It's based on an open source app called Jumpcut.

On the Mac, every time you copy a code piece, Flycut stores it in history. Later, you can paste it using Shift-Command-V even if you have something different in your current clipboard. You can change the hotkey and other settings in preferences.

On iOS, every time you open Flycut, it checks for a new clipping and stores it in history. Later, you can tap any item in the history list to place it on the clipboard. You can also swipe web links in the history to open them without placing them on the clipboard.

Developed by developers for developers.

**Donation:**
If you like Flycut, you can donate [here](https://paypal.me/flycut)

## Install

***For OSX 10.13 and older use DRM-Free version***

***For OSX 10.14 and later use either App Store or DRM-Free versions. But don't forget to give Flycut access in System Preferences -> Security & Privacy -> Privacy -> Accessibility. If you had previous version of Flycut installed, you might need to remove it from Accessibility first and add it again.***

**Mac App Store:**
Download from the App Store [here](http://itunes.apple.com/us/app/flycut-clipboard-manager/id442160987?mt=12)

**DRM-Free:**
Download latest DRM-Free version [here](https://github.com/TermiT/Flycut/releases)

**iOS App Store:**
Download from the App Store [here](https://itunes.apple.com/us/app/flycut/id1273639655?mt=8)

## Use
**Documentation:**
[Mac Help File](help.md) / [iOS Help File](help.iOS.md)

## Develop

For macOS startup timing, run the built app's executable directly: `./Flycut.app/Contents/MacOS/Flycut --flycut-startup-diagnostics`. The opt-in writes `flycut-startup <stage> monotonic_ns=<timestamp>` lines to stderr. `main.entry` is the first timestamp inside the process's `main`; compare it with a launch-start timestamp from the same monotonic clock to account for pre-main time. `status-item.configured` means the app configured its status item, not that the menu is visible or actionable through Accessibility.

**Contributors:**
Check the list of contributors [here](https://github.com/TermiT/Flycut/graphs/contributors)

**License:**
MIT
