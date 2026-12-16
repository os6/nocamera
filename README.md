# nocamera

**Hold anything against your MacBook's screen and it tells you the color. The camera stays off.**

Türkçe: [README.tr.md](README.tr.md)

> Based on [os6/nocamera](https://github.com/os6/nocamera) by [Cody Collier](https://x.com/codycollier) (MIT). The idea
> and most of the code are Cody's. This copy is restyled after [yeqq](https://yeqq.com.tr): Outfit, black and white,
> lowercase, the `[yeqq]` mark. It speaks Turkish and English, and it measures white on each Mac.

Next to the camera is a small light sensor that macOS uses for True Tone. It only measures light, so nocamera turns
the screen into a lamp for it. The screen shines white onto whatever you hold there, and the light that bounces back
into the sensor carries that thing's color. Then the screen flashes black for a moment, so the sensor can measure the
room's own light and take it away. A red Santa hat reads #D42E3F.

## 01 / before you start

```text
[ brightness halfway up ]   the screen is the lamp; dimmer than half is too dark
[ something matte ]         fabric, paper, leaves and skin read best
[ press it flat ]           on the glass, just under the camera, where it glows
```

The first time on each Mac, it asks for two steps.

1. Take everything off the glass, then press space. The screen reads its own light. After that, that light is taken
   out of every color.
2. Hold plain white paper flat against the top of the screen. Every color is measured against that white.

Both are saved for that Mac. Press **w** to do them again.

While it measures, the screen flashes black once. That's the sensor reading the room's light. Hold still until the
color fills the screen.

## 02 / run it

`[ from source ]`

```sh
git clone https://github.com/1styeqq/nocamera
cd nocamera
sh nocamera.sh
```

Or download the ZIP from GitHub, unzip it, and run `sh nocamera.sh` in that folder. The script builds
`nocamera.swift` into `nocamera.app`, once, and opens it. It downloads nothing and installs nothing. Building needs
Apple's command line tools. If they're missing, the script tells you how to install them. `./build.sh` builds `nocamera.app`
for Apple silicon and Intel. Drag it into Applications to keep it.

The script checks first that this is a MacBook with True Tone.

Every color you measure is copied to the clipboard right away and kept between runs. **c** cycles the format (hex, rgb,
hsl, oklch, SwiftUI or UIKit), and **e** copies all your colors at once. **p** saves them as a GIMP palette
(`.gpl`), or as CSS variables if the name ends in `.css`. Each variable notes its nearest Tailwind 3.4 color. Each color also shows its contrast ratio on white and on black, with its WCAG grade (AA or AAA). **k** picks a text color, then a background, and shows the contrast between them.
The app menu has **open at login**, which starts nocamera when you log in (macOS 13 and later).

The interface is in Turkish or English, following the language of macOS. Press **t** to switch. Your choice is kept.

## 03 / needs

A MacBook with True Tone: MacBook Pro from 2018 on, MacBook Air from 2019 on. macOS 13 or later. Brightness at least
halfway up. If the light sensor can't see color, the app says so on screen. It needs the MacBook's own screen. If the
lid is closed (docked to a monitor), it asks you to open it.

```text
tested on

MacBook Pro (Mac17,10)   M5 Max   macOS 27   the numbers below are the original author's
MacBook (Mac16,12)       M4       macOS 27   this restyled version was run here; colors not checked against a reference
```

The sensor and the screen differ from model to model. So the first run on each Mac measures its own white, and colors
are never read against another model's numbers.

## 04 / how it works

In short: the screen shines white light on what you're holding. The light sensor next to the camera measures what
bounces back. A red thing sends back mostly red light, a blue thing mostly blue. A quick black flash measures the
room's own light so it can be subtracted. What's left is the object's color.

```text
screen ──▶ object ──▶ sensor ──▶ minus black ──▶ hex
white      bounces    X Y Z      the room's     copied
light      its color             light cancels
```

The sensor is the ambient light sensor macOS uses for auto-brightness and True Tone. On True Tone MacBooks it has
several color channels. macOS turns them into CIE X, Y and Z, the standard numbers for a color as the eye sees it.
There's no public API for it, so nocamera reads it through IOKit's private HID event system
(`IOHIDServiceClientCopyEvent`, event type 12, fields 7 to 9), many times a second. It needs no permission.

The lamp: when something is close, the screen goes to full brightness, past normal white on screens that support it.
That light hits the object. The object absorbs part of it, and some of what's left bounces back into the sensor. A
red Santa hat sends back mostly red.

The black flash: the sensor also picks up room light that leaks in around the object. So the screen goes white for
0.55 seconds, black for 0.45, then white for 0.45. The black reading is the room alone. It's subtracted from the
average of the two whites, which leaves only the screen's light bounced off the object. If the two white readings
disagree by more than 30%, the object moved, and it asks you to hold still.

The color: first, the screen's own light is taken out. That's measured once per Mac, with nothing held. Then each of
X, Y and Z is divided by what the sensor reads off plain white paper, so white paper comes out white. The result is
converted to sRGB and copied as a hex code. A reading brighter than white is scaled down to white's brightness. When
almost no light comes back, from something black or very dark, or from nothing pressed close, it says "nothing came
back" and doesn't guess.

Why half brightness: how bright the screen can go during a scan depends on the brightness setting. At 100% and 51%,
the same red Santa hat read #D42E3F and #E03345. At 22% and 15%, the light coming back was about 30 times weaker,
too faint to read. So below half, it asks you to turn the brightness up.

Knowing something is there: the top of the screen glows past white. In a dim room, something held against it bounces
that glow back, and the sensor's reading rises well above the room's. In a lit room, the room light the object blocks
and the glow it bounces back can come out about even. So every 1.3 seconds the glow brightens for a moment. Room light
doesn't change with the glow, but light bounced off something on the glass does. Either way, nocamera waits for the
reading to hold steady, then measures. As something comes close, the glow reaches further down the screen, so you can
see it react past whatever you're holding. It learns the room's level only while nothing is near. It pauses while the
Mac is moving, using the built-in accelerometer. Press space to measure right away.

The code is one Swift file, [nocamera.swift](nocamera.swift), with no dependencies. The font is Outfit (SIL Open Font
License), embedded in that file. `make-icon.swift` draws the app icon. To check the color math, run the app's
binary with `NOCAMERA_SELFTEST=1`: it prints `selftest ok` and exits. [accuracy.swift](accuracy.swift) compares measured colors with known ones in ΔE00:
`swift accuracy.swift patches.csv`.

## 05 / caveats

- The camera is never opened. The green light stays off, macOS never asks for camera permission, and nothing in the
  code touches AVCapture, the framework Mac apps use to read the camera.
- It measures the color of a thing under the screen's light, which is close to daylight white. Shiny packaging
  reflects the screen like a mirror and reads paler. Something held loosely, with a gap at the edge, reads 15 to 45%
  darker than the same thing pressed flat.
- The sensor's interface is private and undocumented, so a macOS update could break this.

The numbers above (the red Santa hat, the brightness tests) are the original author's, measured on the M5 Max. The M4
has not been checked against a reference.

Original by [Cody Collier](https://x.com/codycollier). Restyled and bilingual by [yeqq](https://yeqq.com.tr).
[MIT license](LICENSE).
