# Shotput

A native macOS screenshot tool built for one loop: press a mouse button, drag an area, paste it
into your agent. Annotate first when the picture needs a pointer.

![The editor](docs/editor.png)

## Install

Needs macOS 26 or later.

From Terminal:

```bash
curl -fsSL https://github.com/keshav-exe/shotput/releases/latest/download/install.sh | bash
```

The script downloads the latest release and checks it against the release's checksums, Shotput's
Developer ID team, and Apple's notarization before it copies anything into Applications. Run it
again to update. Add `bash -s -- --version 0.3.0` to pin a version, or `bash -s -- --uninstall` to
remove the app (settings and pins stay).

Or download `Shotput-<version>.dmg` from [Releases](https://github.com/keshav-exe/shotput/releases/latest),
open it, and drag Shotput to Applications. Releases are signed and notarized, so it opens like
any other app. From 0.3.0 on, Shotput updates itself if you let it (About → Install updates
automatically).

To build it yourself instead, you need Xcode's command line tools:

```bash
./Scripts/build.sh --install
```

That builds `build/Shotput.app`, signs it, copies it to `/Applications`, and opens it.

The first launch opens a short guide, with your wallpaper behind it:

1. A few seconds of Shotput at work.
2. Screen Recording.
3. Whether Shotput becomes your screenshot tool. If you say yes, it takes ⇧⌘3 and ⇧⌘4 and shows
   you how to switch off whatever still answers those keys. ⇧⌘5 stays with macOS.
4. Your shortcuts.
5. Setting up a mouse button.
6. Opening at login and automatic updates.

Settings → Shortcuts → Show Me How brings back the mouse button page.

## Languages

English and Russian. The interface follows the system language; Shotput has no language setting of
its own. Adding a language is one folder and one line in `Info.plist`: see
[docs/LOCALIZING.md](docs/LOCALIZING.md).

## Use it from a Logitech mouse

Shotput's shortcuts are ordinary system-wide hotkeys, so Logi Options+ can fire them.

1. Open Logi Options+ and pick your mouse, then the button.
2. Choose **Keyboard shortcut** from the actions list.
3. Press the Shotput shortcut you want on that button.

The gesture button takes five actions (click, plus hold and move in four directions), which
covers every shortcut below.

| Action | Default | What happens |
|---|---|---|
| Capture area | ⌃⌥⌘A | Drag an area. It is on the clipboard when you let go. |
| Capture area and annotate | ⌃⌥⌘D | Same, then the editor opens where you captured. |
| Capture window | ⌃⌥⌘W | Click a window. You get it alone, with clean corners. |
| Capture screen | ⌃⌥⌘S | The display under the pointer. |
| Capture a scrolling area | ⌃⌥⌘L | Drag an area, scroll it, and the whole page comes out as one image. |
| Capture history | ⌃⌥⌘H | Every recent capture, to copy, drag or annotate again. |
| Capture area after a timer | none | Drag an area, get a menu or hover ready, and it's captured after the count. |
| Annotate last capture | ⌃⌥⌘E | Opens the most recent capture in the editor. |
| Copy text from area | ⌃⌥⌘T | Drag over text and it is copied as text, read on your Mac. Over a QR code or barcode, you get what it says. |
| Repeat last area | none | Captures the same area again, with no selection. |
| Annotate clipboard image | none | Opens the image on the clipboard in the editor. |

Change any of them in Settings. Pressing the same capture shortcut again while selecting backs out, so
one button both starts and cancels. A second copy of the same shortcut within 0.4 seconds is
ignored, since some mouse utilities send a button's keystroke twice.

Launchers and Smart Actions can also open links: `shotput://area`, `shotput://annotate`,
`shotput://window`, `shotput://text`, `shotput://scroll`, `shotput://timer`, `shotput://history`, `shotput://last`, `shotput://clipboard`,
`shotput://bar`, `shotput://settings`. Turn links off under Settings → General.

## Selecting

- The screen freezes while you select, so open menus and hover states stay put.
- The crosshair snaps to window edges and corners, the menu bar, and the Dock. The guides turn
  blue when snapped. Hold ⌘ to place freely.
- Click without dragging to capture the window under the pointer.
- Switch between area, window and screen at any time: click the bar at the foot of the display,
  press Tab (Shift Tab goes back), or 1, 2 and 3. Space flips between area and window, as it does
  in macOS. Return captures the window or screen that's lit up.
- Another capture shortcut switches too. Start with Capture area, press Capture window, and you're
  picking a window; press Copy text from area, and the selection is copied as text.
- While dragging, hold Space to move the selection and Shift to keep it square. Arrow keys move
  the crosshair one point at a time, ten with Shift, mid-drag as well.
- Press R to hold the selection to a shape: 1:1, 4:3, 16:9 or 9:16, then back to any shape.
- The loupe shows the colour under the crosshair. Press C to copy it as hex.
- Esc or a right click cancels.

### Scrolling captures

Press ⌃⌥⌘L, drag over the part that scrolls, then scroll it yourself at any speed you like. A
small picture beside the area grows as you go. Return finishes and Esc cancels, without leaving the app
you're in. Scroll up as well as down; fixed headers and footers appear once. If you go too fast
for two views to overlap, it says so and waits for you to come back. Blank stretches longer than
the area, and pages that animate all over, can't be joined.

## After a capture

The image is on the clipboard straight away, so you can paste without waiting. A small preview
then lands in the corner you pick under Settings → Capture (bottom right to start with).

- Click it to annotate.
- Point at it for its dock: annotate, copy, save, float and pin. The name of the one under the
  pointer shows above it.
- Drag it into any app as a file, or up to the notch to pin it.
- Float it: the screenshot stays on screen above every window until you close it.
- Right-click for the rest, including closing every preview at once.
- Ignore it and it leaves on its own, after anything from 2 seconds to a minute, or never: you
  choose under Settings → Capture. Pointing at it holds it. It never takes focus.

Take several in a row and they stack in the corner, the newest in front. Point at the stack and
it fans out so each one is in reach; click one to bring it to the front.

Right-click a preview and choose Save and Copy Path, or ⌥-click Save, to paste the file's path into
a terminal. Settings → Output can put the path beside the picture on the clipboard every time.

### History

⌃⌥⌘H opens your recent captures along the foot of the screen. Just type to search by app, by day, or
by the words in the picture. Return copies, ⌘Return annotates, Space previews, and the rest is in
the right-click menu. Drag one out as a file, or ⌘-click several. Captures are kept for a week
unless you change it under Settings → Capture, up to 200 of them and 1 GB, and only on this Mac.
There you can also turn history off or clear it.

### Floating screenshots

Float a screenshot from its preview, from the editor's bar under the image, or with Float Last
Capture in the menu bar menu. It opens where it was taken, at its real size, above every window.
Drag it to move it: it snaps to the screen's edges and to other floats, so two can sit side by
side (hold ⌘ to place it freely). Drag an edge or corner, scroll, or pinch to resize it; the shape
stays the same. ⌥-scroll fades it. ⌥-drag drops it into another app as a file, and a double click
opens it in the editor. Esc closes it, ⌘C copies and ⌘S saves. Right-click for opacity, actual
size, its shadow, locking its position and size, and closing them all.

Settings can open the editor every time instead, or skip the preview and copy quietly.

## Taking over from macOS

Shotput can stand in for the screenshot tool that comes with your Mac, in two steps you can take
separately.

- **Keep the macOS keys, get Shotput's preview.** Turn on Settings → General → Preview macOS
  screenshots and allow the folder macOS saves to (Desktop, unless you changed it). Every ⇧⌘3
  and ⇧⌘4 shot then gets Shotput's preview and goes on the clipboard. macOS's floating thumbnail
  holds each file back until it goes away, so Shotput turns it off, but only while macOS answers
  ⇧⌘3 or ⇧⌘4 and not ⇧⌘5. The thumbnail is how macOS's recordings get their preview and trim,
  so Shotput never takes it away from ⇧⌘5. Shots macOS copies instead of saving, such as ⌃⇧⌘4,
  don't make a file, so they are not seen.
- **Give Shotput the keys.** Turn on Settings → Shortcuts → Use ⇧⌘3 and ⇧⌘4. Capture screen and
  Capture area move onto them. macOS keeps answering those keys until you turn its screenshot
  shortcuts off under System Settings → Keyboard → Keyboard Shortcuts → Screenshots, and
  Settings has a button that opens it. Turning the option off again puts your old shortcuts back.
- **Optionally, the capture bar on ⇧⌘5.** Off unless you turn on Settings → Shortcuts → Open the
  capture bar with ⇧⌘5. The bar puts Shotput's area, window and screen captures beside macOS's
  own recorder: Record opens macOS's toolbar in that mode, and the recording, its thumbnail and
  its stop button are all macOS's. Press 1 to 6 to pick, Return for the last one, Esc to close.

## Pins

Pin a preview, or any file. Start dragging and the notch grows a pin; bring the drag up to it
and it opens into a glass well. Let go to pin. It works for files from Finder, attachments from
Mail, photos from Photos, and pictures from a web page, as well as Shotput's own previews. Macs
without a notch, and external displays, get a Dynamic Island: a black pill in the menu bar, out
of sight until it has something to show. Settings → Pins → Show on keeps it on the built-in
display or moves it to whichever display you're using. Settings > Pins turns
off the notch for files dragged in other apps; previews can always be dragged there, and the pin
button on a preview still works.

If another notch app is installed (NotchNook, Boring Notch, Alcove and the like), the guide asks
where pins should go: Shotput's island at the notch, or a glass card that drops out under the
Shotput menu bar icon and leaves the notch alone. Clove shares the notch with Shotput: it folds back
to the bare notch while a drag is on, so there's nothing to choose.

Select files in Finder and press ⌃⌥⌘P to pin them without dragging: they fly up into the notch
(or the menu bar icon). Settings > Pins can also make ⌘X cut files in Finder, so ⌘V moves them.
Shotput presses Finder's own Copy and Move Item Here to do it, which needs Accessibility; the
clipboard is put back after the pin shortcut copies.

Pinned files are copied into Shotput's container (an instant clone on APFS), so they stay put
if the original moves. Dropping the same file again moves it to the front.

The notch wears your pins like a badge: ears either side of it, Shotput's icon on the left and a
pin with how many on the right, which pops as each one arrives. Rest the pointer on the
notch to peek at the tray, which closes as you move away, or click to open it and keep it there;
Esc, a click on the notch, or a click anywhere else closes it. The bare notch works the same way,
and the menu bar icon opens the same tray. Settings → Pins → Open on hover leaves it to clicks. With Clove running, the
notch itself is Clove's to open, so only the ears answer: click them and Clove steps aside while
the tray opens. While Clove wears ears of its own, the pins step out into a small bubble beside
them, the way iOS shows a second live activity. In menu bar mode the tray drops out under the icon
instead, and the menu bar icon stays on while pins live there. The tray holds the last 15 pins in a strip that scrolls
sideways. Point at one for the same buttons a preview has: annotate, copy, save, float, and unpin in
the corner. Beside the strip's filters, Area, Window and Text start a capture. Click a pin to copy it, Option-click to annotate a picture or open any other file, or
drag it into any app.

With more than one kind of thing pinned, the row under the title filters the strip: screenshots,
images, documents, audio and video, or other files, each with how many. Drag a pin sideways
within the tray to reorder it; the others slide apart to show where it lands, and the order is
kept. Dragged out of the tray, it goes to another app as before.

To work with several, ⌘-click them (⇧-click picks a run), or click the tick beside the
notch. Then Copy puts them
all on the clipboard as separate items, dragging one drags them all, and Unpin removes them.
Right-click the icon for captures, Settings, Check for Updates, and Quit.

## Annotating

| Tool | Key | Notes |
|---|---|---|
| Select | V | Click a mark to move, reshape or restyle it. |
| Rectangle | R | Shift for a square. Outline, fill, tinted, stripes or dots, with square to very round corners. |
| Filled rectangle | F | |
| Ellipse | O | Shift for a circle. The same fills as rectangles. |
| Line | L | Drag the middle handle to curve it, double click it to straighten. |
| Arrow | A | Shift snaps to 45° steps. Tapered, even or double-headed, straight or curved. |
| Text | T | Return finishes, Shift Return adds a line. Plain, outlined, or on a label. |
| Redact | B | Pixelate, Blur (secure), Blur (smooth) or Black out, with a strength. |
| Spotlight | S | Dims everything but the areas you mark. |
| Magnifier | M | Drag over a detail and an enlarged copy of it appears in a loupe. Move and resize the loupe or the area it shows; round or rectangular. |
| Step number | N | Counts up on each click. Filled, ring or square. |
| Pen | P | Sketch a line, arrow, rectangle, or circle and it becomes one. ⌘Z keeps the sketch. |
| Highlighter | H | A translucent marker that multiplies into the image, so text under it stays sharp. Drag across a line of text and it settles into a straight, level band; Shift draws it straight. |

The tools sit in one row along the top, followed by the chosen tool's colour, size and options.
Select a mark and they show, and change, that mark's style. Keys 1 to 8 pick a colour, and
**[** and **]** step the size down and up. Tools share the settings that mean the same thing for
them: pick yellow for an arrow and the next rectangle is yellow too, and the same goes for line
width, shadow, opacity, dashes, curves and corners. The highlighter, redaction and spotlight keep
their own. Every mark
has a thin halo and soft shadow, so it stays readable on any background, including one of its own
colour.

Text wraps at the screenshot's right edge as you type. Drag the handle on a selected label's right
edge to set where it wraps, and double-click the handle to put it back on one line.

Marks can go past the screenshot's edge, and you can draw in the space around it too. The canvas
grows to take them in, and the extra space is transparent when you copy or save (a checkerboard in
the editor shows where). A mark that stays on the screenshot is still cut at its edge, spotlight
works on the screenshot alone, redaction also covers pictures and marks under it, and a crop cuts
off whatever reached past it.

Shift-click marks, drag a box around them with the select tool, or press ⌘A to select several,
then move, restyle, duplicate or delete them together. A moved mark snaps to the edges and centres
of other marks and of the screenshot, with a guide line to show it (hold ⌘ to place it freely).
The Arrange menu brings marks forward (⌘]) or sends them back (⌘[), all the way with ⌥, and lines
them up or spaces them evenly; with one mark selected, Align lines it up with the screenshot.
⌘C copies the image and the selected marks with it, so ⌘V pastes them as marks in this editor or
another one; ⌘X cuts just the marks.

**Cover Secrets** (⇧⌘B) reads the screenshot on your Mac and redacts what looks private: email
addresses, phone and card numbers, IP addresses, API keys, tokens, passwords and private keys. The
covers are ordinary redactions, so you can move, restyle or delete them, and one ⌘Z removes them
all. It's a helper, not a guarantee, so look before you share.

To combine pictures, drop them on the editor, paste them, or choose File > Add Image. Drop one near
an edge and it lines up beside the screenshot at a matching size, and several line up in a row; drop it in the middle and it's a
mark like any other.

While you draw a shape or a line, a label shows its size or length in pixels. Hold Space and drag
to move around a zoomed-in screenshot. The colour popover keeps your last five custom colours and
has an eyedropper for picking a colour off the screen, and text can be aligned left, centre or
right.

Drag any mark to move it, drag its handles to reshape it, and use the arrow keys to nudge (a run
of nudges undoes in one step). ⌘D duplicates it, Option-drag drags off a copy, and Delete removes
it.

**C** crops. Pick freeform, the original ratio, square or a common ratio, rotate or flip, or type
an exact size in pixels. The crop snaps to edges in the image (hold ⌘ to switch that for one
drag), and Revert to Original undoes every crop. Grab any side or corner, hold Shift to keep the
box's shape or ⌥ to keep its centre, and nudge it with the arrow keys (⌥ and the arrows resize it).
Double-click or Return crops.

The toolbar's Background button opens a sidebar laid out like CleanShot X's, in Liquid Glass:
gradients, wallpapers (your desktop as it is right now, the macOS desktop pictures, and pictures
you add, kept as bookmarks and never copied), the same wallpapers blurred, and plain colours with
transparency and a custom colour. Gradients are drawn from a few colours each and pictures come
from your Mac, so Shotput ships no background images and never downloads any. Below them: padding;
inset, a band of the screenshot's own edge colour, with Auto-balance to even out uneven margins;
shadow; corner radius; and a ratio such as 1:1 or 16:9 with the screenshot's alignment in it.
Presets keep a look to use again, and Apply Previous Settings brings back the last one. Marks stay
where you put them, and None takes it all off again.

**Return** copies the result and closes the editor. ⌘C copies and keeps it open, and ⌘S saves.
The bar under the image can also copy the text in the screenshot (read on your Mac), float it,
or pin it.

## Settings

| Tab | What you can change |
|---|---|
| General | Open at login, the menu bar icon, the capture sound, previews for macOS screenshots, links, and a reset. |
| Capture | The magnifier and its zoom (scroll while selecting to change it), edge snapping, selection hints, what follows a capture, where the preview sits and how long it stays, window shadows, a wallpaper or colour behind window captures, the pointer and the desktop icons in captures, how long history is kept, the timer, and whether Shotput's own windows can be captured. |
| Editor | What Esc does, whether ⌘C also closes, turning sketches into shapes, and how text recognition joins lines. |
| Output | Standard resolution, the save folder, saving every capture, PNG, JPEG or HEIC with a quality slider, and a file name template such as `%n %Y-%m-%d %H.%M.%S`. |
| Pins | Where drags go (the notch or the menu bar icon), files from other apps, the pin shortcut, and ⌘X to cut in Finder. |
| Shortcuts | Every action above, taking over ⇧⌘3 and ⇧⌘4, the optional capture bar on ⇧⌘5, and the mouse button guide. |
| About | The version, automatic updates, and Check for Updates. |

## Privacy and footprint

- Sandboxed with no network entitlement. macOS itself stops Shotput from sending anything.
  Updates come through [Sparkle](https://sparkle-project.org)'s separate download helper,
  which fetches the release feed from GitHub and installs an update only if it is signed with
  the project's key.
- It can write only to a folder you choose, or a location you pick in a save panel. It reads
  the macOS screenshot folder only after you allow it.
- Outside its own settings it reads two system ones: where macOS saves screenshots, and whether
  macOS still owns ⇧⌘3 to ⇧⌘5. It changes macOS's floating thumbnail, and puts it back when you
  turn the preview off or quit, and the mode macOS's toolbar opens in when you record from the
  capture bar.
- Links can only start captures that put a selection on screen. A silent full-screen capture is
  shortcut only, so another app cannot use Shotput to read your screen.
- Idle, it uses no CPU and about 20 MB of memory. Hotkeys are event driven and nothing polls.
  Pointer moves far from the notch are ignored at once, and a drag is only watched until it's
  clear it carries nothing.
- Copies made for dragging and pinning are cleared when Shotput quits. History stays until it's due
  to go, or you clear it.
- One dependency, Sparkle, for updates. Everything else is Swift, AppKit, and ScreenCaptureKit.

## Development

```bash
swift run shotput-dev editor /tmp/editor.png
```

```bash
swift run shotput-dev overlay /tmp/overlay.png
```

```bash
swift run shotput-dev settings /tmp/settings.png
```

The first two drive the editor and the selection overlay offscreen with synthetic mouse events,
check the results, and write renders you can look at. The editor run also tests shape
recognition and curved arrows. `settings` renders every Settings tab, each welcome step, and
frames of the welcome film, and checks that each page fits a small screen.

`preview` renders every kind of mark, `installer` draws the installer window background into
`Resources/Installer`, and `Scripts/make-icon.sh` rebuilds the app icon. All three use the same
renderer as the editor.

## Releasing

The signed, notarized way is from a Mac with your Developer ID certificate:

```bash
./Scripts/release.sh 0.3.0
```

It runs the checks, builds a universal app, signs and notarizes the `.dmg` and `.zip`, writes
`appcast.xml`, the update feed, tags the version, and publishes the GitHub release with
`install.sh` attached, which is what the `curl` line above fetches.

The feed is signed with an EdDSA key kept in this Mac's keychain, made once with
`.build/artifacts/sparkle/Sparkle/bin/generate_keys --account shotput`. Its public half is
`SUPublicEDKey` in `Resources/Info.plist`. Back the private key up with `generate_keys
--account shotput -x key.txt` and keep it safe: without it, no future update can be installed
by apps already out there. Notarization needs a keychain profile saved once
with `xcrun notarytool store-credentials shotput`, and the script says so if it's missing.
Versions with a hyphen, such as `0.3.0-beta.1`, become pre-releases.

Pushing a `v*` tag also runs the Release workflow on GitHub Actions. It publishes only when the
Developer ID, notary, and Sparkle key secrets listed in `.github/workflows/release.yml` are set, and it leaves
an existing release's files alone, so it can't replace a notarized download with an unsigned one.

## Licence

MIT. See [LICENSE](LICENSE).
