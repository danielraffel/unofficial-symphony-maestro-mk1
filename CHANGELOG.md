# Changelog

## 1.0.17 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Presets for converters, and two preset fixes for the Symphony I/O. The ThunderBridge and PCIe driver is the same as in 1.0.16 (build 178), so if you have 1.0.11 or later, there's nothing to unplug or restart. If you update from an older version, unplug the ThunderBridge and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### What's changed

- **Converters (AD-16X, DA-16X, DD-16X and Rosetta): the Presets menu, File › Save and Open Preset now work.** They only gave an error. A preset holds the converters' routing both ways, both mixers, the channel names and the meter hold times. It opens with the same converters in the same order. Thanks to ginger for reporting it.
- **Converters connected behind a Symphony I/O are saved too.** A preset or setup file used to hold only the Symphony I/O. Presets you already have still open, and leave the converters as they are.
- **Open the most recent setup file at launch now also works with converters.**
- **ThunderBridge and PCIe: a preset brings back the Software Return level.** After you opened one, the mixers went back to the level from before.
- **ThunderBridge and PCIe: a preset with different Software Return settings on Mixer 1 and Mixer 2 opens.** It could be saved, but not opened.
- **Preset names can have a slash,** as in "44.1/48". Saving one failed.

## 1.0.16 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Faster buttons and menus in Pro Tools HD and Standalone modes, and a tidier Input page. The ThunderBridge and PCIe driver is the same as in 1.0.15 (build 178), so if you have 1.0.11 or later, there's nothing to unplug or restart. If you update from an older version, unplug the ThunderBridge and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### What's changed

- **Pro Tools HD and Standalone modes: buttons and menus respond right away.** Mute, Dim, Sum to Mono, Soft Limit, the analog level and the other buttons and menus took about a second to show a change, because Maestro first read every setting back from the Symphony.
- **Pro Tools HD and Standalone modes: a click made right after another one is no longer lost.** Maestro ignored it while it was still reading.
- **Input page: shorter strips with an 8MicPre until you use a mic preamp.** The space for Group, Insert and the Ø, 48V and 80Hz buttons now appears when an input is set to Mic or Instrument, and goes away when none is. It used to be there all the time. This is the same in every mode.
- **Input and Output pages: everything changes height together.** When you show or hide the trims, or set an input to Mic or Instrument, the strips, the lines between them, and the Speaker, Digital and ADAT columns now grow and shrink as one. Before, the strips moved first and the rest jumped after them.

## 1.0.15 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Meters that keep moving in Pro Tools HD and Standalone modes. The ThunderBridge and PCIe driver is the same as in 1.0.14 (build 178), so if you have 1.0.11 or later, there's nothing to unplug or restart. If you update from an older version, unplug the ThunderBridge and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### What's changed

- **Pro Tools HD and Standalone modes: the meters keep moving while you adjust something.** They froze for as long as you held a trim, mic preamp gain, headphone or speaker control, and for up to about a second and a half after you changed a switch or a menu.

## 1.0.14 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Missing trims in Pro Tools HD and Standalone modes are back. The ThunderBridge and PCIe driver is the same as in 1.0.13 (build 178), so if you have 1.0.11 or later, there's nothing to unplug or restart. If you update from an older version, unplug the ThunderBridge and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### What's changed

- **Pro Tools HD and Standalone modes: every output shows its trim again.** With **Show Trims** on, an output with its digital reference at -20 dBFS and its trim at 0.0 dB had no trim fader.
- **Pro Tools HD and Standalone modes: a trim outside the normal range is now shown too.** Earlier versions could leave an input or output with a 12.7 dB trim when its level was changed. Maestro hid such a trim, and **Reset Trims** skipped it. If you see one, press **Reset Trims** to set all the trims on that page to 0 dB. That channel's level will change, so turn your monitors down first.
- **Pro Tools HD and Standalone modes: Show Trims stays on** when you go to another page or quit Maestro, separately for Input and Output. It turned itself off when you left the page.
- **Output page: the trim scale of an output at -20 dBFS reads 0, -1, -2.** It read "0, -0, -1, -2, -2".
- **Channel strips keep the same height with Show Trims on** in these modes, also when a channel has no trim.
- **The Speaker, Headphone and Digital controls have the same outlined panel in these modes** as on the normal Input and Output pages.
- **With two Symphonys in these modes,** each unit's strips have rounded corners beside its name, and the panels and dividing lines are as tall as the strips next to them.
- **Device Settings: the note about Pro Tools controlling the clock is now a line of small text** under the Clock section instead of a blue box at the top.
- **Mixer: the Master name looks like the other channel names.**

## 1.0.13 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Meters that follow the sound more closely. The ThunderBridge and PCIe driver is the same as in 1.0.12 (build 178), so if you have 1.0.11 or 1.0.12, there's nothing to unplug or restart. If you update from an older version, unplug the ThunderBridge and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### Changes that may affect your setup

- **The meters fall twice as fast, on every connection.** They now fall 80 dB a second, closer to the Symphony's front panel. Before, they fell 40, as in Apogee's app. To go back, choose **View › Meter Fall Speed › Slow**. There is also a **Medium**.

### What's changed

- **Maestro USB: Software Return and Master on the Mixer page react sooner.** They now follow what your Mac plays about 60 times a second instead of 20. Maestro asks the Symphony for no more than before. With **USB Audio**, these meters still depend on what the Symphony reports, so they react as they did.
- **USB: the input meters on the Mixer page fall in smaller, even steps.**
- **Help has a Meters section,** which explains why the meters react differently on each connection. Choose **View › Meter Fall Speed › About Meter Speed**.
- **Links to Help open at the right section.** When Help wasn't open yet, they could stop at a different one.

## 1.0.12 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A small update to how Maestro updates itself. The ThunderBridge and PCIe driver is the same as in 1.0.11 (build 178), so if you have 1.0.11, there's nothing to unplug or restart. If you update from an older version, unplug the ThunderBridge and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### What's changed

- **A newer version of the updater.** Maestro now uses Sparkle 2.11.2, the open-source software that finds and installs its updates.
- **Stricter checks on updates.** Maestro has always refused an update that wasn't signed by us. It now also refuses a list of available updates that isn't signed by us, and checks an update's signature before unpacking it.
- **A file inside the ThunderBridge driver could not be read by everyone on the Mac.** This made a check of the installed app's signature fail with "Permission denied". It didn't affect sound or how the driver works.

## 1.0.11 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Faster Software Return and Master meters on the Mixer page. This update replaces the ThunderBridge and PCIe driver (build 178). Afterwards, with a ThunderBridge, unplug it and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### What's changed

- **USB: Software Return and Master on the Mixer page follow the sound sooner.** Maestro read them from the Symphony ten times a second. When you play through **Maestro USB**, they now move with what your Mac plays, about twenty times a second, like the Input and Output pages. When your DAW plays through **USB Audio**, Maestro reads them about fifteen times a second, and ten while an input shows a level. It asks the Symphony for no more in total than before.
- **ThunderBridge and Symphony 64 PCIe card: the meters on the Mixer page and for Apogee converters follow the sound about twice as fast again.** The card now sends its levels about forty times a second instead of twenty. A short sound, such as a click, always shows. We have no PCIe card to test this on, so please tell us how it works.

## 1.0.10 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

See and control two Symphony I/Os together in Pro Tools HD mode, a fix for a Symphony that stopped answering in that mode, and faster Mixer meters with the Symphony 64 PCIe card. This update replaces the ThunderBridge and PCIe driver (build 177). Afterwards, with a ThunderBridge, unplug it and plug it in again, or restart the Mac. With a PCIe card, restart the Mac. USB-only setups need nothing.

### What's changed

- **Pro Tools HD mode: a Symphony no longer stops answering Maestro after a few minutes.** Input, Output and Device Settings went blank until you switched the Symphony off and on. Maestro asked it for something Apogee's own app never did. This also affected earlier versions, with one Symphony or two.
- **Pro Tools HD and Standalone modes: two Symphony I/Os connected by USB now share the Input and Output pages.** Each has its own section with its own meters and controls, as two units on a ThunderBridge do. In 1.0.9 you had to switch between them.
- **Device Settings has a Symphony 1 / Symphony 2 switch** that chooses whose settings you see. The toolbar, the status row and ⌘K belong to Symphony 1. Every control changes one unit only.
- **If one unit is slow, switched off or unplugged, the other keeps working.**
- **Two units, and the Standalone mode changes, were tested with simulated units only.** If you have two Symphony I/Os in Pro Tools HD mode, or use Standalone mode, please tell us how it works. Help explains how to see which unit is which.
- **Quitting Maestro with Identify on is no longer held up by a Symphony that has stopped answering.** Maestro now quits after a few seconds.
- **Pro Tools HD and Standalone modes: the up and down arrow keys no longer stop on pages the sidebar doesn't show,** and Device Settings leaves out headings with nothing under them.
- **Pro Tools HD and Standalone modes: if a Symphony does stop answering, Maestro now says so.** It says which unit, and to switch it off and on. Until now it kept saying "USB Connected".
- **Pro Tools HD and Standalone modes: Device Settings shows what the other modes show:** the connection with Rescan, the clock source (Pro Tools HD mode), an explanation of Loop Sync, the FPGA and card versions, and Copy. The note at the top has a **Learn more** link to Help.
- **Pro Tools HD and Standalone modes: Rescan, or a connection that drops for a moment, no longer opens another page.**
- **Symphony 64 PCIe card: the meters on the Mixer page and for Apogee converters follow the sound about twice as fast.** The card now sends its levels about twenty times a second instead of ten, as the ThunderBridge has since 1.0.7. In 1.0.7 to 1.0.9 these meters also fell in uneven steps with this card; that is fixed. We have no PCIe card to test this on, so please tell us how it works.
- **ThunderBridge and PCIe: reading the card's meters no longer holds up the rest of Maestro** when the driver is busy, for example while you move a fader.
- **Standalone mode: the status row shows whether the clock is locked.**
- **Pro Tools HD and Standalone modes: if changing the Main Output format fails while the output is muted, Maestro mutes it again.** With one Symphony it could stay unmuted.
- **Pro Tools HD and Standalone modes: Input and Output remember where you scrolled with one Symphony,** as in the other modes.
- **Diagnostics records more about Pro Tools HD and Standalone modes:** how the Symphony answers, and which Avid cards, drivers and Pro Tools version the Mac has. The Privacy Policy lists it. It also records how often the Mixer page's meters update over ThunderBridge and PCIe. As before, nothing is sent unless you choose to.
- **The buttons are no longer cut off when you switch from Beta to Stable.**
- **Help, the Terms and the installer say that Pro Tools and the related names are Avid's trademarks,** and that Maestro is not connected with Avid.

## 1.0.9 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Control two Symphony I/Os in Pro Tools HD mode. If you use one Symphony, nothing changes. The ThunderBridge and PCIe driver is the same as in 1.0.8 (build 176), so there is nothing to unplug if you already run that version. Coming from an older version, the update also replaces the driver: afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac.

### What's changed

- **Pro Tools HD and Standalone modes: choose between two Symphony I/Os connected by USB.** Maestro used to find only one of them. A **Symphony 1 / Symphony 2** picker now appears above Input, Output and Device Settings. You control one unit at a time, and the other keeps its settings. The audio of both units still goes through your Avid card.
- **This was tested with simulated units, not with two real ones.** If you have two Symphony I/Os in Pro Tools HD mode, please tell us how it works. Help explains how to see which unit you picked.

## 1.0.8 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Input Routing now works over ThunderBridge and PCIe. This update replaces the ThunderBridge and PCIe driver (build 176). Afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac. USB-only setups need nothing.

### Changes that may affect your setup

- **If you ever changed Input Routing for a Symphony I/O, that choice now takes effect over ThunderBridge and PCIe.** Until now it was shown but not used there. It counts if you made it over USB, or with a routing preset or a setup file. After this update your DAW may record different inputs, and the Mixer may monitor different ones. Check the Input Routing page before you record. **Reset Routing** there goes back to the standard order. If you never changed Input Routing, nothing moves.

### What's changed

- **ThunderBridge and PCIe: Input Routing for a Symphony I/O changes what you record.** The page showed your choice, but the Symphony kept recording its inputs in the standard order. Maestro was writing the routing list the Symphony uses for USB instead of the one it uses for ThunderBridge. Input Routing over USB, Output Routing, and Input Routing for Apogee converters were not affected.
- **When you change an input's route, its Mixer strip is silent until the strip's own level and mute are in place,** so an input you muted is not heard in your monitors for a moment. The same goes for the time after you switch the Symphony off and on. Recording is not interrupted.

## 1.0.7 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Faster meters on the ThunderBridge. This update replaces the ThunderBridge and PCIe driver (build 171). Afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac. USB-only setups need nothing.

### What's changed

- **ThunderBridge: the meters on the Mixer page and for Apogee converters follow the sound about twice as fast.** The card itself sends the meter levels to the Mac, and it did so about ten times a second, as set by Apogee's original driver. Each level arrived one to two of those steps late. The card now sends them about twenty times a second. The Input and Output pages of a Symphony I/O read the meters in the Symphony itself and do not change.
- **The Symphony 64 PCIe card keeps its original meter speed,** because we have no card to test a change on.

## 1.0.6 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Two small changes to the Maestro app. The ThunderBridge and PCIe driver is the same as in 1.0.0 to 1.0.5 (build 170), so there is nothing to unplug if you already run one of them. Coming from an older version, the update also replaces the driver: afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac.

### What's changed

- **A shortcut for the sidebar.** Control-Command-S hides or shows it, and so does Hide Sidebar in the View menu.
- **About Maestro shows the build number without a comma.**

## 1.0.5 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Help has its own window, and some meters follow the sound more closely. Only the Maestro app changes. The ThunderBridge and PCIe driver is the same as in 1.0.0 to 1.0.4 (build 170), so there is nothing to unplug if you already run one of them. Coming from an older version, the update also replaces the driver: afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac.

### What's changed

- **Help opens in its own window.** You can move it, resize it, put it behind Maestro and keep working while it is open. It opens where you last left it. Command-/ opens it, and Escape or Command-W closes it. Before, it was fixed in front of the main window.
- **ThunderBridge and PCIe: the meters on the Mixer page and for Apogee converters follow the sound more closely.** Maestro now shows a new meter reading as soon as the card has written it. In our timing with a simulated card, the usual delay went from about 75 to about 55 thousandths of a second. In 1.0.0 it was more than 100.
- **Help explains how to use both USB devices together:** Maestro USB for the Mac's sound and volume keys, and USB Audio in your DAW, which then has no extra delay.
- **The installer's first page is up to date.** It gives the right channel counts (64 with two Symphony I/Os), describes what is installed, and links to the list of tested hardware.

If you are on 1.0.0, the meters on every page also become quicker with this update, because of the changes in 1.0.1.

## 1.0.4 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Two fixes, one for 8MicPre users and one for USB. The Maestro app and its USB helper change. The ThunderBridge and PCIe driver is the same as in 1.0.0 to 1.0.3 (build 170), so there is nothing to unplug if you already run one of them. Coming from an older version, the update also replaces the driver: afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac.

### What's fixed

- **Maestro's background helper could crash when a DAW changed an 8MicPre input over ThunderBridge or PCIe.** The background copy of Maestro that restores your settings at login kept listening for 8MicPre changes after Maestro's window opened, and the next change could crash it. macOS then reported that Maestro had quit unexpectedly. It now stops listening when the window takes over. Versions 1.0.0 to 1.0.3 have this fault. Thank you to the tester who sent the crash reports.
- **"Maestro USB" could stay missing after a Symphony I/O on USB was switched off or unplugged and later came back.** Maestro's USB helper could go on using an old list of the Mac's audio devices, and only restarting the helper or the Mac brought the device back. The helper now notices and restarts itself, and the device usually returns within about half a minute. Versions 1.0.0 to 1.0.3 have this fault.

Neither fault could be reproduced on demand here. If you see either one again with this version, please [tell me](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues).

## 1.0.3 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

With two Symphony I/Os, the Input and Output pages now show both at once. Only the Maestro app changes. The ThunderBridge and PCIe driver is the same as in 1.0.0 to 1.0.2 (build 170), so there is nothing to unplug if you already run one of them. Coming from an older version, the update also replaces the driver: afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac.

### What's new

- **Two Symphony I/Os together on the Input and Output pages.** Each unit has its own panel, strips and controls, so you see both units' meters at the same time. Before, a switch showed one unit or the other. Choose **Stacked** (one unit per row, how two units open) or **Side by Side** (one long row) above the strips.
- **Fold and stack a Symphony I/O like a converter.** This works with two Symphony I/Os, and with one Symphony I/O and up to four converters. Click the triangle beside a unit's name to fold it away; it keeps its small meters. The clicks with Option, Shift and Command, and the shortcuts ⌥⌘1, ⌥⌘2 and so on, ⌥⌘0 and ⌥⌘L, now cover every unit on the page.

I have one Symphony I/O, so the pages with two were tested with simulated units only. If you have two, please [tell me how it works for you](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues).

### What's changed

- With two Symphony I/Os, **Show Trims** covers both units, and **Reset Trims** and **Reset Defaults** ask which one. Input Routing and Device Settings still show one unit at a time.
- With one Symphony I/O on its own, or with only converters, the pages are the same as in 1.0.2.

### What's fixed

- **With two Symphony I/Os, the second unit's Input strips could show Over when the first unit clipped.** Each unit now shows its own.

## 1.0.2 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

With several Apogee converters, you can now show just the ones you are working with. It also has everything in beta 1.0.1, which made the Input, Output and Mixer pages much faster while audio plays. Only the Maestro app changes. The ThunderBridge and PCIe driver is the same as in 1.0.0 and 1.0.1 (build 170), so there is nothing to unplug if you already run either. Coming from an older version, the update also replaces the driver: afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac.

### What's new

- **Fold a converter away on the Input and Output pages.** Click the triangle beside its name. A folded converter still shows small meters and, unless it is behind a Symphony I/O, an Over warning if a channel clips. Option-click folds or unfolds every converter, Shift-click a range of them, and Command-click shows only that one. This was a tester's idea; thank you.
- **Stack converters one above the other.** With two or more converters and no Symphony I/O, choose **Side by Side** or **Stacked** above the strips. When stacked, each converter's name stays in view as you scroll sideways.
- **Keyboard shortcuts for both, and for the two mixes.** ⌥⌘1, ⌥⌘2 and so on fold or unfold a converter, ⌥⌘0 all of them, and ⌥⌘L switches between Side by Side and Stacked. On the Mixer page, ⇧⌘M switches between Mix 1 and Mix 2. They are in the **View** menu while a page they apply to is open, and Help now lists Maestro's shortcuts under **Settings & updates**.

Folding and stacking change only what the Input and Output pages show. Audio, routing and channel numbers stay the same, and Maestro remembers your choice.

### Checking your download

- From this version, GitHub locks each release when it is published, so the installer can't be replaced afterwards. The README explains [how to verify your download](https://github.com/danielraffel/unofficial-symphony-maestro-mk1#how-to-verify-your-download).

## 1.0.1 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

The Input, Output and Mixer pages stay fast while audio plays, however many channels you have. Only the Maestro app changes. The ThunderBridge and PCIe driver is the same as in 1.0.0 (build 170), so there is nothing to unplug if you already run 1.0.0 or beta 0.9.65. Coming from an older version, the update also replaces the driver: afterwards, unplug the ThunderBridge and plug it in again, or restart the Mac.

### What's fixed

- **The Input, Output and Mixer pages were slow to scroll, and their meters lagged, while audio was playing.** It was worst with many channels, such as several Apogee converters on a ThunderBridge. The pages now scroll smoothly, the meters keep moving at full speed, and Maestro uses far less of your Mac's processor.
- **The Input Routing and Output Routing pages scroll smoothly with the pointer over the grid.**
- **The Input and Output pages open faster,** most of all with many channels.
- **Maestro could keep a processor core busy, and feel slow everywhere, after it was opened for the first time on a Mac.**
- **With only Apogee converters connected (no Symphony I/O), an output's meter now shows what Output Routing sends to that output,** as in Apogee's software. Before, it always showed the DAW output of the same number.

### What's changed

- **With only Apogee converters connected, the Input and Output pages no longer show controls the converters do not have:** Show Trims, Reset Trims, Reset Defaults, and the level and Soft Limit menus. Set a converter's levels on its front panel. The controls are there as before whenever a Symphony I/O is connected.
- Each converter now has a panel with its name and channels, in the same style as the Speaker and Digital panels, and its channel strips have rounded corners like the rest of the app.

### How much faster

Measured on the same Mac, 1.0.0 against 1.0.1, with audio on every channel of five simulated Apogee converters (32 inputs, 48 outputs):

- **Processor use while the meters move,** as a share of one core: Output 1% instead of 38%, Input 1% instead of 38%, Mixer 3% instead of 41%.
- **Scrolling:** 95% of frames take about 2 ms or less on all three pages. Before, it was up to 44 ms on Output, 31 ms on Input and 49 ms on the Mixer. A frame has to take less than 17 ms to look smooth at 60 frames a second.
- **Routing pages:** scrolling with the pointer over the grid takes about 4 ms a frame instead of 37.
- **Opening a page:** Output appears in about 60 ms instead of 450, and Input in about 35 ms instead of 260. The Mixer takes about 180 ms, a little less than before.
- **Meters** update 20 times a second. Before, it was 16 at best, and about 6 on one tester's Mac with music playing.

Scrolling and opening times are from a development build, so yours will differ.

### Known issues

- An output you disconnected on Output Routing (no source) plays its default software pair again over USB after the Symphony is switched off and on, and over ThunderBridge or PCIe after the Mac restarts.
- Converter routes are written by Maestro: after the Mac restarts, converter outputs play one-to-one until you open Maestro. The background restore does not cover converters.
- With Apogee converters behind a Symphony I/O, a mix's Software Return offers DAW outputs 1–32 only.

## 1.0.0

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Maestro reached 1.0 through the testing and feedback of the people using it. Special thanks to Jeff Dykhouse and Minnie Hutchings for their especially detailed testing and thoughtful feedback. Thank you as well to @kiwimartin, @MarioMolinari67, @andrzejgiegiel-stack, @knrz5g8v99-ops, @valentinaka-maker, @serhio70037-dev, @tweek52, @Arola47, @happyFish, @spencer-kin, @vjandrea, @santilini, @GeorgeMalamas, @huseyinaytac, @hyeon980322, @zhangliyin126 and @Labsubs, and to everyone who reported problems, sent diagnostics and tested the betas.

Maestro 1.0 is the same code as beta 0.9.65, under the 1.0 number. Since 0.9.33 it adds Pro Tools HD and Standalone modes over USB, routing and Mixer strips for Apogee converters behind a Symphony I/O, and a background restore that puts your ThunderBridge and PCIe routing and mixers back without opening Maestro. Over USB, mutes, headphone levels and your mix now survive the Symphony being switched off and on, and the app has a calmer new look. It replaces the ThunderBridge and PCIe driver (build 170).

### Changes that may affect your setup

