# Unofficial Symphony Maestro<br>for Apogee Symphony I/O MK I

Apple Silicon support for the Apogee Symphony I/O MK I. Works over **USB and ThunderBridge**, on **macOS 26 (Tahoe) or later**.

<h1><a href="https://github.com/danielraffel/unofficial-symphony-maestro-mk1/releases/latest/download/UnofficialSymphonyMaestro.pkg">
Download the latest Installer (.pkg)</a></h1>

> [!TIP]
> **If you find this useful please consider making a donation to the [SF-Marin Food Bank](https://www.sfmfoodbank.org).**

For what changed in each version, see the [release notes](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/releases). Maestro also includes an optional in-app updater: **Check for Updates…** is always available, and scheduled checks can be turned off in **App Settings › Updates**.

## Overview

This project restores support for the **Apogee Symphony I/O MK I** on Apple Silicon Macs. It was developed with **[Apogee's knowledge and blessing](https://apogeedigital.com/blog/symphony-io-mk1-independent-mac-software/)**, but it is **not affiliated with, supported by, or endorsed by Apogee** in any way. Apogee DOES NOT provide support for this software.

Due to the technical approach used, this software **requires an Apple Silicon Mac running macOS 26 or later**. It will **never support Intel Macs or versions of macOS earlier than macOS 26**.

## Screenshots

<table>
<tr>
<td width="50%"><a href="docs/screenshots/input.png"><img src="docs/screenshots/input.png" alt="Input"></a><br><sub><b>Input</b> — a strip per installed converter: analog and digital reference, soft limiter, meters, and trims on demand.</sub></td>
<td width="50%"><a href="docs/screenshots/output.png"><img src="docs/screenshots/output.png" alt="Output"></a><br><sub><b>Output</b> — the same per channel on the way out, plus the monitor section: speaker and headphone level, Mute / Dim / Sum, and what each output listens to.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/two-symphonys-stacked.png"><img src="docs/screenshots/two-symphonys-stacked.png" alt="Two Symphony I/Os on one page, stacked"></a><br><sub><b>Two Symphony I/Os together</b> — both units on the Input and Output pages, stacked or side by side.</sub></td>
<td width="50%"><a href="docs/screenshots/symphony-with-converters.png"><img src="docs/screenshots/symphony-with-converters.png" alt="A Symphony I/O with two DA-16X converters on the Output page"></a><br><sub><b>Or a Symphony I/O with converters</b> — each unit has its own row, and any of them can be folded.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/converters-folded.png"><img src="docs/screenshots/converters-folded.png" alt="Two converters folded, one open"></a><br><sub><b>Fold converters away</b> — with several Apogee converters, show just the ones you are using. Folded ones keep small meters.</sub></td>
<td width="50%"><a href="docs/screenshots/converters-stacked.png"><img src="docs/screenshots/converters-stacked.png" alt="Three converters stacked"></a><br><sub><b>Stack converters</b> — one above the other, with each name in view as you scroll sideways.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/converters-side-by-side.png"><img src="docs/screenshots/converters-side-by-side.png" alt="Converters side by side, one folded"></a><br><sub><b>Or keep them side by side</b> — in one row, with any of them folded.</sub></td>
<td width="50%"><a href="docs/screenshots/mixer.png"><img src="docs/screenshots/mixer.png" alt="Mixer"></a><br><sub><b>Mixer</b> — two low-latency mixes, each with pan, fader, mute and solo.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/input-routing.png"><img src="docs/screenshots/input-routing.png" alt="Input Routing"></a><br><sub><b>Input Routing</b> — which hardware input feeds which software input.</sub></td>
<td width="50%"><a href="docs/screenshots/output-routing.png"><img src="docs/screenshots/output-routing.png" alt="Output Routing"></a><br><sub><b>Output Routing</b> — which software output or mix feeds which hardware output.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/device-settings.png"><img src="docs/screenshots/device-settings.png" alt="Device Settings"></a><br><sub><b>Device Settings</b> — clock and sample rate, Loop Sync, connection, volume keys, front-panel meters, and device info.</sub></td>
<td width="50%"><a href="docs/screenshots/app-settings.png"><img src="docs/screenshots/app-settings.png" alt="App Settings"></a><br><sub><b>App Settings</b> — appearance, what happens when a device connects, Stable or Beta updates, and Diagnostics.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/firmware-update.png"><img src="docs/screenshots/firmware-update.png" alt="Firmware warning"></a><br><sub><b>Firmware check</b> — an orange triangle marks a card whose firmware is older than Apogee's last release (5.4c), with a link to the unofficial firmware updater for Apple silicon Macs.</sub></td>
<td width="50%"><a href="docs/screenshots/usb-connection.png"><img src="docs/screenshots/usb-connection.png" alt="USB connection"></a><br><sub><b>USB connection</b> — USB supports up to 96 kHz; ThunderBridge supports up to 192 kHz where the hardware supports it.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/maestro-help.png"><img src="docs/screenshots/maestro-help.png" alt="Maestro Help"></a><br><sub><b>Built-in Help</b> — contextual explanations are available throughout Maestro.</sub></td>
<td width="50%"><a href="docs/screenshots/diagnostics-toggle.png"><img src="docs/screenshots/diagnostics-toggle.png" alt="Update channel and Diagnostics settings"></a><br><sub><b>Update channel and Diagnostics</b> — choose Stable or Beta updates; turn on Diagnostics to record what Maestro and the driver do while you reproduce a problem.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/diagnostics-confirm.png"><img src="docs/screenshots/diagnostics-confirm.png" alt="Turn on diagnostics"></a><br><sub><b>You stay in control</b> — Maestro asks first, saves the report to your Desktop, and sends nothing unless you agree.</sub></td>
<td width="50%"><a href="docs/screenshots/diagnostics-on.png"><img src="docs/screenshots/diagnostics-on.png" alt="Diagnostics running"></a><br><sub><b>While it records</b> — a bar shows the time and a Stop Diagnostics button, and suggests switching the unit off and on for connection problems.</sub></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/diagnostics-form.png"><img src="docs/screenshots/diagnostics-form.png" alt="Send diagnostics"></a><br><sub><b>Send it privately</b> — tick your setup, describe the problem, link a GitHub issue if you have one, and email the report to the developer. Everything is optional.</sub></td>
<td width="50%"><a href="docs/screenshots/diagnostics-sent.png"><img src="docs/screenshots/diagnostics-sent.png" alt="Diagnostics sent"></a><br><sub><b>Sent</b> — you get a reference to quote; a copy stays on your Desktop.</sub></td>
</tr>
</table>


## What's Included

- **Maestro**, a native macOS app for device configuration: inputs, outputs, monitor section, two low-latency mixers, input and output routing with presets, device and system settings
- A native **ThunderBridge DriverKit driver** (32 channels in and out, or 64 with two Symphony I/Os, 44.1–192 kHz where the installed converter FPGA supports it, ADAT and optical output; channel names in Maestro, Audio MIDI Setup and DAWs follow each card's optical format and sample rate)
- A modern **USB** implementation using Apple's USB audio stack, with hardware volume-key support
- Automatic recovery when the Symphony is powered off and on or a cable is replugged, on either connection
- On ThunderBridge and PCIe, your saved routing, mixers and device settings come back after a Mac restart or when the Symphony is switched off and on, even with Maestro closed: a second **Maestro** process runs in the background while you are logged in (it shows in Activity Monitor), puts back what Maestro puts back when it opens, turns levels only down, never up, may mute but never unmutes, never changes the Mac's volume or sample rate, changes the Mac's sound output only to switch it back to the Symphony after Maestro itself moved the sound to the Mac's speakers when the Symphony was unplugged, and leaves the Symphony alone while the app is open. With two units at 64 channels, only for the two units Maestro last set up, on the same ports (open Maestro once with both connected). Not with Apogee converters, where your setup comes back when you open Maestro
- Appearance controls with **Auto**, **Light**, and **Dark** modes
- Support for Apogee Converters with up to four units on each port, in cable order with the nearest first: [AD-16X](https://www.apogeedigital.com/pdf/ad16x_usersguide.pdf), [DA-16X](https://apogeedigital.com/pdf/da16x_usersguide.pdf) and [Rosetta 800](https://apogeedigital.com/pdf/rosetta800_usersguide.pdf) converters.
- Support for up to two Symphony I/O units (64 channels), over [ThunderBridge or the Symphony 64 PCIe card](https://knowledge.apogeedigital.com/symphony64-pcie-thundebridge-users-guide-documentation-and-downloads).
- Control of a Symphony I/O in **Pro Tools HD** or **Standalone** mode over USB (see [Pro Tools HD and Standalone modes](#pro-tools-hd-and-standalone-modes))
- Optional in-app updates through Sparkle, with **Stable** and **Beta** channels: stay on a stable build, or choose Beta to get updates before they reach Stable (see [Beta versions](#beta-versions))

### Connecting over USB and ThunderBridge

The Symphony's front-panel mode decides which one Maestro uses: in **Symphony** mode audio and control go through ThunderBridge (or PCIe), and in a **USB** mode they go through USB. Switching modes on the front panel is followed automatically.

Over USB the Mac sees two devices. Use **Symphony I/O : Maestro USB** for the Mac’s sound output and volume keys. It has no inputs. For recording, or a DAW that wants one device for inputs and outputs, choose **Symphony I/O : USB Audio**. USB carries 16 channels each way; ThunderBridge and PCIe carry 32, or 64 with two Symphony I/Os.

### Pro Tools HD and Standalone modes

A Symphony I/O set to **Pro Tools HD** on its front panel sends its audio over the PC-32 (DigiLink) cable to an Avid card, where each I/O module appears to Pro Tools as an Avid HD I/O. USB then carries control only, and Maestro works as a control panel for the Symphony, as Apogee's software did:

- **In Maestro:** input and output meters, speaker and headphone levels, Mute, Dim, Sum to Mono, reference levels and trim (calibration), Soft Limit, the Main Output format (speaker or Line), headphone sources, mic preamp settings with an 8MicPre (48 V, polarity, high pass, Group, Insert), meter banks and Peak/Over Hold, optical format and S/PDIF coax assignment, and Loop Sync.
- **In Pro Tools:** clock source, sample rate and all routing. Maestro shows no Routing or Mixer pages in this mode.
- **On the front panel or in Maestro:** adjust speaker and headphone levels or mic preamp gain.

Connect USB to change settings; the Symphony keeps them, so USB can be unplugged afterwards. Maestro sends nothing to the Symphony when it connects in this mode, except that it puts back your headphone sources if the Symphony comes back with different ones. The Symphony stores the front-panel meter bank sources itself in this mode, a few seconds after you change them. The status row shows the sample rate the Symphony measures and **Pro Tools** as the clock; it follows when you open a session at another rate.

**Standalone** mode is recognised the same way, with the same settings except headphone source and Loop Sync. In Standalone mode the front panel sets the clock source and sample rate, and the Symphony keeps the routing it has; Maestro cannot change Standalone routing yet.

What you need for Pro Tools HD mode is Apogee's and Avid's to say, not ours: an Avid HDX, HD Native (PCIe or Thunderbolt), HD Core, HD Accel or HD Process card, Pro Tools HD or Pro Tools Ultimate, the right DigiLink cable or adapter, and for Pro Tools 12.6 and later a DigiLink I/O license. Apogee's articles:

- [Setting up and configuring Symphony I/O for Pro Tools HD](https://knowledge.apogeedigital.com/setting-up-and-configuring-symphony-i/o-for-pro-tools-hd) and the [Pro Tools HD Quick Start Guide](https://knowledge.apogeedigital.com/symphony-i/o-pro-tools-hd-quick-start-guide)
- [Connecting to Pro Tools HD PCI cards](https://knowledge.apogeedigital.com/symphony-i/o-connecting-to-pro-tools-hd-pci-cards) and [Does Symphony I/O connect to the Pro Tools HD Native PCIe card?](https://knowledge.apogeedigital.com/does-symphony-i/o-connect-to-the-pro-tools-hd-native-pcie-card)
- [Compatibility with Pro Tools HD 11 and beyond](https://knowledge.apogeedigital.com/symphony-i/o-ad/da-16x-and-rosetta-series-compatibility-with-pro-tools-hd-11)
- [Do I use the same PC-32 or DigiLink cable for both Symphony and Pro Tools HD?](https://knowledge.apogeedigital.com/do-i-use-the-same-pc-32-or-digi-link-cable-for-both-symphony-and-pro-tools-hd) and [How do I switch between a Pro Tools HD card and Logic/Symphony 64?](https://knowledge.apogeedigital.com/how-do-i-switch-between-pro-tools-hd-card-and-logic/symphony-64)
- [Audio Interface Mode (AIM)](https://knowledge.apogeedigital.com/symphony-i/o-audio-interface-mode-aim): how to change the mode on the front panel
- [Outputs 1-2 are lower than the other outputs](https://knowledge.apogeedigital.com/outputs-1-2-on-my-symphony-i/o-are-lower-than-the-other-outputs) and [how to set outputs 1/2 for Line level](https://knowledge.apogeedigital.com/no-sound-or-lower-level-on-symphony-i/o-outputs-1/2-how-to-set-outputs-1/2-for-line-level)
- [The routing is incorrect / no audio in Pro Tools HD Native](https://knowledge.apogeedigital.com/the-routing-is-incorrect/no-audio-in-pro-tools-hd-native-with-symphony-i/o), [how the 2x6 module shows up in Pro Tools HD](https://knowledge.apogeedigital.com/how-does-the-routing-for-the-symphony-i/o-2x6-i/o-module-show-up-in-pro-tools-hd) and [Pro Tools delay compensation](https://knowledge.apogeedigital.com/symphony-i/o-pro-tools-delay-compensation)
- [No Loop Sync option in Maestro](https://knowledge.apogeedigital.com/symphony-i/o-no-loop-sync-option-in-maestro)
- [Using Symphony I/O connected to Pro Tools HD for the audio output of other apps](https://knowledge.apogeedigital.com/how-do-i-use-symphony-i/o-connected-to-protools-hd-for-audio-output-of-other-apps)

Verified by a tester with an HD Native card and Pro Tools Ultimate 2023.12 playing: detection, meters, headphone sources, speaker and headphone levels, mute, dim and mono, meter banks, and unplugging USB during playback. Not yet verified: Loop Sync with a second interface, external word clock, digital I/O, HDX cards, and Standalone mode on a real system. A [Diagnostics report](#feedback) from any of those would help.

If Maestro says **Disconnected** with the Symphony in Pro Tools HD mode and USB connected, unplug and reconnect the USB cable (or switch the Symphony off and on) and please send a Diagnostics report. Installing Avid's HD driver on an Apple silicon Mac can require allowing system extensions in Startup Security Utility; that is Avid's and Apple's step and has nothing to do with Maestro.

### Mic Pre

With an 8MicPre installed, channels 1-8 gain a preamp: gain, 48 V phantom, polarity, an 80 Hz high-pass, Group, and the Insert controls. Only the first four channels offer Instrument, because that is how many 1/4" jacks the module has.

<a href="docs/screenshots/input-micpre.png"><img src="docs/screenshots/input-micpre.png" alt="Mic Pre input channels" width="70%"></a>

> **The device-control screenshots use Maestro’s built-in card simulator**, with a 16x16 Analog In/Out module, and an 8MicPre or three DA-16X converters where shown. The “no hardware” banner identifies simulated views. I don't own an 8MicPre and the Mic Pre controls are based on the documented hardware behavior and have been exercised by one tester on real hardware (see [Tested Hardware](#tested-hardware)). The 8MicPre can be controlled in DAWs like Logic.

## Requirements

- Apple Silicon Mac (M-series)
- macOS 26 (Tahoe) or later
- Apogee Symphony I/O MK I, connected over USB or an Apogee ThunderBridge

## Known Issues
_Intel Macs and earlier versions of macOS are not supported._

## Project Status & Roadmap

This software is developed and maintained by a single developer. The project is relatively mature in terms of functionality, although there are [some known remaining feature gaps](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues?q=is%3Aissue+state%3Aclosed+label%3A%22feature+gap%22).

There are currently no plans to actively expand the feature set. As long as the developer has a working Symphony I/O, the intention is to continue maintaining the software, prioritizing bug fixes, stability, and performance over new features.

If a particular feature is important to you, please express your interest by commenting on the relevant existing (or new) issue. While this does not guarantee implementation, it helps gauge community interest.

Thoughtfully developed pull requests are welcome and will be considered, provided they align with the project's goals of stability, performance, and maintainability.

## Tested Hardware

The following hardware configurations have been verified by community testers.

### Symphony I/O MK I

| Module configuration | Connection | macOS |
|---|---|---|
| 8×8 Analog + Optical | ThunderBridge | 26 |
| 8×8 Analog + Optical + 16 Analog In / 16 Digital Out | USB, ThunderBridge | 26, 27 |
| 16×16 Analog | USB | 26, 27 |
| 16×16 Analog + ADAT | ThunderBridge | 27 |
| 16×16 Analog + 8MicPre | USB, ThunderBridge PCIe | 26 |
| 16 Analog In / 16 Optical Out + 16×16 Analog | ThunderBridge | 27 |
| 8×8 AES | ThunderBridge PCIe | 26 |

### Legacy Converters

- **AD-16X** — ThunderBridge PCIe
- **DA-16X** — ThunderBridge PCIe

Thank you to everyone who has contributed their time, hardware, and feedback to help verify compatibility.

If your configuration differs, it may work, but it has not been verified.

## Installation

The installer is Apple signed and notarized, so no security workarounds are needed. Install, launch Maestro, and approve the driver extension when macOS asks (ThunderBridge users). After a driver update, once Maestro has reopened, unplug the ThunderBridge cable and plug it back in (audio stops for a few seconds). You can instead turn the driver off and on in System Settings › General › Login Items & Extensions, or restart your Mac. Maestro shows a banner until the new driver is running. The release notes say when a release updates the driver.

The project source is available under the [MIT license](license.md), without warranty. Third-party components retain their own licenses. Previously published installers retain their original embedded notices.

## Feedback

If you have a Symphony I/O MK I and an Apple Silicon Mac, I’d appreciate hearing how it goes.

**The best way to report a problem is Diagnostics.** Turn it on in **App Settings › Diagnostics**, use your Symphony until the problem happens (for a connection problem, switch the unit off and on while it runs), then press **Stop Diagnostics**. Maestro saves the report to your Desktop, so you can see exactly what it collected, and offers to email it privately to the developer; it is never posted publicly. Fill in what you can on the form, and if you have opened a GitHub issue, paste its link so the two can be matched. This is what we use to find and fix problems.

**Fixes and new hardware support arrive on Beta first.** Stable is the default and is kept working smoothly. Bug fixes and new hardware support go out on the Beta channel, and move to Stable once testers confirm they work and time has let them soak. You can seamlessly switch channels in **App Settings › Updates** at any time.

If you encounter problems, please <a href="https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/new?template=bug_report.yml">file an issue</a> and include:

* The Maestro version (**Maestro › About**) and macOS version
* Whether you’re using USB or ThunderBridge
* Installed I/O modules
* Mac model

If everything works, a <a href="https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/new">short issue</a> saying so is just as valuable: it tells others which configurations have been tested, and it gets added to the list above.

## Support

This is an independent community project. Apogee does **not** provide support for this software. Please direct all feedback, bug reports, and questions to this project's GitHub Issues page.

The source is available for community maintenance, learning and further development. Most users should use the prebuilt installer.

## Acknowledgments

Many thanks to Apogee for their cooperation during development, for trusting me and for making it possible to explore restoring support for this hardware on modern versions of macOS. “Apogee”, “Symphony”, “Maestro”, “AD-16X”, “DA-16X” and “Rosetta 800” are trademarks of their respective owners, used here only for identification and compatibility. Pro Tools, Pro Tools | HD, HDX, HD Native and DigiLink are trademarks or registered trademarks of Avid Technology, Inc. or its subsidiaries in the United States and/or other countries. This project is not affiliated with, endorsed by or supported by Avid.

Thanks also to the testers who have filed detailed reports on GitHub and in the Gearspace thread; most of the fixes since the first release came directly from them.

During development I sent countless commands that could easily have bricked my device, while I did have to reboot my machine a lot I never encountered a single unrecoverable issue. That’s a real testament to the engineering and care that went into the Apogee firmware. The team clearly designed it to guard against invalid states, preventing me from ever putting the hardware into a bad or unrecoverable condition. Respect.

## Appendix
- <a href="https://knowledge.apogeedigital.com/legacy-symphony-i/o-mk-i-guide-for-intel-and-apple-silicon-macs">About Apogee Symphony I/O MK I</a><br>
- <a href="https://www.soundonsound.com/reviews/apogee-symphony-io">Sound on Sound Review of Apogee Symphony I/O MK I</a>
- <a href="https://gearspace.com/threads/apogee-symphony-i-o.516748/page-45">Gearspace Thread Announcing project</a>
- <a href="https://apogeedigital.com/blog/symphony-io-mk1-independent-mac-software/">Apogee blogged about the project</a>
- <a href="https://github.com/danielraffel/unofficial-symphony-io-mk1-firmware-updater">Unofficial Symphony I/O MK1 Firmware Updater</a>: to update the firmware of the Symphony I/O or its modules we recommend Apogee's own updater, from their <a href="https://22712264.fs1.hubspotusercontent-na1.net/hubfs/22712264/Software%20Installers/Symphony%20IO/SymphonyIO_Release_5.4c.dmg">Symphony I/O Release 5.4c installer</a>. If you have no Mac that can run it, this separate tool is available. It was tested on one unit only and you use it entirely at your own risk; read its terms first.

## Appearance and updates

Maestro follows your Mac by default with **Auto** appearance. You can choose **Light** or **Dark** in **App Settings › General**; the choice applies only to Maestro and is saved for the next launch.

Updates are downloaded from this repository; the updater collects no telemetry.

**Still on 0.8.13?** That version uses an older update key. If it rejects an
update, download the [latest stable installer](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/releases/latest/download/UnofficialSymphonyMaestro.pkg),
verify it as described below, then run it to update Maestro. Leave macOS
signature checks enabled.

### How to verify your download

Every installer is signed with the developer's Apple certificate and checked (notarized) by Apple. macOS checks both when you open it. To check it yourself before opening, run this in Terminal from the folder with your download:

```
pkgutil --check-signature UnofficialSymphonyMaestro.pkg
```

It should say **Notarization: trusted by the Apple notary service** and list **Developer ID Installer: Daniel Raffel (95CX6P84C4)**. That shows who signed the installer. To check that it is exactly the file published here, run `shasum -a 256 UnofficialSymphonyMaestro.pkg` and compare the result with the SHA-256 shown beside the file on its [release page](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/releases).

From 1.0.2, GitHub also locks each release when it is published: the installer can't be replaced afterwards, and GitHub signs a record of it. [GitHub's command-line tool](https://cli.github.com) can check a download against that record. It needs a free GitHub account: sign in once with `gh auth login`, then run this with the version you downloaded:

```
gh release verify-asset v1.0.2 UnofficialSymphonyMaestro.pkg --repo danielraffel/unofficial-symphony-maestro-mk1
```

### Beta versions

From 0.8.40, Maestro can also offer beta versions: builds that are still being tested and may have bugs. They are for people helping to test, and are not recommended for anyone else. Stable is the default. To get betas, choose Beta under Update channel in App Settings › Updates; choosing Stable again offers to reinstall the latest stable version. Betas are listed as pre-releases on the Releases page. Bug fixes and new hardware support land on Beta first and move to Stable once they have been tested.

<table>
<tr>
<td width="50%"><a href="docs/screenshots/appearance-light.png"><img src="docs/screenshots/appearance-light.png" alt="Maestro in Light appearance"></a><br><sub>Maestro also supports a clean Light appearance, selected in App Settings.</sub></td>
<td width="50%"></td>
</tr>
<tr>
<td width="50%"><a href="docs/screenshots/update-available.png"><img src="docs/screenshots/update-available.png" alt="Maestro update available dialog"></a><br><sub>Update notifications show the release notes before you install.</sub></td>
<td width="50%"><a href="docs/screenshots/update-current.png"><img src="docs/screenshots/update-current.png" alt="Maestro up to date dialog"></a><br><sub>Manual checks also report when you are already up to date.</sub></td>
</tr>
</table>


## Uninstalling Unofficial Symphony Maestro

To uninstall Maestro, run this command in Terminal (in Applications › Utilities) and enter your Mac's password when asked.

```
sudo /Applications/Maestro.app/Contents/Resources/uninstall.sh
```

The script removes the app, audio plug-in, background service and background restore process, and restores Apogee's original audio plug-in if our installer had set it aside. Audio stops briefly. Confirm the removal if macOS asks, and the script removes the ThunderBridge driver. If automatic removal fails, the script tells you how to remove the driver in System Settings.

If Apogee's original ThunderBridge or PCIe driver is loaded and Maestro's driver is active, stopping Maestro's driver can crash your Mac. The script stops before making any changes. Shut down your Mac, disconnect the ThunderBridge or PCIe chassis, start up again, and rerun the script.

The script keeps your Maestro settings in `~/Library/Preferences/com.danielraffel.maestro.plist` so reinstalling restores your setup. To delete those settings, run this command as your usual user.

```
defaults delete com.danielraffel.maestro
```

If you have already deleted the app from Applications, the same script is in this repository at [Installer/uninstall.sh](Installer/uninstall.sh).

## Going back to Apogee's official software

Unofficial Symphony Maestro and Apogee's own Symphony I/O software can't be installed side by side: their drivers interfere with each other and the installer for this software aims to prevent it so you don't end up with problems. To use Apogee's official software again:

1. Uninstall Unofficial Symphony Maestro with the command above.
2. Restart your Mac.
3. Download Apogee's installer, [Symphony I/O Release 5.5](https://knowledge.apogeedigital.com/hubfs/Software%20Installers/Symphony%20IO/SymphonyIO_Release_5.5.dmg), open it and choose **Install**.
4. For anything beyond that, such as which Macs and macOS versions it runs on, see Apogee's own guide: [Legacy Symphony I/O MK I guide for Intel and Apple Silicon Macs](https://knowledge.apogeedigital.com/legacy-symphony-i/o-mk-i-guide-for-intel-and-apple-silicon-macs).

Apogee's software is theirs, not ours: we don't provide, test or support it, and Apogee doesn't support this project.

## Coming from Apogee's official software

Going the other way, remove Apogee's Symphony I/O software before installing Unofficial Symphony Maestro. If it is still there, our installer stops and says: "Apogee's original Symphony I/O drivers were detected. Symphony Maestro cannot be installed or updated while they are installed or loaded. Running both can crash your Mac and make it restart repeatedly." To fix this:

1. Download Apogee's latest installer, [Symphony I/O Release 5.5](https://knowledge.apogeedigital.com/hubfs/Software%20Installers/Symphony%20IO/SymphonyIO_Release_5.5.dmg)
2. Open the DMG and choose **Uninstall**
3. Restart your Mac
4. Run this installer again (Apogee's Uninstall also removes Maestro; this puts it back)

A first install stops while any part of Apogee's original Symphony I/O software is found. An update stops while Apogee's driver for the ThunderBridge or PCIe card is loaded or is in an Extensions folder; a copy that only macOS has kept does not stop an update, and Maestro's Device Settings warns about it. The details, and what to do if you are still blocked, are in the user guide under [Removing Apogee's original drivers](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/blob/dev/docs/UserManual.md#removing-apogees-original-drivers). We can't troubleshoot removing Apogee's software ourselves. If you found something that worked, or are stuck, other users compare notes in this issue: https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/32

On some Macs, macOS keeps loading Apogee's old drivers even after their uninstaller has run. One user worked out why and how they cleared it, and wrote it up in detail: [their report](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/issues/32#issuecomment-7050613371). It's one person's experience on their own Mac, shared in case it helps, and not a procedure we've tested.

## Source and development

The repository includes the Maestro desktop app, shipping ThunderBridge and USB support, installer resources, and build/install tools. Source is provided for learning, maintenance and further development. **We strongly recommend the prebuilt, signed and notarized installer for everyday use.**

**Building and distributing the complete driver package requires appropriate Apple Developer certificates, provisioning profiles and approved DriverKit entitlements.** Private signing keys and profiles are not included. Keep SIP enabled and obtain the required approvals rather than relying on development security bypasses. Testing and development with SIP disabled is not recommended. See the [advanced build instructions](docs/BUILDING.md) for Apple entitlement requirements and private signing setup, and [contributor guidance](AGENTS.md) for release boundaries.
