# Maestro user guide

Maestro is an independently maintained app and driver package for the original Apogee Symphony I/O MK I. Use the prebuilt signed and notarized installer unless you intend to develop or maintain the software.

## Install and connect

Use an Apple Silicon Mac running macOS 26 or later. Quit audio applications before installing: the installer replaces Maestro, stops its USB helper and, when USB support is selected, restarts the system audio service. Save your work first.

The required component installs Maestro and its embedded ThunderBridge extension. The optional USB component installs the Maestro USB audio device and its background hardware-control service. Keep USB support selected if you use that connection. On ThunderBridge and PCIe, a second **Maestro** process runs in the background while you are logged in. While the Maestro app is closed it puts back on the Symphony I/O what Maestro puts back when it opens (your saved routing, both mixers and the device settings Maestro keeps, phantom power and Mic Pre gain included), after a Mac restart, a driver update, or when the Symphony is switched off and on. It only ever turns levels down, never up, may mute but never unmutes, never changes the Mac's volume or sample rate, changes the Mac's sound output only to switch it back to the Symphony after Maestro itself moved the sound to the Mac's speakers when the Symphony was unplugged, and leaves the Symphony alone while the app is open. A level or mute you change while Maestro is closed, with the volume keys, in Sound settings or with the front-panel knob, stays where you put it when Maestro opens, unless the Symphony was switched off and on, or its driver restarted, since Maestro last had it. With two units at 64 channels it does this only for the two units Maestro last set up at 64 channels, each on the same port as then (Maestro knows each by its hardware ID), once they look the same for a few seconds; open Maestro once with both units connected so it knows them. When one unit is switched off and on, it puts back that unit's Input Routing and settings, and the driver keeps Output Routing and the mixers. With any other unit on either port, or the units swapped, it changes nothing, and with two units a level you change while Maestro is closed is not kept. With Apogee converters it changes nothing. You can switch it off in System Settings › General › Login Items & Extensions; the uninstaller removes it. If the installer reports conflicting original Apogee drivers, follow its removal instructions before retrying (see [Removing Apogee's original drivers](#removing-apogees-original-drivers)).

Open Maestro from Applications after installation. With a ThunderBridge connected, follow the system-extension approval prompt. Keep System Integrity Protection enabled; the distributed installer is intended for normal macOS security settings.

The Symphony front-panel mode selects the active transport: Symphony mode for ThunderBridge, or a USB mode for USB. In macOS Sound settings or your audio application's device settings, select the appropriate Symphony device. For the provided USB path use **Symphony I/O : Maestro USB**. USB supports 16 channels each way; ThunderBridge and PCIe support 32, or 64 with two Symphony I/Os. Supported sample rates depend on the connection and hardware configuration.

If the Symphony isn't found over USB after a Mac restart but appears once you switch it off and on, the Mac didn't detect it during the restart; Maestro can't see a unit macOS hasn't detected. Some Macs, Mac minis in particular, do this with other audio interfaces too. A powered USB hub, a different USB port, or a cable without adapters usually stops it.

## Find the controls

- **Input:** channel reference levels, trims and available input options. A compatible microphone-preamp module adds its corresponding controls.
- **Output:** output reference levels, trims and monitor controls.
  - **Trims can be typed.** Press **Show Trims** on the Input or Output tab, click the trim value under a channel's trim fader, type the value and press Return. Tab applies it and moves to the next channel's trim, Shift-Tab to the previous one, and Esc leaves it unchanged. A value outside the fader's range is set to the nearest value the fader allows. The box beside the trim value shows the meter level to a tenth of a dB, for calibrating against a tone.
- **Mixer:** hardware monitoring mixes. Input strips have level, pan, mute and solo; Software Return has a stereo fader, mute and solo. The value under each fader can be typed in the same way as a trim, and Tab moves along the strips to Software Return and Master.
  - **By default no mixer feeds an output.** Every hardware output plays the matching software output directly (1-2 → Line 1/2 and so on), so you hear your Mac's audio directly and your inputs only through your DAW, and the Mixer page does nothing until you route a mixer to an output.
  - **The Mixer only changes outputs that are fed from a mixer.** In Output Routing, route Mixer 1 or Mixer 2 to an output and that mixer's controls apply to it: your Mac's audio arrives through Software Return, and Master sets the level.
  - **You hear an input directly through the Symphony only when its strip is unmuted in a mixer that feeds an output in Output Routing.** There is no other setting for it.
  - **Mixer 1 and Mixer 2 are separate.** A control on Mixer 2 changes only outputs fed from Mixer 2.
  - **Over USB,** Software Return mute behaves slightly differently with "Symphony I/O : Maestro USB" and "Symphony I/O : USB Audio". Maestro's Help has the details under "The Mixer over USB".
- **Input Routing and Output Routing:** map available hardware and software channels. Verify routing at a low monitoring level before use.
  - **Reset Routing** puts the page you are on back to its default, after asking: each software input records the matching hardware input, and each software output goes to the matching hardware output.
  - **Presets:** the preset button at the right of each routing page saves only that page's routing, and each page keeps its own list. The **Presets** menu saves the whole unit (mixer, routing, inputs, outputs and names) under a name; **Manage Presets…** shows them in Finder. **File › Save** and **Save As** save the whole unit to a setup file you choose, and **File › Open Preset** opens one. **Open the most recent setup file at launch** in App Settings reopens the last one you saved or opened.
  - **Presets with converters:** all of these also work with an AD-16X, DA-16X, DD-16X or Rosetta. The Presets menu and setup files then hold the converters' routing both ways, both mixers, the channel names and the meter hold times. They open only with the same converters: the same units in the same order, with the same Device Type and the same 32 or 64 channel setting. The clock, the Device Type and the number of channels stay as they are. With converters on port 2 behind a Symphony I/O, the file holds both; if the converters are different when you open it, Maestro loads the Symphony I/O's part and says it skipped the converters.
  - **Identify** (Output Routing) lights every front-panel light on the Symphony I/O so you can find it; click again to turn them off. Quitting Maestro also turns them off. With two units there is one button for each.
- **Device Settings:** the Symphony I/O itself, in the sections **Clock** (sample rate, clock source, Loop Sync, Word Clock Output), **Connection** (device name and connection, the 32 or 64 channel **Ports** choice, Rescan), **VBus** (on ThunderBridge and PCIe: the number of VBus channels, and which device channels they are), **Volume Keys** (see below), **Front Panel** (meter banks, Peak Hold, Over Hold, and over USB **Follow the front panel while Maestro is closed**), **Cards** (Optical Format, Insert Labels with an 8MicPre), **Naming** (Peripheral Prefix) and **Info** (Audio Interface Mode, firmware, cards, the ThunderBridge driver extension).
  - **Volume Keys › Audio Output** chooses what the Mac's volume and mute keys control: **Speaker** (the default), **Headphone 1** or **Headphone 2**, as in Apogee's software. The choice is kept for each Symphony I/O; on ThunderBridge and PCIe it takes effect when Maestro opens (after a restart, until then, the keys control the speaker, or Headphone 1 if the outputs are set to Line), and turning up or unmuting waits about five seconds after the Mac starts or wakes, the Symphony reconnects, the Ports setting or the VBus size changes, or macOS restarts its audio (turning down and muting work at once). Setting Analog Out Format to Line on the Output page changes Audio Output to **Headphone 1**, as in Apogee's software. When you leave Line it goes back to the output it was on before, unless you chose another Audio Output yourself in the meantime. With **Speaker (0ch)** chosen in Line mode the volume keys do not change a level (the mute key still mutes the speaker output). A unit without an analog output card offers the headphones only. With two units at 64 channels, **Peripheral** chooses the unit first. With converters only, the choices are **Mixer 1 level** (the keys turn Mixer 1 down and up, heard on outputs fed from Mixer 1) and **None**; that level control is our addition, Apogee's software had none for converters.
- **App Settings:** Maestro itself, in the sections **General** (appearance, tooltips, meter zone coloring, scroll positions), **When a Device Connects**, **Updates**, **Diagnostics**, **Feedback & Support** and **About** (the Maestro and macOS versions).

Controls depend on installed modules and the selected transport. The app's built-in Help provides contextual guidance. A **Simulated** or **no hardware** indicator means the view represents a simulated configuration, not confirmation of connected hardware operation.

## Meters

How soon a meter reacts depends on how Maestro gets the level:

- **Maestro USB:** the sound from your Mac passes through Maestro on its way to the Symphony, so Maestro can measure it directly. **Software Return** and **Master** on the Mixer page show it about 60 times a second.
- **USB Audio:** macOS sends the sound straight to the Symphony, so Maestro never sees it and has to ask the Symphony for the levels. That is 10 to 15 times a second for **Software Return** and **Master**.
- **Inputs and the Output page, over either USB connection:** these are measured inside the Symphony, so Maestro has to ask for them too, up to 20 times a second.
- **PCIe and ThunderBridge:** on the Mixer page, the card sends its levels to the Mac by itself, about 40 times a second with the current driver.

Requests over USB share the connection with your audio. In an early beta that asked more often, Maestro USB audio cut out. We fixed several things at once, so we can't say that this alone caused it, but Maestro now asks no more than about 20 times a second.

To change how fast the bars fall, choose **View › Meter Fall Speed**. It applies to every connection. **Fast**, the default, falls 80 dB a second, which is closer to the Symphony's front panel. **Medium** falls 60. **Slow** falls 40, as in Apogee's app. This changes only how the bars fall, not how soon they rise.

## Channel names

Optical channels are named after the card's optical format and the sample rate:

- **ADAT** at 44.1 and 48 kHz.
- **SMUX** at 88.2 and 96 kHz.
- **SPDIF Opt** when the optical format is set to S/PDIF.
- **N.A.** when a channel carries nothing at the current setting, for example optical channels at 176.4 and 192 kHz, or past the first pair in S/PDIF format.
- **SPDIF Cx** for an input pair that SPDIF Coax Replaces has handed to the coax input.

N.A. channels stay in place but are faded, as in Apogee's original Maestro.

Every name starts with the unit's peripheral prefix letter, set in Device Settings › Naming ("A Line 1"). The letter is stored in the Symphony. With one Symphony I/O (or one converter), you can show the names without it in Input and Output Routing ("Line 1/2"): turn on **Hide the prefix letter in Input and Output Routing** in App Settings › General. Only Maestro's display changes: the Symphony keeps the letter, and your DAW and macOS still show it. With two Symphony I/Os, or more than one converter, the setting does nothing and the letters stay, because they tell the units apart.

Over ThunderBridge and PCIe, as over USB, Mac channels are in Apogee's order by default: every analog input of the card in slot 1, then of the card in slot 2, then slot 1's digital inputs (AES, then optical), then slot 2's. With an 8x8 with ADAT in slot 1 and an A16 in slot 2, Mac inputs 1-24 are Line 1-24 and 25-32 are ADAT 1-8. Each Mac input is named after what feeds it, so a change on Input Routing renames it.

Mac outputs follow the same order: every analog output of both cards first, then the digital ones, unless you route them elsewhere. Mac outputs keep fixed names based on their position in that order: each is named after the output at the same place ("A Line 1", "A ADAT 1"), or "N.A." where nothing is there, and the name does not change when you re-route it. This differs from the original, which renamed each output after the hardware it reached: an output that fed the mixer rather than a hardware output read "N.A.".

ThunderBridge drivers before build 150 (Maestro 0.9.24 and earlier) laid the channels out card by card: all of slot 1's channels, then slot 2's, with Mac outputs 17-32 on slot 2. The first time Maestro finds the newer driver on a setup whose channels moved, it puts the routing whose channels moved back to its defaults once, on ThunderBridge and USB: Input Routing if the inputs moved, Output Routing (including routes from the mixers and speaker sets) if the outputs moved. With an 8x8 in slot 1 and an A16 in slot 2 only the inputs move, so only Input Routing is reset. A message says what moved and what was reset, and a note stays on the Routing pages until you dismiss it. Routing presets saved before then are marked "(old channel order)" and cannot be applied where their channels moved: delete them, or set the routing again and save them again. Setup files saved before then restore everything except their routing.

The optical format, the S/PDIF settings, the prefix letter and your routing choices are kept when the Symphony is turned off and on.

## Two units (64 channels)

This section is about ThunderBridge. For two units in Pro Tools HD or Standalone mode, see [Pro Tools HD and Standalone modes](#pro-tools-hd-and-standalone-modes).

This is a test build; two units have not been tried on hardware yet. Connect the first Symphony I/O to ThunderBridge port 1 and the second unit to port 2.

Audio MIDI Setup shows a **Source** menu for the ThunderBridge, on the Input and Output tabs, with two entries: **Symphony I/O: ThunderBridge** (32 channels, the default) and **Symphony I/O: ThunderBridge 64** (64 channels; 33-64 are the unit on port 2). The macOS Sound menu in the menu bar shows the selected entry's name in place of the device name, which is why the default entry reads like the device name. Apogee's software called these "Port 1: 32ch" and "Port 1-2: 64ch".

In Maestro the same setting is **Ports** in Device Settings › Connection, with the choices **32 channels** and **64 channels (two units)**. If no second unit is found on port 2, 64 channels is refused, the device stays at 32 and Device Settings › Connection says why.

The Input and Output pages show both Symphony I/Os, each with its own panel, strips and controls. See [Several units on the Input and Output pages](#several-units-on-the-input-and-output-pages) for how to fold and stack them. **Show Trims** covers both units; **Reset Trims** and **Reset Defaults** ask which one. Input Routing and Device Settings show one unit at a time, chosen with the **Unit A / Unit B** switch at the top.

## Several units on the Input and Output pages

With two Symphony I/Os, a Symphony I/O and converters, or two or more converters, these pages can show just the units you are working with:

- Click the triangle beside a unit's name to fold it away. It still shows small meters and, unless it is a converter behind a Symphony I/O, an **Over** warning if a channel clips. Option-click folds or unfolds every unit on the page. Shift-click does it for every unit from the last one you clicked to this one. Command-click shows only that unit and folds the others; do it again to show them all. From the keyboard, ⌥⌘1, ⌥⌘2 and so on fold or unfold the first unit, the second and so on, and ⌥⌘0 all of them.
- Choose **Side by Side** or **Stacked** above the strips, or press ⌥⌘L. Stacked puts each unit on its own row, and its name stays in view as you scroll sideways.

This changes only what the two pages show. Audio, routing and channel numbers stay the same, and Maestro remembers your choice.

## Pro Tools HD and Standalone modes

Verified with one Symphony I/O, an HD Native card and Pro Tools Ultimate 2023.12. Set the mode on the Symphony's front panel (push and hold the right encoder, choose the mode, push again; the Symphony restarts). See Apogee's [Audio Interface Mode (AIM)](https://knowledge.apogeedigital.com/symphony-i/o-audio-interface-mode-aim).

In **Pro Tools HD** mode the audio goes over the PC-32 (DigiLink) cable to an Avid HDX, HD Native or HD Core/Accel/Process card, and each I/O module appears in Pro Tools as an Avid HD I/O. USB carries control only. With one Symphony, Maestro shows its mode and controls.

Connect each Symphony I/O by USB. Both can be in Pro Tools HD mode, both in Standalone, or one in each. **Input** and **Output** show both units and their modes. In HD mode, each unit carries audio over DigiLink to the Avid card.

Choose **Stacked** for a row per unit or **Side by Side** for one long row. Click a triangle to fold a unit down to small meters. Each section controls only the unit in its title. **Show Trims** reveals both sets of trims. For **Reset Trims**, choose a unit by name.

The toolbar adjusts speaker and headphone levels and mutes on **Symphony 1**. The status row shows its clock and rate. **Clear Meters** and ⌘K clear Symphony 1. Click an Over light in either section to clear that unit’s meters. Use **Output** for Symphony 2’s speakers and headphones.

In **Device Settings**, choose **Symphony 1** or **Symphony 2**. This doesn’t change which unit plays. Moving USB cables can swap the numbers. To identify Symphony 1, select it, change a front-panel meter bank, see which display changes and restore the old setting.

In **Device Settings**, **Connection** shows that USB carries control only. **Rescan** checks both units, just like **File › Rescan**. **Clock** shows the measured rate. In HD mode, you change the rate and clock source in Pro Tools.

In Pro Tools HD mode, leave the ThunderBridge unplugged from your Mac. With it plugged in, Maestro can stop responding. If Maestro says **Not answering**, the Symphony has stopped replying over USB. Turn your speakers down, then switch the Symphony off and on.

**Use Loop Sync** (Pro Tools HD mode) keeps two or more units on the same clock, through a cable from each unit's **Loop Out** to the next unit's **Loop In**. Apogee recommends it. Turn it off to clock each unit separately (“star clocking”), for example from a word clock. Standalone mode has no Loop Sync switch.

**Info** shows the selected unit’s mode, hardware ID, firmware, main FPGA and cards. **Copy** copies them.

Meters can stay blank for about three seconds after a unit connects. Switching in Device Settings doesn’t restart that delay. If one unit takes longer, use the other. Check power, mode and USB on the missing unit, then choose **Rescan** (⌘R). If you disconnect one unit, the other stays on screen.

If Maestro shows a **Symphony 1 / Symphony 2** picker above every page, it could not open both units yet. You can control one at a time. Maestro tries again by itself after a few seconds. If the picker stays, restart the Mac. We haven’t checked two units together on real hardware yet.

| Where | What you set there |
|---|---|
| Maestro | Input and output meters, speaker and headphone levels, Mute, Dim, Sum to Mono, reference levels and trim, Soft Limit, Main Output format (speaker or Line), headphone sources, mic preamp settings with an 8MicPre (48 V, polarity, high pass, Group, Insert and its return), meter banks, Peak Hold and Over Hold, optical format, S/PDIF coax assignment, Loop Sync |
| Pro Tools | Clock source, sample rate, routing |
| Front panel | Speaker and headphone levels and mic preamp gain are also available in Maestro |

Things to know:

- There are no Routing or Mixer pages, presets or volume keys in this mode, and the Mac has no Symphony audio device: Pro Tools owns the audio.
- Maestro reads the settings on each Symphony. In Pro Tools HD mode it reads the saved headphone sources from that unit and reconnects those outputs to its headphones. Leave the Symphony on for a few seconds after changing a front-panel meter bank so it can save the change.
- In Pro Tools HD mode, the status row shows the sample rate the Symphony measures and **Pro Tools** as the clock. It follows within about ten seconds when you open a session at another rate. **Ready** means the clock is internal or the external source is locked.
- If Maestro says **Disconnected** with the Symphony in this mode and USB connected, unplug and reconnect the USB cable, or switch the Symphony off and on.
- Changing Pro Tools' **Playback Engine** (for example from the Mac's speakers to HD Native) makes Pro Tools ask to be quit and reopened. That is Pro Tools' own behaviour; Maestro's pages stay as they are while it switches.
- Changing the **Main Output** format turns off Mute, Dim and Sum to Mono, as in Apogee's software. Outputs 1-2 are a volume-controlled speaker output by default (about 20 dB down); choose **Line** to make them fixed line level, for example with an external monitor controller. Turn that controller down first.
- Once the settings are made you can unplug USB; Pro Tools does not need it.
- Pro Tools, Pro Tools | HD, HDX, HD Native and DigiLink are trademarks or registered trademarks of Avid Technology, Inc. or its subsidiaries in the United States and/or other countries. Maestro is not affiliated with, endorsed by or supported by Avid.
- Changing the mode back to **USB** or **Symphony** on the front panel returns Maestro to its normal pages, and your saved settings for that connection come back.
- **Standalone** mode is recognised too, with the same settings except headphone source and Loop Sync. The front panel sets the clock source and sample rate, and the Symphony keeps the routing it has; Maestro cannot change Standalone routing yet.

For the Pro Tools side (supported cards and versions, cables, Hardware Setup, I/O Setup, Loop Sync cabling), follow Apogee's instructions: [Setting up and configuring Symphony I/O for Pro Tools HD](https://knowledge.apogeedigital.com/setting-up-and-configuring-symphony-i/o-for-pro-tools-hd), the [Pro Tools HD Quick Start Guide](https://knowledge.apogeedigital.com/symphony-i/o-pro-tools-hd-quick-start-guide), [compatibility with Pro Tools HD 11 and beyond](https://knowledge.apogeedigital.com/symphony-i/o-ad/da-16x-and-rosetta-series-compatibility-with-pro-tools-hd-11), and [routing is incorrect / no audio in Pro Tools HD Native](https://knowledge.apogeedigital.com/the-routing-is-incorrect/no-audio-in-pro-tools-hd-native-with-symphony-i/o). A Symphony I/O cannot be connected to a Symphony 64 card and a Pro Tools HD card at the same time ([Apogee's answer](https://knowledge.apogeedigital.com/can-symphony-i/o-be-connected-to-two-mac-pros-at-the-same-time-one-for-symphony-and-the-other-for-pro-tools-hd)).

## VBus

VBus adds virtual channels to the Symphony's audio device for sending audio from one application to another, or from one place to another in the same application: what is played to **VBout 1** is recorded from **VBin 1**, and so on. Nothing on these channels reaches the hardware. For example, in Logic set the output of several tracks to VBout 1-2 and record a new track from VBin 1-2 to print a submix.

Choose the number of channels in Device Settings › **VBus**: **None** (the default), or 2, 4, 8, 16, 32, 48 or 64 channels, as in Apogee's software. VBus is available on ThunderBridge and the Symphony 64 PCIe card, with a Symphony I/O or with converters alone, and not over USB. The VBus channels come after the hardware channels: from channel 33, or from 65 when 64 channels are selected under Ports (they move when you change Ports); **Device channels** under the pop-up shows which, for example 33–40. The ⓘ button next to **VBus** explains it and links to Apogee's article. The choice is kept for each card and set again when Maestro opens; after a restart of the Mac the VBus channels appear once Maestro is open.

Applications that are open pick the VBus channels up without being relaunched. If an open audio application doesn't show them, quit and reopen it; Maestro says so under the pop-up after you change the size. Logic lists the VBus channels as numbered inputs and outputs after the hardware ones (for example Input 33–40), unless its I/O Labels are set to the driver's names.

## Appearance and updates

In **App Settings › General**, choose Auto, Light or Dark appearance; **Show tooltips** there controls the short explanations shown when you hold the pointer over a control; it is on by default. Software updates use Sparkle and the configured project update feed. An available update is not installed merely by opening this guide; follow the updater's prompts and save audio work before installing.

**Update channels.** Maestro normally offers stable versions only. In **App Settings › Updates** you can choose **Beta** to get versions that are still being tested. They may have bugs and can replace the ThunderBridge driver. Choose **Stable** again to stop getting them; Maestro then offers to reinstall the latest stable version. If you install a beta package yourself, Maestro sets that copy to Beta when it next reads the update feed, and it keeps getting betas until you choose Stable.

## Removing Apogee's original drivers

Maestro isn't supported alongside Apogee's original Symphony I/O drivers. When the installer finds them, it stops and says:

> Apogee's original Symphony I/O drivers were detected. Symphony Maestro cannot be installed or updated while they are installed or loaded. Running both can crash your Mac and make it restart repeatedly.

The installer stops:

- **a first install** while any part of Apogee's original Symphony I/O software is found;
- **an update** while Apogee's driver for the ThunderBridge or PCIe card is loaded, or is in an Extensions folder (macOS can load it the next time the Mac starts).

A copy of Apogee's driver that only macOS has kept (see below) does not stop an update: Apogee's uninstaller does not remove that copy, and it does remove Maestro. **Device Settings** shows a warning at the top while any of Apogee's original Symphony I/O software is found, and while Apogee's driver is loaded Maestro does not start or update its own driver.

To fix this:

1. Download Apogee's latest installer, [Symphony I/O Release 5.5](https://knowledge.apogeedigital.com/hubfs/Software%20Installers/Symphony%20IO/SymphonyIO_Release_5.5.dmg). Use this one even if you installed from an older release: older uninstallers leave parts behind.
2. Open the DMG and choose **Uninstall**
3. Restart your Mac
4. Run Maestro's installer again (Apogee's Uninstall also removes Maestro; this puts it back), then restart once more.

**If Maestro says both drivers are running,** do this first: shut down your Mac and disconnect the ThunderBridge or PCIe chassis, then start up again. Don't unplug it while the Mac is on, and don't update or remove Maestro until then: with both drivers on the card, the Mac can crash when either one lets go of it. Maestro's uninstall script refuses to run in that state for the same reason.

Apogee's Uninstall also removes Maestro and Apogee Maestro 2, and resets macOS's audio device settings. If you use Apogee Maestro 2 with another Apogee interface, reinstall it from Apogee afterwards.

---

**You shouldn't need anything below this line.** The steps above are all most people ever do. What follows is future-proofing, for two situations: the warning is still there after you've followed those steps, or Apogee's uninstaller can't run on your Mac. It is an older Intel app, and a future macOS may no longer run it.

<details>
<summary>If the warning is still there after uninstalling and restarting</summary>

macOS can keep its own stored copy of Apogee's kernel extensions and load it again after a restart. No uninstaller from Apogee removes that copy. Maestro's warning says when it finds one (open **What was found**).

What follows is feedback from a user who had this problem and reported that these steps cleared it on their Mac. We have not tested them.

```
sudo kmutil clear-staging
```

```
sudo kmutil rebuild
```

1. Shut down your Mac and disconnect the ThunderBridge or PCIe chassis, then start up again. The user reported a crash when they tried to remove the old driver with it connected.
2. Open **Terminal** (in Applications › Utilities) and run the two commands above, one at a time, typing your Mac's password when asked. Approve the change if macOS asks you to.
3. Restart your Mac, then reconnect.

This is one user's experience on their own Mac, shared in case it helps. It is not a tested fix and Maestro can't do it for you. Leave System Integrity Protection on.

[Read the user's report](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/32#issuecomment-7050613371).

We can't troubleshoot removing Apogee's software ourselves. If you found something that worked, or are stuck, other users compare notes in this issue: https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/32

</details>

<details>
<summary>If you can't run Apogee's uninstaller</summary>

If Apogee's uninstaller won't run on your Mac, these are the parts of Apogee's original Symphony I/O software that need to be removed. We recommend the uninstaller whenever it runs. Restart afterwards.

- Kernel extensions in **/Library/Extensions**: **Symphony64Thunderbridge.kext**, **Symphony64.kext**, **SymphonyIOUSBOverideDriver.kext**, **SymphonyMobile.kext**
- Audio plug-ins: the **Symphony Systems** folder in **/Library/Audio/Plug-Ins/HAL/Apogee**
- Background helpers: **com.SymphonyDaemon.plist** and **com.SymphonyIOUSBDaemon.plist** in **/Library/LaunchDaemons**

For reference only, the complete list of what Apogee's Release 5.5 uninstaller deletes is [published here](https://gist.github.com/danielraffel/2c7d4f68adb562e7c94245907295320b). It is kept for education, in case a future macOS can no longer run Apogee's uninstaller. It is not a procedure, and we don't recommend removing those files by hand.

</details>

## Remove the software

Run this command in Terminal and enter your Mac's password when asked. Audio stops briefly during removal.

```sh
sudo /Applications/Maestro.app/Contents/Resources/uninstall.sh
```

Confirm the removal if macOS asks, and the script removes the ThunderBridge driver. If automatic removal fails, the script tells you how to remove the driver in System Settings.

The script keeps your Maestro settings in `~/Library/Preferences/com.danielraffel.maestro.plist` so reinstalling restores your setup. To delete those settings, run this command as your usual user.

```sh
defaults delete com.danielraffel.maestro
```

## Firmware updates

**Device Settings › Info** shows the firmware and FPGA versions the Symphony I/O and its modules report over USB, ThunderBridge or PCIe, including USB control in Pro Tools HD and Standalone modes. An orange warning triangle next to a row's name means its version is not the one in Apogee's last release (5.4c); click it to see the latest version and a link to the unofficial firmware updater's page. Up-to-date versions have no icon.

Maestro does not update the firmware of the Symphony I/O or its modules. Apogee's own firmware updater comes with their [Symphony I/O Release 5.4c installer](https://22712264.fs1.hubspotusercontent-na1.net/hubfs/22712264/Software%20Installers/Symphony%20IO/SymphonyIO_Release_5.4c.dmg); use it if you have a Mac that can run it.

If you don't, there is a separate, unofficial [Symphony I/O MK1 Firmware Updater](https://github.com/danielraffel/unofficial-symphony-io-mk1-firmware-updater) for current Macs. We used it to update one of our own modules and it worked well, but it has been tested on that one unit only, a firmware update cannot always be undone, and you use it entirely at your own risk. Read its terms before you try it.

## Help and feedback

Report issues through [the project repository](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues). Include app/driver versions, macOS version, connected modules, transport and steps to reproduce. Review diagnostics before sharing them. Apogee does not maintain or provide support for this unofficial project.