- **The update replaces the ThunderBridge and PCIe driver (0.11.23, build 170).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac. macOS may ask you to allow the driver again.
- **Each analog level keeps its own trim.** Changing an input or output between +4 dBu, −10 dBV and Variable puts back the trim the channel last had at that level (0 dB if it never had one), as in Apogee's software, also when a DAW changes the level. Check your trims if you switch levels.
- **8MicPre inputs set to Mic or Instrument are named "A Mic 1" or "A Inst 1" in your DAW** and Audio MIDI Setup, instead of "A Line 1", as Apogee's driver named them.
- **Maestro remembers which outputs you muted and mutes them again when the Symphony comes back,** also after you quit Maestro or restart the Mac. It only ever mutes or turns a level down, never unmutes or turns up.
- **Over USB, headphone levels and mutes are put back when the Symphony is switched on,** also with Maestro closed. A headphone you turned up or unmuted on the front panel while Maestro was closed is turned back down or muted, unless you turn on the new front-panel setting (see What's new).
- **USB, Maestro open: after the Symphony is switched off and on, sound returns a few seconds later,** once your routing, mixers and levels are back.
- **USB, Maestro closed: your saved mix comes back by itself a few seconds later.** In a few cases (just after a change, a Mic Pre card fitted, a headphone or Software Return saved muted, an output on a non-default software pair) mixer-fed outputs stay silent until you open Maestro.
- **USB: right after the Symphony is switched on, sound can start about 2 seconds later,** to prevent a lock-up.
- **ThunderBridge and PCIe: your routing, mixers and settings now come back after a Mac restart or a power cycle without opening Maestro.** A background **Maestro** item in System Settings › General › Login Items & Extensions does this. It does not cover Apogee converters.
- **Two Symphony I/Os at 64 channels: open Maestro once with both units connected after installing,** so the background restore knows them.
- **ThunderBridge and PCIe: when Maestro moved the Mac's sound to its speakers because the Symphony was unplugged, the sound goes back to the Symphony when you plug it in again,** also with Maestro closed.
- **ThunderBridge and PCIe: audio comes back about a quarter of a second later after the Mac wakes.**
- **Meters are faster and fall like Apogee's.** On ThunderBridge and PCIe the Input and Output pages get about twenty readings a second instead of about two. In every mode bars fall at a steady 40 dB per second.
- **New look,** built with the macOS 27 SDK. Maestro still runs on macOS 26.
- **Double-clicking a Mixer pan knob, or a Speaker or Headphone knob on the Output page, opens it for typing.** It no longer centres the pan or jumps the level to −20 dB.
- **The level overlay is removed** from App Settings.
- **USB: the first time you open Maestro after updating,** a mixer-fed output may go quiet briefly while it restores your settings.

### What's new

- **Pro Tools HD and Standalone modes over USB.** Maestro shows and changes levels, trims, mic preamp settings, meters and speaker and headphone controls. Pro Tools (or the front panel) sets the clock, sample rate and routing. Not yet in Standalone mode: routing, clock source, sample rate and headphone source.
- **Apogee converters behind a Symphony I/O (64 channels):** the port-2 converters appear on the Input and Output pages, in their own group on the routing pages, and in the Mixer. New Mixer strips start muted.
- **Converters are labelled by unit,** and Help has Apogee's connection rules for them.
- **Device Settings › Info shows firmware, FPGA and module versions over USB too,** with an orange warning triangle on any that are not the latest from Apogee (5.4c). Click it for a link to the unofficial firmware updater.
- **Device Settings › Volume Keys › Follow the front panel while Maestro is closed** (USB only, off by default) keeps front-panel level and mute changes you make while Maestro is closed.
- **App Settings › General › Hide the prefix letter in Input and Output Routing** shows "Line 1/2" instead of "A Line 1/2" with one Symphony I/O or one converter.
- **Help** covers a Symphony not found over USB after a Mac restart, Pro Tools HD mode, presets and clock sources.

### What's fixed

**USB**

- A Symphony could stop answering until it was switched off and on, or show as disconnected after the Mac started.
- Opening Maestro could silence a mixer-fed output for a few seconds.
- Maestro USB could go silent at 88.2 or 96 kHz.
- The output could end up on "USB Audio" instead of "Maestro USB" after a power cycle.
- Headphones could come back unmuted, at -20 dB, on the wrong source, or with a short burst of sound after a power cycle.

**ThunderBridge and PCIe**

- The Mac could restart (kernel panic) when the card disappeared just after a wake. If the ThunderBridge then keeps dropping off Thunderbolt, unplug its power for ten seconds.
- A sample-rate change just as the card disappeared could crash macOS's audio service.
- 8MicPre: a level change from a DAW could set the wrong trim. Check the trim of any level that was affected.
- 8MicPre: an input type chosen in Maestro now shows in Logic and other DAWs.
- A muted output could come back unmuted after a power cycle or restart.
- Maestro could freeze with Device Settings open while a unit connected, and opening it could interrupt the sound for a moment.

**Pro Tools HD and Standalone modes**

- A level change could leave the wrong trim, insert or gain group.
- The Input and Output pages could stay empty after a power cycle, or take 15 seconds to appear after a mode switch.
- The status row could show Clock Mismatch or a stale sample rate.

**Converters**

- A linked converter was sometimes not found, and a converter on ThunderBridge could be silent after start-up. (Not all confirmed on hardware yet.)
- A DA-16X was called "DD-16X", Device Settings showed the wrong DAW channels for port 2, and with converters on both ports outputs 33 to 64 had no meters.

**App**

- Option-clicking a Mixer fader to 0 dB now changes the sound.
- A Speaker or Headphone level typed on the Output page now reaches the Symphony.
- The Input and Mixer pages now have a scroll bar when macOS always shows them.
- Typing a value no longer flashes an empty panel.

### What's better

- **Calmer colours in dark and light,** slimmer faders, clearer meters and tidier Input, Output, Mixer and routing pages.
- **A faster Mixer, and a calmer launch:** pages no longer flash or redraw in stages while Maestro connects.
- **Fuller Diagnostics reports.**

### Known issues

- An output you disconnected on Output Routing (no source) plays its default software pair again over USB after the Symphony is switched off and on, and over ThunderBridge or PCIe after the Mac restarts.
- Converter routes are written by Maestro: after the Mac restarts, converter outputs play one-to-one until you open Maestro. The background restore does not cover converters.
- With Apogee converters behind a Symphony I/O, a mix's Software Return offers DAW outputs 1–32 only.
- With only Apogee converters connected (no Symphony I/O), an output's meter shows the software output of the same number, not what Output Routing sends to it.

## 1.0.0 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Maestro 1.0. It is the same code as 0.9.65, under the 1.0 number; the release notes list everything since the last stable release, 0.9.33. It includes the ThunderBridge and PCIe driver 0.11.23, build 170, so anyone updating from before 0.9.65 gets the driver replaced: after installing, unplug the ThunderBridge and plug it in again, or restart the Mac.

## 0.9.65 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A fix for the 8MicPre's line-level trims when a DAW changes an input's level over ThunderBridge or PCIe. The Maestro app and the ThunderBridge and PCIe driver (build 170) change.

### Changes that may affect your setup

- **The update replaces the ThunderBridge and PCIe driver (0.11.23, build 170).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running.

### Fixed

- **ThunderBridge and PCIe, 8MicPre: changing an input to +4 dBu, -10 dBV or Variable from a DAW (or Audio MIDI Setup) could set the wrong trim.** When Maestro had not set that input's trim since the driver started, the driver sent a value the Symphony stores as a 12.7 dB trim (+4 dBu and -10 dBV; for Variable, a different wrong value). Otherwise it carried the trim of the level the input came from. The driver now sends the trim the Symphony has stored for the new level, as Apogee's software did, and as Maestro does since 0.9.62. A level that was left with that wrong trim gets 0 dB the next time an input is changed to it from a DAW; check its trim on the Input page. If the Symphony does not answer when the driver asks for the stored trim, the level is not changed and the DAW shows the level the input still has.

## 0.9.64 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A small change to the firmware version warning in Device Info. Only the Maestro app changes.

### Changed

- **The orange warning triangle now sits next to the row's name, where an info icon would, and clicking it explains.** It shows the version the Symphony I/O reports, the latest from Apogee's last release (5.4c), and a link to the unofficial firmware updater's page. Before, it sat after the version and opened the page directly.

## 0.9.63 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Device Info shows the firmware and module versions over USB, and marks any that are not the latest. Only the Maestro app changes.

### Added

- **Device Settings › Info shows the Symphony I/O's firmware, main FPGA and module versions over USB too,** as Apogee's software did. Before, they showed only over ThunderBridge and PCIe. They are read when Device Settings opens and when Diagnostics starts, never in the background. Not in Pro Tools HD or Standalone mode.
- **An orange warning triangle next to a version that is not the one in Apogee's last release (5.4c).** Click it to open the unofficial firmware updater's page. Up-to-date versions have no icon. Device Info's Copy and Diagnostics include a "Firmware check" line that says the same.

## 0.9.62 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Changing an analog level in Maestro now sends the Symphony what Apogee's software sends, in USB, ThunderBridge, Pro Tools HD and Standalone modes. Only the Maestro app changes.

### Changes that may affect your setup

- **Each analog level keeps its own trim.** When you change an input between +4 dBu, −10 dBV and Variable, or an output between +4 dBu and −10 dBV, the channel goes back to the trim it last had at that level (0 dB if it never had one), as in Apogee's software. Before, Maestro kept the current trim and fitted it into the new level's range. Check your trims after the update if you switch levels.
- **Pro Tools HD and Standalone modes: a channel an earlier Maestro changed to a line level may sound quieter after its next level change.** Earlier versions could leave it with a much higher trim than the ±2 dB a trim allows (see below). The next level change puts back the trim the channel had, or 0 dB.

### Fixed

- **Pro Tools HD and Standalone modes: changing an analog level could leave the channel with the wrong trim.** With the new level, Maestro sent a value meaning "leave the trim as it is". Apogee's software sends that value only for Mic and Instrument; for +4 dBu, −10 dBV and Variable it sends the trim the channel last had at that level, because the Symphony's firmware stores the value as the trim, which by our reading of it is 12.7 dB. Maestro now sends the stored trim too, or 0 dB if the stored one is out of range. If anything fails before the change, nothing is changed.
- **Pro Tools HD and Standalone modes, Mic Pre card: changing a channel between line levels now always releases its insert,** as Apogee's software does. Before, Maestro released it only when the channel left Mic or Instrument. USB and ThunderBridge modes already did this.
- **Pro Tools HD and Standalone modes, Mic Pre card: changing a channel to Mic or Instrument now takes it out of its gain group,** as Apogee's software and Maestro's other modes do.

## 0.9.61 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Two additions to Help and the user guide. Only the Maestro app changes.

### Changed

- Help › Troubleshooting: what to do when the Symphony isn't found over USB after a Mac restart but appears once it is switched off and on. The Mac didn't detect it during the restart, as some Macs (Mac minis in particular) do with other audio interfaces too; a powered USB hub, another port or a cable without adapters usually stops it. Thanks to a tester who tracked this down.
- Help › Pro Tools HD mode: Pro Tools asks to be quit and reopened when you change its Playback Engine. That is Pro Tools' own behaviour, and Maestro's pages stay as they are while it switches.

## 0.9.60 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A small fix to typing a value. Only the Maestro app changes.

### Fixed

- Double-clicking a knob or level to type a value could briefly open an empty panel under it. It was a macOS text panel (Writing Tools or text suggestions) with nothing to offer for a number. Maestro's type-in fields no longer open it. With tooltips off, this also explains the "empty tooltip" flash that 0.9.57 tried to fix.

## 0.9.59 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A fix for a Symphony on USB that stops answering, a safer ThunderBridge and PCIe driver when the card disappears, and small App Settings and Device Settings changes. The Maestro app, the USB helper and the ThunderBridge and PCIe driver (build 169) all change.

### Changes that may affect your setup

- **The update replaces the ThunderBridge and PCIe driver (0.11.23, build 169).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running.
- **ThunderBridge and PCIe: audio comes back about a quarter of a second later after the Mac wakes.** The driver now waits until the card has answered twice, 250 ms apart, before it talks to it again.
- **USB: right after the Symphony is switched on or changes to USB mode, sound starts about 2 seconds later** than before, when Maestro's settings are not being restored at that moment. See the first fix below.

### Fixed

- **USB: a Symphony that locked up just after a switch from ThunderBridge to USB, or after it was switched on.** A Symphony that has just been switched on takes about 3 seconds to answer the helper's first request, so the helper finished setting it up just as Maestro connected. When Maestro was half a second late asking the helper to keep the Symphony muted until its settings were restored, the helper let audio through and audio started, and Maestro's first status request a moment later left the Symphony answering nothing until it was switched off and on. The helper now keeps a Symphony that was slow to set up muted until audio has been running for 2 seconds, or until Maestro has restored its settings.
- **USB: the output ended up on "USB Audio" instead of "Maestro USB"** after a switch to USB or a power cycle. Maestro waited 3 seconds for Maestro USB, which can take about 5 seconds to appear after the Symphony is switched on. Maestro still uses USB Audio after 3 seconds so there is sound, and now moves to Maestro USB when it appears, unless you have chosen another output since.
- **USB: a Symphony that stopped answering until it was switched off and on.** When one request to the Symphony went unanswered, Maestro's USB helper reset its USB port. Apogee's software never does this, and in two reports the reset left the Symphony answering nothing at all: once just after audio started, and once while it was changing to Pro Tools HD mode, where Maestro then showed no Input or Output pages. A Symphony left like that is also not found when the Mac restarts. The helper now waits a moment and asks again, and never resets the port.
- **USB: switching to Pro Tools HD mode.** When the Symphony changed mode, the helper kept looking for it in USB Audio mode for up to 15 seconds before Maestro could show its Pro Tools HD pages. It now hands over at once.
- **ThunderBridge and PCIe: the Mac could restart (kernel panic) when the card disappeared just after a wake.** After a Mac woke from a deep sleep with its battery run down, the Thunderbolt connection to the ThunderBridge came and went for a minute, and the driver wrote to the card at a moment it was gone, which restarts the Mac. The driver now stops at once when the card stops answering, and waits until it has answered twice before talking to it again. Afterwards the ThunderBridge kept dropping off Thunderbolt until its power was unplugged; if that ever happens to you, unplug the ThunderBridge's power for ten seconds.
- **ThunderBridge and PCIe: a sample-rate change on a card that has just disappeared** went on waiting for the card for a second. macOS's audio service can crash in that moment (a fault in macOS, reported to Apple), stopping sound in every app. The driver now gives up at once, which makes that much less likely.
- Diagnostics now also show how the Symphony is connected over USB (directly, or through which hubs) and each channel's saved level, gain and insert.

### Changed

- The connection badge in the sidebar fades in whole when it changes, as the status bar does, instead of seeming to unroll from "Connecting…".
- App Settings › Updates: one line under the update channel, and "Updates are never installed automatically." under the automatic check.
- App Settings: Diagnostics has its own section, and Report a Bug and Gearspace are under Feedback & Support. Discuss on Gearspace is a button like Report a Bug, and the line under Report a Bug now says that without diagnostics we can't investigate.
- Device Settings no longer redraws in stages as Maestro opens. While it is still looking for the Symphony, the page already has the rows of the connection you used last time (ThunderBridge or USB), with "—" in them, and only the values appear when the Symphony is found. After you switch connections the page changes once.
- The status bar shows "—" until the clock has been read, instead of a brief "Clock Mismatch", and Loop Sync's rows show "—" while they load instead of "Not read".
- Device Settings: a menu such as Sample Rate closes at once when you pick an entry. Before, it hung half-faded for a moment while the page updated.
- App Settings › General: **Hide the prefix letter in Input and Output Routing**, for a setup with one Symphony I/O (or one converter), shows "Line 1/2" instead of "A Line 1/2" in the Software Inputs and Software Outputs columns. It is off by default and changes only Maestro's display: the Symphony keeps its Peripheral Prefix, and your DAW and macOS still show it. With two Symphony I/Os, or more than one converter, it does nothing and the letters stay.
- ThunderBridge and PCIe: choosing **64 channels (two units)** in Maestro with nothing on port 2 goes back to 32 channels within a few seconds, with the reason under the menu, instead of looking for a second unit for up to ten minutes. When port 2 has a clock (a unit that is on but not ready yet), or 64 was already set when the ThunderBridge connected, Maestro keeps looking as before.

## 0.9.58 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A calmer launch, and the background restore now covers two Symphony I/Os at 64 channels. Only the Maestro app changes. The USB helper is the same as in 0.9.55, and the ThunderBridge and PCIe driver the same as in 0.9.48.

### Changes that may affect your setup

- **Two Symphony I/Os at 64 channels (ThunderBridge and PCIe): the background restore now covers them** (issue 70). Until now, with two units at 64 channels it changed nothing, and your setup came back only when you opened Maestro. It now restores them, but only for the two units Maestro last set up at 64 channels, each on the same port as then (Maestro knows each by its hardware ID, as Apogee's software did), and only once they look the same for a few seconds after they come up. **Open Maestro once with both units connected after installing this version**, so that it knows them; until then the background restore leaves two units alone, as before. After a Mac restart it puts back both units' routing, both mixers and both units' settings. When one unit is switched off and on, it puts back that unit's Input Routing and settings (and unit A's, when unit A was), and the driver keeps Output Routing and the mixers. Another unit on either port, the units swapped, or a card that was not read is left for Maestro to set up when you open it. With two units, a level you change while Maestro is closed is not kept. One Symphony I/O, USB and converters work as before.

### Changed

- **Opening Maestro is calmer.** While Maestro looks for the Symphony, the sidebar says "Connecting…" and the status bar "Looking for your Symphony…". Once it is found, the connection, clock status, sample rate and clock source appear together. "Disconnected" shows only when no Symphony is found. The pages no longer flash while they load: Input, Output and the Mixer (including its meters) no longer turn grey and back, the speaker controls no longer dim and come back, Device Settings no longer swaps in grey placeholder bars or moves its sections down as the connection details arrive, and the routing pages no longer show a brief spinner. A page that is loading ignores clicks, and shows that it is loading only if that takes more than a second.
- The sample rate and clock source no longer blink to "—" while Maestro starts.
- The status bar's message and the connection badge change with the same short, gentle fade every time, as do the text values on Device Settings. The message and its icon fade as one, so the icon no longer slides as the text changes length, and "Restoring saved settings…" shows only when the restore takes more than a second.
- Device Settings opens with the values it last read and changes only what differs, instead of filling its fields one by one each time it opens. The device name is right as soon as the page opens (over ThunderBridge it no longer shows "Symphony I/O : USB Audio" first), and the values read when it opens appear together. The Symphony Source row no longer has two lines of explanation under it (its ⓘ explains the choices) and is there while the page loads, so the section does not grow.
- The first time Maestro opens, its window is as wide as the screen and as tall as the Mixer, with the sidebar wide enough for every page name. After that it keeps the size you give it.
- A routing column whose two channels have different names, such as "Mic 1/Line 2", shows its kinds over its numbers, "Mic/Line" over "1/2", like every other column, instead of leaving the last number alone on the second line.
- Device Settings lists the front-panel meter bank sources in the original's order, inputs first: Analog In 1-8, Analog Out 1-8, Digital In 1-8, and so on.
- **Two units at 64 channels: when a preset recall or a mixer change interrupts Maestro's restore of both units, it now always sends both units the unlock that ends a restore, as Apogee's software did.** Before, a restore stopped this way did not send it.

## 0.9.57 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Small display fixes. Only the Maestro app changes. The USB helper is the same as in 0.9.55, and the ThunderBridge and PCIe driver the same as in 0.9.48.

### Changed

- With no device connected, the sidebar now says "No device", in sentence case like Maestro's other labels.
- The Speaker format menu is a little wider (the Speaker Select 1, 2 and 3 buttons are slightly narrower), so its arrows no longer overlap "Stereo (Out 1-2)" when the pointer is over it.
- With tooltips turned off in Preferences, controls no longer carry an empty tooltip. Double-clicking a knob to type a level could briefly flash an empty tooltip box.

## 0.9.56 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

One USB fix: opening Maestro could briefly silence an output fed by a mixer. Only the Maestro app changes. The USB helper is the same as in 0.9.55, and the ThunderBridge and PCIe driver the same as in 0.9.48.

### Fixed

- **USB: opening Maestro could silence Line 1/2 (or any output or headphone fed by a mixer) for a few seconds.** When the Symphony already holds this Mac's settings, Maestro leaves it alone at launch. It could only tell that after the USB helper had restored the settings itself, at the Mac's start; after Maestro restored them (after an update, or a reconnection), it never could, because analog channel settings it found already on the Symphony were not counted. So every later launch restored again, and took mixer-fed outputs off their mixer while it did. Those settings now count; a headphone that follows the Symphony's own Output Source no longer makes the saved settings look different at each launch; the routing Maestro sends again just after a restore no longer stops it from confirming that the Symphony has the settings; and quitting Maestro within a couple of seconds of changing a setting no longer leaves that confirmation unsent. The first launch after updating still restores the settings once, so a mixer-fed output can go quiet briefly that one time.

## 0.9.55 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Two USB fixes from testing, a note on the clock, and a clearer Master label in the Mixer. Both the Maestro app and the USB helper change. The ThunderBridge and PCIe driver is the same as in 0.9.48.

### Fixed

- **USB: a Symphony that was on while the Mac started could show as disconnected** until it was switched off and on. The USB helper starts with the Mac and could open the Symphony while macOS was still setting it up, which stopped macOS from finishing, so the Symphony's audio device never appeared. The helper now waits until macOS has set the Symphony up before opening it.
- **USB: a headphone could play the wrong source, or nothing, until its Output Source was chosen again.** When this Mac had no Output Source saved for a headphone (after a new installation of macOS, for example), Maestro left the headphone on USB 1-2 while the Output page showed the source stored in the Symphony. Maestro now follows the source stored in the Symphony in that case, at every connection, as Apogee's software did. Choosing a source on the Output page still saves it on this Mac.

### Changed

- **Device Settings › Clock: an info button beside Clock Source** says which clock sources each connection offers. Over USB it is Internal only, as in Apogee's software, so Clock Source now shows Internal as text instead of a menu with one entry. Help › Clock says the same, and that an audio application with a session open, such as Logic, keeps the Symphony at its session's sample rate.
- **Mixer: the label under Master names every output its mixer plays out of.** It shows the first, with "+ more" when there are others, and its tooltip lists them. It said "None" when the mixer fed no output and showed only the first output otherwise, as in Apogee's software; it now says "No output". It is still a label: outputs are chosen in Output Routing.
- **The numbers on meter and fader scales use the same type as the level readouts**, so a 0 on a scale no longer looks different from the 0 below it.

## 0.9.54 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A fix for Maestro USB at 88.2 and 96 kHz, and clearer column lines in the routing grids. The ThunderBridge and PCIe driver is the same as in 0.9.48.

### Fixed

- **Maestro USB could go silent after switching the Symphony to 88.2 or 96 kHz,** until the rate went back to 44.1 or 48 kHz. After a rate change the USB helper restarts its audio, and at the higher rates that restart could start while macOS was still setting up the Symphony's USB device, then never receive any audio from it. The helper now notices when a restart gets no audio within a second and starts it again, up to three times, waiting a little longer each time. Symphony I/O : USB Audio itself was not affected.

### Changed

- **Input Routing and Output Routing: the column headers have visible lines between them,** continuing the grid's columns. In dark mode they matched the page and could not be seen; in light mode they were faint.

## 0.9.53 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A small follow-up to 0.9.52, the new paint and the move to the macOS 27 SDK on the way to version 1.0. If you are updating from 0.9.51 or earlier, see [what 0.9.52 changed](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/releases/tag/v0.9.52). Only the Maestro app changes. The ThunderBridge and PCIe driver is the same as in 0.9.48, and the USB helper the same as in 0.9.51.

### Changed

- **Device Settings › Clock: the Clock Status info button is beside its label,** as on the other rows, instead of after Ready.

## 0.9.52 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Getting ready for version 1.0, after which changes are likely to be frozen. This beta is a coat of new paint: calmer colours in dark and light, with tidier Input, Output, Mixer and routing pages, and a faster Mixer. Maestro is now built with the latest macOS SDK (macOS 27) and still runs on macOS 26 and later. Only the Maestro app changes. The ThunderBridge and PCIe driver is the same as in 0.9.48, and the USB helper the same as in 0.9.51.

### Changes that may affect your setup

- **Maestro now uses the current macOS look** for its window, sidebar and controls (it is built with the macOS 27 SDK and still runs on macOS 26). Every page has the same grey background, the channel strips are lighter than the page, the toolbar and sidebar share one frame colour instead of white, and the sidebar's selection is a quiet grey instead of bold blue.
- **A Speaker or Headphone knob's ring is grey when nothing is on,** instead of blue, and takes the colour of the button that is on: red for Mute, orange for Dim, purple for Sum to Mono.
- **Mixer: the pan value is inside the knob, and double-clicking a pan knob opens it for typing** instead of centring it. The box under the knob is gone. To centre one strip, double-click and type 0 or C; Option-click still centres every strip.
- **Double-clicking or Option-clicking a Speaker or Headphone knob no longer sets it to −20 dB.** From a low level that was a sudden jump up. On the Output page a double-click on the knob now opens its level for typing, as on the Mixer's pan; in the toolbar it does nothing.
- **The level overlay is removed** from App Settings. Over USB it showed mutes but not volume changes, which macOS shows itself, and two overlays at once were confusing. If you had turned it on, it no longer appears.

### Changed

**Speed**

- **Mixer: moving a fader or pan knob redraws only that strip,** so it follows the mouse more closely.
- **Opening and closing the sidebar, and zooming the window, are quicker on the Mixer, Input and Output pages.** Those pages no longer rebuild every channel strip on each frame while the window size changes.
- **Mixer: the dB scales beside the meters are redrawn only when their size changes,** not at every meter update, so the Mixer does less work all the time and zooming it is smoother.

**Look**

- **Calmer colours in dark and light,** after Logic in dark and Ableton Live's light theme in light: one scale of greys per mode for the toolbar, sidebar, status bar, page, strips, value boxes and buttons, so nothing competes. Light mode is a mid grey instead of white.
- **Buttons that are on are a solid colour with a white letter** (Mute, Solo, Dim, Sum to Mono), in Logic's shades, and the meters' green, yellow, orange and red match them. In light mode Solo is a clearer amber, and Master's name a golden amber beside it instead of peach.
- **Light mode: meters are easier to read.** Unlit segments are a light grey just under the strip, and lit ones a little deeper, so the level stands out at a glance instead of an idle meter reading as a grey column.
- **Knob arcs have flat ends,** as in Logic, so a pan arc stops exactly at the centre and at its value, and the centre mark is a thin notch in the track.
- **Input Routing and Output Routing: the row and column under the pointer are a soft purple,** a nod to Apogee's logo, and the line shows faintly through routed cells.
- **Faders are slimmer and no longer fill blue below the cap,** as on Apogee's original Maestro. Knobs are flatter, with a thinner pointer.
- **Mixer: the pan value is shown inside the knob,** with its sign, as in Logic, and the pan area above the faders is shorter. A centred knob shows a thin orange mark at the top instead of the grey notch, and a panned one keeps a short pointer at the edge of its face. While you type a pan value, the field sits on the knob and the number inside is hidden.
- **The Speaker, Headphone and DIGITAL controls sit on their own panel,** a shade set back from the strips with the page's own margin on either side, so they no longer look like another channel strip. Its titles (Speaker, Headphone 1 and 2, Digital) are plain headings instead of a name box, everything starts at one left edge, and the space around the panel's lines is even.
- **Channel strips have the same inset on all four sides.**
- **Values (levels, trims, meter peaks, the Speaker and Headphone levels) use the system font** with even-width digits instead of a typewriter font.
- **Input Routing and Output Routing: the stripes run straight across** from the names into the grid (they were swapped at the edge of the grid), and the grid's bottom corners are rounded like its top ones. The Software column is a little wider, so the Hardware column starts under the status bar's line before the clock source. In light mode the names are a step lighter than their rows, so the last name stands out from the page. A route is marked with a check mark instead of an X, and Identify is a plain text button like Reset Routing, coloured while the lights are on.

**Channel strips**

- **Channel strip names are the same size on every page.** Names on the digital pair columns (ADAT, S/PDIF) and on Mixer strips were drawn smaller than those on the analog strips beside them.
- **Meters are the same width on the Input, Output and Mixer pages.** A strip with a gain knob or a trim fader had a narrower meter than the strip next to it, the digital pairs' bars were narrower again, and the Mixer's were narrower than both. Mixer strips with two meters are a little wider to fit them. Meters are also a little narrower than before. With Meter Zone Coloring on, idle segments show only a faint trace of their zone.
- **Input page with an 8 Mic Pre: less empty space under the meters,** and a faint empty box where a Mic or Instrument input has no digital reference setting, as under the Mixer's Master.
- **The strips of a page are drawn as one panel,** with a line between strips from top to bottom, in dark as well as light. There is none after the Mixer's Master.
- **Output page: the Speaker, Headphone 1 and Headphone 2 labels start at the same place,** above the left edge of their knobs.
- **Mixer: a strip's own label is centred in its box and ends in "…" when too long,** at full size. It no longer moves when you click into it to edit.
- **Mixer: the same margin after Master as before the first strip, and the same as on the Input and Output pages,** and the mix shown (Mix 1 or Mix 2) is marked in grey instead of a bold blue button.

**Page layout**

- **The row of buttons above the strips or grid is the same height on every page** and lines up with the edge of the strips, so the content below no longer moves between pages.
- **Show Trims / Hide Trims keeps its width,** so the buttons beside it no longer move when you click it.
- **Reset Defaults on the Input and Output pages is a small button like Reset Trims beside it,** in the same size and weight, with its menu arrow inside.
- **Input Routing and Output Routing: slightly larger text and cells,** and the grid at the same height on both pages. **Reset Routing and the preset menu no longer flash** when you switch between the two pages.
- **The status bar (Ready, sample rate, clock) is its own band again,** a shade between the toolbar and the page, and its sample rate has a plain waveform icon. The sample rate keeps the same space at every rate, centred in it, so the clock source no longer shifts when the rate changes and the gaps stay even.
- **Diagnostics: the bar across the top is grey with "Diagnostics on" outlined in red,** and its timer counts as 00:00 so the outline never changes size. The note above Agree and Send is a solid pale yellow, Agree and Send is green, and the send window uses the app's colours. Its five text boxes look alike, and the one you type in has a thin edge in your accent colour, shown at once, instead of the thick ring that grew in around only the email and GitHub fields. "ThunderBridge" no longer wraps onto two lines.
- **Menus opened from an icon or a label show one small arrow beside it** (channel visibility on the Mixer, presets on the routing pages, Reset Defaults). On the icon menus the arrow was drawn over the icon.
- **The sidebar button and the Speaker and headphone controls in the toolbar no longer show a capsule outline,** at launch as well as later.
- **The Speaker and headphone knobs in the toolbar are level with the buttons beside them.** They sat a little low.
- **The up and down arrow keys still move between pages** in the sidebar.

**Fixes and text**

- **Output page: a Speaker or Headphone level typed under its knob is now sent to the Symphony.** Before, it changed only the number on screen. The field now opens over the number instead of pushing the panel down, only one is open at a time, and a click elsewhere closes it, leaving the level as it was.
- **Mixer: a pan or level field that is open for typing closes on a click elsewhere, leaving the value as it was, as Escape does,** and it always has the text cursor. A double-click could open it without the cursor, and then a click elsewhere left it open.
- **Two quick clicks on a mute button in the toolbar no longer resize the window.** They counted as a double-click on the title bar.
- **Help explains the Mac's volume display under Volume keys:** with a headphone chosen under Volume Keys › Audio Output, the on-screen level and the menu bar's Sound slider show that headphone, with macOS's speaker icon, while the speaker stays at its own level.
- **Help explains the three kinds of preset** (routing presets, the Presets menu and setup files), under Routing, and **"Open the most recent setup file at launch"** has an info button that links there.
- **Copy (Device Settings › Info, and the About box) copies a shorter report again:** the device, the software and whether Apogee's original drivers are installed. The saved mixer state and the USB start-up log it gained in 0.9.46 are only in Diagnostics recordings now.
- **Tooltips say "Headphone 1" and "Headphone 2" everywhere,** and Show Trims on the Input page and Reset Routing on the Symphony 64 card's Input Routing page have tooltips.

### Please test

- Look over the Input, Output, Mixer and routing pages with your cards, with Show Trims on and off, and say if anything is cut off, overlaps or no longer lines up.

## 0.9.51 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A fix for Pro Tools HD and Standalone modes, and more detail in Diagnostics. The Maestro app and the USB helper change. The ThunderBridge and PCIe driver is the same as in 0.9.48.

### Fixed

- **Pro Tools HD and Standalone modes: the Input and Output pages no longer stay empty after the Symphony is switched off and on.** A Symphony that has just powered on can take a few seconds to answer. Maestro's helper stopped waiting after 150 ms, and the Symphony then refused every request, in one report until the Mac was restarted. For the first 30 seconds after the Symphony appears, the helper now waits for each answer, as Apogee's software did.

### Changed

- **Diagnostics record more about saved mixer levels over USB.** A report now says whether macOS accepted each mixer save, and notes when the saved levels were missing at launch and an older copy replaced them. This is to find why one tester's Software Return goes back to an old level each time Maestro opens. It is not fixed yet.
- **The helper log names the first request the Symphony did not answer** in Pro Tools HD and Standalone modes, and any answer slower than 100 ms just after power-on.

### Please test

- **Pro Tools HD or Standalone mode:** with Maestro open, switch the Symphony off, wait ten seconds and switch it on. The Input and Output pages should come back within about half a minute. If they stay empty, save a Diagnostics report before restarting anything.
- **USB with a Software Return that will not stay where you set it:** set it, quit Maestro, open it again and save a Diagnostics report.

## 0.9.50 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Two more small changes to how Maestro looks. Only the Maestro app changes. The ThunderBridge and PCIe driver and the USB helper are the same as in 0.9.48 and 0.9.49.

### Changed

- **The speaker and headphone mute buttons in the toolbar are now the same width.** The speaker button was wider than the two headphone buttons.
- **The Controls list in the sidebar no longer collapses.** Clicking beside "Controls" hid every page, App Settings included.

### Please test

- The same as 0.9.48, below.

## 0.9.49 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Two small changes to how Maestro looks. Only the Maestro app changes. The ThunderBridge and PCIe driver and the USB helper are the same as in 0.9.48.

### Changed

- **A muted headphone output now shows a crossed-out headphones icon** in the toolbar and in the level display, instead of the crossed-out speaker. Speakers are shown as before.
- **The sidebar is a little wider when Maestro is first opened,** so that "ThunderBridge Connected" fits. You can still drag it narrower, and a width you have already set is kept.

### Please test

- The same as 0.9.48, below.

## 0.9.48 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Meters on ThunderBridge and PCIe now keep up with the sound, as in Apogee's software, and your ThunderBridge and PCIe routing and mixers come back after a restart, or after the Symphony is switched off and on, without opening Maestro. The Maestro app and the ThunderBridge and PCIe driver change in this beta. The USB helper is the same as in 0.9.47.

### Changes that may affect your setup

- **ThunderBridge and PCIe: the Input and Output page meters now take a new reading from the Symphony I/O as soon as the previous one has arrived,** as Apogee's software did, and the Input page reads the levels from the Symphony I/O itself. Before, the Input page showed the card's own meter values, which change only ten times a second, and the Output page took about two readings a second, so the bars ran behind drum hits and other short sounds.
  - How many readings a second you get depends on how fast the Symphony answers over the card; Maestro never takes more than twenty a second. After a reading fails, it takes at most ten a second for two seconds. Anything you change in Maestro is always sent before the next meter reading.
  - The driver now asks the card whether it is ready for the next byte ten times as often as before, as Apogee's driver did. On the unit we tested, one reading takes about 13 ms (before: about 90 ms), so the pages get about nineteen or twenty readings a second (before: about two). The front panel draws its own meters and will still be slightly ahead.
  - Between readings a bar falls at the usual speed. If the Symphony stops answering for half a second, the page shows the card's meter values until it answers again.
  - The Mixer page, Apogee converters, and the inputs of a second Symphony I/O are read as before.
- **ThunderBridge and PCIe: your routing and mixers now come back after you restart your Mac or switch the Symphony off and on, even if you don't open Maestro,** as with Apogee's software. Before, until you opened Maestro, every output played its own channel from the Mac, the mixers were at their starting levels, and Input Routing was at its default.
  - While you are logged in, a second **Maestro** process now runs in the background without a window. You can see it in Activity Monitor. It starts when you log in.
  - After a Mac restart, a cable reconnect or a driver update, it puts back everything Maestro puts back when it opens: your saved Input Routing, Output Routing, both mixers, the clock source, the monitor mode (Line included), the speaker set, the analog input and output settings and reference levels, soft limit, the Mic Pre settings (gain and phantom power included), mono, dim, the optical format and S/PDIF settings, front-panel meters, peak and over hold, Loop Sync, headphone sources, the Volume Keys output and VBus. When you switch the Symphony off and on, or the Mac wakes from sleep, it puts back Input Routing and those settings, except the Volume Keys output and VBus, which stay as the driver has them; Output Routing and the mixers are kept by the driver. If the Symphony is off, it waits until you switch it on.
  - Speaker and headphone levels are only ever turned down to the level you saved, never up. It may mute an output you saved muted, it never unmutes, and it never changes the Mac's volume or sample rate, as when Maestro opens. It changes the Mac's sound output only to switch it back to the Symphony after Maestro itself moved the sound to the Mac's speakers when the Symphony was unplugged. A level or mute you change while Maestro is closed, with the volume keys, in Sound settings or with the front-panel knob, stays where you put it when Maestro opens, unless the Symphony was switched off and on, or its driver restarted, since Maestro last had it.
  - While the Maestro app is open, the background process leaves the Symphony alone. When you quit Maestro it takes over again without changing anything.
  - With two Symphony I/Os at 64 channels or with Apogee converters it changes nothing, and your setup comes back when you open Maestro, as before. USB is not affected.
  - macOS may tell you that Maestro added an item that can run in the background. The background process is listed as **Maestro**, with Maestro's icon, under **System Settings › General › Login Items & Extensions**. The USB helper is listed there too, as **Maestro** or under the developer's name (Daniel Raffel). Switching the **Maestro** background item off stops the background restore; your setup then comes back when you open Maestro, as before. The uninstaller removes them.
- **ThunderBridge and PCIe: when Maestro moved the Mac's sound to its speakers because the Symphony was unplugged, the sound now goes back to the Symphony when you plug it in again, also with Maestro closed.** Before, it went back only while Maestro was open. If you choose another output yourself while the Symphony is unplugged, it stays on the one you chose, also if you then choose the Mac's speakers again. This follows **Automatically switch to Symphony when connected** in **App Settings › When a Device Connects**. Nothing changes when macOS moved the sound itself (Maestro was closed when you unplugged the Symphony): macOS then decides, as before.
- Nothing saved is changed. The driver change is only in how often it asks the card whether it can take the next control byte; the part of the driver that carries audio and the USB helper are not touched.

### Changed

- **Diagnostics reports include how many meter readings a second were made on ThunderBridge and PCIe and how long they took.**

### Fixed

- **Maestro no longer freezes when the Device Settings page is open while a ThunderBridge or PCIe unit connects or changes sample rate.** If the page was the last one you had open, Maestro could freeze each time it started. Sound was not affected.
- **ThunderBridge and PCIe: opening Maestro no longer interrupts the sound for a moment when the Symphony is already set up.**

### Please test

- **ThunderBridge or PCIe:** with audio playing, open the Input page and then the Output page. Do the meters now move in time with the sound? Do you hear any click or dropout while a meter page is open, or when you change a level or routing while it is open?
- **ThunderBridge or PCIe:** set up your routing and a mixer, quit Maestro, and then restart your Mac, switch the Symphony off and on, unplug and reconnect the cable, and let the Mac sleep and wake. Without opening Maestro, is your routing and mixer back each time, and does the sound return to the Symphony? If something does not come back, open Maestro and send a Diagnostics report.

## 0.9.47 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A small update on top of 0.9.46 with fixes found in review. This beta updates the USB helper. The ThunderBridge and PCIe driver is the same as in 0.9.45 and 0.9.46.

### Changes that may affect your setup

- **Recalling a preset or setup file no longer changes the front-panel meter bank sources unless the file holds sources that were read from a Symphony.** Before, a preset saved while the sources could not be read wrote Analog Out 1-8 and Analog Out 9-16 when recalled. A file that already holds sources applies them as before; nothing saved is changed.

### Fixed

- **Standalone mode: the status row could show the wrong clock status.** It now follows Apogee's rule: on its internal clock the Symphony is shown as locked.
- **A Symphony switched from Pro Tools HD or Standalone mode to USB while Maestro was starting** could leave Maestro still treating it as the earlier mode for a moment. Maestro now lets go of the earlier connection first.
- **The USB helper checks that its log file is the expected one before emptying it** when the log reaches its size limit.
- **The USB helper's start-up note about which Apogee USB devices it sees was always empty** in 0.9.46, even with a Symphony attached. It now lists them, so a Diagnostics report shows what macOS had on USB when the helper started.

### Please test

- The same as 0.9.46, below.

## 0.9.46 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Fixes from the first test of Pro Tools HD mode on a real Avid system, meters that move like Apogee's, and fuller Diagnostics reports. This beta updates the USB helper. The ThunderBridge and PCIe driver is the same as in 0.9.45.

### Changes that may affect your setup

- **Meters fall differently.** In every mode the bars now rise at once and fall at a steady 40 dB per second, as in Apogee's software. Before, how fast they fell depended on how often Maestro read them.
- **USB: meters no longer hang after a short sound.** After a click or a drum hit into silence, the bars stayed at the last level for about a second before dropping. They now fall straight away.
- **Pro Tools HD and Standalone modes: meters are read twenty times a second** instead of ten, as Apogee's software showed them.
- Nothing saved is changed. The update replaces the USB helper; the driver and the audio plug-in are unchanged.

### Fixed

- **Pro Tools HD mode: the status row said Clock Mismatch** while Pro Tools and the Symphony agreed, and the sample rate shown did not follow when a session at another rate was opened. Maestro now shows the rate the Symphony measures and keeps it up to date.
- **Pro Tools HD and Standalone modes: mic preamp gain and trims were awkward to change.** You had to click before dragging, and the value settled a second after you let go. You can now drag straight away, including while Maestro is reading the unit, and the value follows the drag.
- **Pro Tools HD and Standalone modes: if the Symphony could not be opened at the first attempt,** Maestro's helper now tries again sooner.

### Changed

- **Diagnostics reports say more,** so that one report shows more of what happened:
  - the mixer levels Maestro has saved (Software Return and Master for each mixer), and a note each time it saves a mixer or restores one over USB;
  - in Pro Tools HD and Standalone modes: the clock reading, the front-panel meter bank sources the Symphony reported when it connected and the ones last chosen in Maestro, and how many meter readings a second were made and how long they took;
  - when the Mac started, when Maestro's helper started and which Apogee USB devices it saw, and what macOS logged about the Symphony's USB connection since the Mac started.
- **Help, the README and the manual** say more about Pro Tools HD mode, with links to Apogee's set-up articles.

### Known

- **Pro Tools HD mode, after restarting the Mac: Maestro may say Disconnected** although the Symphony is on. In the one report we have, macOS itself did not list the Symphony on USB until it was switched off and on. Switch the Symphony off and on, or unplug and reconnect the USB cable. If you see this, a Diagnostics report saved before you do that would help.
- **Pro Tools HD and Standalone modes: the Symphony stores the front-panel meter bank sources itself,** a few seconds after you change them; Maestro shows what the Symphony reports and does not put them back, as with Apogee's software. One tester's unit came back with older sources; the report now records what was last chosen in Maestro and what the Symphony reported, to help find out why.
- USB: on one setup the Software Return level goes back to an older value after Maestro is reopened. Not yet found; see below.

### Please test

- **Pro Tools HD mode:** with Pro Tools playing, leave the Output page open for two minutes. Do the meters follow the music closely, and does playback stay clean? Open a session at another sample rate: does the status row follow?
- **Pro Tools HD mode, meter banks:** choose Bank 1 Source and Bank 2 Source in Device Settings, wait ten seconds, switch the Symphony off and on. Are your choices still there? Please send the report either way.
- **If your Software Return or Master level changes by itself after you quit and reopen Maestro:** turn on Diagnostics (App Settings › Diagnostics & Feedback), set the level you want, quit Maestro, open it again, and send the report.

## 0.9.45 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Three things: over USB your mix now comes back by itself after the Symphony is switched off and on; Maestro works with a Symphony I/O in Pro Tools HD mode; and Apogee's older converters are found more reliably after re-cabling. This beta updates the ThunderBridge and PCIe driver (0.11.23, build 160) and the USB helper, so macOS may ask you to allow the driver again.

### Changes that may affect your setup

- **USB: after the Symphony is switched off and on, or reconnected, your saved mix comes back by itself a few seconds later, even with Maestro closed.** In 0.9.44 an output or headphone fed from a mixer stayed silent until you opened Maestro. Opening Maestro afterwards no longer interrupts the sound, because there is nothing left for it to restore.
  - The mix is left silent until you open Maestro when the helper cannot be sure it has your current settings: right after you changed something, with a Mic Pre card fitted, with a headphone saved muted, with Software Return muted, or with an output routed to a different software pair than the default.
  - With Maestro open, nothing changes: Maestro restores your settings itself, as before.
- **ThunderBridge and PCIe, 64 channels:** if the unit on port 2 does not answer straight away, Device Settings now shows **Looking for a unit on port 2…** and keeps trying for about ten minutes, instead of going back to 32 channels at once. If it gives up it says why (no clock, link down, or the unit did not answer). Choose 32 channels to stop the search.
- The update replaces the ThunderBridge and PCIe driver and the USB helper. A Symphony I/O on ThunderBridge or PCIe starts exactly as before. The audio plug-in is unchanged.
- Nothing saved is changed.

### Added

- **Pro Tools HD mode and Standalone mode.** A Symphony I/O set to **Pro Tools HD** or **Standalone** on its front panel is now recognised over USB. The usual Input and Output channel strips and Device Settings show the values the Symphony reports: reference levels and trim, soft limit, mic preamp settings (gain, 48 V, polarity, high pass, group, insert and insert return), meter hold, optical format and S/PDIF coax assignment. Input and Output show signal meters with peak and over hold. The Output page has speaker and headphone level, Mute, Dim and Sum to Mono controls. Main Output lets you set outputs 1–2 to Line or choose a speaker format for the fitted cards. Changing the Main Output format turns off Mute, Dim and Sum to Mono, as Apogee’s software did. In Pro Tools HD mode you can also choose the source for each headphone and turn Loop Sync on or off.
  - Pro Tools (or the front panel, in Standalone mode) sets the clock, sample rate and routing, so the Routing and Mixer pages, presets and volume keys are not shown in these modes. The audio goes over the PC-32 cable, not through Maestro.
  - Nothing is sent to the Symphony when it connects in these modes, except that in Pro Tools HD mode Maestro puts your headphone source back, as Apogee's software did, because the Symphony forgets it when it restarts.
  - Not yet in Standalone mode: routing, clock source, sample rate and headphone source.

### Fixed

- **Converters on ThunderBridge or PCIe: a second, linked converter was not found after it had been moved to another port with the power on.** The driver now resets the chain once more after the link is up, as Apogee's driver did, and looks again. If it is still not found, switch the moved converter off and on.
- **Converters on port 2: a converter that answered only when addressed directly was ignored** when 64 channels was chosen, so the choice had to be made several times.
- **The Mixer page hid the scroll bar** when scroll bars are set to show always, or with an ordinary mouse.

### Known

- USB: a mix with a Mic Pre card fitted, a muted headphone, a muted Software Return or an output on a non-default software pair still waits for Maestro to be opened after a power-cycle.
- An output you disconnected on Output Routing (no source at all) plays its default software pair again after the Symphony is switched off and on.
- A mix's Software Return cannot take DAW pairs above 32 when converters are behind a Symphony I/O.

### Please test

- **USB, an output or headphone fed from a mixer, Maestro closed:** switch the Symphony off and on once. After a few seconds, is your mix back by itself? When you then open Maestro, does the sound carry on without a gap?
- **The same after unplugging and reconnecting the USB cable** with the Symphony left on. Do you hear any click or dropout on outputs that play straight from the Mac?
- **Pro Tools HD mode:** set the mode on the front panel, connect USB and open Maestro. Does it say Pro Tools HD mode? Change a setting such as Peak Hold or a reference level: does the Symphony follow? Does Pro Tools keep playing while you do, and after you unplug USB?
- **Two linked converters:** after moving a converter to another port, are both found without switching anything off? If not, please send a Diagnostics report before and after switching the moved converter off and on.

## 0.9.44 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Two things: routing for Apogee converters behind a Symphony I/O, and a change to what happens over USB when the Symphony is switched off and on. This beta updates the ThunderBridge and PCIe driver (0.11.23, build 159) and the USB helper, so macOS may ask you to allow the driver again.

### Changes that may affect your setup

- **USB: an output or headphone that you feed from a mixer now stays silent after the Symphony is switched off and on, until Maestro is open and has put your mix back.** Before, it played what the Mac was sending at full level for a moment (with Maestro open) or until Maestro was opened (with Maestro closed). Outputs that play straight from the Mac are not affected and come back as before.
  - This starts once Maestro has saved your mixer routing for this Symphony and the cards fitted in it, which it does by itself the first time it restores your settings.
  - If the USB helper cannot tell for certain which Symphony and cards are connected when it starts, it does exactly what it did before.
- The update replaces the ThunderBridge and PCIe driver and the USB helper. A Symphony I/O starts exactly as before. The audio plug-in is unchanged.
- Nothing saved is changed.

### Added

- **Symphony I/O on port 1 with converters on port 2 (64 channels): the converters are now on the Input Routing and Output Routing pages**, in their own Port 2 group beside the Symphony's. You can choose which converter input feeds each DAW input from 33 upward, and which DAW output or mixer feeds each converter output. The group has its own Reset. The Symphony's own routing, presets and Reset are untouched.

### Fixed

- **USB: with an output fed from Mix 1 or Mix 2, a short burst could still be heard after the Symphony was switched on with Maestro open.** See above: those outputs are now silent until your mix is back.

### Known

- Converter routes are kept by Maestro, not by the converters. After the Mac restarts, converter outputs play one-to-one until Maestro has opened and written your routes.
- A mix's Software Return cannot take DAW pairs above 32 when converters are behind a Symphony I/O.
- USB with Maestro closed: your mix itself does not come back until Maestro is opened; the outputs it feeds stay silent until then.
- Port 2 is used only after you choose 64 channels (Ports 1 and 2) in Device Settings, as with Apogee's software.

### Please test

- **USB, an output or headphone fed from a mixer, Maestro open:** switch the Symphony off and on once. Is the burst gone on that output? Does your mix come back as you left it? Do outputs that play straight from the Mac come back as before?
- **The same with Maestro closed:** the mixer-fed output should stay silent until you open Maestro, and then return with your mix.
- **Symphony I/O on port 1, converters on port 2, 64 channels:** on Output Routing, send a DAW output or a mixer to a converter output; on Input Routing, change which converter input feeds a DAW input. Does the sound follow? After switching to 32 channels and back to 64, are your routes still as you set them?

## 0.9.43 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

More for Apogee's older converters on a ThunderBridge or Symphony 64 PCIe card, and two fixes for headphones over USB. This beta updates the ThunderBridge and PCIe driver (0.11.23, build 156), so macOS may ask you to allow it again.

### Fixed

- **Symphony 64 PCIe card: a linked converter was not found after the Mac restarted** unless the converter was switched off and on. A converter that was left on can keep the address it had before the restart; the driver now also asks for it at that address. Not yet confirmed on hardware.
- **A converter's Device Type could show a model the driver had not been told about** after switching between 32 and 64 channels. Maestro now sends the saved choice each time the unit appears and shows what the driver reports.
- **The Input page had no scroll bar** when macOS shows scroll bars all the time (the usual case with a mouse), so inputs beyond the width of the window could not be reached. The Output page was not affected.
- **USB: headphones did not follow when the number of speaker sets was reduced.** A headphone set to follow an output pair that had just been freed kept playing its old source. It now follows, as with Apogee's software.
- **USB: choosing a headphone source could show the new source while the Symphony kept the old one**, if the change did not reach the unit. A mix's Software Return fader then seemed to do nothing. Maestro now sends it again until it is applied.

### Added

- **Converters: each unit is labelled on the Input and Output pages.** A label column where each converter's strips begin shows the unit, its model and its DAW channels, and a line above the strips lists every unit (for example "A DA-16X: DAW inputs 1–16 · B AD-16X: DAW inputs 17–32"), so a second unit is not missed off-screen.
- **Converters on port 2 are now in the Mixer**, behind a Symphony I/O or with converters on both ports, when 64 channels (Ports 1 and 2) is chosen. Their strips come after the existing ones in both mixes, with level, pan, mute and solo. **They start muted**, so nothing new enters a mix until you unmute it. Not yet confirmed on hardware.

### Known

- Converters on port 2 behind a Symphony I/O are not in the routing pages yet.
- USB with Maestro open: after the Symphony is switched off and on, an output fed from Mix 1 or Mix 2 can still pass a short burst. Outputs routed straight from the Mac do not.
- USB with Maestro closed: after the Symphony is switched off and on, the mixers are at the Symphony's own defaults until Maestro is opened.

### Changes that may affect your setup

- The update replaces the ThunderBridge and PCIe driver. A Symphony I/O starts exactly as before. The USB helper and the audio plug-in are unchanged.
- New Mixer strips for port-2 converters start muted. Nothing saved is changed, and existing strips keep their settings and positions.

### Please test

- **Symphony 64 PCIe card with two linked converters:** restart the Mac with both left on. Are both listed in Device Settings › Info without switching one off and on?
- **Converters on port 2 at 64 channels:** in the Mixer, unmute one of the new strips. Does that converter's input reach the mix, and do level, pan, mute and solo act on the right channel? Are your existing strips exactly as before?
- **Two converters:** on the Input page, is it clear which strips and DAW inputs belong to the second unit?

## 0.9.42 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

For Apogee's older converters (AD-16X, DA-16X, Rosetta) on a ThunderBridge or Symphony 64 PCIe card, alone, linked, on both ports, or behind a Symphony I/O. This beta updates the ThunderBridge and PCIe driver (0.11.23, build 155), so macOS may ask you to allow it again.

### Fixed

- **A linked converter was sometimes not found.** If the second unit on a cable was slow to answer when the driver looked for it, the driver stopped at one unit. It now asks again before deciding the chain has ended.
- **ThunderBridge: a converter could be silent after the Mac started** until the converter was switched off and on. At start-up the driver now waits for the converter's clock to settle and checks its sample rate before aligning it, as Apogee's driver did. Not yet confirmed on hardware.
- **A DA-16X in Advanced Routing was called "Apogee DD-16X".** A unit in Advanced Routing does not say whether it is an AD-16X or a DA-16X. Maestro now shows the model you choose under Device Settings › Info › Device Type, and a neutral name until you choose.
- **"Port 2: in use (channels 33–64)" was wrong for converters.** With converters, DAW channels are counted unit by unit across both ports, as in Apogee's software: one 16-channel converter on each port gives 1–16 and 17–32. Device Settings › Info now lists each unit's DAW inputs and outputs, and the port rows no longer suggest other numbers.

### Added

- **Symphony I/O on port 1 with converters on port 2:** with 64 channels (Ports 1 and 2) chosen in Device Settings, the Input and Output pages now show the converters' channels after the Symphony's own, at the right-hand end of the row under a PORT 2 label: their names, their DAW channels (33 upward) and level meters. They are shown only; there is nothing to set on them.
- **Converters on port 1 with a Symphony I/O on port 2:** Device Settings › Info and Help now say this order is not used, and to connect the Symphony I/O to port 1 and the converters to port 2, as Apogee's guide requires.
- Help now has Apogee's connection rules for converters: which port, linking, word clock, firmware and choosing 64 channels.

### Known

- Converters on port 2 behind a Symphony I/O are not in the Mixer or the routing pages yet. They play and record on DAW channels 33 upward.
- Port 2 is used only after you choose 64 channels (Ports 1 and 2) in Device Settings, as with Apogee's software.
- In Advanced Routing each AD-16X or DA-16X uses 16 channels each way. With an AD-16X first and a DA-16X second, the DA-16X's analog outputs are DAW outputs 17–32 (Apogee's Symphony 64 guide, page 22).

### Changes that may affect your setup

- **Starting up with converters takes about half a second longer**, and longer if a converter is slow to lock. A Symphony I/O starts exactly as before.
- The update replaces the ThunderBridge and PCIe driver. The USB helper and the audio plug-in are unchanged.
- Nothing saved is changed, and channel numbers are the same as in 0.9.41.

### Please test

- **ThunderBridge with a converter:** restart the Mac with the converter left on. Is there sound without switching the converter off and on?
- **Two linked converters:** are both always listed in Device Settings › Info after a restart?
- **Two converters, linked or one per port:** play to the DAW outputs that Device Settings › Info lists for the second unit (for example 17–18). Does it play? Does its input arrive on the DAW inputs listed?
- **Symphony I/O on port 1, converters on port 2, 64 channels:** do the converters' channels appear at the right-hand end of the Input and Output pages (scroll right), and are the Symphony's own settings, Mixer and routing exactly as before?

## 0.9.41 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A fix for the older Apogee converters (AD-16X, DA-16X) on ThunderBridge.

### Fixed

- With converters on both ThunderBridge ports and 64 channels selected, the Output page showed meters on outputs 1 to 32 only. Outputs 33 to 64 now have meters too.

### Changed

- A Diagnostics report now says whether the card is metering inputs and outputs 33 to 64, which helps us with 64-channel setups we cannot test ourselves.

### Known

- With converters, an output's meter shows the software output of the same number. If you change Output Routing, the meter does not follow yet.

### Changes that may affect your setup

- None. Only the Maestro app changes. The USB helper, the audio plug-in and the ThunderBridge and PCIe driver are unchanged (driver 0.11.23, build 154).

### Please test

- **Converters on both ports, 64 channels:** play something to outputs 33 to 64. Do the meters on the Output page follow?

## 0.9.40 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Over USB with Maestro open, the Symphony now stays silent after it is switched on until Maestro has put its routing and mixers back, as Apogee's software did.

### Changes that may affect your setup

- **Over USB with Maestro open, sound returns a few seconds later after the Symphony is switched off and on or reconnected** (about 3 seconds later in our tester's setup). In exchange, nothing plays before your routing, mixers and levels are back.
- If Maestro does not finish within about 8 seconds, or is quit, the Symphony is let through anyway, so it cannot stay silent.
- With Maestro closed nothing changes.
- The update replaces the USB helper. The audio plug-in and the ThunderBridge and PCIe driver are unchanged (driver 0.11.23, build 154).

### Fixed

- Over USB with Maestro open, a short burst of whatever was playing could be heard after the Symphony was switched on, before Maestro had restored its settings.

### Please test

- **USB, Maestro open, something playing:** switch the Symphony off and on a few times. Is the burst gone? About how long until sound returns? Are levels, mutes, routing and Mic Pre settings as you left them?
- **Maestro closed:** the same. It should behave as before.
- **Quit Maestro a second after switching the Symphony on:** sound should come back straight away.
- If the Symphony ever stays silent for more than about 15 seconds while it is on and connected, start Diagnostics and send the report.

## 0.9.39 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A small fix for the Mixer, and two improvements to Diagnostics.

### Fixed

- **Mixer: Option-clicking a fader to reset it to 0 dB now changes the sound.** Before, the fader showed 0 dB but the Symphony kept the old level until you moved the fader again. Double-clicking a fader was not affected.

### Diagnostics

- A report now includes a hang report macOS wrote for Maestro itself, when there is one.
- Each line of Maestro's own log in a report now carries the time.

### Changes that may affect your setup

- None. The USB helper, the audio plug-in and the ThunderBridge and PCIe driver are unchanged (driver 0.11.23, build 154).

### Please test

- **Mixer:** turn a fader down (an input strip, Software Return and Master), then Option-click it. Does it go to 0 dB and can you hear it at once?

## 0.9.38 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta fixes two things that happened over USB when the Symphony was switched off and on while Maestro was open.

### Fixed

- **A short burst of sound after power-on with unmuted headphones.** Maestro's helper set the Symphony up twice in a row and let sound through for a moment in between. It now sets it up once.
- **The headphone chosen for the volume keys came back muted** when the speakers were muted. Maestro told the Mac's volume control about the speakers' mute before it knew which output the keys control.
- **Diagnostics:** the note box you are typing in is now taller (about five lines). The other two stay visible at one line each.

### Changes that may affect your setup

- The update replaces the USB helper. The audio plug-in and the ThunderBridge and PCIe driver are unchanged (driver 0.11.23, build 154).

### Please test

- **USB, Maestro open, speakers muted, a headphone chosen under Device Settings › Volume Keys › Audio Output and unmuted at about -40 dB:** switch the Symphony off and on, a few times. Is there any burst of sound? Is the headphone still unmuted and at -40 dB afterwards? Press volume down once: does it step from -40 dB?
- **Diagnostics note boxes:** when you send a report, are all three boxes, the consent text and the buttons visible, also in a small window?
- If a step fails, start Diagnostics, repeat that step and send the report, saying which step it was.

## 0.9.37 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta adds an optional setting for people who use the Symphony's front-panel knobs while Maestro is closed. Nothing changes unless you turn it on.

### New

- **Device Settings › Volume Keys › Follow the front panel while Maestro is closed** (off unless you turn it on; USB only for now). Turn it on if you change speaker or headphone levels or mutes on the Symphony's front panel while Maestro is not running. Maestro's background helper then keeps track of those changes, so a headphone you turned up or unmuted there is no longer turned back down or muted again the next time the Symphony or the Mac restarts.
- While it is on and Maestro is closed, the helper asks the Symphony for changes about once a second, including while you record or play. While Maestro is open the helper does not ask; Maestro follows the front panel itself, as before.
- Speaker changes are followed in every speaker format except Line.
- Over ThunderBridge and PCIe the setting is shown but not available yet.
- Help has a new question that explains it: "What does 'Follow the front panel while Maestro is closed' do?"

### Changes that may affect your setup

- The update replaces the USB helper. The ThunderBridge and PCIe driver is unchanged (0.11.23, build 154).
- With the setting off, everything behaves as in 0.9.36.

### Please test

- **Everything in 0.9.36 still applies with the setting off:** over USB, muted headphones at about -40 dB stay muted and at -40 dB through a power cycle of the Symphony, with Maestro open and with Maestro closed, with no burst of sound.
- **With the setting on:** quit Maestro and wait 15 seconds. On the Symphony's front panel, unmute and turn a headphone up a little. Wait a few seconds, then switch the Symphony off and on. The headphone should still be unmuted and at the level you set. Then open Maestro: it should show the same and not mute it.
- **Maestro open:** with the setting on and Maestro open, press the mute button on the Symphony. Maestro should show the change every time.
- **Recording:** with the setting on and Maestro closed, record or play for a few minutes. Any clicks or dropouts?
- If a step fails, start Diagnostics, repeat that step and send the report, saying which step it was.

## 0.9.36 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Over USB, this beta puts your headphone level and mute back when the Symphony is switched off and on, before any sound is let through, and also when Maestro is not open.

### Changes that may affect your setup

- **Over USB, Maestro's background helper now remembers the level and mute of both headphones and puts them back when the Symphony starts or is reconnected.** It only ever turns a headphone down or mutes it; it never turns one up or unmutes it. Apogee's software also put its saved levels and mutes back when the Symphony connected.
- **A headphone level or mute changed on the Symphony's front panel while Maestro is closed is not remembered.** The next time the Symphony is switched off and on or reconnected, or the Mac is restarted, a headphone you turned up there is turned back down to the level Maestro last knew, and one you unmuted there is muted again. Changes made in Maestro, with the Mac's volume keys, or on the front panel while Maestro is open are remembered.
- **If you unmute a headphone on the front panel while Maestro is closed and then open Maestro, it now stays unmuted**, as long as the Symphony was not switched off and on or reconnected, and the Mac was not restarted, in between. In 0.9.35 Maestro muted it again.
- The update replaces the USB helper. The ThunderBridge and PCIe driver is unchanged (0.11.23, build 154).

### Fixed

- Over USB, a short burst of sound could be heard from muted headphones when the Symphony was switched on.
- Over USB, the headphone level came back at -20 dB after the Symphony was switched off and on, not at the level you had set.
- Over USB, muted headphones stayed unmuted after a power cycle until Maestro was opened.
- A headphone turned all the way down could be shown as muted when it was not, and a mute saved for it was then not put back. This also applies to ThunderBridge and PCIe.

### Please test

- **USB, Maestro open:** set both headphones to about -40 dB and mute them. Switch the Symphony off and on. Is there any burst of sound? Are both still muted and at -40 dB?
- **USB, Maestro closed:** the same, but quit Maestro before switching the Symphony off and on. Listen before opening Maestro: are the headphones silent? Then open Maestro: muted and at -40 dB?
- **Unmuted stays unmuted:** unmute both in Maestro, switch the Symphony off and on. They should stay unmuted, at -40 dB.
- **Volume keys:** if a headphone is your Audio Output for the volume keys, press volume down once after the Symphony has come back. The level should step from where it was, never jump louder.
- If a step fails, start Diagnostics, repeat that step and send the report, saying which step it was.

## 0.9.35 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta keeps a muted headphone or speaker muted when the Symphony is switched off and on, or reconnected.

### Changes that may affect your setup

- **Maestro now remembers which outputs you muted and mutes them again when the Symphony comes back**: the two headphones over USB, and the speakers and both headphones on ThunderBridge and the Symphony 64 PCIe card. This also holds after you quit Maestro or restart the Mac. Apogee's software also put its saved mutes back when it connected.
- **Maestro only ever mutes, it never unmutes.** If you muted an output in Maestro and later unmuted it on the Symphony's front panel or with the Mac's mute key while Maestro was closed, it is muted again the next time Maestro connects. Unmute it in Maestro and it stays unmuted.
- The driver is unchanged (0.11.23, build 154).

### Fixed

- Over USB, both headphones came back unmuted after the Symphony was switched off and on, although they were muted before. The speakers stayed muted.
- On ThunderBridge and PCIe, a muted output could come back unmuted after the Symphony was switched off and on or the Mac was restarted.

### Please test

- **USB:** turn the headphone levels up a little, mute Headphone 1 and 2 in Maestro, then switch the Symphony off and on. Are both still muted, in Maestro and by ear? Then quit Maestro, switch the Symphony off and on, and open Maestro: still muted? Then unmute both and switch it off and on again: they should stay unmuted.
- **ThunderBridge or PCIe:** the same with the speakers and both headphones, and once more after restarting the Mac.
- If a step fails, start Diagnostics, repeat that step and send the report, saying which step it was.

## 0.9.34 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes Logic and other DAWs follow an 8MicPre input type chosen in Maestro, on ThunderBridge and the Symphony 64 PCIe card.

### Changes that may affect your setup

- **The update replaces the ThunderBridge and PCIe driver (0.11.23, build 154).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running.
- **With an 8MicPre, an input set to Mic or Instrument is now named "A Mic 1" or "A Inst 1" in your DAW and in Audio MIDI Setup, instead of "A Line 1".** This is how Apogee's driver named them. An input set to +4 dBu, -10 dBV or Variable keeps its "Line" name. Nothing changes without an 8MicPre.

### Fixed

- With an 8MicPre, an input type chosen in Maestro now shows in Logic. Before, Logic kept showing the old type, although the Symphony had changed.

### Please test

- **An 8MicPre with Logic or another DAW:** change an input's type in Maestro (Mic, Instrument, +4 dBu, -10 dBV, Variable). Does the DAW show the new type each time, including between +4 dBu and -10 dBV? Does the input's name follow (Mic, Inst, Line)? If not, start Diagnostics, repeat the change and send the report.

## 0.9.33

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This release makes Maestro's meters work when no audio application is open, on ThunderBridge and the Symphony 64 PCIe card.

### Changes that may affect your setup

- **On ThunderBridge and PCIe, the Input and Mixer meters now move whenever the Symphony is on, not only while a DAW or another application is playing or recording.** This is how Apogee's software behaved. Nothing about the audio changes.

### What's fixed

- On ThunderBridge and PCIe, Maestro's Input and Mixer meters were dark until an audio application was open, although the Symphony's own front-panel meters showed signal.
- Over USB, the connection status now reads "Connected via USB". It read "Connected via XPC proxy" when Maestro was opened with the Symphony already connected.

### Known issue

- **With an 8MicPre, an input type changed in Maestro may not show in Logic or another DAW,** which keeps showing the old type. Changing the type in the DAW works. If you see this, start Diagnostics, change the type in Maestro and send the report: this version records what Maestro tells the DAW.

## 0.9.33 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes Maestro's meters work when no audio application is open, on ThunderBridge and the Symphony 64 PCIe card.

### Changes that may affect your setup

- **On ThunderBridge and PCIe, the Input and Mixer meters now move whenever the Symphony is on, not only while a DAW or another application is playing or recording.** This is how Apogee's software behaved. Nothing about the audio changes.

### Fixed

- On ThunderBridge and PCIe, Maestro's Input and Mixer meters were dark until an audio application was open, although the Symphony's own front-panel meters showed signal.
- Over USB, the connection status now reads "Connected via USB". It read "Connected via XPC proxy" when Maestro was opened with the Symphony already connected.

### Please test

- **An 8MicPre with Logic or another DAW:** when you change an input's type in Maestro, the DAW may keep showing the old type. If you see this, start Diagnostics, change the type in Maestro, then switch polarity on and off in Maestro, then move the gain a little in Maestro, and send the report. Say after which step, if any, the DAW showed the new type. This beta records what Maestro tells the DAW, so the report will show where the change is lost.

## 0.9.32

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This release makes the warning about Apogee's original drivers clearer.

### Changed

- When Apogee's original Symphony I/O drivers are found alongside Maestro's, the banner at the top of the window now says to remove them before using Maestro, and why, and a Show Steps button opens the removal steps in Device Settings.

## 0.9.32 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes the warning about Apogee's original drivers clearer.

### Changed

- When Apogee's original Symphony I/O drivers are found alongside Maestro's, the banner at the top of the window now says to remove them before using Maestro, and why, and a Show Steps button opens the removal steps in Device Settings.

## 0.9.31

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This release fixes the Symphony's speaker and headphone level over USB.

### What's fixed

- Over USB, setting the speaker or headphone level in Maestro or with the Symphony's knob no longer makes the Symphony louder a moment later; Maestro and macOS now show the level the Symphony is really playing.
- Over USB, the Mac's volume keys again move Maestro's level, and Maestro's level again reaches the Mac's volume, when Maestro opens right after an install or update. Before, this needed Maestro to be quit and opened again.

## 0.9.31 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta fixes the Symphony's speaker and headphone level over USB.

### Fixed

- Over USB, setting the speaker or headphone level in Maestro or with the Symphony's knob no longer makes the Symphony louder a moment later; Maestro and macOS now show the level the Symphony is really playing.
- Over USB, the Mac's volume keys again move Maestro's level, and Maestro's level again reaches the Mac's volume, when Maestro opens right after an install or update. Before, this needed Maestro to be quit and opened again.

## 0.9.30

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This release brings Maestro much closer to Apogee's own software. On ThunderBridge and the Symphony 64 PCIe card, the Mac's channels now come in Apogee's order, the Mixer sounds and behaves as it did in Apogee's software, and the meters and clock status are right. It adds VBus for sending audio between applications, a choice of which output the Mac's volume keys control, two Symphony I/Os at 64 channels, support for Apogee's older converters, the PCIe card, and 8MicPre controls in your DAW. Over USB, latency drops from about 39 ms to about 13 ms and audio no longer cuts out. Several things now work differently from 0.8.40, so please read the first section before you play anything loud.

### Changes that may affect your setup

These work differently from 0.8.40. Most match Apogee's original software; check them after updating.

#### After installing

- **The update replaces the ThunderBridge and PCIe driver (0.11.22, build 153).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running.
- **Turn your monitors down before you play anything after updating.** Several of the changes below can make an output louder than you are used to, or send it to a different speaker.
- **Maestro will not install, update or start its driver while Apogee's original Symphony drivers are installed or loaded.** Running both can crash the Mac. The installer and Device Settings explain how to remove Apogee's drivers. The uninstaller now removes Maestro's driver too, and keeps your settings.

#### Routing and channels

- **Routing and both mixers go back to Apogee's defaults once, the first time you open this version.** Every output plays the matching Mac output directly, no mixer feeds an output, and every mixer strip is at 0 dB and unmuted, including strips you had muted. Levels, trims, channel names, speaker and headphone settings and saved presets are kept. Set your routing and mixer again if you had changed them.
- **Input Monitoring (DAW / Direct Monitor) is gone.** Apogee's software never had it. You hear an input directly through the Symphony only when its strip is unmuted in a mixer that you route to an output in Output Routing.
- **Line 1/2 now plays Mac outputs 1-2 directly, not Mixer 1.** This is the default and what Reset Routing puts back, as in Apogee's software. To hear the Mixer on Line 1/2, choose Mixer 1 for it in Output Routing.
- **On ThunderBridge and PCIe, the Mac's channels are now in Apogee's order: every analog channel first, then the digital ones.** Before, they went card by card. With two cards, your DAW's channel numbers can move. For example, with an 8x8 in slot 1 and an A16 in slot 2, inputs 1-24 are now the 24 Line inputs and 25-32 the ADAT inputs. On some setups Mac outputs also play on different hardware outputs (with two 8x8s, outputs 9-16 now play on slot 2's Line 1-8). Check your DAW sessions and your speakers. A single card, or two cards with no digital channels, does not change. The first time Maestro finds the new driver on a setup whose channels moved, routing whose channels moved is reset once more (the mixers and speaker and headphone levels are not), so unplug and replug the ThunderBridge, or restart, before you set your routing again.
- **Routing presets and setup files saved before this update can't bring back routing where the channels moved.** Those presets are marked "(old channel order)": delete them, or set the routing again and save over them. Setup files restore everything except the routing, and Maestro tells you so.
- **An output fed from a mixer is silent for a moment when Maestro connects,** while Maestro sets the mixer first. Outputs fed directly are not affected.
- **Choosing 2 or 3 Speaker Sets copies the Line 1-2 source onto Line 3-6,** as in Apogee's software.

#### Mixer (ThunderBridge and PCIe)

- **The Mixer now sounds as it did in Apogee's software, so some mixes will sound different.** Master turns down the inputs as well as Software Return, and Master mute silences the inputs too. Pan uses Apogee's law: a centred strip is about 3 dB quieter on each side, and a hard-panned strip is silent on the other side. A fader at the bottom is off.
- **Faders and Master now go up to +6 dB.** Before, anything above 0 dB played at 0 dB. So nothing gets louder by itself, any saved fader above 0 dB is set to 0 dB once, and the Mixer page tells you when it does this. Older setup files load the same way.
- **On some pairs of cards, Mixer strips used to control a different input from the one in their name.** They now control the input they are named for, so an input may be louder or unmuted compared with before. Inputs that are not routed in Input Routing no longer appear as Mixer strips.
- **Faders move in whole dB,** as the Symphony's mixer only plays whole-dB levels. A strip that read -0.5 shows -1, the level it was already playing.
- **Software Return and Master are each one stereo fader, as in Apogee's software.** The link buttons and the Software Return pan knob are gone. If left and right were set differently, both take the lower level once.
- **Software Return mute and solo are separate for Mixer 1 and Mixer 2.**

#### Mixer and outputs over USB

- **The Software Return fader and mute, and the Master fader, now work over USB, and only on outputs fed from that mixer.** Before, Master was ignored, and Software Return turned Mac outputs 1-2 down everywhere. If you had them turned down, an output may be louder or quieter than before.
- **Maestro USB plays about 26 ms sooner** (about 13 ms at a 512-sample buffer, was 39 ms). If you line up recordings by hand, check them again.
- **Maestro always puts your mixer, routing and speaker setting back when the Symphony comes back over USB,** and no longer puts the speaker setting back to Stereo each time. The "Restore my mixer after a USB reconnect" setting is gone, and so are "Display pop-ups", "USB connection health check" and Word Clock Divide, which never did anything.
- **A reset from the Symphony's front panel now resets Maestro's settings for that unit too, over USB,** as Apogee's software did. Maestro never turns the speakers or headphones up after it.

#### Levels, mute and volume keys

- **A muted speaker stays muted.** Maestro no longer unmutes the speakers when it opens or reconnects over USB, and on ThunderBridge and PCIe it mutes them again after a replug or power cycle.
- **On ThunderBridge and PCIe, speaker and headphone levels come back at what you last set, never louder,** after a reconnect or after the Symphony is switched off and on. A level you turned down on the front panel while Maestro was closed stays down.
- **You can choose which output the Mac's volume and mute keys control: Speaker, Headphone 1 or Headphone 2,** in Device Settings › Volume Keys. Speaker is the default. In Line mode, Speaker reads "Speaker (0ch)" and the keys leave it alone. Choosing Line on the Output page switches it to Headphone 1, as in Apogee's software, and leaving Line puts it back.
- **For a few seconds after the Mac starts or wakes, or the Symphony reconnects, turning the volume up or unmuting with the Mac's keys does nothing.** This stops macOS from putting back an old, louder level. Turning down and muting work at once; press the key again after a moment.
- **The Mixer goes silent while the Mac sleeps** and comes back when it wakes. While the Mac sleeps and for a few seconds after waking, Maestro's controls are locked until it has checked the hardware.
- **When the driver starts, the outputs stay silent for up to three seconds** until macOS has put back your saved mute, volume and sample rate. This prevents a burst of audio after a replug.

#### Clock

- **A clock source other than Internal, including an AES, S/PDIF or ADAT input, is now kept through restarts, sleep and reconnects.**
- **Clock Status reads "Ready" or "Clock Mismatch",** Apogee's wording, and now says Clock Mismatch when an external clock has no usable signal.
- **Use Loop Sync is offered with one Symphony I/O and is on unless you turn it off,** as in Apogee's software. It sends the unit's clock out of Loop Sync Out.
- **A new sample rate reaches the Symphony straight away,** even with nothing playing, and takes a second or two to change over.

#### 8MicPre

- **After a reconnect, a restart or waking the Mac, the first time you switch 48V on from your DAW it may not take. Wait a few seconds and click it again.** This stops macOS from switching 48V back on by itself.
- **48V switched on from your DAW is shown in Maestro but not saved,** so after a reconnect it is off until you switch it on again. 48V switched on in Maestro is remembered for that unit and channel only.
- **48V saved by 0.8.40 comes back off after updating.** Switch it on again in Maestro for the channels that need it; from then on it is remembered.
- **48V can only be on for a channel set to Mic,** and leaving Mic switches it off. Instrument gain now reaches the Instrument stage (0-65 dB), and Mic and Instrument gains are remembered separately, as in Apogee's software.

### What's new

- **App Settings › Updates shows the newest Stable and Beta versions** with their dates and release notes, so you can see when a beta has fixes you might want.
- **VBus: virtual channels for sending audio from one application to another,** as in Apogee's software, on ThunderBridge and PCIe. Choose a size in Device Settings › VBus; applications see them as VBout and VBin after the hardware channels. It is off until you turn it on.
- **Two Symphony I/Os at 64 channels on one ThunderBridge or PCIe card,** with a Unit A / Unit B picker and a "ThunderBridge 64" choice in Audio MIDI Setup. The second unit gets its own inputs, outputs, headphones, routing, mixer, presets, Device Settings › Info and Loop Sync, and Output Routing lets any of the 64 DAW channels feed any output on either unit.
- **Apogee's older converters (AD-16X, DA-16X, DD-16X and Rosetta)** on ThunderBridge and PCIe: up to four units on each port, named and routed as in Apogee's software, with routing, word clock and a Volume control.
- **The Symphony 64 PCIe card works,** with audio, and Maestro names it "Symphony 64 PCIe".
- **8MicPre polarity, high-pass, input type, gain and 48V can be set from your DAW** over ThunderBridge and PCIe. Maestro and the DAW show the same values whichever one changes them, and Maestro follows the front-panel knob.
- **Settings stay with each physical Symphony I/O,** even if it moves to another port.
- **Mixer strips can be selected and moved together like Logic** (Shift-click, Command-A, Option-drag), pan reads like Logic (0 at centre), and faders, pan, trims and 8MicPre gain can be typed. Double-clicking a fader resets it to 0 dB.
- **Setup files work like documents:** File › Save and Save As, the window title shows unsaved changes, and they open from Finder.
- **Meters show Over lights, Peak Hold and Over Hold,** every digital output pair is metered, and level readouts show tenths of a dB.
- **Identify** lights up the Symphony's front panel so you can find the unit.
- **Settings are on two pages,** Device Settings and App Settings, and Maestro reopens on the page you last used.
- **A level overlay** shows speaker, headphone and 8MicPre gain changes on screen, including front-panel ones. Turn it on in App Settings.
- **Help is rewritten, with a list of sections and a search field,** plus info buttons and tooltips on the controls.
- **Report a Bug** opens a GitHub form with your version, Mac and hardware filled in (nothing that identifies you), and **Diagnostics** can record a report to send privately to the developer.

### What's fixed

#### ThunderBridge and PCIe

- **Connecting is quicker and quieter:** after a replug sound comes back sooner, the mixers are restored in under a second, levels come back within a few seconds of a power cycle, and settings are sent once rather than several times.
- **Your mixer, routing and clock are put back by themselves** after a replug, power cycle, sleep, link recovery or driver update, even with the Mixer page closed.
- **Every input and output channel's level, trim and settings are sent to the Symphony when Maestro connects,** so the pages show what the unit is really at.
- **Audio stops cleanly when your DAW stops,** instead of repeating the last fraction of a second.
- **After switching from USB to ThunderBridge, Maestro connects** without being reopened.
- **The status bar shows the real clock source and sample rate,** and Clock Source follows changes made in Audio MIDI Setup or a DAW.

#### USB

- **Maestro USB audio no longer cuts out or drops,** and unplugging, replugging or power-cycling the Symphony no longer leaves it silent.
- **Clock Status reads "Ready" over USB,** and a louder volume macOS tries to restore at start-up is refused.

#### Mixer

- **Faders, pan, Software Return and Master change the sound while you move them,** not only when you let go.
- **Mixer strips follow Input Routing,** and an input that loses its route is muted and unsoloed so a hidden solo can't silence the mix.
- **Software Return offers all 16 pairs** of the port with one Symphony I/O.

#### Routing

- **With no Symphony connected, routing controls are greyed out** instead of failing with an error.
- **Presets on ThunderBridge and PCIe restore routing, mixer, monitor and channel settings,** not only channel names.

#### Meters

- **Digital output meters (AES, ADAT/SMUX and S/PDIF) now move,** and each output meter shows what Output Routing plays there.
- **Input and Mixer meters show the right channel,** follow routing changes within a couple of seconds, and no longer jump when you mute a strip.
- **The Software Return and Master meters show what you hear.**

#### 8MicPre

- **Mic and Instrument settings, including both gain stages, are restored after a reconnect,** and 48V switched off on the unit or in another app is never switched back on.

#### Converters and two units

- **A second Symphony I/O, or one that starts slowly, is no longer mistaken for a DD-16X,** and 64 channels no longer drops back to 32.
- **The Mac's volume keys and the speaker knob work with converters.**

#### App

- **Maestro's window opens straight away,** even when macOS audio is slow right after an update.
- **The warning about Apogee's original drivers is accurate,** including when macOS has kept its own copy of them.
- **A sample rate choice is no longer ignored now and then.**
- **Opening a setup file Maestro can't use now says so.**

### Known issue

- **Over USB, Pro Tools HD mode is not handled yet.** Apogee's Maestro set levels, formats and headphone routing in that mode; this one does not.

## 0.9.30 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta simplifies the version lines in App Settings › Updates.

### What's new

- **App Settings › Updates no longer marks one version "Newer".** Each channel shows its newest version, date and release notes; the dates show which is newer.

## 0.9.29 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

### What's new

- App Settings › Updates shows the newest Stable and Beta versions with their dates and release notes, and marks the newer one.

## 0.9.28 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes ThunderBridge connect faster after a replug or after the Symphony is switched off and on, and makes the 8MicPre's input type and 48V show correctly in your DAW and in Maestro. It includes 0.9.27, which was not released separately.

### Changes that may affect your setup

- **The update replaces the ThunderBridge driver (0.11.22, build 153).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running.
- **After a reconnect, a restart or waking the Mac, the first time you switch 48V on from your DAW for an input it may not take. Wait a few seconds and click it again.** This stops macOS from switching 48V back on by itself.

### Fixed

- **When you change an 8MicPre input type in Logic or another DAW, it shows the new type straight away.** Before, it often kept showing the previous type, although the Symphony had changed.
- **48V is shown correctly in both Maestro and your DAW, whichever one switches it.** 48V switched on in your DAW now lights the 48V button in Maestro, and 48V switched in Maestro now shows in your DAW. 48V switched on in a DAW is only shown in Maestro: Maestro does not save it or switch it on again later.
- **After you change an input type in Maestro, your DAW no longer shows 48V on when it is off.**
- **On the Output page with Show Trims on, the digital output meters line up with the analog ones again.**
- **After a ThunderBridge replug, sound comes back about two seconds sooner.**
- **After the Symphony is switched off and on, your speaker and headphone levels come back within a few seconds instead of about ten.** A muted speaker stays muted, as before.
- **Maestro no longer re-sends the clock and optical format several times when the ThunderBridge connects.** With Use Loop Sync on, it is switched off and back on once when the driver starts, instead of several times.
- **Mixer 1 and Mixer 2 are restored in under a second after a replug.**

## 0.9.26 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta fixes Maestro USB audio cutting out and dropping when the Symphony connects, and makes the Software Return and Master faders always move together.

### Changes that may affect your setup

- **The update replaces the ThunderBridge driver (0.11.20, build 151).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running.

### Fixed

- **With no Symphony connected, Reset Routing, Identify, routing grids and routing presets are greyed out, Device Settings no longer looks stuck loading, and the clock status shows a dash instead of the last "Ready".** Before, Reset Routing could be pressed and reported "32 of 32 routes failed to write", and a failed write showed a raw error.
- **On ThunderBridge and PCIe, the outputs stay silent when the driver starts until macOS has put back your saved sample rate, for three seconds at most.** The driver starts the Symphony at 44.1 kHz and macOS sets your rate a moment later; before, the outputs could play during that moment. The front panel still shows 44.1 kHz briefly. If an app is already playing to the Symphony when the driver starts, it can still be heard at 44.1 kHz for that moment.
- **"Saving diagnostics…" now appears as soon as you press Stop Diagnostics.** It used to show up a few seconds later.
- **Maestro USB audio no longer cuts out while Maestro is open.** Maestro now reads the Symphony's meters only while a meter is on screen, and no longer rewrites the mixer when you open the Mixer page or after a single failed read. The USB helper no longer writes its log from the audio thread, which made macOS skip a cycle of Maestro USB audio now and then, with Maestro open or closed.
- **Over USB, audio no longer stops for a moment when you plug the Symphony in with Maestro open.** Maestro no longer sends routes and the optical format that the unit already has while audio is playing.
- **Over USB, Maestro no longer re-sends your settings when you unplug and replug the Symphony.** It checks what the unit still holds and sends only what it lost, so a Symphony that was switched off and on still gets its settings back. Where the unit does not answer Maestro's check, Maestro sends the setting anyway. If you route a mixer to an output, that output still goes quiet for a few seconds after a replug while Maestro checks the mixer, and then comes back. Maestro also connects to the Symphony once when it appears, not twice.
- **Over USB, a reset from the Symphony's front panel now resets Maestro too.** When you reset the Symphony from its front panel as it starts, Maestro puts its own settings for that unit back to the defaults, as Apogee's software did, and sends them to the unit. Reset All But Calibration keeps your reference levels and trims. Maestro never turns the speakers or headphones up after a reset, and it leaves their mute and dim as they were. It turns them down before it sends anything else, and only once for each reset. An output set to -10 dBV stays at -10 dBV, and no output reference level or trim is changed in the louder direction. Maestro acts only when the unit reports the reset twice, and only after it has read the installed cards. After such a reset, that unit's saved ThunderBridge routes no longer send its mixers to any output either.
- **Maestro USB no longer drops for a moment about ten seconds after the Symphony connects.**
- **On ThunderBridge and PCIe, Maestro restores the mixers and routing once when it connects, not twice, and opening the Mixer page no longer re-sends every strip.**
- **The Software Return and Master faders now always stay together.** Each of these is one stereo fader, but pulling down one side and then Option-clicking could swap or split left and right. Left and right are now a single level, so any move, reset, double-click, typed value or group drag changes both, and a saved setting that was already split loads with both sides equal.

## 0.9.25 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta puts the Mac's channels on ThunderBridge and the Symphony 64 PCIe card in Apogee's order, the same order Maestro USB and Apogee's own software use: every analog channel first, then the digital ones.

### Changes that may affect your setup

- **On ThunderBridge and PCIe, Mac channels are now in Apogee's order: all analog inputs and outputs first, then digital.** Before, they went card by card (all of slot 1, then slot 2). With two cards, DAW channel numbers past the first card's analog channels can move. For example, with an 8x8 with ADAT in slot 1 and an A16 in slot 2, Mac inputs 1-24 are now Line 1-24 and 25-32 ADAT 1-8 (before, 9-16 were ADAT 1-8 and 17-32 the A16). Check the inputs and outputs in your DAW sessions. A single card in slot 1, or two cards without digital channels (two 16x16s), does not change.
- **On some setups, Mac outputs now play on different hardware outputs.** For example, with two 8x8s, Mac outputs 9-16 now play on slot 2's Line 1-8 instead of slot 1's ADAT outputs, and with slot 1 empty, Mac outputs 1-16 now play on the card in slot 2. Check your levels and speakers before playing loud material. Where only the inputs move (an 8x8 in slot 1 and an A16 in slot 2), the outputs play where they did.
- **Routing whose channels moved is reset to the defaults once, inputs and outputs separately.** The first time Maestro finds the new driver on a setup whose channels moved, it resets Input Routing if the inputs moved, and Output Routing (including routes from the mixers and speaker sets) if the outputs moved, on ThunderBridge and USB, since both keep the same routing for a unit. Routing whose channels did not move is kept: with an 8x8 and an A16, only Input Routing is reset. The mixers are not changed. Maestro does not show a message about it; this note is the explanation. Set your routes again if you had changed them. Speaker and headphone levels are not part of this reset (see the levels change below).
- **Routing presets saved before this update can't be applied** where their channels moved: Input Routing presets where the inputs moved, Output Routing presets where the outputs moved. They stay in the list marked "(old channel order)": delete them, or set the routing again and save them under the same name.
- **Setup files saved before this update restore without their routing** on a setup whose channels moved. Everything else in them is restored, and Maestro says the routing was skipped.
- **On ThunderBridge and PCIe, speaker and headphone levels come back at what you last set, never louder.** When Maestro connects, or the Symphony I/O is switched off and on again, each level is set to the quieter of the one Maestro saved and the one the unit has. A unit that started at its own -20 dB goes back down to your lower level. If you turned a level down on the front panel while Maestro was closed, it stays down. A level is never turned up. In Line mode the speaker level is left alone. Mutes are kept as they are. Maestro starts saving the levels with this version, so the first connect after the update leaves them as they are. Over USB, nothing changes.
- **The update replaces the ThunderBridge driver (0.11.19, build 150).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running. Until then the old driver keeps the old order, and Maestro keeps using it.

### Fixed

- **Use Loop Sync no longer flashes in Device Settings.** Its switch and info button greyed out and came back every two seconds while Maestro checked the clock; they now stay steady and only grey out while a change you made is being applied.

## 0.9.24 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes the Mixer on ThunderBridge and the Symphony 64 PCIe card sound as it did in Apogee's software, fixes the meters, cuts Maestro USB's latency from about 39 ms to about 13 ms, and adds Use Loop Sync with one Symphony I/O. It contains everything in 0.9.21; 0.9.22 and 0.9.23 were never released, and their changes are listed here.

Thanks to the testers who reported that the AES meters did not move while music played through AES 3/4, and that the routing pages went blank with converters on both ports.

### Changes that may affect your setup

- **On ThunderBridge and PCIe, speakers you muted stay muted after a replug, a power cycle or a dropped link.** The Symphony forgets its mute when the link goes, and Maestro now mutes it again as soon as it reconnects (it only ever mutes, never unmutes).
- **When the ThunderBridge driver starts (Mac start-up, a replug, a driver update; also on PCIe), the card's outputs stay silent until macOS restores the saved mute and volume, or three seconds pass.** This prevents a short burst of audio when the speaker was muted before a replug.
- **The uninstaller removes the ThunderBridge driver after you confirm in macOS.** It keeps your Maestro settings so reinstalling restores your setup.

- **Choosing 2 or 3 Speaker Sets replaces the routes on Line 3-6 with the Line 1-2 source.** Leaving speaker sets or resetting the Output tab restores those outputs to their default DAW pairs.

- **The update replaces the ThunderBridge driver (0.11.18).** After installing, unplug the ThunderBridge and plug it in again, or restart the Mac, so the new driver is the one running.
- **Mixer levels on ThunderBridge and PCIe now follow Apogee's arithmetic, so some mixes will sound different.** Master now turns down the inputs as well as Software Return, as it did in Apogee's software (before, it only changed Software Return). Pan uses Apogee's law: a centred strip is about 3 dB quieter on each side than before, and a hard-panned strip is silent on the other side. A fader or Master at the bottom is off. Master mute silences the inputs too.
- **Faders and Master now go up to +6 dB on ThunderBridge and PCIe.** Before, anything above 0 dB played at 0 dB. So that your mix does not get louder by itself, Maestro sets any saved fader above 0 dB to 0 dB once, the first time it restores the mixers with this driver (it keeps the old values). Setup files saved with an earlier version load the same way; files saved now load as written.
- **Use Loop Sync is offered with one Symphony I/O** on ThunderBridge and PCIe, and is on unless you turn it off, as in Apogee's software. It sends the unit's clock out of Loop Sync Out for other gear.
- **The Mixer goes silent while the Mac sleeps** on ThunderBridge and PCIe, and comes back when it wakes, as in Apogee's software. Over USB, Maestro mutes the Symphony before the Mac sleeps, shuts down or restarts and unmutes it after waking; if a shutdown or restart does not happen, it unmutes after a minute.
- **Maestro USB plays about 26 ms sooner** (it reports 13.6 ms at a 512 buffer, was 39 ms). Its own hand-over is now 64 frames, 1.3 ms at 48 kHz, and it reports its real latency to your DAW before anything plays. If you line up recordings by hand, check them again.
- **Over USB, a muted speaker stays muted.** Maestro used to unmute the speakers whenever it opened, reconnected, woke with the Mac or recalled a preset. That was our addition; Apogee's software left the mute as it was. If you leave the speakers muted, they are still muted next time, and a preset saved with the speakers muted recalls muted.
- **Mixer faders move in whole dB.** The Symphony's mixer only takes whole-dB levels, as in Apogee's software, so a strip that read -0.5 was really playing -1. Faders, Software Return and Master now step and read in whole dB, and a level you had at a half shows the level it was already playing. Nothing sounds different.
- **A digital input chosen as clock source is remembered.** On ThunderBridge and PCIe, if you set Clock Source to an AES, SPDIF or ADAT/SMUX input, Maestro now sets it again when it connects after a restart, as Apogee's software did. Before, the Symphony came back on Internal or Word Clock. If that input has no signal when Maestro connects, Clock Status reads "Clock Mismatch" until it does.
- **Leaving Line puts the volume keys back on the output they were on.** Setting Analog Out Format to Line still switches Volume Keys › Audio Output to Headphone 1 by itself, as in Apogee's software. When you set the format back, Audio Output now returns to what it was before (Speaker, usually), unless you chose another Audio Output yourself while in Line. Apogee's software left it on Headphone 1; this is our own change.
- **On ThunderBridge and PCIe, with some pairs of cards, Mixer strips controlled a different input from the one in their name.** This happened with a card that has digital inputs in slot 1 together with a card that has analog inputs in slot 2 (an 8x8, 16 Digital In / 16 Analog Out or 2x6 in slot 1 with an 8x8, 16 Analog In / 16 Digital Out, 16x16 or 2x6 in slot 2), and with slot 1 empty and a card in slot 2, where no input reached the mixer at all. Faders, pan, mute and solo now act on the input the strip is named for. After updating, each strip's saved settings apply to the input in its name, so an input may be louder or unmuted compared with before: check the mixer before turning your monitors up. Over USB nothing changes.

### Fixed

- **Output monitor controls now match Apogee's behavior.** Option-clicking Mute, Dim or Sum to Mono applies it to the speaker and both headphones, plain clicks stay local, speaker-set formats copy the Line 1-2 route to each active set, and Output reset restores the speaker-set and headphone routing defaults.

- **With converters on both ports of the card at 64 channels, the routing pages no longer go blank,** show 32 inputs and 48 outputs, and Software Return offers all 32 pairs.
- **With one Symphony I/O on the card, Software Return offers all 16 pairs** of the port, as in Apogee's software (it offered 8).
- **After switching from USB to ThunderBridge, Maestro connects** instead of staying Disconnected until it was reopened.
- **In Line, the speaker level and mute are left alone.** The Symphony reports them as 0 there and ignores changes. Option-clicking Mute still applies to the speaker and both headphones, as in Apogee's software.
- **ThunderBridge driver: replies are matched to the read they answer,** so a late reply can no longer be taken for another setting, and longer replies are accepted.
- **Double-clicking the title bar** zooms or minimizes the window, as set in System Settings.
- **Tests no longer touch a connected Symphony I/O or the Mac's volume** (for people building Maestro).
- **Tests clean up their temporary preferences files** after each test.
- **After Line, the Speaker knob shows the speakers' real level.** While Analog Out Format is Line the Symphony reports its speaker level as 0 dB, whatever it is. Maestro took that for the level, so after you left Line the knob read 0 dB and the next turn or key press could send a level far louder than the speakers were on. Maestro no longer reads the speaker level or mute in Line, and reads them from the Symphony again when you leave it.
- **Mixer faders and pan now change the sound while you move them.** A fader, pan knob or Master only took effect once you stopped moving it, so a drag was heard late and as one jump. The level now follows the control as it moves, as in Apogee's software.
- **Output Routing shows a mixer route again when you come back to the page.** An output you had routed to Mixer 1 or Mixer 2 was drawn back on its default software pair after you left the page and returned, while the Symphony went on playing the mixer. The routing itself was kept; only the grid was wrong.
- **A Mixer strip's meter no longer jumps when you mute it.** With Pre-Mute Metering on (the default) the meter shows the signal arriving at the strip, whatever the fader and mute are set to; before, it followed the fader until you muted the strip and showed the full signal afterwards. With Pre-Mute Metering off it follows the fader and goes dark on mute, as before.
- **The Software Return meter shows the pair chosen in its menu, on Mixer 1 and Mixer 2** (ThunderBridge and PCIe). Mixer 1's always showed Mac output 1-2, and Mixer 2's never moved. It also follows Pre-Mute Metering like the other strips: on, it shows what arrives; off, it follows the fader and mute.
- **The Software Return fader changes the sound while you move it,** like the other faders.
- **Over USB, Clock Status reads "Ready".** It could read "Clock Mismatch" although the Symphony is always its own clock over USB.
- **Opening a setup file that Maestro can't use now says so.** A file saved by Apogee's Maestro 2 gave a confusing message or none. Over USB, File › Open Preset now tells you when only channel names were restored.
- **Command-N no longer opens a second Maestro window.**
- Mixer strips on ThunderBridge and PCIe now control the card input named by each strip.
- Mixer strips also follow an Input Routing change.
- Removing an input route immediately mutes and unsolos its card mixer strip, including batch mixer actions on hidden strips.

- **On ThunderBridge and PCIe, the digital output meters on the Output page now work:** AES, ADAT/SMUX and S/PDIF. They stayed dark whatever was playing; the audio itself was not affected.
- **On ThunderBridge and PCIe, each Output page meter now shows the level of what Output Routing plays on that output, analog and digital.** This also covers the second Symphony I/O at 64 channels.
- **With an 8x8 or 2x6 card in slot 1 and a card with analog outputs in slot 2, the second card's output meters show its own outputs.** They showed the first card's digital outputs.
- **Over USB, the Master meter no longer shows Software Return while an input strip is soloed.** The solo itself was right: Software Return was silent, but the Master meter went on showing it. Thanks to the tester who reported it.
- **Input and output meters follow a routing change within a couple of seconds, however long Maestro has been open.** After opening the Mixer page they could keep showing the old routing for a long time.
- **Over USB, a louder volume macOS tries to restore in the first seconds after start-up is refused and the Mac's volume control shows the Symphony's real level,** so the next key press does not jump up.
- **On ThunderBridge and PCIe, inputs that are not routed to the card no longer show as Mixer strips,** as in Apogee's software. An input that loses its route is muted and unsoloed on the card at once, so a hidden solo can never silence the mixer.
- **When the update lowers saved faders above 0 dB to 0 dB, the Mixer page says so once.**
- **Show Trims and insert labels are remembered separately for each Symphony I/O.**
- **Inputs removed from Input Routing no longer appear as live Mixer strips.** Their saved settings return when the route is restored.
- **Over Hold now offers Off, 2 Seconds and Infinite, as in Apogee's software.** Older Auto Clear values are shown as 2 Seconds, the behavior this app used for them.

### What's new

- **Mixer strips can be selected like Logic.** Shift-click a strip, on its name or anywhere else on it, to add a range, Shift-Command-click to remove one, and Shift-Command-Option-click to remove a range. Edit › Select All (Command-A) selects visible strips; Edit › Deselect All (Shift-Command-A), Shift-D, Escape, a click on empty space or a plain click on a strip that is not selected clears the selection. Option-drag from empty space, above or below the strips, draws a selection box. Moving one selected fader or pan moves the selection by the same amount, keeping its spacing; typing a value sets every selected strip to that value. Software Return and Master join groups. Option with a selection applies to that selection. The monitor knob ring is purple for Sum.

- **Setup files work like documents:** the window title shows the open file and whether it has changes, File › Save and Save As write it, Maestro asks before closing unsaved changes, and .mst2 files open from Finder. App Settings can reopen the last file at launch.
- **A level overlay**, a HUD that shows speaker, headphone and 8MicPre gain changes on screen, including ones made with the front-panel knob. Off by default: turn it on in App Settings › Show level overlay.
- **Meters show Over lights, Peak Hold and Over Hold** as set in Device Settings › Front Panel, and every digital output pair is metered. On ThunderBridge and PCIe the Input and Mixer Over lights come on when a meter reaches full scale. As in Apogee's meters, the Over box sits beside the 0 label in dark red and lights bright red.
- **Pan reads 0 at centre, -n to the left and +n to the right,** like Logic, in Apogee's 64 steps per side; inputs are named Mic N and Inst N in Input Routing and the Mixer.
- **Mixer pan values can be typed** in Logic-style steps, and double-clicking a Mixer fader resets it to 0 dB.
- **Menus:** Settings… (⌘,), File › Rescan, Window › Maestro (⇧⌘O).
- **Info buttons** on Use Loop Sync, Configured Role, Clock Status, Audio Output, Symphony Source, Audio Interface Mode, Show level overlay, Automatically switch and Preferred USB output, and new Help questions on Maestro USB, recording with no monitoring delay, and Loop Sync.
- **Report a Bug opens the bug form on GitHub with what Maestro knows filled in:** Maestro version, update channel and driver, Mac and macOS version, connection, the Symphony's modules, firmware and FPGA, a second unit or converters, and the sample rate (Help menu, Help and App Settings). Nothing that identifies you or the unit (no serial numbers, hardware IDs or user names). Maestro no longer offers a feedback email address.
- **The Master strip names the output its mixer is routed to,** under the fader, or "None" when the mixer is not routed to an output in Output Routing. It is a label, as in Apogee's software.
- **Mic and instrument gain on an 8MicPre can be typed:** click the number under the gain knob. Tab moves to the next channel.
- **Software Return's pairs are named "Out 1-2", "Out 3-4"…,** the strip is headed "Software Return", and sample rates read "48 kHz" rather than "48.0 kHz", as in Apogee's software.
- **Maestro reopens on the page you last used.**

### Release notes

- ThunderBridge driver 0.11.18 (build 147), from 0.11.17 (build 143).
- Over USB, Pro Tools HD mode is not handled yet: Apogee's Maestro set levels, formats and headphone routing in that mode, and this one does not.

### Please test

- **ThunderBridge or PCIe Mixer:** do levels, pan and Master sound as they did in Apogee's software? Does a fader above 0 dB get louder?
- **Use Loop Sync with one unit:** does gear clocked from Loop Sync Out lock, and does turning it off stop it?
- **USB:** play through Maestro USB from a DAW at a small buffer. Any clicks? Do the volume keys work?
- **Sleep and wake:** is the Symphony silent while the Mac sleeps, and does sound come back after waking?
- **ThunderBridge or PCIe:** solo each Mixer strip in turn and check the right input plays.

- **ThunderBridge or PCIe, Output page:** play music from the Mac to each output pair in turn, analog and digital. Does that pair's meter move? Try it with Optical Format on ADAT/SMUX and on SPDIF, and with AES if your card has it.
- **Output Routing:** route a different software pair, then Mixer 1, to an output. Does its meter follow? Does the Mixer's Master strip name that output?
- **USB:** with the Output page open and music playing, do the output meters look right? Please send diagnostics from a USB session if you can: this version records whether the Symphony reports its own output meters over USB.
- **Two Symphony I/Os at 64 channels:** check unit B's Output page meters, analog and digital.
- **With the Output page open:** do the knobs, Mute, Dim and the Mac's volume keys still respond as quickly as before?

## 0.9.21 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta removes Input Monitoring and puts Output Routing, Input Routing and the mixer back to how Apogee's software worked. It lets you choose which output the Mac's volume and mute keys control, adds VBus, Apogee's virtual channels for sending audio from one application to another, and updates the ThunderBridge and PCIe driver. It contains everything in 0.9.18.

Betas 0.9.19 and 0.9.20 were not released; everything made for them is in this one.

### Changes that may affect your setup

- **Breaking change: Input Monitoring is gone, and routing and the mixer are reset to how Apogee's software worked. We got this wrong, and we're sorry for the disruption.** There is no DAW / Direct Monitor setting any more; Apogee's software never had one. The first time you open this version, Output Routing, Input Routing and both mixers go back to their defaults: every output plays the matching software output directly, no mixer feeds an output, and every mixer strip is at 0 dB and unmuted. Everything in the mixers returns to default, so a strip or Software Return you had muted comes back unmuted. If you use Apogee converters (AD-16X, DA-16X, DD-16X or Rosetta) on a ThunderBridge or PCIe card, their input and output routing goes back to default as well. You hear an input directly through the Symphony only when its strip is unmuted in a mixer that you route to an output in Output Routing. If you had routed a mixer to your outputs, or had Software Return or Master turned down, your outputs may be louder than before: turn your monitors down first, then set your routing and mixer again. Levels, trims, channel names, speaker and headphone settings and your saved presets, including converter routing presets, are kept.
- **This beta updates the ThunderBridge and PCIe driver from build 141 to 0.11.17, build 143.** macOS usually switches to the new driver by itself within a few seconds of installing (audio stops briefly); if Device Settings › Info still shows an older build, restart the Mac or reconnect the ThunderBridge or PCIe chassis.
- **Maestro no longer installs or updates while Apogee's original Symphony driver is loaded or installed.** The installer says: "Apogee's original Symphony I/O drivers were detected. Symphony Maestro cannot be installed or updated while they are installed or loaded. Running both can crash your Mac and make it restart repeatedly." A user's report showed this happening on a ThunderBridge. The installer leaves your Mac and your current Maestro as they were, and gives the fix: download Apogee's latest installer (Symphony I/O Release 5.5), open the DMG and choose Uninstall, restart your Mac, then run Maestro's installer again. Before, only a first install was stopped. If you see this when updating, the installer found Apogee's driver for the ThunderBridge or PCIe card loaded, or in an Extensions folder; earlier versions did not check during an update. A copy of that driver that only macOS has kept does not stop an update: the update goes ahead. Device Settings warns about a staged copy; it does not show a copy that is only in the auxiliary kernel collection. A first install with only such a kept copy is stopped, and the installer sends you to the removal guide.
- **Maestro does not start or update its own driver while Apogee's original Symphony driver is loaded.** The warning at the top of Device Settings, and a banner at the top of the window, say so and give the same steps. If both drivers are already running, Maestro leaves its driver alone and tells you to shut down your Mac and disconnect the ThunderBridge or PCIe chassis before you remove anything; don't unplug it while the Mac is on. An update from inside Maestro, and going back to Stable, are refused meanwhile, and Maestro's uninstall script does not run in that state. If you see this after updating, this version found Apogee's original driver; earlier versions did not check.
- **The pan knob on Software Return is gone.** It was our addition: Apogee's Software Return had a fader, mute and solo, and no pan. A Software Return you had panned is centred again.
- **Line 1/2 now plays Software 1-2 directly by default, on every connection.** Until now Maestro put Mixer 1 on Line 1/2: over USB every time the Symphony connected, and over ThunderBridge and PCIe unless you had chosen otherwise. A mixer now reaches an output only when you route it there in Output Routing. On ThunderBridge and PCIe the card also starts this way before Maestro opens; before, Line 1/2 went through Mixer 1 from the moment the Mac started until Maestro opened and set your routing. A mixer you route to an output is still put back by Maestro when it connects.
- **On ThunderBridge and PCIe, the card starts that way even before Maestro opens.** Before, Line 1/2 went through Mixer 1 from the moment the Mac started until Maestro opened.
- **An output you feed from a mixer is silent for a few seconds when Maestro connects, on USB and on ThunderBridge.** Maestro sets that mixer first, then turns the output on. Over USB the same goes for a headphone whose Output Source is an output pair fed from a mixer: it is silent until that mixer is set. The status bar shows "Restoring mixer and routing…" while this happens. Outputs and headphones fed directly are not affected.
- **On ThunderBridge and PCIe, turning the volume up or unmuting with the Mac's keys waits about five seconds after the Mac starts or wakes, after the Symphony reconnects, after a Ports 32/64 change, after a VBus size change and after macOS restarts its audio.** Turning down and muting work at once. In that time macOS may put back a volume it saved earlier, possibly for another output; Maestro's driver no longer passes a louder level or an unmute on to the Symphony then, so the level cannot jump up. Press the key again after a moment.
- **Choosing Line on the Output page now switches Volume Keys › Audio Output to Headphone 1,** as Apogee's software did. You can change it to Headphone 2, or back to Speaker, under **Device Settings › Volume Keys › Audio Output**; it stays as you set it when you leave Line. Before, on ThunderBridge and PCIe the Mac's volume keys moved Headphone 1 in Line mode and went back to the speakers in any other format, without any setting showing it. If your outputs are already set to Line when you update, Audio Output starts on Headphone 1.
- **With Speaker chosen in Line mode, the volume keys do not change a level,** as in Apogee's software, and the entry reads "Speaker (0ch)". The mute key still mutes the speaker output there. Over USB, the keys used to set the speaker level in Line mode although nothing could be heard of it.
- **Over USB, your speaker setting is no longer put back to Stereo every time the Symphony connects.** Maestro restores the one you chose on the Output page, or sets Stereo if you never chose one.
- **Over USB, your settings come back after the Symphony is switched off and on while Maestro is open:** Output Routing, Input Routing, both mixers and the speaker setting. Before, only Master and Software Return came back.
- **This beta updates the USB helper.** The standard install does this for you. If you installed with a custom install that left out "USB support" and you connect over USB, the status bar asks you to reinstall Maestro with USB support. Until you do, Maestro does not set the mixers and does not turn on an output fed from a mixer, and Audio Output cannot be chosen: Device Settings › Volume Keys says so, and the keys control the speaker as before.
- **The "Display pop-ups" setting in App Settings is gone.** It never did anything. Apogee's software showed an on-screen level display; [issue 34](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/34) describes what it would take to add one.
- **Nothing changes in the Symphony's channels unless you turn VBus on.** VBus is set to None, and the Symphony's audio device then has the same channels as before.
- **With VBus on, the Symphony's audio device has more channels than the hardware.** They come after the hardware channels (from channel 33, or from 65 when 64 channels are selected under Ports), so the hardware channels keep their numbers. An application that lists every channel of the device shows them too.

### Fixed

- **Over USB, the Master meter follows the Software Return and Master faders.** It used to show your Mac's playback at full level whatever those faders, or a Software Return mute, were set to.
- **Soft Limit's choices are named as in Apogee's software:** Soft Saturate and Soft Crush (we had "Saturate" and "Crunch").

### New

- **Device Settings › Volume Keys has an Audio Output choice: Speaker, Headphone 1 or Headphone 2,** as in Apogee's software. The Mac's volume and mute keys, and the volume slider in the menu bar, control the output you choose, and show its level. Speaker is the default. Maestro remembers the choice for each Symphony I/O. A unit without an analog output card offers the two headphones only. Over USB this applies to "Symphony I/O : Maestro USB".
- **With two Symphony I/Os at 64 channels, the unit choice is now called Peripheral and lists each unit by its prefix and name,** as in Apogee's software. Audio Output then lists the outputs of the unit you chose, and each unit keeps its own Audio Output.
- **With converters only (AD-16X, DA-16X, DD-16X or Rosetta), Audio Output offers Mixer 1 level and None.** Mixer 1 level is what the keys did until now: they turn Mixer 1 down and up. With None the keys do nothing and Mixer 1 goes back to full level, unmuted. This level control is our own addition; Apogee's software had no volume control for converters.
- **VBus: virtual channels for sending audio from one application to another, or within one,** as in Apogee's software. What an application plays to a VBus output is what an application records from the VBus input with the same number; nothing on these channels reaches the Symphony. For example, in Logic set the output of several tracks to VBout 1-2 and record a new track from VBin 1-2 to print a submix.
- **VBus has its own section in Device Settings, after Connection:** None, or 2, 4, 8, 16, 32, 48 or 64 channels, as in Apogee's software. It is None until you choose a size, and Maestro remembers the choice for each ThunderBridge or PCIe card. **Device channels** shows which channels of the device they are (for example 33–40), and the About VBus button (ⓘ) explains VBus and links to Apogee's article.
- **Applications show the VBus channels as "VBout 1", "VBout 2"… for playing and "VBin 1", "VBin 2"… for recording.**
- **VBus is available on ThunderBridge and the Symphony 64 PCIe card, with a Symphony I/O or with converters only (AD-16X, DA-16X, DD-16X or Rosetta). It is not available over USB,** as in Apogee's software.
- **An open application picks the VBus channels up without being relaunched.** If an open audio application doesn't show them, quit and reopen it. Logic lists them as numbered inputs and outputs after the hardware ones (for example Input 33–40), unless its I/O Labels are set to the driver's names.
- **Trim values on the Input and Output pages can be typed, as in Apogee's software.** Click the trim value under a trim fader, type a number and press Return. Tab applies it and moves to the next channel's trim, and Shift-Tab to the previous one.
- **Tab also moves along the fader values on the Mixer page,** from one strip to the next, then Software Return and Master.
- **The level readout on the Input and Output pages shows tenths of a dB, as in Apogee's software.** It showed whole dB before, which was too coarse for calibrating a trim against a tone.
- **On the Symphony 64 PCIe card, the sidebar and the status bar now say "Symphony 64 PCIe".** They said ThunderBridge on that card before.
- **When the card is there but no Symphony answers, the status bar says "No hardware detected", or "Bus error", in a few words.** With 64 channels selected it names the port, for example "No hardware detected on port 1". The ⓘ button next to it shows the whole message, which the status bar used to show the first sentence of.
- **The Reset Routing confirmation is shorter and plainer.** It lists what each block of channels goes back to, one line each, for example "Software 1–8: Card 1 analog in 1–8", with the cards named Card 1 and Card 2 as in Device Settings. What the reset does is unchanged.
- **Help and the user guide are rewritten for all of this.** Help has three new questions: "When do I hear an input directly through the Symphony?", "What do the Mac's volume and mute keys control?" and "What is VBus, and how do I send audio from one application to another?". "Why doesn't the SW Return fader or mute, or Master, change what I hear?" and "The Mixer over USB" now describe the default routing, and the user guide describes Volume Keys and VBus.
- **Help has a list of sections and a search field.** The info buttons for Clock Status, Ports, VBus, Audio Interface Mode and the status bar message end with "See Help for more.", which opens Help at that section.
- **Help was checked against this version and corrected.**
- **Diagnostics is now on the Stable channel too.** Turn it on in App Settings › Diagnostics & Feedback; you no longer need to switch to Beta first.
- **Help has a "Supported hardware" section,** listing the Macs, connections, I/O modules and converters Maestro works with, with links to Apogee's pages. "Connection types" now covers the Symphony 64 PCIe card.
- **In Help, the Up and Down arrow keys move from one section to the next,** the list marks the section you are reading, and text can be selected across a whole section.
- **Reporting a bug on GitHub now opens a short form** that asks for your version, connection and hardware, and for diagnostics.
- **Help has a new section, "How to report a bug":** open an issue on GitHub, record diagnostics while the problem happens, then send them with the issue's link so the two can be matched. Help › How to Report a Bug opens it.

### Please test

Please say which connection you used (USB, ThunderBridge or the PCIe card), and which applications.

Routing and mixer, on USB and on ThunderBridge:

- **The default, right after updating:** play audio from your Mac. Do you hear it on your outputs? Then play or speak into an input with your DAW closed: it should be silent.
- **Route Mixer 1 to Line 1/2 in Output Routing:** is an unmuted input now audible, and silent again when you mute its strip? Do the Software Return and Master faders change the level you hear, and does the Master meter move with them?
- **Unplug and replug, or switch the Symphony off and on:** do Output Routing, the mixer and the speaker setting come back as you left them, and is the clock source still the one you chose?
- **ThunderBridge or PCIe, after restarting the Mac with Maestro closed:** play audio from the Mac. Do Line 1/2 play, and are the inputs silent on the outputs?

Volume keys, on USB and on ThunderBridge:

- **Each Audio Output choice:** choose Speaker, then Headphone 1, then Headphone 2. Do the Mac's volume keys and the mute key move that output and no other? Does the Mac's volume slider jump to that output's level when you change the choice? Does it follow when you turn that output's knob in Maestro or on the front panel?
- **Line mode:** set Analog Out Format to Line. Does Audio Output change to Headphone 1, and do the keys move Headphone 1? Set it back to Stereo: is it still Headphone 1? In Line mode, choose Speaker by hand: does the entry read "Speaker (0ch)", and do the volume keys do nothing?
- **Two units at 64 channels:** choose each unit under Peripheral, and a different Audio Output for each. Do the keys follow, and does each unit keep its own choice after you reconnect?
- **Converters only:** with Mixer 1 routed to an output, do the keys turn it down with Mixer 1 level chosen, and leave it at full level with None?
- **Unplug and replug, or sleep and wake:** do the keys still control the output you chose?

VBus, on ThunderBridge or the PCIe card:

- **Turning it on:** with your DAW closed, choose 2 Channels, then open the DAW. Does it list VBout 1/2 among the outputs and VBin 1/2 among the inputs, after the hardware channels? Do the same with 8 and with 16 Channels.
- **With the DAW open:** change the size while the DAW is open. Does it show the new channels, or only after you quit and reopen it? Did you have to restart the Mac?
- **The loopback:** play a track to VBout 1/2 and record a new track from VBin 1/2. Is the recording the same audio, and is anything heard on the Symphony's outputs that should not be?
- **Changing the size while audio plays in another application:** does the audio continue after a short gap, and do the hardware channels still play and record correctly?
- **Ports with VBus on (two units):** switch Ports between 32 and 64 channels. Do the VBus channels move to follow the hardware channels (33 on, then 65 on), and does the loopback still work?
- **Sleep and wake, and unplug and replug:** are the VBus channels still there, and does the loopback still work?
- **Converters only:** the same checks with an AD-16X, DA-16X or Rosetta chain.
- **With VBus set to None:** does the Symphony's audio device have the same channels as before you turned VBus on, and do they play and record correctly?

Symphony 64 PCIe card:

- **Does Maestro name your card?** Do the sidebar and the status bar say "Symphony 64 PCIe", and not ThunderBridge?

### Release notes

- Saved presets still load. A preset saved while Input Monitoring was set to DAW no longer mutes the input strips when it loads, and a preset's Software Return pan is not applied.
- Audio Output and VBus are offered once the new driver is the one running. If macOS has not switched to it yet (Device Settings › Info shows a build older than 143), the keys behave as before, and the VBus pop-up is disabled and says so.
- On ThunderBridge and PCIe the Audio Output choice and the VBus size are put in place when Maestro opens. After the Mac restarts, until Maestro is open, the keys control the speaker, or Headphone 1 if the outputs are set to Line, as in earlier versions, and the device has no VBus channels; an audio application opened before Maestro may need to be reopened to see them. Over USB the Audio Output choice is kept while Maestro is closed.
- When you change Audio Output, the Mac's volume slider moves to that output's level, read from the Symphony. Over USB, turning up and unmuting are ignored for a moment (up to three seconds) while that happens; turning down and muting work at once.
- If the Symphony is switched on after the Mac has started, the slider takes the Symphony's own levels when it connects.
- With Speaker chosen in Line mode the Mac's volume slider goes back to where it was after each key press.
- **Reset Defaults** on the Output page puts Audio Output back on Speaker (Headphone 1 on a unit without an analog output card), as in Apogee's software.
- Changing the VBus size, like changing Ports, stops audio on the device for a moment in every application.
- When Ports changes between 32 and 64 channels, the VBus channels move so that they stay after the hardware channels. A project that used them at channels 33 on needs them chosen again at 65 on.
- The VBus channels carry audio exactly as it is played to them, without a level control, and cannot be routed to hardware outputs or mixers in Maestro, as in Apogee's software.

## 0.9.18 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes the Symphony I/O take a new sample rate the moment it is set, on ThunderBridge and PCIe. It contains everything in 0.9.17.

Thanks to the tester whose diagnostics reports showed why Word Clock kept blinking after a restart.

### Changes that may affect your setup

- **This beta updates the ThunderBridge and PCIe driver (0.11.15, build 141).** macOS usually switches to the new driver by itself within a few seconds of installing (audio stops briefly); if Device Settings › Info still shows an older build, restart the Mac or reconnect the ThunderBridge or PCIe chassis.
- **Changing the sample rate now reaches the Symphony I/O straight away,** as it did with Apogee's driver. Before, the Symphony only took the new rate when audio next started playing. Choosing a rate in Maestro, Audio MIDI Setup or a DAW now takes a second or two while the Symphony changes over, even with nothing playing, and audio then starts without that wait.

### Fixed

- **With Word Clock or a digital input as the clock source, the Symphony I/O now locks after a restart or reconnect without anything having to play first.** After a restart the Symphony started at 44.1 kHz and was only given your sample rate once audio started. Until then it could not lock to an external clock running at another rate, and its sample rate display blinked.

### Please test

- **Word Clock or a digital input as clock source:** after restarting the Mac, or unplugging and replugging the ThunderBridge, does the Symphony lock by itself with nothing playing? If not, a Diagnostics report started before the replug shows us why.

### Release notes

- The Symphony I/O does not follow an external clock's sample rate by itself, and did not with Apogee's software: set the same rate in Maestro or your DAW.

## 0.9.17 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta gives Mixer 1 and Mixer 2 their own Software Return mute and solo. It contains everything in 0.9.16.

### Changes that may affect your setup

- **Software Return mute and solo are now separate for Mixer 1 and Mixer 2.** Before, muting or soloing Software Return on one mixer showed on the other as well. Now each mixer keeps its own, as in Apogee's software. After updating, both mixers start with the setting you had; from then on a change on one leaves the other alone. The Software Return pan is still one control for both.
- **Over USB, muting Software Return on one mixer no longer silences "Maestro USB" playback on outputs that do not go through that mixer.** Maestro silences channels 1-2 of "Symphony I/O : Maestro USB" everywhere only when Software Return is muted on every mixer that uses the default 1-2 pair. If you relied on one mute to silence an output fed straight from a software pair, mute it on both mixers.

### New

- **Help says that Direct Monitor is our own addition.** It was not in Apogee's software; it is a simple way to hear the inputs played straight through, and we do not plan to develop it further.

### Please test

- **USB, "Maestro USB" device, an output fed from Mixer 1:** mute Software Return on Mixer 1 only. Does playback go silent? Then check that Mixer 2 still shows unmuted.

### Release notes

- The ThunderBridge and PCIe driver is unchanged from 0.9.13 (0.11.14, build 140), so there is no need to reconnect anything after updating.

## 0.9.16 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta fixes a crash when stopping a diagnostics recording. It contains everything in 0.9.15.

### Fixed

- **Maestro no longer crashes when you press Stop Diagnostics.** It could quit at that moment if it was still writing to its log, and the report was then finished the next time Maestro opened. Thanks to the person who reported it.

### New

- **Help says more plainly when the Mixer's Software Return and Master controls can be heard:** only on outputs fed from that mixer in Output Routing, with Mixer 1 and Mixer 2 each affecting only their own outputs. It is under "Why doesn't the Software Return fader, pan or mute, or Master, change what I hear?", and in the user guide.

### Release notes

- The ThunderBridge and PCIe driver is unchanged from 0.9.13 (0.11.14, build 140), so there is no need to reconnect anything after updating.

## 0.9.15 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes Clock Status tell the truth on ThunderBridge and PCIe. It contains everything in 0.9.14.

### Changes that may affect your setup

- **"Restore my mixer after a USB reconnect" is gone from App Settings, and Maestro now always restores it.** When the Symphony I/O comes back over USB after a power cycle or sleep, Maestro puts back your mixer and monitoring mode every time, as Apogee's software restored a returning unit. Before, switching that setting off restored only part of the mixer.
- **Clock Status can now read "Clock Mismatch" where it used to read "Ready".** With Word Clock or a digital input chosen as the clock source and no usable signal on it, the Symphony I/O is not locked, and Maestro now says so, in the status bar and in Device Settings › Clock. On Internal clock it always reads "Ready", as in Apogee's software.

### Fixed

- **Clock Status follows the Symphony I/O's own lock indicator on ThunderBridge and PCIe.** Before, it compared two sample rates that are always equal on those connections, so it could not show an unlocked external clock.

### New

- **An info button next to Clock Status** in Device Settings › Clock explains what Ready and Clock Mismatch mean.
- **The warning about Apogee's original drivers has updated advice for when it is still there after uninstalling and restarting:** steps a user reported worked on their Mac, with a link to their report. We have not tested them ourselves, and the warning says so.

### Release notes

- The ThunderBridge and PCIe driver is unchanged from 0.9.13 (0.11.14, build 140), so there is no need to reconnect anything after updating.
- Diagnostics reports now record the clock source, the Symphony I/O's lock indicator and the Clock Status shown, each time they change, and list any of Apogee's original drivers that macOS still keeps, even when they are not loaded.

## 0.9.14 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes Maestro show the clock source the Symphony I/O is actually using, and removes two controls that did nothing. It contains everything in 0.9.13.

### Changes that may affect your setup

- **Word Clock Divide is gone from Device Settings › Clock.** It was always greyed out: it was a setting for a different Apogee interface, and the Symphony I/O has no such option.
- **"USB connection health check" is gone from App Settings.** It was off by default and did nothing Maestro doesn't already do: Maestro notices a stale USB connection by itself and reconnects.

### Fixed

- **The status bar now shows the real clock source.** Before, it always said "Internal".
- **The Clock Source menu in Device Settings follows changes made elsewhere,** for example in Audio MIDI Setup or a DAW, on ThunderBridge and PCIe. Before, it kept showing its last value until the page was reopened.

### Release notes

- The ThunderBridge and PCIe driver is unchanged from 0.9.13 (0.11.14, build 140), so there is no need to reconnect anything after updating.
- Maestro does a little less background work: Device Settings no longer repeats a check the app already makes, and the Loop Sync status is only refreshed with two Symphony I/Os at 64 channels.

## 0.9.13 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta keeps your chosen clock source through restarts and reconnects, and makes it easier to get past a blocked install. It contains everything in 0.9.12.

Thanks to the tester who reported Word Clock blinking after every restart.

### Changes that may affect your setup

- **This beta updates the ThunderBridge and PCIe driver (0.11.14, build 140).** macOS usually switches to the new driver by itself within a few seconds of installing (audio stops briefly); if Device Settings › Info still shows an older build, restart the Mac or reconnect the ThunderBridge or PCIe chassis.
- **With Word Clock or a digital input as the clock source, the Symphony I/O is now told its clock source again each time the sample rate changes,** and audio starts up to a second later while it locks. With Internal clock nothing changes.

### Fixed

- **A clock source other than Internal now survives a restart of the Mac.** Before, the Symphony's clock could blink after a restart until you switched to Internal and back in Maestro. This is new and has not been tried with an external clock yet, so please tell us whether it works for you.
- **The clock source also survives sleep, a reconnect and a link recovery.** Before, the Symphony went back to Internal while Maestro still showed your choice.

### New

- **If the installer stops because Apogee's original drivers are present, its message now has an Open Removal Guide button,** and shows the guide's address and Apogee's download address, for when the uninstall steps didn't clear it or Apogee's uninstaller won't run.
- **The warning about Apogee's original drivers gives numbered steps,** and, set apart below a line, a macOS command you can try if the warning is still there after uninstalling and restarting. Most people will never need that part.

### Please test

- **Word Clock or a digital input as clock source:** after restarting the Mac, or unplugging and replugging the ThunderBridge, does the Symphony lock by itself? If not, a Diagnostics report started before the replug shows us why (turn on **Diagnostics** in **App Settings › Diagnostics & Feedback**, replug, wait 20 seconds, then press **Stop Diagnostics**).

## 0.9.12 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta makes the warning about Apogee's original drivers accurate when macOS has kept its own copy of them. It contains everything in 0.9.11.

Thanks to the tester who found Apogee's kernel extensions still loading from a folder Maestro wasn't checking.

### Fixed

- **Maestro now finds Apogee's original kernel extensions in /Library/StagedExtensions,** where macOS can keep its own copy after the originals are gone. Before, Maestro saw only that one was still loaded and said a restart would finish removing it, which wasn't true when a copy there loaded it again. The warning in Device Settings now lists the copy and says what to do; the installer finds it too.
- When the warning says a restart is all that's left and it is still there after restarting, it now asks for a Diagnostics report.

### Release notes

- The ThunderBridge and PCIe driver is unchanged from 0.9.11 (0.11.13, build 139), so there is no need to reconnect anything after updating.

## 0.9.11 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta fixes a second Symphony I/O being mistaken for a DD-16X converter. It contains everything in 0.9.10.

Thanks to the tester with two Symphony I/Os who sent the diagnostics report that showed this.

### Changes that may affect your setup

- **This beta updates the ThunderBridge and PCIe driver (0.11.13, build 139).** macOS usually switches to the new driver by itself within a few seconds of installing (audio stops briefly); if Device Settings › Info still shows an older build, restart the Mac or reconnect the ThunderBridge or PCIe chassis.
- **A second Symphony I/O with one 16-channel I/O card is now recognised as a Symphony I/O.** Before, Maestro showed it as a DD-16X and treated it as a converter. If you used it that way, its channels are now named and routed as unit B's, and it follows the clock settings in Device Settings › Clock (Loop Sync by default).

### Fixed

- **With two Symphony I/Os, the second unit is recognised whatever I/O cards it has.** A unit with a single 16-channel card (for example 16 Analog In / 16 Optical Out, or 16x16 Analog) was taken for a DD-16X, so it got none of unit B's set-up: no Loop Sync, no outputs above 16, and none of its own routing, mixer or Device Info. Maestro now asks the unit what it is, the way Apogee's software did.
- **Choosing 64 channels no longer drops back to 32 over and over with a second Symphony I/O connected.** After Maestro had found the second unit once, later checks could miss it and report nothing on port 2.

### Please test

- **Two Symphony I/Os at 64 channels:** does Device Settings › Info show the second unit as a Symphony I/O with its cards, do the two units lock with Loop Sync (BNC Loop Sync cables between them) or Word Clock, and do DAW outputs 33–64 play? If anything fails, please send a Diagnostics report (turn on **Diagnostics** in **App Settings › Diagnostics & Feedback**, reproduce the problem, then press **Stop Diagnostics**).
- **Converters on port 2 (AD-16X, DA-16X, DD-16X, Rosetta 800):** are they still shown and working as before?

### Release notes

- Driver: every unit on port 2 is asked its device type when it is found, and a unit that keeps its address between checks is found there.
- Diagnostics show the second unit's device type and, if its set-up is incomplete, which step failed.

## 0.9.10 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

This beta brings Maestro closer to what Apogee's software did: a second Symphony I/O at 64 channels gets its own input routing, outputs, mixer, Loop Sync and presets; an 8MicPre's polarity, high-pass and input type can be set from your DAW; Identify; and settings that stay with each physical unit. Maestro now also behaves when the Mac sleeps, restores the card mixer after the driver restarts, and fixes Software Return mute over USB. Settings are reorganised into Device Settings and App Settings. It contains everything in 0.9.9; please share diagnostics if anything behaves differently.

Thanks to the people who reported Software Return mute not working over USB, and who confirmed the 8MicPre controls in Reaper and Pro Tools on the PCIe card.

### Changes that may affect your setup

- **This beta updates the ThunderBridge and PCIe driver (0.11.12, build 138).** macOS usually switches to the new driver by itself within a few seconds of installing (audio stops briefly); if Device Settings › Info still shows an older build, restart the Mac or reconnect the ThunderBridge or PCIe chassis.
- **While the Mac sleeps and for a few seconds after it wakes, Maestro does not write to the Symphony I/O,** and the Input, Output, Mixer and routing controls are locked until it has checked the hardware. The status bar says "Hardware sleeping" or "Validating hardware after wake…".
- **Maestro now checks for Apogee's original Symphony I/O drivers, including the ThunderBridge and Symphony 64 PCIe kernel extensions.** Maestro doesn't support running alongside them: they can interfere with it. A first install stops while they are installed; an update of Maestro goes ahead, and Device Settings then shows a warning at the top until they are removed. Remove them with Uninstall in Apogee's Symphony I/O Release 5.5 installer, restart, then reinstall Maestro (Apogee's Uninstall also removes Maestro). Help and the user guide explain removal.
- Settings are on two pages: Device Settings (the Symphony I/O) and App Settings (Maestro itself).
- Symphony settings, input routes and channel labels now follow the identified physical unit when it moves between ports. Previously saved layout settings are preserved for their first identified owner; replacement units do not inherit them. Saved phantom power from an unverified migration cannot authorize preset recall.
- 8MicPre Mic and Instrument settings are restored after connection and recovery, including both gain stages. Phantom power is restored only when Maestro recorded it for the same physical unit, board slot and Mic channel. Older or unverified settings restore phantom OFF.
- Leaving Mic turns phantom power off, including when another setting fails.
- **Mixer master, Software Return, fader links and routing mode are now saved for each physical Symphony I/O.** Your current mixer settings move to the first unit Maestro identifies after the update. If Maestro cannot read the unit's identity, it keeps using your existing settings as before.
- On an 8MicPre, phantom power switched from a DAW or Audio MIDI Setup now turns on only for a channel in Mic mode, as in Apogee's software. Switching it off always works.
- A queued 8MicPre gain or phantom change from a DAW is dropped if the channel's input routing changes before it is sent; switching phantom off still reaches the channel it was meant for.
- **Instrument gain on an 8MicPre now reaches the preamp's Instrument stage, with its own 0-65 dB range.** Before, Maestro sent Instrument gain as Mic gain. Mic and Instrument gains are now remembered separately for each channel, as in Apogee's software, so switching a channel between Mic and Instrument brings back the gain you last used for that type.
- **The connection in Device Settings › Info reads "Thunderbolt (Symphony 64 PCIe card)",** without the word "experimental".

### New

- **With two Symphony I/Os at 64 channels, Output Routing is one grid for the card, as in Apogee's software:** "Hardware Outputs" over unit A's outputs and then unit B's, each block headed by its unit, scrolling sideways when wide. Output Routing no longer follows the Unit A / Unit B picker on other pages. A routing preset saved with two units holds both units' outputs, and loading it is refused, with nothing changed, if unit B's I/O cards are not the ones it was saved with. A preset saved with one unit leaves unit B's outputs as they are. Presets saved earlier for unit B alone appear as "name (Unit B only)".
- **Help menu: Report a Bug… and Discuss on Gearspace…,** also in App Settings › Diagnostics & Feedback.
- **Tooltips explain the controls,** including the status bar's clock status, sample rate and clock source; turn them off with Show tooltips in App Settings › General.
- **On ThunderBridge, Device Settings › Info shows which ports are in use:** Port 1 (channels 1–32) and Port 2 (channels 33–64 at 64 channels, otherwise "not in use").
- **After the ThunderBridge or PCIe driver restarts (a replug, power cycle or driver update), Maestro restores your saved card mixer by itself,** even if the Mixer page is never opened. It writes only settings you saved, and nothing when the driver kept its state (a reconnect or link recovery).

- **On ThunderBridge and PCIe, the driver now offers an 8MicPre channel's polarity, 80 Hz high-pass and input type to macOS, so apps that support these controls can set them, and Maestro's Inputs page follows those changes and DAW gain moves, on unit A or B.** Polarity and high-pass apply to Mic and Instrument only, as in Apogee's software. Switching to a line type turns phantom power and the insert off first, and the type does not change if that fails. After a channel is switched to Mic from a DAW, phantom power can be turned on from the DAW after two seconds, so Core Audio replaying saved settings when the Symphony I/O appears cannot turn +48 V on by itself. For 5 seconds after the Symphony I/O appears, after the Mac wakes, after the driver reconfigures the device (a port change or link recovery) and after Core Audio connects to the driver, a DAW cannot change the input type, polarity or high-pass or turn phantom power on; this is how Maestro ignores Core Audio replaying saved settings, as Apogee's software did. The controls keep showing the real values, Maestro's own changes are not affected, and switching phantom off always works.
- With two Symphony I/Os at 64 channels, Device Settings › Clock now offers Use Loop Sync and a choice of Loop Sync Master. Turning Loop Sync off puts unit B on Word Clock. Clock roles and measured lock are shown separately.
- **With two Symphony I/Os at 64 channels, Device Settings › Volume Keys lets you choose which unit receives the Mac's volume keys and Core Audio mute control.** It remembers the choice and returns to unit A if unit B is disconnected.
- **With two Symphony I/Os at 64 channels, Mixer and Output Routing use each unit's own prefix and board names, including optical format and `N.A.` channels; custom mixer labels stay with their unit.**
- **With two Symphony I/Os at 64 channels, Input Routing on ThunderBridge and PCIe can map either unit’s input streams to any software input.** With one unit, Input Routing shows a single grid, as before. Card input choices are remembered on reconnect, included in single-unit preset bundles, and cleared by Reset Routing.
- **With two Symphony I/Os at 64 channels, choosing Unit B on the Outputs page shows unit B's own speaker and headphone controls,** as Apogee's software did. The Mac's volume keys still control unit A.
- **Identify, on the Output Routing page, lights up all of the Symphony I/O's front-panel lights** so you can find the unit, as Apogee's software did; press it again to turn them off. With two units there is one for each.

### Fixed

- **Software Return mute over USB now works when you play through "Maestro USB".** That device is rendered by Maestro's USB helper, and the mute only reached the Symphony's own mixer. Now it reaches both, and a saved mute is no longer undone when the unit reconnects or the Software Return source changes. Solo stays on the Symphony's mixer. Diagnostics now record whether each mute and solo asked for on or off.
- **A DD-16X is no longer shown as connected when a Symphony I/O starts up slowly** (for example right after it is switched on), which left the sidebar empty until a replug.
- **8MicPre phantom power switched off on the unit or by another app is tracked,** so Maestro no longer turns it back on when it restores settings.
- **With an older driver still serving after updating, front-panel volume and Mute All still reach the Mac's volume.**
- The status bar shows the sample rate before the clock source, in the same order as Device Settings › Clock, and the sidebar icons no longer touch their labels.

- Device Settings › Info shows “Unknown” for unreadable firmware components and no longer labels the USB daemon’s software version as hardware firmware. Port errors use the original Maestro wording.
- **Over ThunderBridge, Device Settings › Info now shows the Symphony I/O’s firmware, FPGA and each card’s FPGA and hardware versions,** read from the unit when the page opens, as Apogee’s software read them. It also shows the unit’s Hardware ID. The XMOS row is gone there, because it repeated the firmware version. Device Model, Mode and Channel Count no longer repeat the device name. The About box copy lists the device first (name, connection, hardware ID, firmware, FPGA, cards, unit B, port 2), then the software, with the app path last.

- Keep each Symphony I/O’s speaker controls and front-panel changes on that unit when Mac volume keys target the other unit. Switching the keyboard-volume target, or losing unit B, restores the selected unit’s own level and mute without a volume jump. Monitor selection no longer waits for the hardware on the app’s main thread.

- **Reset Routing keeps working when an older driver is still serving after an app update.** The card-input grid requires driver build 132 or newer, and Reset Output Routing leaves card inputs unchanged.

- Restore both Symphony I/Os’ routing, mixers and headphone sources after returning to 64 channels, waking or recovering a link, even with the Mixer page closed.
- **With two Symphony I/Os at 64 channels, Reset Routing resets the selected routing direction across the whole card and both units.**
- **Settings bundles now save and restore both Symphony I/Os.** Older bundles restore unit A only. If unit B is absent or has different cards, Maestro restores unit A and reports that unit B was skipped.

- **Device Settings › Info now shows Unit B’s own firmware, board versions and hardware ID with two Symphony I/Os at 64 channels.** Unreadable fields say “Unknown”, and copied diagnostics include both units.
- **Unit B’s headphone sources now work on the Outputs page**, and stay routed after resetting or loading unit B’s output routing.

- **Input Routing now follows the Unit A / Unit B picker with two Symphony I/Os at 64 channels.** Unit B shows its own inputs and saves its routing choices separately.
- **Saving and loading a preset on ThunderBridge or PCIe now restores the Symphony I/O’s routing, mixer, monitor and channel settings.** Previously, loading a bundle restored only its channel names. Presets for a different card layout are refused before any settings change.
- **With two Symphony I/Os at 64 channels, Output Routing lets any of the 64 DAW channels and both mixers feed any output on either unit,** as Apogee's software did. Before, unit A's outputs could not play DAW channels 33-64.
- **The 8MicPre gain control in your DAW follows the channel's Mic or Instrument setting.** On an Instrument channel it stops at 65 dB (the slider still shows 0-85 dB).
- **Clear Meters clears peaks and overs on both units.**
- **Identify stays on when you leave Output Routing, and Maestro turns the lights off when it disconnects or quits.**
- **Turning the Symphony's knob on an 8MicPre Mic or Instrument channel now moves that channel's gain in Maestro too,** as Apogee's software did.
- **Choosing 64 channels with nothing on port 2 no longer flickers.** The Ports menu stays at 32 channels with a small spinner while Maestro looks for a unit on port 2, then shows 64 or the warning.

### Please test

If you have any of these, a Diagnostics report helps a lot (turn on **Diagnostics** in **App Settings › Diagnostics & Feedback**, reproduce the problem, then press **Stop Diagnostics** and send the file).

- **USB with Software Return:** does muting Software Return silence playback through "Maestro USB" and through "USB Audio"? Please say which output device your DAW uses, and whether Direct Monitor is on (it passes live inputs through).
- **An 8MicPre over ThunderBridge or PCIe in Logic, Pro Tools or Audio MIDI Setup:** do polarity, high-pass and input type appear and work, does Maestro's Inputs page follow them, and does anything change by itself when the device appears or the Mac wakes?
- **Two Symphony I/Os at 64 channels:** unit B's Input Routing, outputs, headphones, presets and Device Settings › Info.
- **Sleep and wake:** does audio come back, with your mixer and routing as you left them?

### Release notes

- The driver is 0.11.12, build 138.
- The 8MicPre DAW controls, two Symphony I/Os at 64 channels and AD-16X / DA-16X / DD-16X / Rosetta converters are written from Apogee's original software and pass Maestro's driver tests, but have not been tried on that hardware yet.

## 0.9.9 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Apogee's older converters and a second Symphony I/O now work the way they did with Apogee's software, on the ThunderBridge and the Symphony 64 PCIe card. It contains everything in 0.9.8. With one Symphony I/O, little changes for you; see "Changes that may affect your setup".

Thanks to the people who reported converters showing only four units, a tone repeating after quitting a DAW on the PCIe card, and input levels that looked reversed.

### Changes that may affect your setup

- **This beta updates the ThunderBridge and PCIe driver (0.11.5, build 131).** After installing, restart the Mac (or reconnect the ThunderBridge or PCIe chassis) so the new driver takes over.
- **Maestro sends each input and output channel's level, trim, Digital Ref and Soft Limit to the Symphony when it connects,** as Apogee's software did. Before, Maestro only showed what it had saved, so after using Apogee's software or switching the unit off and on, a page could show a level the unit was not at. Channels on an 8MicPre set to Mic or Instrument are left as they are.
- **The clock status reads "Ready" or "Clock Mismatch",** Apogee's wording, instead of "Locked" or "Unlocked".
- **The Sample Rate menu comes back sooner after a change:** once the Symphony has locked to the new rate (between 1.5 and 3 seconds) instead of after a fixed 5 seconds.
- **On the PCIe card and the ThunderBridge, audio stops cleanly when your DAW stops.** Before, the card could keep repeating the last fraction of a second it played.

### AD-16X, DA-16X, DD-16X and Rosetta converters

- **Up to four units on each port**, port 1 and, with 64 channels, port 2: eight in all. Maestro lists every unit with its X-Symphony firmware, and warns when one is older than 2.7.
- **The driver now sets the converters up as Apogee's driver did:** it addresses and checks each unit, sets the rate and word clock, lines up their timing after every rate change, and sends them none of the Symphony I/O's own messages.
- **Channels are placed and named as in Apogee's software.** Your DAW sees names such as "A Line 1" and "C Line 1", including the gaps Apogee's software left for some mixes of units (a Rosetta followed by an AD-16X, for example).
- **Input and Output Routing can be changed for converters**, both ways, on both ports. Reset Routing puts back the default layout.
- **Every DAW output now goes straight to its converter output,** as in Apogee's software, so nothing in the Mixer changes what your DAW plays. The Mac's volume keys still control Mixer 1; you hear them when Mixer 1 is routed to an output in Output Routing.
- **Clock Source offers Internal and External (word clock)** for converters, in Maestro and in Audio MIDI Setup.
- **Device Type**, as in Apogee's software, for the units that do not say what they are: choose DD-16X / AD-16X or DA-16X for a unit in Advanced Routing, and Rosetta 800 or Rosetta 200 for a Rosetta.
- **The driver keeps an eye on the units** about once a second and recovers if one drifts out of time, stops answering, or a unit is added or removed.
- **The latency your DAW compensates for** is the converters' own.
- None of this has been tried on real converters yet. If you have them, please send a Diagnostics report (see "Please test" below).

### Two Symphony I/O units (64 channels)

- **The second unit (on port 2) is now set up when 64 channels start,** as Apogee's software did: it follows the first unit's clock through Loop Sync, and its routing and optical format are set. Before, it ran on whatever it had stored.
- **Connect the two units' Loop Sync connectors with BNC cables,** as Apogee's guide shows, and choose the clock source on the first unit.
- **A Unit A / Unit B picker** appears in Maestro when the second unit is set up. Inputs, Outputs, Input Routing and Device Settings show the chosen unit, with its own saved settings and meters.
- **The Mixer and Output Routing include the second unit's channels,** and your DAW sees its channel names for 33-64.
- **The ThunderBridge's port 2 light** is on while port 2 carries audio and flashes when it loses its clock.
- **64 channels comes back by itself** when the second unit is switched on after the Mac, or returns after a problem.
- This has not been tried with two units yet. Reports are welcome.

### 8MicPre

- **Phantom power and gain for the 8MicPre now appear in your DAW over ThunderBridge and PCIe.** The driver was looking for the Mic Pre in the wrong slot, so the controls never appeared.

### Please test

If you have any of these, a Diagnostics report helps a lot: in **App Settings › Diagnostics & Feedback**, turn on **Diagnostics**, switch your units off and on, use them for a few minutes, then press **Stop Diagnostics** and send the report.

- **AD-16X, DA-16X, DD-16X or Rosetta converters,** on port 1, port 2 or both: do all your units appear, with the right names and channels in your DAW, and do routing changes and rate changes work? Please say which units are on which port, in cable order.
- **Two Symphony I/Os at 64 channels:** does the second unit appear, follow the first unit's clock over Loop Sync, and play and record on channels 33-64?
- **An 8MicPre over ThunderBridge or PCIe:** do phantom power and gain appear in your DAW and work?
- **The Symphony 64 PCIe card:** does audio stop cleanly when you stop or quit your DAW?

### What's next

More is on the way in the following betas:

- **Second Symphony I/O:** editing its Input Routing, its headphone and monitor controls, its firmware and serial in Device Settings › Info, and Reset Routing and presets that cover its outputs.
- **8MicPre:** Mic and Instrument settings sent to the unit when Maestro connects, as line levels already are.
- Fixes for whatever the reports above turn up.

### Release notes

- The driver is 0.11.5, build 131.
- Some differences from Apogee's software remain on purpose: a converter that fails Apogee's authenticity check is reported, not refused; channels 33-64 start at 33 after a Symphony I/O on port 1; and editing routing for the second Symphony I/O's inputs is not available yet.

## 0.9.8 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Maestro opens straight away, even when macOS audio is slow. It contains everything in 0.9.7.

### Changes that may affect your setup

- **Maestro's window opens immediately at launch and then connects to your Symphony.** Before, Maestro asked macOS for its audio devices before showing anything, so when macOS audio was slow, as it is for a minute or two after installing any update, Maestro bounced in the Dock and looked stuck. Now the window appears at once, the status reads "Looking for your Symphony…" for a moment, and if macOS audio takes longer than a few seconds it reads "Waiting for macOS audio to respond…" until it connects. Your settings, routing and presets are restored as before.

### Release notes

- The ThunderBridge and PCIe driver is unchanged from 0.9.6 (0.11.4, build 130), so there is no need to reconnect anything after updating.

## 0.9.7 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Reset Routing now matches Apogee's software over ThunderBridge and PCIe. It contains everything in 0.9.6. Over USB nothing changes.

Thanks to the PCIe tester who confirmed audio now works on the Symphony 64 PCIe card, and who asked for this.

### Changes that may affect your setup

- **Over ThunderBridge and PCIe, Reset Routing on the Output Routing page now does what Apogee's software did.** Every software output goes to the matching hardware output, so Line 1/2 plays Software 1/2 directly, and no mixer is routed to an output. Before, Reset put Line 1/2 on Mixer 1. After a reset, the Mixer's Master, Software Return and input monitoring no longer change Line 1/2 until you route a mixer there. Easy to change back: choose Mixer 1 for Line 1/2 in Output Routing (Maestro remembers it), or save your layout as a routing preset and load it after a reset. Maestro's start-up default is unchanged: if you never press Reset, Line 1/2 stays on Mixer 1.

### Release notes

- The ThunderBridge and PCIe driver is unchanged from 0.9.6 (0.11.4, build 130), so there is no need to reconnect anything after updating.

### Known issue

- **Right after installing an update, Maestro can bounce in the Dock for a minute or two before its window opens.** The installer restarts macOS's audio system, and Maestro waits for it at launch. Give it a moment; if it is still bouncing after about five minutes, restart the Mac. A coming beta opens the window straight away and connects once macOS audio is ready.

## 0.9.6 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

The next step for the Symphony 64 PCIe card, and a clearer diagnostics report. It contains everything in 0.9.5. If you use USB or a ThunderBridge, nothing changes for you.

Thanks to the PCIe tester whose diagnostics report showed exactly where audio stopped: 0.9.5 picked the right interrupt on the card, but the card's audio engine never started.

### Changes that may affect your setup

- **This beta updates the ThunderBridge and PCIe driver (0.11.4, build 130).** After installing, restart the Mac (or reconnect the ThunderBridge or PCIe chassis) so the new driver takes over.
- **On the Symphony 64 PCIe card, the driver now starts the card the way Apogee's driver did.** It tells the card it is the only card in the system, turns off the card's internal clock while the Symphony I/O provides the clock, aligns the card with the Symphony after each sample rate change, and starts the card's audio engine again when an app starts playing if it is not already running. Each of these is a step Apogee's driver takes that this driver skipped. On a ThunderBridge nothing changes.
- **On the PCIe card, the Speaker knob should follow the front panel again once audio runs.** The Mac's speaker volume reaches the Symphony with the audio, so it could not while the card's audio engine was stopped. Headphones were not affected.

### What's better

- **Diagnostics reports say more about the PCIe card and the volume controls.** The driver now records whether the card's audio engine started, whether the card reaches the Mac's memory, and the card's error state, and repeats this summary in every report even when the driver started long before. Each snapshot also shows the speaker and headphone levels in Maestro and in macOS, so a volume problem can be checked against both.

## 0.9.5 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

A likely fix for the Symphony 64 PCIe card, a USB reconnect fix, and a new Diagnostics option for sending the developer a report. It contains everything in 0.9.4.

Thanks to the testers with Symphony 64 PCIe cards whose careful reports, and whose check on an Intel Mac with Apogee's software, pointed to the cause.

### Changes that may affect your setup

- **This beta updates the ThunderBridge and PCIe driver (0.11.3, build 129).** After installing, unplug the ThunderBridge or PCIe chassis cable and plug it back in (or restart) so the new driver takes over.
- **On the Symphony 64 PCIe card, the driver now picks the card's interrupt the way Apogee's driver did.** On Apple Silicon a card can only signal the Mac in one particular way, and Apogee's driver looked for it rather than assuming. This is the likely reason the PCIe card was detected and could change sample rate but gave no audio. On a ThunderBridge nothing changes: it picks the same one as before.
- **Over USB, unplugging, replugging or power-cycling the Symphony no longer leaves it silent.** Maestro could reconnect to the old connection, show meters and play nothing until a second replug. It now sets the Symphony up again every time it comes back.

### What's new

- **Diagnostics, for testers on the Beta channel.** Turn it on in App Settings › Diagnostics & Feedback, do what causes the problem, then press Stop Diagnostics. Maestro saves a file to your Desktop and offers to email it privately to the developer, with optional details about your setup and the problem. Nothing is sent until you press Agree and Send, and it is never posted publicly. Help › "When and how should I use diagnostics?" explains when it is useful.

### What's better

- **The Privacy Policy and Terms describe what Maestro sends and when:** update checks, and diagnostics only if you choose to send them.

### Release notes

- The driver's own log is easier to read in a diagnostics report, and it records which interrupt the card uses and whether audio starts. This changes nothing you hear.

## 0.9.4 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Small changes that make it easier to tell which version you are on. It contains everything in 0.9.3.

### What's new

- **About Maestro says whether you are on Stable or Beta.** The version reads, for example, "Version 0.9.4 (Beta)".
- **The copied details include your update channel.** The copy button in About Maestro and in App Settings › About now adds a line such as "Update channel: Beta", so a pasted report shows which channel you follow.

### What's better

- **Over USB, Maestro no longer sends an optical setting to an 8x8 card set to AES.** Apogee's software never sent it to an AES card, and the Symphony ignored it, so nothing you hear changes.

### Release notes

- The ThunderBridge driver is unchanged from 0.9.3, so there is no need to unplug and reconnect the ThunderBridge after updating.

## 0.9.3 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

For people using Apogee's older converters (AD-16X, DA-16X, DD-16X or Rosetta 800) on a ThunderBridge or Symphony 64 PCIe card without a Symphony I/O. It contains everything in 0.9.2. If you have a Symphony I/O, nothing changes for you.

Thanks to the tester with a DA-16X on a ThunderBridge whose report showed that the Mac's volume keys did nothing on their setup.

### Changes that may affect your setup

- **This beta updates the ThunderBridge driver.** After installing, unplug the ThunderBridge cable and plug it back in (or turn the Maestro driver off and on in System Settings, or restart).
- **On converters, the Mac's volume and mute keys now work.** They turn Mixer 1 up and down, from full level to -64 dB, and the mute key silences it. Mixer 1 feeds outputs 1-2 unless you have changed Output Routing; outputs that are routed directly do not follow the keys. The Master fader in the Mixer still works as before and is separate. Apogee's own software did nothing with the volume keys on converters, so this is new. Nothing gets louder: the keys start from the level macOS already shows for the ThunderBridge.

### What's new

- **On converters, the speaker knob now works, in the toolbar and on the Output page.** On the Output page it is now called Volume. The knob, its mute button and the Mac's volume and mute keys are the same control and move together. The headphone controls and the speaker-only controls (Dim, Sum to mono, Analog Out Format and Speaker Select) are greyed out, because these converters have no speaker or headphone outputs; hold the pointer over them to see why.

### Release notes

- A DD-16X gets the new volume keys only if it answers the driver's extended identity question. If it does not, it keeps today's behaviour, because without that answer it cannot be told apart from a Symphony I/O.
- This has not been tried on a real converter yet. If you have one, please tell us whether the keys change the level and whether macOS remembers the level after a restart.
- With a Symphony I/O connected, the speaker knob, headphone knobs and volume keys work exactly as before.

## 0.9.2 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Over USB, the Mixer's Software Return and Master controls now work the way they did in Apogee's Maestro. It contains everything in 0.9.1.

Thanks to Minnietheandroid, whose [testing and report over USB](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/1#issuecomment-6887494993) showed that these controls had no effect, and led to them being rewired.

### Changes that may affect your setup

The first two apply over USB only. Turn your monitors down before the first playback after updating.

- **The Software Return fader and mute now affect only outputs fed from that mixer.** Before, on the "Maestro USB" device, they turned Mac output 1-2 down everywhere, even on an output that did not go through the mixer. If you had Software Return turned down or muted and you listen on an output that is not fed from the mixer in Output Routing, that output will be louder after updating.
- **The Master fader now works.** Over USB it was ignored. If a Master fader in the Mixer is not at 0 dB, outputs fed from that mixer change level to match it after updating.
- **The link buttons on Software Return and Master are gone.** Linking and unlinking was something we added ourselves. We assumed that two fader handles meant left and right could be set separately, and that was wrong: in Apogee's Maestro each of these is one stereo fader whose two handles always move together, and the Symphony's own mixer, used over USB, has no separate left and right level at all. This goes back to the original behaviour, over USB and ThunderBridge. If you had left and right set to different levels, both are set once, on the first launch after updating, to the lower of the two, so nothing gets louder. The faders show that level and move as normal from then on.

### What's fixed

- **Software Return fader, mute and solo, and the Master fader, now work over USB.** They did nothing when your DAW played through "Symphony I/O : USB Audio", and Master and Software Return solo did nothing on either device. They are now done by the Symphony's own mixer, so they work whichever of the two devices your DAW uses.
- **Your Master and Software Return settings are put back when the Symphony reconnects** or is turned off and on, for both mixers.
- **A sample rate choice is no longer ignored now and then.** The first time you went back to the rate Maestro started at, the choice showed for a moment and then jumped back without reaching the Symphony. Separately, a choice made while the Symphony was still switching could be dropped, so the Sample Rate menu is now greyed out for about five seconds after a change, until the Symphony has finished switching. Both apply over USB and ThunderBridge.

### Release notes

- The ThunderBridge driver is unchanged from 0.9.1. Over ThunderBridge the only changes are that Software Return and Master can no longer be unlinked, and the Sample Rate menu's short wait.
- Software Return pan still needs the "Maestro USB" device.
- If Maestro is not running when the Symphony is turned off and on, the Symphony's mixer stays at its own defaults (0 dB, not muted) until Maestro next connects.

## 0.9.1 (beta)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

The first beta, for people helping to test two Symphony I/O units on one ThunderBridge (64 channels), or a Symphony I/O on a Symphony 64 PCIe card. It contains everything in 0.8.40. Betas may have bugs; if you rely on your setup, stay on Stable.

### Changes that may affect your setup

- **This beta updates the ThunderBridge driver.** After installing, unplug the ThunderBridge cable and plug it back in (or turn the Maestro driver off and on in System Settings, or restart). Until then the old driver keeps running and Maestro shows a banner.
- **The ThunderBridge now has a Source choice** in Audio MIDI Setup and the macOS Sound menu: "Symphony I/O: ThunderBridge" (the usual 32 channels) and "Symphony I/O: ThunderBridge 64". Leave it on the first unless you have two units. Your DAW keeps the same device either way.

### New

- **64 channels with two Symphony I/O units.** Connect the second unit to ThunderBridge port 2, then choose 64 channels (two units) under Ports in Device Settings › Connection, or pick "Symphony I/O: ThunderBridge 64" as the Source. Channels 33-64 are the unit on port 2. If no second unit is found, the driver stays at 32 channels and Device Settings › Connection says why. This has not yet been confirmed on real hardware.
- **A Symphony I/O on a Symphony 64 PCIe card should now be recognised (experimental).** With the PCIe card in a Thunderbolt chassis, Maestro showed the Symphony I/O as an "Apogee DD-16X" and none of Maestro's settings reached it. It should now appear as a Symphony I/O with its option cards. This has not yet been confirmed on real hardware.

### For testers

- Please report whether 64 channels work with two units, and whether 32 channels still work as before with one.
- If you use the Symphony 64 PCIe card: please report whether Device Settings › Info now lists your option cards, whether Maestro's controls work, and whether audio plays and records. If it still shows a different unit, press Copy next to Device Settings › Info and send the text.
- If you have one of the 64-channel test builds (9004-9006), install this package by hand once. When Maestro next checks for updates it sets the update channel to Beta, and you keep getting betas.
- To leave the beta, choose Stable under Update channel in App Settings › Updates; Maestro offers to reinstall the latest stable version.

## 0.8.40

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Every option card now behaves the way it did in Apogee's original Maestro: the optical format, the S/PDIF coax settings, the clock choices and the channel names.

### Changes that may affect your setup

These work differently from 0.8.39. Most match Apogee's original; check them after updating.

- **This release updates the ThunderBridge driver.** After installing, unplug the ThunderBridge cable and plug it back in (or turn the Maestro driver off and on in System Settings, or restart). Until then the old driver keeps running and Maestro shows a banner.
- **Input routing choices saved over ThunderBridge are cleared once.** The Symphony goes back to its default layout (each card's inputs in order). Choose them again on Input Routing; from now on they are kept and put back after reconnecting. Choices made over USB in 32-channel mode are cleared too.
- **2x6 card in slot 1 with a second card (ThunderBridge only):** the second card's inputs move from Mac inputs 17-32 to 13-28, as in the original. Check your DAW's input assignments.
- **Channel names in your DAW change over ThunderBridge.** Inputs and outputs now have names ("A Line 1", "A ADAT 3", "A N.A."...) instead of plain numbers. The channels themselves don't move.
- **Clock Source over ThunderBridge:** "Loop Sync" and the "IO Board 1" / "IO Board 2" entries are gone; each card's own inputs are listed instead. If you used one of those, choose the clock source again.
- **Headphones following an output of the slot 2 card** now play that output over ThunderBridge. Before, they played the matching output of the slot 1 card.
- **Reset Routing over ThunderBridge** puts back the layout the driver actually uses. With two 8x8 cards, or with slot 1 empty, this differs from what earlier versions wrote.
- **The Peripheral Prefix letter is now stored in the Symphony,** as the original did, and is written to it when Maestro connects.
- **Optical format and S/PDIF coax settings are now restored when the Symphony connects** (USB and ThunderBridge). Before, the Symphony started from ADAT and the defaults after every power cycle.

### New

- **Update channel: Stable or Beta.** Device Settings › Preferences has a new Update channel setting. Stable is the default and is what most people should use: nothing changes unless you choose Beta. Beta offers versions that are still being tested; they may have bugs and can replace the ThunderBridge driver. Switching back to Stable offers to download and reinstall the latest stable version.
- **Maestro reopens after an update is installed.**
- **An older Maestro package can be installed over a newer one.** From this version on, the installer replaces the app instead of leaving the newer one in place.

### What's fixed

- **S/PDIF settings for the card in slot 2 now take effect.** "SPDIF Coax 3-4 Replaces" and "SPDIF Coax 3-4 Mirrors" were sent in a form the Symphony ignores, and the Mirrors menu was not sent at all. Both now work, over USB and ThunderBridge.
- **S/PDIF settings show what the Symphony is set to over ThunderBridge.** The Replaces and Mirrors menus used to go back to their defaults whenever you left the tab.
- **Your optical format and S/PDIF settings are kept when the Symphony is turned off and on.** They used to go back to ADAT and the defaults. Maestro and the USB helper now put them back when the Symphony connects, as the original did. They go back only onto the card they were chosen for, so a card you swap in starts from its defaults.
- **Presets keep the optical format and S/PDIF settings of both cards.** They used to keep the first card's only.
- **Input Routing over ThunderBridge shows what the Symphony actually records.** The page drew the USB layout (all Line inputs first), but the ThunderBridge driver sends each card's inputs in order: Mac inputs 1-16 from the card in slot 1, 17-32 from slot 2. The page now shows that, and Reset Routing puts that layout back.
- **With a 2x6 card in slot 1, the card in slot 2 now starts at Mac input 13 over ThunderBridge,** right after the 2x6's 12 inputs, as in the original. It used to start at 17, leaving Mac inputs 13-16 empty. Every other setup keeps slot 2 on Mac inputs 17-32. This needs the driver in this release. If you record from a slot 2 card behind a 2x6, check your DAW's input assignments after updating.
- **Saved input routing choices are now put back when the Symphony reconnects** over ThunderBridge, including after the driver recovers the link. Until now the page kept showing your choices while the Symphony had gone back to the default.
- **Input routing choices saved by earlier versions are cleared once over ThunderBridge.** They were made on a page that showed the wrong layout, and the Symphony had not been using them since it last reconnected. Putting them back now could move your inputs without warning, so the first ThunderBridge connection after updating forgets them and the Symphony keeps its default layout. Choose them again on Input Routing if you want them; from now on they are kept. If you used Input Routing over USB in 32-channel mode, those choices are shared with ThunderBridge and are cleared too.
- **The software inputs on Input Routing are named after what is routed to them,** as in the original: "A SPDIF Opt 1/2" for a pair fed from the optical input, "N.A." for a pair with nothing behind it. They used to read "A Line" for every row.
- **Output Routing over ThunderBridge shows where each Mac output actually plays.** The driver sends Mac outputs 1-16 to the card in slot 1 and 17-32 to the card in slot 2, in order, but the page drew the USB layout, with every Line output first. With two cards that both have Line outputs, such as two 8x8 cards, Mac outputs 9-10 were labelled as slot 2's Line 9/10 while they played on slot 1's digital outputs. With slot 1 empty, the slot 2 card's outputs were labelled as Mac outputs 1-16 while they played on 17-32. The software rows are now named after the outputs they reach, the default the page shows matches what plays, and Reset Routing over ThunderBridge puts that default back. Saved routing choices are not changed. If you used Reset Routing over ThunderBridge with two such cards, or with slot 1 empty, the outputs keep that older layout until the driver restarts (for example when you restart the Mac); press Reset Routing again to get the default that matches the page.
- **"SPDIF Opt 1/2" fits on its Input and Output tab strip** instead of being cut short.
- **Input meters over ThunderBridge show the right channel.** Each strip used to read the meter at its position on the page, so with an 8x8 in slot 1 the slot 2 card's strips showed slot 1's digital inputs and the Mixer's digital strips showed the slot 2 card. Each strip now reads the input it belongs to, including after you change Input Routing, and the Input tab's digital strips move over ThunderBridge.
- **Device Info names the driver build that is actually running the ThunderBridge.** After a driver update macOS can keep the old driver on the card while it already lists the new one as active. Device Info used to show the new build. It now asks the running driver for its build. Drivers from before this release cannot answer, so they are reported as "a build before 123".
- **A driver update that macOS has not finished is now called that.** When the new driver is installed and enabled but the old one is still running the ThunderBridge, Maestro used to say the old copy was "finishing cleanup", or show nothing. It now shows a banner at the top of the window until the new driver is running. The banner has one instruction: "Unplug the ThunderBridge cable and plug it back in" (audio stops for a few seconds). A smaller line lists the other ways: turn the Maestro driver off and on in System Settings, or restart your Mac. An Open Driver Settings link opens that page. Device Info keeps the detail, including which driver build is still running.
- **Headphones set to follow an output of the card in slot 2 now play that output over ThunderBridge.** They played the matching output of the card in slot 1 instead (for example, slot 2's Line 1-2 played what goes to slot 1's Line 1-2). USB was not affected.

### What's better

- **Channel names follow the optical format and sample rate.** In the Mixer, the Input and Output tabs and both routing pages, optical channels are named ADAT at 44.1 and 48 kHz, SMUX at 88.2 and 96 kHz, and "N.A." where the optical ports carry nothing (at 176.4 and 192 kHz, or beyond the first pair in S/PDIF format, where they show SPDIF Opt). A pair replaced by the coax input is named "SPDIF Cx". The names change as soon as you change the rate or format.
- **Clock Source over ThunderBridge lists each card's own inputs,** as the original did: the S/PDIF coax input, then AES pairs or the optical input. An 8x8 Optical card shows "ADAT 1-8" (or SMUX, SPDIF Opt), an A16 IP or 16x16 card shows its coax input, an A16 OP its coax and optical inputs, and an empty or Mic Pre slot shows nothing. A second AES card continues the AES numbering (9-10 to 15-16). Loop Sync is no longer listed; the original offered it only in Pro Tools HD mode.
- **Menu names as in the original:** optical pairs are "Optical 1-2" in the S/PDIF and headphone menus, the input menu is "SPDIF Coax Replaces", and the optical format choices are "ADAT/SMUX" and "SPDIF".
- **Audio apps see channel names over ThunderBridge.** The driver now names each input and output channel ("A Line 1", "A ADAT 3", "A SPDIF Cx 1"...) for Audio MIDI Setup and DAWs, following the same rules. Each Mac output is named after the output it plays through by default: Mac outputs 1-16 after the card in slot 1, 17-32 after the card in slot 2, so with an 8x8 set to S/PDIF in slot 1 and an A16 IP in slot 2 they read "A Line 1" to "A Line 8", "A SPDIF Opt 1" and "2", "A N.A." for 11-16, then "A ADAT 9" to "A ADAT 24". The names on the Output Routing page are the same. The letter in front is the Peripheral Prefix from Device Settings, which Maestro now stores in the Symphony, as the original did.
- **Channels that carry nothing are greyed out.** "N.A." strips, routing columns and mixer names stay where they are, as in the original, but are faded.
- **The ThunderBridge driver no longer sends an optical format to an AES card.** An AES card has no optical format to set, and Apogee's software never sent one.

### Release notes

- This release includes a new ThunderBridge driver (0.10.17, build 123) carrying the driver changes above: input and output channel names with the prefix letter, names that follow the sample rate, no optical format for an AES card, keeping your settings after a link recovery, and Device Info's driver build report.
- Mac outputs keep fixed names based on their position, on purpose. They do not change when you re-route an output on Output Routing or send it through the mixer. The original renamed each output after the hardware it reached, so an output feeding the mixer read "N.A.". The user guide explains channel names.
- The USB helper changes with this release.

## 0.8.39 (build 1035)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Fixes for people using the AES port on an 8x8 card, following a user report.

### What's better

- **AES outputs are called AES.** On the Output Routing page, the software outputs that go to an 8x8 card's AES port were labelled "ADAT". They now follow the card.
- **The 8x8 AES/OPT card is named correctly.** System Setup > Device Info now shows "8x8 AES/OPT" for the combined AES and optical card, whichever way its DIG I/O button is set.
- **No optical format setting for an AES card.** With the card's DIG I/O button on AES, its digital channels use the AES connector, so Device Settings no longer offers an optical format for it. This matches Apogee's original Maestro.
- **Clock Source over USB offers Internal only,** as Apogee's software did. Over USB the Symphony runs on its own clock; the other choices did nothing. Over ThunderBridge all clock sources are still offered.

### Using the AES port on an 8x8 card

The 8x8 AES/OPT card sends its 8 digital channels to either the AES connector or the optical ports, chosen with the **DIG I/O** button on the card. After pressing it, turn the Symphony off and on again. Over USB the Symphony is the clock master, so set your AES device to follow the clock on its AES input.

### Release notes

- App-only update. The ThunderBridge driver is unchanged (build 121).
- Quit your audio apps before installing. The installer restarts macOS's audio system, which interrupts audio for a few seconds.

## 0.8.38 (build 1034)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

Three small changes from user feedback, each matching Apogee's original Maestro.

### What's better

- **The Mixer remembers which mix you were on.** It used to go back to Mix 1 every time you left the Mixer tab, which made it easy to adjust the wrong mix. It now returns to the mix you were using, and the button for that mix is filled in so you can see at a glance which one is showing. A fresh launch still starts on Mix 1.
- **The polarity button shows the Ø symbol** on Mic Pre channels, as it did in the original.
- **The Analog Level menu is in the original order:** +4 dBu, -10 dBV, then Variable. Only the order changed; each choice does exactly what it did before.

### Release notes

- Nothing changes in what Maestro sends to your Symphony. The ThunderBridge driver is unchanged (build 121), so there is no driver swap if you already have 0.8.36 or 0.8.37.
- Quit your audio apps before installing. The installer restarts macOS's audio system, which interrupts audio for a few seconds.

## 0.8.37 (build 1033)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

### Fixed

- **No sound through "Symphony I/O : Maestro USB" after updating to 0.8.36.** The 0.8.36 installer skipped a restart of macOS's audio system that the USB audio path depends on. If you updated to 0.8.36 and have no sound through Maestro USB, installing 0.8.37 fixes it; restarting your Mac also does.

### Release notes

- If you are on 0.8.36, quit your audio apps before installing. The installer restarts macOS's audio system again, which interrupts audio for a few seconds. With a ThunderBridge connected it can occasionally take a minute or two to come back.
- The ThunderBridge driver is unchanged from 0.8.36 (build 121).

## 0.8.36 (build 1032)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

### What's new (experimental)

Both of these are written from Apogee's original source for hardware we do not own. We could not try them on the real thing, so testing and feedback are very welcome.

- **Symphony 64 PCIe card.** If you use the original Symphony 64 PCIe card in a Thunderbolt chassis, Maestro's driver now recognises it. Earlier versions contained support for the card but never actually connected to it, so it was not detected.
- **AD-16X, DA-16X, DD-16X and Rosetta 800 converters.** When the unit on the cable is not a Symphony I/O, the driver now asks it what it is, the way Apogee's software did, and does the same for up to four units chained together (an AD-16X and a DA-16X, for example). If they answer, Maestro adds up their inputs and outputs, shows that many channels, and names the units under System Setup > Device Info. If they do not answer, Maestro shows the generic 32-channel layout as before.
- **Device Info says what is connected.** The Connection row names the Symphony 64 PCIe card when that is what you are using, and a converter is described as a converter instead of as a Symphony with missing cards.

### What's better

- **Direct output routing is really direct (ThunderBridge).** With Software 1-2 routed to your main outputs, the Mixer's Master and Software Return faders still changed the level, because that route was quietly passing through Mixer 1. A software output now goes straight to the outputs, as it did with Apogee's software. Your main outputs default to Mixer 1, so Software Return, Master and input monitoring keep working out of the box, and Output Routing now shows that. If you had saved Software 1-2 on your main outputs, Maestro relabels it as Mixer 1 once, so nothing changes in what you hear. Choose Software 1-2 for those outputs when you want the mixer out of the path.
- **The front panel knob is followed over ThunderBridge too.** Turning the volume knob on the Symphony, or muting from the front panel, now updates Maestro over ThunderBridge as it does over USB. This also fixes a fault that had stopped Maestro reading anything back from the Symphony over ThunderBridge.

### Known limits with converters

- Maestro's pages are still laid out for a Symphony I/O. With a converter you will see controls that do nothing (per-channel input settings, the speaker and headphone knobs, most of Device Settings and System Setup), and the routing pages use generic channel names. We will tidy these once we hear from people using them.
- A Symphony I/O and converters on the same cable are not supported together.

### How to send feedback

Choose Maestro > About Maestro and click the copy button next to the version number. Paste that into your message. If you can, add screenshots of the Input, Output Routing and System Setup pages, and tell us which units you have, in what order they are cabled, and which inputs and outputs actually pass audio. See "Does Maestro work with AD-16X, DA-16X or Rosetta converters?" in Help.

### Release notes

- Version 0.8.35 was not released by itself. Everything listed under 0.8.35 below is part of this update.
- **This update replaces the ThunderBridge driver** (now build 121). macOS swaps the driver when you install. Close your audio apps first, and if Maestro asks, disconnect and reconnect the ThunderBridge.
- If you use a Symphony I/O over ThunderBridge, nothing should change for you. The new question is only asked when the connected unit does not answer as a Symphony I/O.
- USB is not affected by the driver change.
- Quit your audio apps before installing. The installer restarts macOS's audio system, and with a ThunderBridge connected that can take a minute or two, during which audio apps may freeze and Maestro may not open. It recovers by itself.

## 0.8.35 (build 1031)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

### What's better

- **Your settings stay put.** Maestro used to forget some settings when you switched tabs or reopened the app, even though the Symphony itself still had them. It now remembers them on your Mac and sets them on the Symphony again each time it connects, which is how Apogee's original software worked. They survive switching tabs, quitting Maestro, and turning the Symphony off and on. This covers the speaker mode, speaker set, dim and mono on the Output tab; dim, mono and source for each headphone; the front panel meter sources; Peak Hold and Over Hold; and the peripheral prefix.
- **The knobs on the Symphony and the knobs in Maestro now agree (USB).** Turn the volume knob on the front of the Symphony and the speaker or headphone level in Maestro moves with it. Mute and unmute from the front panel show up in Maestro too. After you stop turning the speaker knob, your Mac's volume slider catches up. Clearing the meters on the front panel clears them in Maestro as well.
- **Headphone knobs match the Symphony.** The headphone knobs in Maestro went much lower than the Symphony can, so the Symphony's quietest setting sat in the middle of the knob. They now cover the same range, 0 to -64 dB.
- **No more clicking after turning the Symphony off and on (USB).** If you power-cycled the Symphony while Maestro was open, playback could come back with a digital clicking sound that only went away when you unplugged and replugged the USB cable. Maestro was talking to the Symphony while it was still starting up. It now waits until the Symphony is ready.
- **Clock Source shows what is in use.** In System Setup, the Clock Source menu used to snap back to Internal when you returned to the tab, even though the Symphony was still using the source you chose.
- **You can close the window.** File > Close Window (Command-W) now works. Closing the window does not quit Maestro: it keeps looking after the Symphony in the background, and clicking its Dock icon brings the window back. Use Quit to stop it.
- **Peak Hold and Over Hold show the Symphony's real setting (USB)** instead of the last thing Maestro sent.
- **Outputs no longer vanish with AD-16X and DA-16X converters.** With one of these connected through a ThunderBridge, Maestro could show every fader the first time and then none at all from then on. It now keeps showing the full set of channels.

- **Help has two new answers** near the end of Common questions: Maestro works with one Symphony I/O at a time, and what to expect with AD-16X, DA-16X and Rosetta converters.

### Good to know

- Maestro only remembers a setting once you have changed it in Maestro. Until then it shows the default.
- Volume, mute, headphone levels and Clock Source are never changed by Maestro when it connects, because you may have set them on the Symphony itself.

### Release notes

- The ThunderBridge driver is unchanged (build 119), so macOS will not ask you to approve it again.
- Installing briefly interrupts audio while the USB audio helper is replaced.

## 0.8.34 (build 1030)

If you find this useful and you’re motivated to support it, please consider making a donation to the [SF-Marin Food Bank ↗](https://www.sfmfoodbank.org/).

### Fixed

- USB Device Settings now reads and writes the optical format for output-capable cards, so Card 2 correctly shows ADAT/SMUX and S/PDIF when using the 16 Analog In / 16 Digital Out configuration.
- USB optical-format changes now wait for a confirmed hardware readback, preventing the picker from reverting or showing a stale selection immediately after a change.

### Release notes

- This is the first release prepared and built from the source code shared in this public repository.
- This release keeps the existing 0.8.x version continuity and ThunderBridge driver build 119.
- The packaged installer is the recommended installation path. Building from source requires Apple DriverKit entitlements and private signing credentials; see [`docs/BUILDING.md`](docs/BUILDING.md).
- Sparkle update signing remains controlled by the project maintainer. The public source does not include the private signing key.

