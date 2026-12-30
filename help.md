### Flycut Help
<a href="http://itunes.apple.com/us/app/flycut-clipboard-manager/id442160987?mt=12"><img src="http://a3.mzstatic.com/us/r1000/047/Purple/fb/53/f2/mzi.mcaxwyjm.175x175-75.png" /></a><br />
**Basics**

Copy the same way as always.

Paste the same way as always.

Press the Main Hotkey (Shift-Command-v, by default) to access your clipboard history.  Or just use the Flycut menu (that little red locker, like the one you see above.

**The Bezel**

The Bezel is what you see when you press the Main Hotkey.  It's the semi-transparent box that appears in the middle of your screen, showing you your clipboard history.  To get started, just use the up and down arrow keys while holding the command key to step through your history. 

If "sticky bezel" option is enabled, there is no need to hold the command key. When you find something you want to paste, press Return and it is pasted while the Bezel closes automatically.  If you don't want to paste, just press the Esc key.

**Bezel Keystrokes**

Here's a complete list of keys you can use in the Bezel.

**Down Arrow** or **Right Arrow**: Move backward in your clipboard history.

**Up Arrow** or **Left Arrow**: Move forward in your clipboard history.

**Return**: Paste the clipboard history item currently displayed, closing the Bezel.

**Esc**: Close the bezel without pasting, preserving bezel position in the history.

**Enter** (Fn-Return): Move the clipboard history item currently displayed to the front of the history, closing the Bezel.

**Command-,**: Display the Flycut preferences panel.

**Home**: Move to the most recent item in your clipboard history.

**End**: Move to the least recent item in your clipboard history.

**PgDn**: Move backward ten positions in your clipboard history.

**PgUp**: Move forward ten positions in your clipboard history.

**Backspace** or **Delete**: Delete the clipboard history item currently displayed, closing the Bezel.

**1** through **9** and **0**: Move to the clipboard history position indicated by the number, or position 10 for zero.

**s** or **S**: Save the clipboard history item currently displayed to a file, closing the Bezel.  Delete the item from the clipboard history if capital S was pressed.  Clipping is saved to a file on the Desktop, akin to how Screen Shots are saved by OS X.  e.g.  "Desktop/Clipping 2015-07-15 at 08.35.10.txt"

**f**: Switch between the main clipboard history store and the favorites store.  The favorites store appears in the Bezel and works in the same way as the main clipboard history store, aside from having a yellow tint to the Bezel.

**F**: Save the clipboard history item currently displayed to the favorites store, deleting it from the main clipboard history store and closing the Bezel.

**Menu Features**

The Flycut menu allows you to select from the most recent items in the main clipboard history store, clear all of them, merge them all into one entry, or access the preferences panel.  You can also Option-Click the Flycut menu icon to disable or reenable clipboard tracking, in case you are copying sensitive information such as passwords.

**Preferences Panel**

The preferences panel allows you to customize a large number of settings, several of which should be documented here but will have to wait for another day.

**Image text and Universal Clipboard (Mac)**

When FlyCut reads text in a copied image, it puts that text on the clipboard next to the image, so pasting into a text-only app pastes the text. Turn this off with **Preferences > Text Recognition > Also put the text on the clipboard, next to the image**. Only the text itself is pasted; the lists also show what the image is. An image copied together with text of its own keeps that text, and nothing is read from it. A copy that Universal Clipboard brought from another device is never rewritten, so FlyCut never replaces that device's clipboard.

A copy made on one Mac reaches the other Macs nearby through Universal Clipboard and through FlyCut's sync. **Preferences > History > Merge Universal Clipboard copies** (on by default) keeps one entry for it, the one from the Mac it was copied on. Removing that entry, or marking it as a credential, covers the copy the other Mac recorded too. A copy from a device that doesn't sync, such as an iPhone, is kept.

**Credentials (Mac)**

FlyCut masks what looks like a credential and seals it in sync. A masked token shows its fixed start (`glpat-`), a password its first character; **Preferences > History > Show start of masked credentials** turns that off.

**Preferences > History > Mask sign-in links** covers addresses that carry a long random sign-in value (`code=`, `session=`, `ticket=` and the like). Turning it off applies to new text only.

**Preferences > History > Shortest random password** sets how long a word of random letters and digits must be to count as a password: 10 characters unless you change it, from 8 to 64. Raising it applies to new text only. What was already recognized stays masked and sealed until you choose **Not a Credential** for it.

**Video OCR (Mac)**

Use **Preferences > Video OCR** to read text in copied inline MOV or MP4 clips. This build does not bundle a decoder. Set the decoder field to a trusted local FFmpeg 9.1 executable (tested with Homebrew `9.1_1`, available through `/opt/homebrew/opt/ffmpeg/bin/ffmpeg` when that version is installed). FlyCut does not search `PATH` or download a decoder. Recheck compatibility if that path points to a different build.

Video OCR is enabled by default when an executable is configured. The default scan covers up to 20 seconds and 12 sampled frames. FlyCut makes the text, with timestamps, what the history entry pastes next to the video. A video copied together with text of its own keeps that text; it does not follow file links or change the live clipboard for video. Use **Cancel Text Recognition** in the menu to stop. If the decoder is unavailable or recognition fails, the original copy stays unchanged.
