// nocamera: your MacBook reads the color of what you hold up to its screen, with the camera off.
//
// Hold something flat against the top of the screen. The screen lights it with bright white, goes black for a
// moment, then lights it again, while the light sensor next to the camera reads each step. The difference between
// the white and black readings is the screen's light bounced back off the object, so the room's own light cancels
// out. That bounced light becomes a color, which fills the screen and is copied to the clipboard.
//
// The sensor is the one macOS uses for auto-brightness and True Tone. It has no public API, so this reads it
// through IOKit's HID event system, the same private calls that brightness utilities use. It only reads, and the
// camera is never opened.
//
// Keys (also shown on screen, and clickable):
//   esc    quit                   D  your colors             C  copy as hex, rgb, hsl, oklch, swiftui or uikit
//   ?      how it works           M  sound on or off         W  measure your own white
//   space  measure now            E  copy all your colors   P  save palette (.gpl or .css)
//   In your colors: click or use the arrow keys to choose, return copies, delete removes, k picks a text and a background pair.
import AppKit
import AVFAudio          // for the sound effects (AVAudioEngine); nothing here uses the camera
import IOKit
import IOKit.hid
import Metal
import QuartzCore
import ServiceManagement  // for "open at login" (macOS 13 and later)

// based on nocamera by Cody Collier (MIT, github.com/os6/nocamera). this copy is restyled by yeqq.
// os6/nocamera projesinden uyarlandı, yazarı Cody Collier (MIT, github.com/os6/nocamera). bu sürüm yeqq tarafından yeniden yapıldı.
// MARK: language. Turkish or English: Turkish when macOS prefers Turkish. [t] switches, and the choice is kept.
var TR: Bool = (UserDefaults.standard.object(forKey: "nocamera.tr") as? Bool) ?? (Locale.preferredLanguages.first?.hasPrefix("tr") ?? false)
func L(_ en: String, _ tr: String) -> String { TR ? tr : en }

// NOCAMERA_SELFTEST=1 ./nocamera checks the color math and exits. It needs no screen and no sensor.
if ProcessInfo.processInfo.environment["NOCAMERA_SELFTEST"] != nil {
  var bad = 0
  func expect(_ got: String, _ want: String) { if got != want { print("✕ got \(got), want \(want)"); bad += 1 } }
  expect(hslOf((1, 0, 0)), "hsl(0 100% 50%)")
  expect(hslOf((0, 1, 0)), "hsl(120 100% 50%)")
  expect(hslOf((0, 0, 1)), "hsl(240 100% 50%)")
  expect(hslOf((0, 1, 1)), "hsl(180 100% 50%)")
  expect(hslOf((1, 0, 1)), "hsl(300 100% 50%)")
  expect(hslOf((0.5, 0.5, 0.5)), "hsl(0 0% 50%)")
  expect(hslOf(fromHex(0xD42E3F)), "hsl(354 66% 51%)")
  expect(hexOf(fromHex(0xD42E3F)), "#D42E3F")
  if abs(contrast((1, 1, 1), (0, 0, 0)) - 21) > 0.001 { print("✕ black on white isn't 21:1"); bad += 1 }
  expect(swiftuiOf((0.831, 0.18, 0.247)), "Color(red: 0.831, green: 0.180, blue: 0.247)")
  expect(uikitOf((0, 0, 1)), "UIColor(red: 0.000, green: 0.000, blue: 1.000, alpha: 1)")
  if grade(21) != "AAA" || grade(7) != "AAA" || grade(4.5) != "AA" || grade(4.49) != "–" { print("✕ WCAG grades"); bad += 1 }
  if paletteText([(1, 0, 0)]) != "GIMP Palette\nName: nocamera\nColumns: 0\n#\n255   0   0\t#FF0000\n" { print("✕ palette text"); bad += 1 }
  if nearestTailwind(fromHex(0xEF4444)) != "red-500" || nearestTailwind(fromHex(0x3B82F6)) != "blue-500" { print("✕ nearest Tailwind color"); bad += 1 }
  if cssText([fromHex(0xEF4444)]) != ":root {\n  --nocamera-1: #EF4444; /* nearest Tailwind: red-500 */\n}\n" { print("✕ css text"); bad += 1 }
  print(bad == 0 ? "selftest ok" : "selftest failed: \(bad)")
  exit(bad == 0 ? 0 : 1)
}

// MARK: the sensor
typealias P = UnsafeMutableRawPointer
let io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)!
func sym<T>(_ n: String, _ t: T.Type) -> T { unsafeBitCast(dlsym(io, n)!, to: T.self) }
let create       = sym("IOHIDEventSystemClientCreate", (@convention(c) (P?) -> P?).self)
let copyServices = sym("IOHIDEventSystemClientCopyServices", (@convention(c) (P?) -> Unmanaged<CFArray>?).self)
let copyEvent    = sym("IOHIDServiceClientCopyEvent", (@convention(c) (P?, Int64, Int32, Int64) -> P?).self)
let getFloat     = sym("IOHIDEventGetFloatValue", (@convention(c) (P?, Int32) -> Double).self)
let setProp      = sym("IOHIDServiceClientSetProperty", (@convention(c) (P?, CFString, CFTypeRef) -> Bool).self)
let ALS: Int64 = 12                                       // kIOHIDEventTypeAmbientLightSensor
func field(_ i: Int32) -> Int32 { Int32(ALS << 16) | i }  // 7, 8, 9 = CIE X, Y, Z
// Terminal output: bold and dim only in a real terminal, and color swatches in 24-bit color where it's supported.
let tty = isatty(1) != 0
func ansi(_ code: String, _ s: String) -> String { tty ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
func bold(_ s: String) -> String { ansi("1", s) }
func dim(_ s: String) -> String { ansi("2", s) }
func out(_ s: String = "") { print(s); fflush(stdout) }
let SPIN = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
// With no terminal (launched as an app) printed words never show, so they go in a dialog. `until` closes the dialog by
// itself once it returns true (the lid opened). Without it, the dialog stays until its button is pressed.
func alert(_ title: String, _ text: String, button: String = L("ok", "tamam"), until done: (() -> Bool)? = nil) {
  let a = NSApplication.shared
  a.setActivationPolicy(.regular); a.activate(ignoringOtherApps: true)
  let box = NSAlert()
  box.messageText = title; box.informativeText = text; box.addButton(withTitle: button)
  var poll: Timer?
  if let done = done {
    poll = Timer(timeInterval: 0.5, repeats: true) { _ in if done() { NSApp.stopModal() } }
    RunLoop.main.add(poll!, forMode: .common)
  }
  box.runModal()
  poll?.invalidate()
}
func fail(_ title: String, _ lines: [String], code: Int32) -> Never {
  if !tty { alert(title, lines.joined(separator: "\n")); exit(code) }
  out("  ✕ " + bold(title)); for l in lines { out("    " + dim(l)) }; out(); exit(code)
}

// First, the lid. When it's closed (a MacBook docked to a monitor), the sensor is covered and the screen is off.
func builtInScreenOn() -> Bool {
  var n: UInt32 = 0
  guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return false }
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
  guard CGGetActiveDisplayList(n, &ids, &n) == .success else { return false }
  return ids.prefix(Int(n)).contains { CGDisplayIsBuiltin($0) != 0 }
}
if !builtInScreenOn() && !tty {
  // an app has no terminal to say it in: the dialog waits, closes by itself when the lid opens, and quit ends it
  alert(L("open your macbook's lid", "macbook'unun kapağını aç"), L("nocamera reads the light sensor next to the camera, so the lid has to be open. it starts on its own.", "nocamera kameranın yanındaki ışık sensörünü okur, bu yüzden kapağın açık olması gerekir. kendiliğinden başlar."), button: L("quit", "çık"), until: builtInScreenOn)
  if !builtInScreenOn() { exit(0) }
  usleep(1_200_000)
}
if !builtInScreenOn() {
  // wait for it rather than quit, since opening the lid is all it takes
  out("  ↑ " + bold(L("open your macbook's lid", "macbook'unun kapağını aç")))
  out("    " + dim(L("nocamera reads the light sensor next to the camera,", "nocamera kameranın yanındaki ışık sensörünü okur,")))
  out("    " + dim(L("so the lid has to be open. it starts on its own.", "bu yüzden kapağın açık olması gerekir. kendiliğinden başlar.")))
  out()
  if tty { print("\u{1B}[?25l", terminator: ""); signal(SIGINT) { _ in print("\r\u{1B}[2K\u{1B}[?25h"); exit(130) } }
  var i = 0
  while !builtInScreenOn() {
    if tty { print("\r  " + SPIN[i % SPIN.count] + " " + dim(L("waiting for the lid · ctrl-c cancels", "kapak bekleniyor · iptal için ctrl-c")), terminator: ""); fflush(stdout) }
    i += 1; usleep(100_000)
  }
  if tty { print("\r\u{1B}[2K\u{1B}[?25h", terminator: "") }
  out("  ✓ " + L("lid open", "kapak açık")); out()
  usleep(1_200_000)                                       // give the screen and the sensor a moment to wake
}
// Find the light sensor, preferring one that's already reporting color. In a dark room a True Tone sensor can read
// zero until the screen lights up, so color is checked again once the page is lit (see sawColor).
func findSensor() -> P? {
  guard let client = create(nil), let arr = copyServices(client)?.takeRetainedValue() else { return nil }
  var found: [P] = []
  for i in 0..<CFArrayGetCount(arr) {
    guard let raw = CFArrayGetValueAtIndex(arr, i) else { continue }
    let s = P(mutating: raw)
    _ = setProp(s, "ReportInterval" as CFString, 20_000 as CFNumber)
    if copyEvent(s, ALS, 0, 0) != nil { found.append(s) }
  }
  for _ in 0..<15 {
    for s in found {
      if let e = copyEvent(s, ALS, 0, 0), getFloat(e, field(7)) + getFloat(e, field(8)) + getFloat(e, field(9)) > 0 { return s }
    }
    usleep(40_000)
  }
  return found.first
}
var sensor = findSensor()
if sensor == nil {
  fail(L("this mac has no light sensor nocamera can read", "bu mac'te nocamera'nın okuyabileceği bir ışık sensörü yok"), [L("it needs a macbook with true tone:", "true tone'lu bir macbook gerekiyor:"), L("macbook pro from 2018 on, or macbook air from 2019 on.", "2018 ve sonrası macbook pro ya da 2019 ve sonrası macbook air.")], code: 2)
}
var sawColor = false, noColorShown = false, shownPicks = 0
let debug = ProcessInfo.processInfo.environment["NOCAMERA_DEBUG"] != nil    // NOCAMERA_DEBUG=1 prints each scan's numbers
typealias V3 = (Double, Double, Double)
// a color as a small block in the terminal: 24-bit where the terminal supports it, else the nearest of 256 colors
let trueColor = ["truecolor", "24bit"].contains(ProcessInfo.processInfo.environment["COLORTERM"]?.lowercased() ?? "")
  || ProcessInfo.processInfo.environment["TERM_PROGRAM"] == "iTerm.app"
func swatch(_ c: V3) -> String {
  guard tty else { return "" }
  let (r, g, b) = (Int((c.0 * 255).rounded()), Int((c.1 * 255).rounded()), Int((c.2 * 255).rounded()))
  if trueColor { return "\u{1B}[48;2;\(r);\(g);\(b)m      \u{1B}[0m  " }
  let q = { (v: Int) in v < 48 ? 0 : v < 115 ? 1 : (v - 35) / 40 }
  return "\u{1B}[48;5;\(16 + 36 * q(r) + 6 * q(g) + q(b))m      \u{1B}[0m  "
}
func readXYZ() -> V3? {
  guard let e = copyEvent(sensor, ALS, 0, 0) else { return nil }
  return (getFloat(e, field(7)), getFloat(e, field(8)), getFloat(e, field(9)))
}
func mean(_ a: [V3]) -> V3 { let n = Double(max(a.count, 1)); return (a.reduce(0) { $0 + $1.0 } / n, a.reduce(0) { $0 + $1.1 } / n, a.reduce(0) { $0 + $1.2 } / n) }
func median(_ a: [Double]) -> Double { let s = a.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }

// MARK: color
// The reference white: what a white object reads under this Mac's screen light. Every color is measured against it.
// Each Mac measures its own, the first time it runs and again with W, because the sensor and the screen's light differ
// between models: one model's numbers don't fit another. (An earlier version shipped an M5 Max's numbers, which read
// far too dim on other Macs, so every scan came back "nothing came back".)
func modelName() -> String {
  var n = 0; sysctlbyname("hw.model", nil, &n, nil, 0)
  var buf = [CChar](repeating: 0, count: max(n, 1)); sysctlbyname("hw.model", &buf, &n, nil, 0)
  return String(cString: buf)
}
let WHITE_KEY = "nocamera.white." + modelName()
let BASE_KEY = "nocamera.base." + modelName()
var baseline: V3 = (0, 0, 0), calibStep = 0    // calibration: step 0 takes the screen's own light (nothing held), step 1 is white paper
var ref: V3 = (1, 1, 1), calibrated = false
if let a = UserDefaults.standard.array(forKey: WHITE_KEY) as? [Double], a.count == 3 { ref = (a[0], a[1], a[2]); calibrated = true }
if let b = UserDefaults.standard.array(forKey: BASE_KEY) as? [Double], b.count == 3 { baseline = (b[0], b[1], b[2]) }
func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
func gam(_ v: Double) -> Double { let c = max(0, min(1, v)); return c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }
func rgb(_ d: V3) -> V3 {
  var X = d.0 / ref.0 * 0.9505, Y = d.1 / ref.1, Z = d.2 / ref.2 * 1.089
  let top = max(X / 0.9505, Y, Z / 1.089)
  if top > 1 { X /= top; Y /= top; Z /= top }             // a closer object reads brighter, so cap it at white
  return (gam(3.2406 * X - 1.5372 * Y - 0.4986 * Z), gam(-0.9689 * X + 1.8758 * Y + 0.0415 * Z), gam(0.0557 * X - 0.2040 * Y + 1.0570 * Z))
}
func labOf(_ c: V3) -> V3 {
  let (R, G, B) = (lin(c.0), lin(c.1), lin(c.2))
  let x = (0.4124 * R + 0.3576 * G + 0.1805 * B) / 0.9505, y = 0.2126 * R + 0.7152 * G + 0.0722 * B, z = (0.0193 * R + 0.1192 * G + 0.9505 * B) / 1.089
  func f(_ t: Double) -> Double { t > 0.008856 ? pow(t, 1.0 / 3) : 7.787 * t + 16.0 / 116 }
  return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
}
func fromHex(_ h: Int) -> V3 { (Double((h >> 16) & 255) / 255, Double((h >> 8) & 255) / 255, Double(h & 255) / 255) }
func hexOf(_ c: V3) -> String { String(format: "#%02X%02X%02X", Int((c.0 * 255).rounded()), Int((c.1 * 255).rounded()), Int((c.2 * 255).rounded())) }
func oklch(_ c: V3) -> String {
  let (r, g, b) = (lin(c.0), lin(c.1), lin(c.2))
  let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b), m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b), s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
  let h = (atan2(B, A) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
  return String(format: "oklch(%.1f%% %.3f %.1f)", L * 100, hypot(A, B), h)
}
// the same color as Swift source, for SwiftUI and for UIKit (iOS code)
func swiftuiOf(_ c: V3) -> String { String(format: "Color(red: %.3f, green: %.3f, blue: %.3f)", c.0, c.1, c.2) }
func uikitOf(_ c: V3) -> String { String(format: "UIColor(red: %.3f, green: %.3f, blue: %.3f, alpha: 1)", c.0, c.1, c.2) }
// hsl, written as CSS writes it: hue in degrees, saturation and lightness in percent
func hslOf(_ c: V3) -> String {
  let mx = max(c.0, c.1, c.2), mn = min(c.0, c.1, c.2), d = mx - mn, l = (mx + mn) / 2
  var h = 0.0, s = 0.0
  if d > 0 {
    s = d / (1 - abs(2 * l - 1))
    if mx == c.0 { h = 60 * (c.1 - c.2) / d } else if mx == c.1 { h = 60 * ((c.2 - c.0) / d + 2) } else { h = 60 * ((c.0 - c.1) / d + 4) }
    h = (h + 360).truncatingRemainder(dividingBy: 360)
  }
  return String(format: "hsl(%.0f %.0f%% %.0f%%)", h, s * 100, l * 100)
}
let FORMATS: [(V3) -> String] = [hexOf, { c in "rgb \(Int((c.0 * 255).rounded())) \(Int((c.1 * 255).rounded())) \(Int((c.2 * 255).rounded()))" }, hslOf, oklch, swiftuiOf, uikitOf]
var fmt = 0
func oklab(_ c: V3) -> V3 {
  let (r, g, b) = (lin(c.0), lin(c.1), lin(c.2))
  let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b), m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b), s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
}
func fromOklab(_ L: Double, _ a: Double, _ b: Double) -> V3 {
  let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3), m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3), s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
  return (gam(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s), gam(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s), gam(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
}
// The text color for a chip: the chip's own hue, very dark or nearly white, whichever reads better on it. On every
// color the worse of the two still has at least 4:1 contrast.
func inkFor(_ c: V3, dark: Bool) -> V3 {
  let (L, a, b) = oklab(c), C = hypot(a, b), h = atan2(b, a)
  let (L2, C2) = dark ? (min(0.3, max(0.2, L - 0.5)), min(C * 0.75, 0.09)) : (0.975, min(C * 0.3, 0.03))
  return fromOklab(L2, C2 * cos(h), C2 * sin(h))
}
// the WCAG grade for text at this contrast: AAA from 7:1, AA from 4.5:1, a dash below that
func grade(_ r: Double) -> String { r >= 7 ? "AAA" : r >= 4.5 ? "AA" : "–" }
func contrast(_ a: V3, _ b: V3) -> Double { let x = luma(a), y = luma(b); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
func isLight(_ c: V3) -> Bool { contrast(c, inkFor(c, dark: true)) >= contrast(c, inkFor(c, dark: false)) }
func ink(_ c: V3) -> V3 { inkFor(c, dark: isLight(c)) }
func ns(_ c: V3, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: a) }
func luma(_ c: V3) -> Double { 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2) }
struct Pick { let c: V3; let n: Int; let when: Date }
var picks: [Pick] = []
// your colors are kept between runs, like the white calibration: the last PICKS_MAX of them
let PICKS_KEY = "nocamera.picks", PICKS_MAX = 200
func savePicks() {
  UserDefaults.standard.set(picks.map { ["c": [$0.c.0, $0.c.1, $0.c.2], "n": $0.n, "t": $0.when.timeIntervalSince1970] as [String: Any] }, forKey: PICKS_KEY)
}
func loadPicks() {
  guard let a = UserDefaults.standard.array(forKey: PICKS_KEY) as? [[String: Any]] else { return }
  picks = a.compactMap { d in
    guard let c = d["c"] as? [Double], c.count == 3, let n = d["n"] as? Int, let t = d["t"] as? Double else { return nil }
    return Pick(c: (c[0], c[1], c[2]), n: n, when: Date(timeIntervalSince1970: t))
  }
}
loadPicks()

// MARK: the light (drawn with Metal in extended dynamic range, so it can be brighter than white)
let MSL = """
#include <metal_stdlib>
using namespace metal;
struct U { float swellI, swellR, t, haloI, haloR, breath, scan, pourR, rimI, cx, rimW, peak; float4 bg; float4 pour; float4 mark; };
struct VO { float4 pos [[position]]; };
vertex VO v(uint i [[vertex_id]]) { float2 q[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) }; VO o; o.pos = float4(q[i], 0, 1); return o; }
fragment float4 f(VO in [[stage_in]], constant U& u [[buffer(0)]]) {
  if (u.scan > 0.5) { float b = u.breath * u.peak; return float4(b, b, b, 1); }
  float2 d = in.pos.xy - float2(u.cx, 0);
  float r = length(d);
  float3 col = u.bg.rgb;
  // The light: a wide, soft band coming down from the notch, brighter than white. It's the lamp that lets the sensor
  // notice what's held there. It's wider than it is tall, so it looks like light from the top edge rather than a
  // flash at the camera.
  float2 q = float2(d.x / (u.haloR * 2.6), d.y / u.haloR);
  float hr2 = dot(q, q);
  float g = u.haloI * (exp(-hr2) + 0.18 * exp(-sqrt(hr2) / 2.2));
  // The swell, as something comes close: the same band reaching further down the screen, past the edge of what's
  // held there. It stays off the glass right at the sensor, so its own light can't look like something being there.
  float2 q2 = float2(d.x / (u.swellR * 2.6), d.y / u.swellR);
  float s2 = dot(q2, q2);
  float reach = smoothstep(u.haloR * 0.9, u.haloR * 1.9, length(float2(d.x / 2.6, d.y)));
  g += u.swellI * (exp(-s2) + 0.18 * exp(-sqrt(s2) / 2.2)) * reach;
  if (u.pourR > 0) {
    float th = atan2(d.y, d.x);
    float rr = u.pourR * (1 + 0.025 * sin(5 * th + 1.7 * u.t) + 0.015 * sin(9 * th - 2.3 * u.t));
    col = mix(col, u.pour.rgb, clamp((rr - r) / 1.5 + 0.5, 0.0, 1.0));
    float e = (r - rr) / u.rimW;
    g += u.rimI * exp(-e * e);
  }
  float a = clamp(g * 3.0, 0.0, 1.0);
  col = col * (1 - a) + (1 + g) * a * float3(1.0, 0.985, 0.95);
  return float4(col, 1);
}
"""
final class LightView: NSView {
  let ml = CAMetalLayer()
  let device = MTLCreateSystemDefaultDevice()!
  var queue: MTLCommandQueue!, pipe: MTLRenderPipelineState!
  override init(frame: NSRect) {
    super.init(frame: frame)
    ml.device = device; ml.pixelFormat = .rgba16Float; ml.wantsExtendedDynamicRangeContent = true
    ml.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    layer = ml; wantsLayer = true
    queue = device.makeCommandQueue()
    let lib = try! device.makeLibrary(source: MSL, options: nil)
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = lib.makeFunction(name: "v"); d.fragmentFunction = lib.makeFunction(name: "f")
    d.colorAttachments[0].pixelFormat = .rgba16Float
    pipe = try! device.makeRenderPipelineState(descriptor: d)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func makeBackingLayer() -> CALayer { ml }
  func render(_ u: [Float]) {
    let s = window?.backingScaleFactor ?? 2
    ml.contentsScale = s; ml.drawableSize = CGSize(width: bounds.width * s, height: bounds.height * s)
    guard let dr = ml.nextDrawable(), let cb = queue.makeCommandBuffer() else { return }
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
    guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
    var uu = u
    enc.setRenderPipelineState(pipe); enc.setFragmentBytes(&uu, length: uu.count * 4, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); enc.endEncoding()
    cb.present(dr); cb.commit()
  }
}

// MARK: words, and your colors (the deck)
func label(_ size: CGFloat, _ w: NSFont.Weight = .regular) -> NSTextField {
  let l = NSTextField(labelWithString: "")
  l.font = F(size, w)
  l.textColor = NSColor(white: 0.07, alpha: 1); l.alphaValue = 0
  return l
}
// MARK: type. Outfit, the portfolio's font, embedded as two static cuts (SIL Open Font License): light for display lines, regular for text.
let OUTFIT_LIGHT_B64 = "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ABAAFgFoAAMAAQQJABEACgF+AAMAAQQJAQEADAGIAAMAAQQJAQQACgF+AEMAbwBwAHkAcgBpAGcAaAB0ACAAMgAwADIAMQAgAFQAaABlACAATwB1AHQAZgBpAHQAIABQAHIAbwBqAGUAYwB0ACAAQQB1AHQAaABvAHIAcwAgACgAaAB0AHQAcABzADoALwAvAGcAaQB0AGgAdQBiAC4AYwBvAG0ALwBPAHUAdABmAGkAdABpAG8ALwBPAHUAdABmAGkAdAAtAEYAbwBuAHQAcwApAE8AdQB0AGYAaQB0ACAAVABoAGkAbgAgAEwAaQBnAGgAdABSAGUAZwB1AGwAYQByADEALgAxADAAMAA7AGYAcgBhAGcAOwBPAHUAdABmAGkAdABUAGgAaQBuAC0ATABpAGcAaAB0AFYAZQByAHMAaQBvAG4AIAAxAC4AMQAwADAAOwBnAGYAdABvAG8AbABzAFsAMAAuADkALgAyADcAXQBPAHUAdABmAGkAdABUAGgAaQBuAC0ATABpAGcAaAB0AE8AdQB0AGYAaQB0ACAAVABoAGkAbgBMAGkAZwBoAHQAVwBlAGkAZwBoAHQAAAADAAAAAAAA/5wAMgAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAf//AA8AAQAAAAwAAACUAAAAAgAWAAEABwABAAoAEgABABQAFAABABYAGgABABwAHQABAB8AJwABACsAMgABADQANAABADYAQAABAEIAQwABAEYASgABAEwATAABAE4ATgABAFAAUwABAFUAVgABAFgAXgABAGAAYAABAGQAZQABAGcAbAABAG4AbgABAHAAcwABAHQAewACABQACAAeACYALgAuADYAVgCIALoAAgABAHQAewAAAAEABAABAU8AAQAEAAEBFgABAAQAAQEXAAUADAAQABQAGAAcAAEBegABAvQAAQRuAAEF6AABB2IACAASABYAGgAeACIAJgAqAC4AAQGVAAEDKgABBL8AAQZUAAEH6AABCX0AAQsSAAEMpgAIABIAFgAaAB4AIgAmACoALgABAYIAAQMEAAEEhgABBggAAQeJAAEJCwABCo0AAQwOAAEABAABAT0AAAABAAAACgAkADIAAkRGTFQADmxhdG4ADgAEAAAAAP//AAEAAAABa2VybgAIAAAAAQAAAAEABAACAAgAAgAKHxYAAQD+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AGn/zABq/8wAa//MAGz/zABt/8QAbv/NAG//wgBw/8QAcf/EAHL/xABz/8YAdP/cAHX/3AB2/9wAd//cAHj/zAB5/8wAev/MAJr/xQCb/8UAnP/aAJ3/2gChAAQAp//gAKn/1wC8/7MAvf/kAHcAAf/aAAL/2gAD/9oABP/aAAX/2gAG/9oAB//aAAj/2gAJ//IACv/WAAv/1gAM//IADf/yAA7/8gAP//IAEP/yABH/8gAS//IAE//yABT/1gAV//IAFv/yABf/8gAY//IAGf/yABr/8gAb/9oAHP/yAB3/8gAe//IAH//yACD/8gAh/9YAIv/WACP/1gAk/9YAJf/WACb/1gAn/9YAKP/yACn/8gAq/9YAK//yACz/1gAt/80ALv/uAC//7gAw/+4AMf/uADL/7gAz/9wANP/kADX/0gA2/9YAN//WADj/7gA5/9IAOv/SADv/0gA8/9IAPf/SAD7/0gA//9IAQP/SAEH/7gBC/9IAQ//SAET/0gBG/9IAR//SAEj/0gBJ/9IASv/SAEv/ygBM/9IATf/uAFX/7gBW/+4AV//oAFj/6ABZ/+gAWv/SAFv/0gBc/9IAXf/SAF7/0gBf/9IAYP/SAGH/6ABi/+gAY//SAGT/6ABl/+gAZ//KAGj/4ABp/+AAav/gAGv/4ABs/+AAbf/GAG7/zABv/9oAcP/GAHH/xgBy/8YAc//oAHT/ygB1/8oAdv/KAHf/ygB4/+AAef/gAHr/4ACp/8AAtf/oALf/6AC8/9IAvf/4AMP/8gATABv/bQAs/7gALv/0ADP/4AA0/9wANf/WADb/1gA4/+oATv/aAFT/1ABl/3IAbv+hAG//hgBz/54AmP/kAKH/7ACn/7wAqf+oAL3/vwBCAAH/5AAC/+QAA//kAAT/5AAF/+QABv/kAAf/5AAI/+QACv/qAAv/6gAU/+oAG//oACH/6gAi/+oAI//qACT/6gAl/+oAJv/qACf/6gAq/+oALf/oADP/6AA0//QANf/uADb/6gA3/+oAOP/kADn/3wA6/98AO//fADz/3wA9/98APv/fAD//3wBA/98AQv/fAEP/3wBE/98ARv/fAEf/3wBI/98ASf/fAEr/3wBL/90ATP/fAFr/3wBb/98AXP/fAF3/3wBe/98AX//fAGD/3wBj/98AZ//dAG3/5ABu/+oAcP/kAHH/5ABy/+QAdP/dAHX/3QB2/90Ad//dAKEABACp/90AvP/fAAcAS//8AGf//ABu//wAdP/8AHX//AB2//wAd//8AAIAb//+AKn/5AADAG7/+gBv//AAqQANAAEAVAA0AAEAbv/4AAEAVAA/ADwAOf/iADr/4gA7/+IAPP/iAD3/4gA+/+IAP//iAED/4gBC/+IAQ//iAET/4gBG/+IAR//iAEj/4gBJ/+IASv/iAEv/3ABM/+IATv/uAFT/7gBX//AAWP/wAFn/8ABa/+IAW//iAFz/4gBd/+IAXv/iAF//4gBg/+IAYf/wAGL/8ABj/+IAZP/wAGX/5ABn/9wAaP/uAGn/7gBq/+4Aa//uAGz/7gBt/9wAbv/cAG//2gBw/9wAcf/cAHL/3ABz/+QAdP/cAHX/3AB2/9wAd//cAHj/7gB5/+4Aev/uAJr/8ACb//AAof/gAKn/wQC8/+IAAwBUAFIAuv/oALv/6ABDADn/3gA6/94AO//eADz/3gA9/94APv/eAD//3gBA/94AQf/kAEL/3gBD/94ARP/eAEb/3gBH/94ASP/eAEn/3gBK/94AS//qAEz/3gBN/+4ATv/uAFT/8ABV/+4AVv/uAFf/8gBY//IAWf/yAFr/3gBb/94AXP/eAF3/3gBe/94AX//eAGD/3gBh//IAYv/yAGP/3gBk//IAZf/kAGf/6gBo/+4Aaf/uAGr/7gBr/+4AbP/uAG3/5ABu/+cAb//oAHD/5ABx/+QAcv/kAHP/5AB0/+oAdf/qAHb/6gB3/+oAeP/uAHn/7gB6/+4Amv+0AJv/tACn/7wAqf/KALUAEgC3ABIAvP/eAL3/6wACALr/6gC7/+oABgBl//IAbv/wAG//7ABz//gAqf/kAK7/3AAoADn/8AA6//AAO//wADz/8AA9//AAPv/wAD//8ABA//AAQv/wAEP/8ABE//AARv/wAEf/8ABI//AASf/wAEr/8ABM//AATv/4AFr/8ABb//AAXP/wAF3/8ABe//AAX//wAGD/8ABj//AAZf/0AG3/8ABu/+oAb//yAHD/8ABx//AAcv/wAHP/+ACa/90Am//dAK7/5AC6//oAu//6ALz/8AAqADn/8AA6//AAO//wADz/8AA9//AAPv/wAD//8ABA//AAQv/wAEP/8ABE//AARv/wAEf/8ABI//AASf/wAEr/8ABL/+kATP/wAFr/8ABb//AAXP/wAF3/8ABe//AAX//wAGD/8ABj//AAZf/wAGf/6QBt/+wAbv/yAG//5gBw/+wAcf/sAHL/7AB0/+kAdf/pAHb/6QB3/+kAqf/jALr/+gC7//oAvP/wADwAOf/jADr/4wA7/+MAPP/jAD3/4wA+/+MAP//jAED/4wBB//QAQv/jAEP/4wBE/+MARv/jAEf/4wBI/+MASf/jAEr/4wBL//gATP/jAE3/9ABO//IAVP/yAFX/9ABW//QAV//0AFj/9ABZ//QAWv/jAFv/4wBc/+MAXf/jAF7/4wBf/+MAYP/jAGH/9ABi//QAY//jAGT/9ABl/+4AZ//4AG3/7gBu/+QAb//kAHD/7gBx/+4Acv/uAHP/6gB0//gAdf/4AHb/+AB3//gAmv+8AJv/vACc//IAnf/yAKn/2gCu/9wAsP/uALL/9gC8/+MAIgA5//YAOv/2ADv/9gA8//YAPf/2AD7/9gA///YAQP/2AEL/9gBD//YARP/2AEb/9gBH//YASP/2AEn/9gBK//YAS//0AEz/9gBa//MAW//2AFz/9gBd//YAXv/2AF//9gBg//YAY//2AGf/9AB0//QAdf/0AHb/9AB3//QApwAQAKn/5QC8//YACwBl/+4Abv/wAG//5ABz/+4AoQApAKUAEgCn/+gAqf/HAK4AOACwADYAsgA4AAQAZf/2AG//+QBz//IAqf/qAAYAgP/8AIX/1wCa/+IAm//iALr/2wC7/9sAAQCF//IAAgCF/+IAqf/cAAMAhf/pAJr/4QCb/+EACgB//9UAgP/xAIL/6QCD/+8Ahf/MAIf/5QCa/9IAm//SALr/vQC7/70AAwCF/94Amv/hAJv/4QAGAH//4wCB//QAhf/aAIf/6QC6/8UAu//FAA8Afv/uAID/8wCB/+cAgv/VAIT/2gCF//AAhv/mAIf/7ACa/7oAm/+6AKn/xgC6ABUAuwAVAMX/7gDm/+4ABwB//+wAgP/2AIH/6gCF/98Ah//xALr/4gC7/+IACwB///QAgP/zAIH/9QCC/+oAhP/gAIX/2gCG/+0Amv+1AJv/tQC6//sAu//7AAwAAf/kAAL/5AAD/+QABP/kAAX/5AAG/+QAB//kAAj/5AAb/+QALf/wADb/5AA3/+QACwAz/60ANP/FAFQAJABu/90Afv/iAH//qwCC/9sAhP/hAIX/vgCH/8gApf+8AAYALf/kADP/7gA0/+4ANv/cADf/3ABUAFkAOQAB/+AAAv/gAAP/4AAE/+AABf/gAAb/4AAH/+AACP/gAAr/5QAL/+UAFP/lABv/3gAh/+UAIv/lACP/5QAk/+UAJf/lACb/5QAn/+UAKv/lAC3/ngAu/+oAL//qADD/6gAx/+oAMv/qADP/vAA0/8QANv+fADf/nwA5//MAOv/zADv/8wA8//MAPf/zAD7/8wA///MAQP/zAEL/8wBD//MARP/zAEb/8wBH//MASP/zAEn/8wBK//MATP/zAFQALQBa//MAW//zAFz/8wBd//MAXv/zAF//8wBg//MAY//zALz/8wBhAAH/xgAC/8YAA//GAAT/xgAF/8YABv/GAAf/xgAI/8YACQAMAAr/4gAL/+IADAAMAA0ADAAOAAwADwAMABAADAARAAwAEgAMABMADAAU/+IAFQAMABYADAAXAAwAGAAMABkADAAaAAwAG/+yABwADAAdAAwAHgAMAB8ADAAgAAwAIf/iACL/4gAj/+IAJP/iACX/4gAm/+IAJ//iACgADAApAAwAKv/iACsADAA5/8gAOv/IADv/yAA8/8gAPf/IAD7/yAA//8gAQP/IAEL/yABD/8gARP/IAEb/yABH/8gASP/IAEn/yABK/8gAS//uAEz/yABX/9IAWP/SAFn/0gBa/8gAW//IAFz/yABd/8gAXv/IAF//yABg/8gAYf/SAGL/0gBj/8gAZP/SAGX/0wBn/+4AaP/oAGn/6ABq/+gAa//oAGz/6ABt/+IAbv/iAHD/4gBx/+IAcv/iAHP/5AB0/+4Adf/uAHb/7gB3/+4AeP/oAHn/6AB6/+gAvP/IAMMADABGAAH/0wAC/9MAA//TAAT/0wAF/9MABv/TAAf/0wAI/9MACgALAAsACwAUAAsAG//DACEACwAiAAsAIwALACQACwAlAAsAJgALACcACwAqAAsALP/eAC3/qwAz/7oANP/XADX/wAA2/6gAN/+oADj/3QA5AA0AOgANADsADQA8AA0APQANAD4ADQA/AA0AQAANAEIADQBDAA0ARAANAEYADQBHAA0ASAANAEkADQBKAA0AS//qAEwADQBaAA0AWwANAFwADQBdAA0AXgANAF8ADQBgAA0AYwANAGf/6gBt/+QAb//jAHD/5ABx/+QAcv/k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"
let OUTFIT_REGULAR_B64 = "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AHX/3AB2/9wAd//cAHj/zAB5/8wAev/MAJr/yACb/8gAnP/eAJ3/3gChAAYAp//gAKn/1QC8/7cAvf/kAHcAAf/aAAL/2gAD/9oABP/aAAX/2gAG/9oAB//aAAj/2gAJ//IACv/XAAv/1wAM//IADf/yAA7/8gAP//IAEP/yABH/8gAS//IAE//yABT/1wAV//IAFv/yABf/8gAY//IAGf/yABr/8gAb/9oAHP/yAB3/8gAe//IAH//yACD/8gAh/9cAIv/XACP/1wAk/9cAJf/XACb/1wAn/9cAKP/yACn/8gAq/9cAK//yACz/2AAt/9AALv/uAC//7gAw/+4AMf/uADL/7gAz/9wANP/kADX/0gA2/9YAN//WADj/7gA5/9QAOv/UADv/1AA8/9QAPf/UAD7/1AA//9QAQP/UAEH/7gBC/9QAQ//UAET/1ABG/9QAR//UAEj/1ABJ/9QASv/UAEv/ygBM/9QATf/uAFX/7gBW/+4AV//oAFj/6ABZ/+gAWv/UAFv/1ABc/9QAXf/UAF7/1ABf/9QAYP/UAGH/6ABi/+gAY//UAGT/6ABl/+gAZ//KAGj/4ABp/+AAav/gAGv/4ABs/+AAbf/GAG7/zABv/9oAcP/GAHH/xgBy/8YAc//oAHT/ygB1/8oAdv/KAHf/ygB4/+AAef/gAHr/4ACp/8MAtf/oALf/6AC8/9QAvf/4AMP/8gATABv/bwAs/7oALv/0ADP/4AA0/9wANf/WADb/1gA4/+oATv/aAFT/1ABl/3UAbv+lAG//igBz/6AAmP/kAKH/8ACn/7wAqf+rAL3/wwBCAAH/5AAC/+QAA//kAAT/5AAF/+QABv/kAAf/5AAI/+QACv/qAAv/6gAU/+oAG//oACH/6gAi/+oAI//qACT/6gAl/+oAJv/qACf/6gAq/+oALf/oADP/6AA0//QANf/uADb/6gA3/+oAOP/kADn/4gA6/+IAO//iADz/4gA9/+IAPv/iAD//4gBA/+IAQv/iAEP/4gBE/+IARv/iAEf/4gBI/+IASf/iAEr/4gBL/+EATP/iAFr/4gBb/+IAXP/iAF3/4gBe/+IAX//iAGD/4gBj/+IAZ//hAG3/5ABu/+oAcP/kAHH/5ABy/+QAdP/hAHX/4QB2/+EAd//hAKEABgCp/+EAvP/iAAcAS//+AGf//gBu//4AdP/+AHX//gB2//4Ad//+AAIAb//9AKn/5gADAG7/+gBv//EAqQAQAAEAVAA0AAEAbv/4AAEAVAA/ADwAOf/lADr/5QA7/+UAPP/lAD3/5QA+/+UAP//lAED/5QBC/+UAQ//lAET/5QBG/+UAR//lAEj/5QBJ/+UASv/lAEv/3gBM/+UATv/uAFT/7gBX//AAWP/wAFn/8ABa/+UAW//lAFz/5QBd/+UAXv/lAF//5QBg/+UAYf/wAGL/8ABj/+UAZP/wAGX/5ABn/94AaP/uAGn/7gBq/+4Aa//uAGz/7gBt/98Abv/fAG//3ABw/98Acf/fAHL/3wBz/+QAdP/eAHX/3gB2/94Ad//eAHj/7gB5/+4Aev/uAJr/8ACb//AAof/iAKn/xgC8/+UAAwBUAFIAuv/rALv/6wBDADn/3wA6/98AO//fADz/3wA9/98APv/fAD//3wBA/98AQf/kAEL/3wBD/98ARP/fAEb/3wBH/98ASP/fAEn/3wBK/98AS//tAEz/3wBN/+4ATv/uAFT/7wBV/+4AVv/uAFf/8ABY//AAWf/wAFr/3wBb/98AXP/fAF3/3wBe/98AX//fAGD/3wBh//AAYv/wAGP/3wBk//AAZf/kAGf/7QBo/+4Aaf/uAGr/7gBr/+4AbP/uAG3/5gBu/+kAb//oAHD/5gBx/+YAcv/mAHP/5AB0/+0Adf/tAHb/7QB3/+0AeP/uAHn/7gB6/+4Amv+zAJv/swCn/74Aqf/OALUAEgC3ABIAvP/fAL3/7QACALr/6gC7/+oABgBl//IAbv/wAG//7ABz//gAqf/mAK7/3AAoADn/8gA6//IAO//yADz/8gA9//IAPv/yAD//8gBA//IAQv/yAEP/8gBE//IARv/yAEf/8gBI//IASf/yAEr/8gBM//IATv/4AFr/8gBb//IAXP/yAF3/8gBe//IAX//yAGD/8gBj//IAZf/0AG3/8ABu/+oAb//yAHD/8ABx//AAcv/wAHP/+ACa/98Am//fAK7/5AC6//0Au//9ALz/8gAqADn/8QA6//EAO//xADz/8QA9//EAPv/xAD//8QBA//EAQv/xAEP/8QBE//EARv/xAEf/8QBI//EASf/xAEr/8QBL/+wATP/xAFr/8QBb//EAXP/xAF3/8QBe//EAX//xAGD/8QBj//EAZf/wAGf/7ABt/+wAbv/yAG//5gBw/+wAcf/sAHL/7AB0/+wAdf/sAHb/7AB3/+wAqf/lALr//QC7//0AvP/xADwAOf/mADr/5gA7/+YAPP/mAD3/5gA+/+YAP//mAED/5gBB//QAQv/mAEP/5gBE/+YARv/mAEf/5gBI/+YASf/mAEr/5gBL//gATP/mAE3/9ABO//IAVP/yAFX/9ABW//QAV//0AFj/9ABZ//QAWv/mAFv/5gBc/+YAXf/mAF7/5gBf/+YAYP/mAGH/9ABi//QAY//mAGT/9ABl/+4AZ//4AG3/7gBu/+QAb//kAHD/7gBx/+4Acv/uAHP/6gB0//gAdf/4AHb/+AB3//gAmv+8AJv/vACc//IAnf/yAKn/3QCu/9wAsP/uALL/9gC8/+YAIgA5//cAOv/3ADv/9wA8//cAPf/3AD7/9wA///cAQP/3AEL/9wBD//cARP/3AEb/9wBH//cASP/3AEn/9wBK//cAS//0AEz/9wBa//MAW//3AFz/9wBd//cAXv/3AF//9wBg//cAY//3AGf/9AB0//QAdf/0AHb/9AB3//QApwASAKn/6QC8//cACwBl/+4Abv/yAG//5gBz/+4AoQAsAKUAEgCn/+wAqf/MAK4AOACwADYAsgA4AAQAZf/2AG//+QBz//IAqf/tAAYAgP/+AIX/2gCa/+UAm//lALr/3gC7/94AAQCF//kAAgCF/+YAqf/gAAMAhf/sAJr/5ACb/+QACgB//9kAgP/zAIL/7ACD//IAhf/PAIf/5wCa/9cAm//XALr/wgC7/8IAAwCF/+EAmv/kAJv/5AAGAH//5wCB//QAhf/fAIf/7AC6/8kAu//JAA8Afv/vAID/9gCB/+sAgv/ZAIT/3QCF//EAhv/qAIf/7gCa/7wAm/+8AKn/ywC6ABcAuwAXAMX/7gDm/+4ABwB//+4AgP/3AIH/7QCF/+MAh//0ALr/5QC7/+UACwB///cAgP/2AIH/9wCC/+0AhP/jAIX/3wCG/+8Amv+5AJv/uQC6//0Au//9AAwAAf/kAAL/5AAD/+QABP/kAAX/5AAG/+QAB//kAAj/5AAb/+QALf/wADb/5AA3/+QACwAz/7EANP/IAFQAJABu/98Afv/lAH//rgCC/+AAhP/kAIX/wwCH/8wApf+8AAYALf/kADP/7gA0/+4ANv/cADf/3ABUAFkAOQAB/+MAAv/jAAP/4wAE/+MABf/jAAb/4wAH/+MACP/jAAr/5wAL/+cAFP/nABv/3wAh/+cAIv/nACP/5wAk/+cAJf/nACb/5wAn/+cAKv/nAC3/oQAu/+0AL//tADD/7QAx/+0AMv/tADP/wAA0/8gANv+jADf/owA5//UAOv/1ADv/9QA8//UAPf/1AD7/9QA///UAQP/1AEL/9QBD//UARP/1AEb/9QBH//UASP/1AEn/9QBK//UATP/1AFQAMABa//UAW//1AFz/9QBd//UAXv/1AF//9QBg//UAY//1ALz/9QBhAAH/xgAC/8YAA//GAAT/xgAF/8YABv/GAAf/xgAI/8YACQAOAAr/5QAL/+UADAAOAA0ADgAOAA4ADwAOABAADgARAA4AEgAOABMADgAU/+UAFQAOABYADgAXAA4AGAAOABkADgAaAA4AG/+yABwADgAdAA4AHgAOAB8ADgAgAA4AIf/lACL/5QAj/+UAJP/lACX/5QAm/+UAJ//lACgADgApAA4AKv/lACsADgA5/8wAOv/MADv/zAA8/8wAPf/MAD7/zAA//8wAQP/MAEL/zABD/8wARP/MAEb/zABH/8wASP/MAEn/zABK/8wAS//uAEz/zABX/9YAWP/WAFn/1gBa/8wAW//MAFz/zABd/8wAXv/MAF//zABg/8wAYf/WAGL/1gBj/8wAZP/WAGX/1QBn/+4AaP/oAGn/6ABq/+gAa//oAGz/6ABt/+IAbv/iAHD/4gBx/+IAcv/iAHP/5AB0/+4Adf/uAHb/7gB3/+4AeP/oAHn/6AB6/+gAvP/MAMMADgBGAAH/2AAC/9gAA//YAAT/2AAF/9gABv/YAAf/2AAI/9gACgANAAsADQAUAA0AG//HACEADQAiAA0AIwANACQADQAlAA0AJgANACcADQAqAA0ALP/iAC3/sgAz/7wANP/VADX/wwA2/6sAN/+rADj/4QA5ABAAOgAQADsAEAA8ABAAPQAQAD4AEAA/ABAAQAAQAEIAEABDABAARAAQAEYAEABHABAASAAQAEkAEABKABAAS//tAEwAEABaABAAWwAQAFwAEABdABAAXgAQAF8AEABgABAAYwAQAGf/7QBt/+YAb//lAHD/5gBx/+YAcv/mAHP/6QB0/+0Adf/tAHb/7QB3/+0Af//KAID/5ACB/8gAhf+zALwAEAASAAr/9AAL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"
let OUTFIT_LIGHT = CGFont(CGDataProvider(data: Data(base64Encoded: OUTFIT_LIGHT_B64)! as CFData)!)!
let OUTFIT_REGULAR = CGFont(CGDataProvider(data: Data(base64Encoded: OUTFIT_REGULAR_B64)! as CFData)!)!
func F(_ size: CGFloat, _ w: NSFont.Weight = .regular) -> NSFont {
  CTFontCreateWithGraphicsFont(w.rawValue <= NSFont.Weight.light.rawValue ? OUTFIT_LIGHT : OUTFIT_REGULAR, size, nil, nil) as NSFont
}
var DECK_N = 7                       // cards shown in your colors: as many as fit, set once the screen size is known
// K, in your colors: the first color picked is the text, the second the background. Pick them to see the contrast.
var pair: [V3] = []
final class DeckView: NSView {
  var sel = 0
  override func draw(_ r: NSRect) {
    NSColor.white.setFill(); bounds.fill()
    let shown = Array(picks.suffix(DECK_N)), cw: CGFloat = 200, ch: CGFloat = 220, gap: CGFloat = 28
    let x0 = bounds.midX - (CGFloat(shown.count) * (cw + gap) - gap) / 2, y0 = bounds.midY - 110
    for (i, p) in shown.enumerated() {
      let lift: CGFloat = i == sel ? 14 : 0
      let card = NSRect(x: x0 + CGFloat(i) * (cw + gap), y: y0 + lift, width: cw, height: ch + 74)
      NSColor(srgbRed: p.c.0, green: p.c.1, blue: p.c.2, alpha: 1).setFill()
      NSRect(x: card.minX, y: card.maxY - ch, width: cw, height: ch).fill()
      func t(_ s: String, _ y: CGFloat, _ f: NSFont, _ g: CGFloat) {
        NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: NSColor(white: g, alpha: 1)]).draw(at: NSPoint(x: card.minX + 14, y: card.minY + y))
      }
      let txt = FORMATS[fmt](p.c)
      t(txt, 40, F(fitSize(txt, fmt == 0 ? 17 : 13, .semibold, 172), .semibold), 0.07)
      t(String(format: "%04d", p.n), 10, F(11, .regular), 0.65)
    }
    let s = picks.isEmpty ? L("no colors yet. press esc and hold something against the top of the screen.", "henüz renk yok. esc'ye bas ve ekranın üst kenarına bir şey tut.") : (TR ? "kayıtlı: \(picks.count) renk" : "saved: \(picks.count) color\(picks.count == 1 ? "" : "s")")
    let a = NSAttributedString(string: s, attributes: [.font: F(15, .medium), .foregroundColor: NSColor(white: 0.3, alpha: 1)])
    a.draw(at: NSPoint(x: bounds.midX - a.size().width / 2, y: picks.isEmpty ? bounds.midY : 112))
    if !picks.isEmpty {
      let g = NSAttributedString(string: L("click or ← → to choose   ·   return copies   ·   delete removes   ·   esc goes back", "seçmek için tıkla ya da ← →   ·   return kopyalar   ·   delete siler   ·   esc geri döner"),
                                 attributes: [.font: F(13), .foregroundColor: NSColor(white: 0.45, alpha: 1)])
      g.draw(at: NSPoint(x: bounds.midX - g.size().width / 2, y: 84))
      // the pair: text on background, with the WCAG ratio and grade, or a hint for the second pick
      if pair.count == 2 {
        let r = contrast(pair[0], pair[1])
        let line = String(format: L("text %@ on %@: %.1f:1 %@", "metin %@ üstünde %@: %.1f:1 %@"), hexOf(pair[0]), hexOf(pair[1]), r, grade(r))
        let pl = NSAttributedString(string: line, attributes: [.font: F(15, .medium), .foregroundColor: NSColor(white: 0.2, alpha: 1)])
        pl.draw(at: NSPoint(x: bounds.midX - pl.size().width / 2, y: 142))
      } else if pair.count == 1 {
        let pl = NSAttributedString(string: L("text \(hexOf(pair[0])). now pick the background and press k.", "metin \(hexOf(pair[0])). şimdi zemini seç ve k'ye bas."), attributes: [.font: F(15, .medium), .foregroundColor: NSColor(white: 0.3, alpha: 1)])
        pl.draw(at: NSPoint(x: bounds.midX - pl.size().width / 2, y: 142))
      }
    }
  }
  override func mouseDown(with e: NSEvent) {
    let pt = convert(e.locationInWindow, from: nil), n = min(picks.count, DECK_N), cw: CGFloat = 200, gap: CGFloat = 28
    let x0 = bounds.midX - (CGFloat(n) * (cw + gap) - gap) / 2, i = Int(floor((pt.x - x0) / (cw + gap)))
    guard i >= 0, i < n, pt.x - x0 - CGFloat(i) * (cw + gap) <= cw, abs(pt.y - bounds.midY) < 170 else { return }
    sel = i; needsDisplay = true
    if e.clickCount == 2 { deckCopy() }
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

// "How it works": a thin line from the notch to the sensor's live readings, then three tiles showing the path of the
// light: white light from the screen, the color that bounces back (your last one), and what the sensor read.
var lastBounce: V3? = nil
final class HowView: NSView {
  let live = NSTextField(labelWithString: ""), colorTile = NSView(), readTile = NSTextField(labelWithString: "")
  init(frame: NSRect, notchDepth: CGFloat) {
    super.init(frame: frame)
    wantsLayer = true; layer?.backgroundColor = NSColor.white.cgColor
    let W = frame.width, H = frame.height, ink = NSColor(white: 0.07, alpha: 1), soft = NSColor(white: 0.46, alpha: 1)
    func y(_ top: CGFloat, _ h: CGFloat) -> CGFloat { H - (H / 2 + top - 491) - h }    // laid out for a screen 982 points tall, kept centered
    func label(_ s: String, _ f: NSFont, _ c: NSColor, _ r: NSRect, _ align: NSTextAlignment = .left, kern: CGFloat = 0, lh: CGFloat = 1) -> NSTextField {
      let p = NSMutableParagraphStyle(); p.alignment = align; p.lineHeightMultiple = lh
      let t = NSTextField(labelWithString: ""); t.maximumNumberOfLines = 0; t.lineBreakMode = .byWordWrapping
      t.attributedStringValue = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c, .kern: kern, .paragraphStyle: p])
      t.frame = r; addSubview(t); return t
    }
    // the label, hanging from the notch
    let top = H - max(notchDepth, 24)
    let line = NSView(frame: NSRect(x: W / 2 - 0.5, y: top - 64, width: 1, height: 56)); line.wantsLayer = true
    line.layer?.backgroundColor = NSColor(white: 0, alpha: 0.28).cgColor; addSubview(line)
    _ = label(L("light sensor, beside the camera", "ışık sensörü, kameranın yanında"), F(13, .medium), ink, NSRect(x: 0, y: top - 92, width: W, height: 18), .center)
    live.font = F(12, .regular); live.textColor = soft; live.alignment = .center
    live.frame = NSRect(x: 0, y: top - 112, width: W, height: 16); addSubview(live)
    // the title and the three tiles
    _ = label(L("how it sees color", "nasıl renk görür"), F(30, .light), ink, NSRect(x: 0, y: y(262, 38), width: W, height: 38), .center, kern: -0.5)
    let T: CGFloat = 192, gap: CGFloat = 64, x0 = W / 2 - (3 * T + 2 * gap) / 2, ty = y(340, T)
    let caps = [L("the screen shines white light on it.", "ekran üzerine beyaz ışık tutar."), L("it bounces back its own color.", "kendi rengini geri yansıtır."), L("the sensor beside the camera reads that light.", "kameranın yanındaki sensör bu ışığı okur.")]
    for i in 0..<3 {
      let x = x0 + CGFloat(i) * (T + gap)
      let tile = i == 1 ? colorTile : NSView()
      tile.frame = NSRect(x: x, y: ty, width: T, height: T); tile.wantsLayer = true
      let l = tile.layer!; l.cornerRadius = 18; l.masksToBounds = false
      switch i {
      case 0:  // the white light: a white tile with a hairline edge, since the page is white too
        l.backgroundColor = NSColor.white.cgColor; l.borderWidth = 1; l.borderColor = NSColor(white: 0.86, alpha: 1).cgColor
      case 1: break  // the color it bounced back, filled in by refresh()
      default:
        l.backgroundColor = NSColor(white: 0.91, alpha: 1).cgColor
      }
      addSubview(tile)
      _ = label(String(format: "%02d", i + 1), F(12, .medium), NSColor(white: 0.54, alpha: 1),
                NSRect(x: x, y: ty - 40, width: T, height: 16))
      _ = label(caps[i], F(15), ink, NSRect(x: x, y: ty - 92, width: T, height: 44), lh: 1.15)
      if i < 2 { _ = label("→", F(18, .light), NSColor(white: 0.62, alpha: 1), NSRect(x: x + T, y: ty + T / 2 - 12, width: gap, height: 24), .center) }
    }
    readTile.font = F(17, .medium); readTile.textColor = NSColor(white: 0.2, alpha: 1)
    readTile.maximumNumberOfLines = 3; readTile.frame = NSRect(x: x0 + 2 * (T + gap) + 26, y: ty + T / 2 - 44, width: T - 40, height: 88); addSubview(readTile)
    _ = label(L("the screen blinks black once to read the room's own light, and that light is taken out. it's the sensor macOS uses for True Tone. the camera stays off.", "ekran bir kez kararır ve odanın kendi ışığı okunur, bu ışık çıkarılır. macOS'in True Tone için kullandığı sensör bu. kamera kapalı kalır."),
              F(14), soft, NSRect(x: W / 2 - 260, y: y(690, 44), width: 520, height: 44), .center, lh: 1.25)
    // the way back: a pill-shaped button right under the text
    let back = NSMutableAttributedString(string: "[esc]   ", attributes: [.font: F(13), .foregroundColor: NSColor.white])
    back.append(NSAttributedString(string: L("back to measuring", "ölçmeye dön"), attributes: [.font: F(15), .foregroundColor: NSColor.white]))
    let b = KeyButton(title: "", target: nil, action: nil)
    b.isBordered = false; b.refusesFirstResponder = true; b.attributedTitle = back
    b.target = b; b.action = #selector(KeyButton.go); b.run = { toggleHow() }
    let bw = b.fittingSize.width + 44
    b.frame = NSRect(x: W / 2 - bw / 2, y: y(770, 40), width: bw, height: 40)
    b.wantsLayer = true; b.layer?.cornerRadius = 20; b.layer?.backgroundColor = NSColor(white: 0.07, alpha: 1).cgColor
    addSubview(b)
  }
  required init?(coder: NSCoder) { fatalError() }
  // before it opens: your last color and what the sensor read for it (a red hat's numbers until you've measured one)
  func refresh() {
    let c = picks.last?.c ?? (0.867, 0.239, 0.302), r = lastBounce ?? (57.2, 33.0, 13.2)
    colorTile.layer?.backgroundColor = ns(c).cgColor
    let p = NSMutableParagraphStyle(); p.lineHeightMultiple = 1.5
    readTile.attributedStringValue = NSAttributedString(string: String(format: "X   %.1f\nY   %.1f\nZ   %.1f", r.0, r.1, r.2),
      attributes: [.font: F(17, .medium), .foregroundColor: NSColor(white: 0.2, alpha: 1), .paragraphStyle: p])
  }
  // the live line: what the sensor reads right now, and the color temperature of the room's light
  func update(_ v: V3) {
    let sum = v.0 + v.1 + v.2
    var k = ""
    if sum > 0.5 {
      let x: Double = v.0 / sum, y: Double = v.1 / sum
      let n: Double = (x - 0.3320) / (0.1858 - y)
      let cct: Double = ((449.0 * n + 3525.0) * n + 6823.3) * n + 5520.33     // McCamy's formula
      k = String(format: "   ·   %.0f K", cct)
    }
    live.stringValue = String(format: "X %.1f   Y %.1f   Z %.1f", v.0, v.1, v.2) + k
  }
  override func mouseDown(with e: NSEvent) { toggleHow() }
}

// MARK: the window
final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
// the menu bar: nocamera's name, its About box (where the credit to Cody Collier is), and Quit
// the app menu's "open at login" item: nocamera starts when you log in, once this is on (macOS 13 and later)
final class MenuActions: NSObject {
  @objc func toggleLogin(_ sender: NSMenuItem) {
    let svc = SMAppService.mainApp
    do {
      if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
    } catch {
      alert(L("couldn't change the login item", "girişte açılma değiştirilemedi"), error.localizedDescription)
    }
    if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
  }
}
let menuActions = MenuActions()
let mainMenu = NSMenu(), appMenu = NSMenu(), appItem = NSMenuItem()
appMenu.addItem(withTitle: L("about nocamera", "nocamera hakkında"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
appMenu.addItem(.separator())
let loginItem = NSMenuItem(title: L("open at login", "girişte aç"), action: #selector(MenuActions.toggleLogin(_:)), keyEquivalent: "")
loginItem.target = menuActions; loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
appMenu.addItem(loginItem); appMenu.addItem(.separator())
appMenu.addItem(withTitle: L("quit nocamera", "nocamera'yı kapat"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu; mainMenu.addItem(appItem); app.mainMenu = mainMenu
// the MacBook's own screen, where the sensor is (an external display can't light the object)
func isBuiltIn(_ s: NSScreen) -> Bool {
  (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
}
guard let screen = NSScreen.screens.first(where: isBuiltIn) else {
  fail(L("nocamera needs the macbook's own screen", "nocamera macbook'un kendi ekranını gerektirir"), [L("it reads the light sensor next to the camera.", "kameranın yanındaki ışık sensörünü okur."), L("open the lid and run it again.", "kapağı açıp nocamera'yı yeniden çalıştır.")], code: 1)
}
let W = screen.frame.width, H = screen.frame.height
DECK_N = max(1, min(7, Int(W - 68) / 228))
// Everything it says while you hold something up sits in the lower half, since the top is covered by what you hold.
let promptY = round(H * 0.36)
// the "copied" notice sits near the top edge, below the menu bar: the middle of the screen is where the color shows
let flashY = H - 84
let win = KeyWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
win.backgroundColor = .white; win.collectionBehavior = [.fullScreenPrimary]
let root = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H)); win.contentView = root
let light = LightView(frame: root.bounds); root.addSubview(light)
let prompt = label(24, .medium), copied = label(14, .medium), name = label(56, .light), meta = label(15)
let sensorL = label(11), brand = label(15)
prompt.alignment = .center; copied.alignment = .center; sensorL.alignment = .right
prompt.frame = NSRect(x: 0, y: promptY, width: W, height: 58)
let pill = NSView(frame: NSRect(x: W / 2 - 52, y: flashY, width: 104, height: 30))
pill.wantsLayer = true; pill.layer?.cornerRadius = 15; pill.alphaValue = 0
copied.frame = NSRect(x: 0, y: 6, width: 104, height: 18); copied.alphaValue = 1
pill.addSubview(copied)
name.frame = NSRect(x: 53, y: 104 + 28, width: W * 0.6, height: 68)
meta.frame = NSRect(x: 56, y: 104, width: W / 2, height: 22)
sensorL.frame = NSRect(x: W / 2, y: 66, width: W / 2 - 56, height: 16)   // above the row of keys, so they never overlap
brand.stringValue = "[yeqq]"; brand.frame = NSRect(x: 56, y: 34, width: 90, height: 24)
for v in [prompt, pill, name, meta, sensorL] as [NSView] { root.addSubview(v) }
root.addSubview(brand)
let sub = label(15), arrow = label(22, .light)
sub.alignment = .center; sub.frame = NSRect(x: W / 2 - 340, y: promptY - 88, width: 680, height: 84)
sub.maximumNumberOfLines = 3; sub.lineBreakMode = .byWordWrapping
arrow.alignment = .center; arrow.stringValue = "↑"; arrow.frame = NSRect(x: 0, y: promptY + 62, width: W, height: 28)
root.addSubview(sub); root.addSubview(arrow)
// the keys along the bottom; each one is also a button
final class KeyButton: NSButton {
  var run: () -> Void = {}
  @objc func go() { run() }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
let hintBar = NSStackView(); hintBar.orientation = .horizontal; hintBar.spacing = 22; hintBar.alphaValue = 0
var hintButtons: [(KeyButton, String)] = []
func addHint(_ key: String, _ run: @escaping () -> Void) {
  let b = KeyButton(title: "", target: nil, action: nil)
  b.isBordered = false; b.refusesFirstResponder = true; b.target = b; b.action = #selector(KeyButton.go)
  b.run = { if hintBar.alphaValue > 0.5 { run() } }     // hidden while measuring, so a click there does nothing
  hintBar.addArrangedSubview(b); hintButtons.append((b, key))
}
// the words for each key; they follow the language, and M says whether sound is on
func hintText(_ key: String) -> String {
  switch key {
  case "esc": return L("quit", "çık")
  case "D": return L("your colors", "renklerin")
  case "C": return L("copy as hex, rgb, hsl, oklch, swiftui or uikit", "hex, rgb, hsl, oklch, swiftui ya da uikit olarak kopyala")
  case "E": return L("copy all your colors", "bütün renklerini kopyala")
  case "P": return L("save palette (.gpl or .css)", "palet kaydet (.gpl ya da .css)")
  case "w": return L("calibrate white", "beyazı yeniden ölçtür")
  case "?": return L("how it works", "nasıl çalışır")
  case "M": return sfx.on ? L("sound on", "ses açık") : L("sound off", "ses kapalı")
  case "T": return TR ? "english" : "türkçe"
  default: return ""
  }
}
func paintHints(_ ink: NSColor) {
  for (b, key) in hintButtons {
    let a = NSMutableAttributedString(string: "[" + key + "]  ", attributes: [.font: F(13), .foregroundColor: ink])
    a.append(NSAttributedString(string: hintText(key), attributes: [.font: F(13), .foregroundColor: ink.withAlphaComponent(0.75)]))
    b.attributedTitle = a
  }
}
root.addSubview(hintBar)
// the [yeqq] mark opens the portfolio (a transparent button over it)
let logoLink = KeyButton(title: "", target: nil, action: nil)
logoLink.isBordered = false; logoLink.isTransparent = true; logoLink.refusesFirstResponder = true
logoLink.target = logoLink; logoLink.action = #selector(KeyButton.go); logoLink.frame = brand.frame.insetBy(dx: -6, dy: -6)
logoLink.run = { if brand.alphaValue > 0.5 { NSWorkspace.shared.open(URL(string: "https://yeqq.com.tr")!) } }
root.addSubview(logoLink)
// "nocamera" beside the mark; a click opens the portfolio too
let site = KeyButton(title: "", target: nil, action: nil)
site.isBordered = false; site.refusesFirstResponder = true; site.target = site; site.action = #selector(KeyButton.go)
site.run = { if site.alphaValue > 0.5 { NSWorkspace.shared.open(URL(string: "https://yeqq.com.tr")!) } }
site.alphaValue = 0; root.addSubview(site)
func paintSite(_ ink: NSColor) {
  site.attributedTitle = NSAttributedString(string: "nocamera", attributes: [.font: F(13), .foregroundColor: ink.withAlphaComponent(0.6)])
  site.frame = NSRect(x: 56 + brand.fittingSize.width + 14, y: 36, width: site.fittingSize.width, height: 20); layoutHints()
}
// at the right margin, unless that would run into the nocamera link on a narrow screen (or one set to larger text)
func layoutHints() {
  let w = hintBar.fittingSize.width
  // the footer is one row, space-between: [yeqq] and nocamera on the left, the keys on the right, all centered at y 46
  hintBar.frame = NSRect(x: max(W - 56 - w, site.frame.maxX + 28), y: 34, width: w, height: 24)
}
// Progress while you hold it up: one long line just under the word, from the moment it finds something to the
// color. It stays on screen through the black blink, since the sensor only sees the light at the top. Its label is
// used only by the brightness meter.
let PW = round(min(560, W * 0.4))
let progWrap = NSView(frame: NSRect(x: W / 2 - PW / 2, y: promptY - 40, width: PW, height: 44)); progWrap.alphaValue = 0
let progLabel = label(14, .medium); progLabel.alphaValue = 1; progLabel.alignment = .center
progLabel.textColor = NSColor(white: 0.5, alpha: 1); progLabel.frame = NSRect(x: 0, y: 14, width: PW, height: 20)
progWrap.wantsLayer = true; progWrap.addSubview(progLabel)
let track = CALayer(), fill = CALayer()
track.frame = CGRect(x: 0, y: 0, width: PW, height: 4); track.cornerRadius = 2; track.backgroundColor = NSColor(white: 0.5, alpha: 0.28).cgColor
fill.frame = CGRect(x: 0, y: 0, width: 0, height: 4); fill.cornerRadius = 2; fill.backgroundColor = NSColor(white: 0.5, alpha: 1).cgColor
progWrap.layer?.addSublayer(track); progWrap.layer?.addSublayer(fill)
root.addSubview(progWrap)
// right under the word while measuring; under the two lines of explanation for the brightness meter
func placeProgress(underSub: Bool) { progWrap.setFrameOrigin(NSPoint(x: W / 2 - PW / 2, y: underSub ? promptY - 150 : promptY - 40)) }
func tintProgress(_ c: NSColor) {
  progLabel.textColor = c; fill.backgroundColor = c.cgColor; track.backgroundColor = c.withAlphaComponent(0.25).cgColor
}
func progress(_ f: Double, _ text: String) {
  CATransaction.begin(); CATransaction.setDisableActions(true)
  fill.frame = CGRect(x: 0, y: 0, width: PW * max(0, min(1, f)), height: 4)
  CATransaction.commit()
  if progLabel.stringValue != text { progLabel.stringValue = text }
}
let deck = DeckView(frame: root.bounds); deck.isHidden = true; root.addSubview(deck)
var how = HowView(frame: root.bounds, notchDepth: screen.safeAreaInsets.top); how.isHidden = true; root.addSubview(how)
func overlayOpen() -> Bool { !deck.isHidden || !how.isHidden }
win.setFrame(screen.frame, display: true)
win.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
app.presentationOptions = [.hideDock, .hideMenuBar]
NSCursor.setHiddenUntilMouseMoves(true)

// the portfolio's own easing (--ease in variables.css: cubic-bezier(0.76, 0, 0.24, 1)), for every fade
func fade(_ v: NSView, _ a: CGFloat, _ d: Double = 0.45) {
  NSAnimationContext.runAnimationGroup { c in c.duration = d; c.timingFunction = CAMediaTimingFunction(controlPoints: 0.76, 0, 0.24, 1); v.animator().alphaValue = a }
}

// MARK: sound: short tones generated here rather than loaded from files (mallet notes, a rising chord, a drop). M turns them off.
final class Sfx {
  let engine = AVAudioEngine(), fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
  var players: [AVAudioPlayerNode] = [], riser = AVAudioPlayerNode(), next = 0, buf: [String: AVAudioPCMBuffer] = [:], on = true
  init() {
    for p in (0..<5).map({ _ in AVAudioPlayerNode() }) + [riser] { engine.attach(p); engine.connect(p, to: engine.mainMixerNode, format: fmt); if p !== riser { players.append(p) } }
    engine.mainMixerNode.outputVolume = 0.7
  }
  func start() { if (try? engine.start()) != nil { (players + [riser]).forEach { $0.play() } } }
  func make(_ name: String, _ dur: Double, _ f: (Double) -> Double) {
    let n = AVAudioFrameCount(dur * 48_000), b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
    b.frameLength = n
    for i in 0..<Int(n) { let v = Float(f(Double(i) / 48_000)); b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v }
    buf[name] = b
  }
  func play(_ name: String) {
    guard on, engine.isRunning, let b = buf[name] else { return }
    let p = players[next]; next = (next + 1) % players.count
    p.scheduleBuffer(b, at: nil, options: .interrupts)
  }
  func rise() { guard on, engine.isRunning, let b = buf["rise"] else { return }; riser.scheduleBuffer(b, at: nil, options: .interrupts); riser.volume = 1 }
  func stopRise() { riser.stop(); riser.play() }
}
let sfx = Sfx()
// a mallet: a soft attack and the partials of a wooden bar (1 : 3.93 : 9.2), each dying away faster than the last
func mallet(_ t: Double, _ f: Double, _ d: Double) -> Double {
  guard t >= 0 else { return 0 }
  let p1 = sin(2 * .pi * f * t) * exp(-t / d)
  let p2 = 0.32 * sin(2 * .pi * f * 3.93 * t) * exp(-t / (d * 0.35))
  let p3 = 0.08 * sin(2 * .pi * f * 9.2 * t) * exp(-t / (d * 0.12))
  return min(1, t / 0.003) * (p1 + p2 + p3)
}
sfx.make("tick", 0.08) { 0.09 * mallet($0, 2_637, 0.02) }                                          // a key, a step
sfx.make("lock", 0.5) { 0.2 * (mallet($0, 1_318.5, 0.12) + 0.8 * mallet($0 - 0.06, 1_975.5, 0.14)) } // it found something
sfx.make("blink", 0.3) { t in                                                                      // the black blink:
  let phase: Double = 2 * Double.pi * (170 * t - 300 * t * t)                                      // a low thump, falling
  return 0.4 * sin(phase) * exp(-t / 0.06) * min(1, t / 0.004)
}
sfx.make("rise", 2.0) { t in                                                                       // the measurement:
  let g = pow(2, t / 1.9), env = min(1, t / 0.35) * max(0, min(1, (1.95 - t) / 0.15))              // a chord rising an octave
  let trem = 1 + 0.12 * sin(2 * .pi * 5 * t), k = 2 * Double.pi * 220 * (1.9 / log(2)) * (g - 1)
  return 0.035 * env * trem * (sin(k) + 0.5 * sin(1.5 * k) + 0.35 * sin(2 * k))
}
sfx.make("done", 1.6) { t in                                                                       // got it: four notes up
  let notes: [(Double, Double)] = [(1_046.5, 0), (1_318.5, 0.07), (1_568, 0.14), (2_093, 0.21)]
  var v = 0.0
  for (f, o) in notes { v += 0.17 * mallet(t - o, f, 0.45) }
  let after = max(0, t - 0.2), swell = min(1, after / 0.15) * exp(-after / 0.7)                   // and a soft chord under them
  for (f, _) in notes.prefix(3) { v += 0.018 * swell * sin(2 * .pi * f * t) }
  return v
}
sfx.make("pop", 0.12) { t in                                                                       // copied: a water drop
  let phase: Double = 2 * Double.pi * (600 * t + 8_000 * t * t)
  return 0.17 * sin(phase) * exp(-t / 0.03) * min(1, t / 0.002)
}
sfx.make("fail", 0.6) { 0.16 * (mallet($0, 880, 0.15) + mallet($0 - 0.12, 698.5, 0.2)) }          // try again: two notes down
sfx.start()
// headphones plugged in or unplugged: the engine stops, so start it again
NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: sfx.engine, queue: .main) { _ in sfx.start() }
func haptic(_ p: NSHapticFeedbackManager.FeedbackPattern) { NSHapticFeedbackManager.defaultPerformer.perform(p, performanceTime: .now) }

// MARK: the motion sensor (pauses while the Mac is being moved; read-only, no admin password)
var acc: V3 = (0, 0, 0), accSlow: V3 = (0, 0, 0), accSeen = false, lastMove = Date.distantPast, accEnergy = 0.0
do {
  var it: io_iterator_t = 0
  IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it)
  while case let svc = IOIteratorNext(it), svc != 0 {
    for (k, v) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 10_000)] {
      IORegistryEntrySetCFProperty(svc, k as CFString, v as CFNumber)
    }
    IOObjectRelease(svc)
  }
}
let hid = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(hid, [kIOHIDPrimaryUsagePageKey: 0xFF00, kIOHIDPrimaryUsageKey: 3] as CFDictionary)
IOHIDManagerRegisterInputReportCallback(hid, { _, _, _, _, _, report, len in
  guard len >= 18 else { return }
  func i32(_ o: Int) -> Double { var v: Int32 = 0; memcpy(&v, report + o, 4); return Double(Int32(littleEndian: v)) / 65536.0 }
  acc = (i32(6), i32(10), i32(14))
  if !accSeen { accSlow = acc; accSeen = true }
}, nil)
IOHIDManagerScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
IOHIDManagerOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone))
// Moving: sustained motion, not a single bump.
func moving(_ now: Date) -> Bool {
  guard accSeen else { return false }
  accSlow = (accSlow.0 + 0.02 * (acc.0 - accSlow.0), accSlow.1 + 0.02 * (acc.1 - accSlow.1), accSlow.2 + 0.02 * (acc.2 - accSlow.2))
  let dx = acc.0 - accSlow.0, dy = acc.1 - accSlow.1, dz = acc.2 - accSlow.2
  // Pressing something against the screen, a wobbly table or typing gives short jolts that fade within a fraction
  // of a second, while carrying or tilting the Mac keeps going. So this follows a smoothed level of motion (over
  // about a quarter second) with each jolt capped, and only sustained motion counts. Small shifts during a scan
  // are caught anyway by comparing its two white readings.
  let d = min((dx * dx + dy * dy + dz * dz).squareRoot(), 0.3)
  accEnergy += 0.06 * (d - accEnergy)
  if accEnergy > 0.05 { lastMove = now }
  return now.timeIntervalSince(lastMove) < 0.6
}

// MARK: how bright the screen is
// The brightness setting (0 to 1, the one the brightness keys and auto-brightness change), read through
// DisplayServices, the private framework the brightness keys use. Below half, the screen can't reach its cap even at
// its HDR maximum (at 22%, a red hat read 30 times dimmer than at 100%), so nocamera asks for at least half.
typealias GetBrightness = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
let getBrightness: GetBrightness? = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
  .flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetBrightness.self) }
let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
func brightnessSetting() -> Double? {
  guard let f = getBrightness else { return nil }
  var b: Float = 0
  return f(displayID, &b) == 0 ? Double(b) : nil
}
var setting = -1.0, dimBlocked = false, brightNow = -1.0, lastBrightCheck = Date.distantPast

// MARK: the sequence
// The steps: watching → hold (something is close and still) → scan (bright white, one black blink, white again)
// → pour (the color fills the screen) → watching again, over the new color.
//
// How it knows something is there. `room` is what the sensor reads with nothing close. It's learned only while nothing
// is close and kept until the screen or the room changes.
//
// In a dim room the screen is the main light, so a thing held to the glass reads well above the room: the screen's
// light bounces back off it. "There" is far above the room and "gone" is back near it, with a gap between the two
// lines, so a reading that wobbles near one of them can't flip back and forth. A reading that falls is the room
// getting darker (or the screen, once a color fills it), so the room level follows it down.
//
// In a lit room the room's light is most of the reading. A thing pressed flat blocks that light and bounces back
// the screen's, and the two can come out about even, so the level alone can miss it. Two more signs are used there:
//   - a deep fall below the room (something covering the sensor), and
//   - a probe: every 1.3 seconds the glow brightens for a moment. Room light doesn't change with the glow, but light
//     bounced off something against the glass does. If the reading rises with the glow, something is there.
//
// After a measurement it waits for the thing to be taken away before it will measure again.
enum S { case watching, hold, scan, pour }
enum Lock { case rise, cover, probe }              // how it knew something was there
var state = S.watching, t0 = Date(), near = 0, settingWhite = false, measureNow = false, lockKind = Lock.rise, byKey = false
var bg: V3 = (1, 1, 1), chip: V3? = nil, newC: V3 = (1, 1, 1), prox = 0.0, lastSensorText = Date.distantPast
var recent: [Double] = [], samples: [[V3]] = [[], [], []], scanPeak = 1.0, edr = 1.0, live: V3 = (0, 0, 0)
var room = -1.0, armed = true, awayFrames = 0, fails = 0, liftHintAt = Date.distantFuture, lastCancel = Date.distantPast
var cooldownUntil = Date().addingTimeInterval(2.0), msgUntil: Date? = nil, wasMoving = false, sensorMissing = 0
let LIT = 25.0                                     // a room this bright (with the white page) counts as lit
func lit() -> Bool { room >= LIT }
func presentLine() -> Double { max(room * 1.8, room + 10) }
func awayLine() -> Double { max(room * 1.35, room + 5) }
func coverLine() -> Double { lit() ? room * 0.45 : -1 }

// The probe (lit rooms only) compares the reading just before the glow brightens with the reading at its peak. What
// a probe adds with nothing there (the glow's own light reaching the sensor) is learned as it goes: it's taken as
// the second smallest of the last eight. Until a scan has confirmed one, it's assumed to be at most 10%.
let PROBE = 0.6
var probeAt = Date(), probePre: [Double] = [], probeTop: [Double] = [], probeDeltas: [Double] = []
var probeCalibrated = false, probeLast = 0.0, probeBase = 0.0, probeStrong = false
var hits = 0, nopes = 0, lastProbe: Bool? = nil, probeSaysThere = false
func probing() -> Bool { state == .watching && lit() && !overlayOpen() && !dimBlocked }
func probeLevel(_ now: Date) -> Double {           // 0 to 1: how bright the probe has made the glow right now
  guard probing() else { return 0 }
  let x = now.timeIntervalSince(probeAt)
  guard x >= 0, x <= PROBE else { return 0 }
  let s = sin(.pi * x / PROBE); return s * s
}
func inProbe(_ now: Date) -> Bool { let x = now.timeIntervalSince(probeAt); return x >= -0.02 && x < PROBE + 0.3 }
func resetProbe(_ at: Date) { probeAt = at; probePre = []; probeTop = []; hits = 0; nopes = 0; lastProbe = nil; probeSaysThere = false }
// called every frame while probing; returns whether something is there when a probe ends
func probe(_ now: Date, _ y: Double) -> Bool? {
  let x = now.timeIntervalSince(probeAt)
  if x >= -0.2 && x < 0 { probePre.append(y) }
  else if x >= 0.22 && x < 0.4 { probeTop.append(y) }
  else if x >= PROBE + 0.1 {
    probeAt = now.addingTimeInterval(0.6)
    defer { probePre = []; probeTop = [] }
    guard probePre.count >= 6, probeTop.count >= 6 else { return nil }
    let b = probePre.reduce(0, +) / Double(probePre.count), t = probeTop.reduce(0, +) / Double(probeTop.count)
    let d = max(0, t - b)
    probeBase = b; probeLast = d; probeDeltas = Array((probeDeltas + [d]).suffix(8))
    let pool = (probeDeltas + (probeCalibrated ? [] : [0.1 * b])).sorted()
    let empty = pool.count >= 3 ? pool[1] : pool[0]
    probeStrong = d > empty * 3 + max(6, 0.15 * b)
    return d > empty * 2 + max(4, 0.12 * b)
  }
  return nil
}
// the scan's three steps: white (rising from the page's white), black (the blink), then white again. The last
// TAIL seconds of each step are read.
var STEPS: [Double] = [0.55, 0.45, 0.45], RAMP = 0.12, TAIL = 0.2, POUR = 1.25, HOLD = 0.45
var TOTAL: Double { HOLD + STEPS.reduce(0, +) }     // about two seconds from "hold still" to the color
var hintNow = ""
func ease(_ x: Double) -> Double { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }
func linV(_ c: V3) -> V3 { (lin(c.0), lin(c.1), lin(c.2)) }
let PROMPT = L("hold something against the top of the screen", "ekranın üst kenarına bir şey tut"), SUB = L("press it flat on the glass, right where it glows.\nthe screen blinks once, then shows its color.", "camın üstüne düz bastır, tam parladığı yere.\nekran bir kez söner, sonra rengini gösterir.")
func inkNow(gray: Bool = false) -> NSColor {
  if let c = chip { return ns(ink(c), gray ? 0.82 : 1) }
  return NSColor(white: gray ? 0.36 : 0.07, alpha: 1)
}
// the prompt: one large centered line, with up to three lines of plain instructions under it in dark gray
func say(_ s: String, gray: Bool = false, sub subText: String = "") {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: F(46, .light), .kern: -1.3, .foregroundColor: inkNow(gray: gray), .paragraphStyle: center])
  fade(prompt, 1)
  let lines = NSMutableParagraphStyle(); lines.alignment = .center; lines.lineHeightMultiple = 1.3
  let subInk: NSColor = chip.map { ns(ink($0), 0.82) } ?? NSColor(white: 0.27, alpha: 1)
  sub.attributedStringValue = NSAttributedString(string: subText, attributes: [
    .font: F(18), .foregroundColor: subInk, .paragraphStyle: lines])
  fade(sub, subText.isEmpty ? 0 : 1)
}
func scanWord(_ s: String, onBlack: Bool) {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: F(46, .light), .kern: -1.3,
    .foregroundColor: NSColor(white: onBlack ? 0.42 : 0.3, alpha: 1), .paragraphStyle: center])
  prompt.alphaValue = 1
}
func sayIdle() {
  if settingWhite {   // first run on this Mac, or W: two steps, the screen's own light first, then white paper
    if calibStep == 0 {
      say(L("step 1 of 2. take everything off the glass.", "1/2 adım. camdan her şeyi çek."),
          sub: L("then press space. this reads the screen's own light. after this, that light is taken out of every color.", "sonra space'e bas. bu, ekranın kendi ışığını okur. bundan sonra her renkten bu ışık çıkarılır."))
    } else {
      say(L("step 2 of 2. hold white paper against the top of the screen.", "2/2 adım. ekranın üst kenarına beyaz kâğıt tut."),
          sub: L("paper, a white shirt, a napkin. every color is then measured against it.", "kâğıt, beyaz bir tişört ya da peçete. her renk buna göre ölçülür."))
    }
    fade(arrow, 1); return
  }
  if chip == nil { say(PROMPT, sub: SUB); fade(arrow, 1) }
  else { say(L("hold up the next thing", "sıradaki şeyi tut"), gray: true); fade(arrow, 0) }
}
// the corner pieces and the keys take the chip's text color, or gray on the white page
func paintChrome() {
  let k: NSColor = chip.map { ns(ink($0)) } ?? NSColor(white: 0.07, alpha: 1)
  paintHints(chip == nil ? NSColor(white: 0.2, alpha: 1) : k); layoutHints()
  paintSite(chip == nil ? NSColor(white: 0.12, alpha: 1) : k)
  sensorL.textColor = chip == nil ? NSColor(white: 0.45, alpha: 1) : k.withAlphaComponent(0.72)
  brand.textColor = chip.map { ns(ink($0)) } ?? NSColor(white: 0.07, alpha: 1)
  arrow.textColor = chip == nil ? NSColor(white: 0.07, alpha: 0.5) : k.withAlphaComponent(0.7)
  tintProgress(chip == nil ? NSColor(white: 0.46, alpha: 1) : k)
}
func chrome(_ on: Bool, _ d: Double = 0.45) { for v in [brand, site, sensorL, hintBar] as [NSView] { fade(v, on ? 1 : 0, d) } }

func showLabels(_ on: Bool) { for v in [name, meta] as [NSView] { fade(v, on && chip != nil ? 1 : 0, 0.3) } }
func note(_ s: String, sub subText: String = "", for secs: Double = 3) { say(s, gray: false, sub: subText); fade(arrow, 0); msgUntil = Date().addingTimeInterval(secs) }
func backToWatching(cool: Double) {
  state = .watching; near = 0; bg = chip ?? (1, 1, 1); recent = []; measureNow = false
  cooldownUntil = Date().addingTimeInterval(cool)
  chrome(true); showLabels(true); fade(progWrap, 0, 0.25); hintNow = ""; paintChrome(); sfx.stopRise()
  resetProbe(Date().addingTimeInterval(cool + 0.3))
}
var lastStep = -1
func startScan() {
  state = .scan; t0 = Date(); samples = [[], [], []]; lastStep = -1
  for v in [sub, arrow, pill, name, meta, sensorL, brand, site, hintBar] as [NSView] { v.alphaValue = 0 }
  scanWord(L("lighting it", "ışıklandırılıyor"), onBlack: false)
  // light the object with everything the screen can give: it asks for more than any screen can show (see `ref`)
  edr = max(1, Double(screen.maximumExtendedDynamicRangeColorComponentValue)); scanPeak = 16
  setting = brightnessSetting() ?? -1
  tintProgress(NSColor(white: 0.5, alpha: 1))       // reads on both the white and the black
}
// a small pill for short messages, tinted faintly with its own text color so it sits lightly on the color under it
var flashID = 0
func flash(_ text: String, on under: V3? = nil, sound: String = "pop") {
  let c = under ?? chip ?? (1, 1, 1), k = ink(c)
  copied.textColor = ns(k); copied.stringValue = text; copied.alignment = .center
  let tw = ceil(copied.attributedStringValue.size().width) + 34
  pill.frame = NSRect(x: W / 2 - tw / 2, y: flashY, width: tw, height: 30); copied.frame = NSRect(x: 0, y: 6, width: tw, height: 18)
  pill.layer?.backgroundColor = ns(k, isLight(c) ? 0.08 : 0.18).cgColor
  pill.layer?.borderColor = ns(k, isLight(c) ? 0.14 : 0.24).cgColor; pill.layer?.borderWidth = 1
  root.addSubview(pill, positioned: .above, relativeTo: nil)
  fade(pill, 1, 0.25); sfx.play(sound)
  flashID += 1; let id = flashID
  DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if id == flashID { fade(pill, 0, 0.6) } }
}
// the largest size (from `size` down to 9) at which `text` fits in `width`: the longer formats are set smaller
func fitSize(_ text: String, _ size: CGFloat, _ w: NSFont.Weight, _ width: CGFloat) -> CGFloat {
  var z = size
  while z > 9 && NSAttributedString(string: text, attributes: [.font: F(z, w)]).size().width > width { z -= 1 }
  return z
}
// the color's value, large: hex, rgb, hsl or oklch (C switches); the longer ones are set a little smaller
func setValue(_ c: V3) {
  let v = FORMATS[fmt](c)
  name.attributedStringValue = NSAttributedString(string: v, attributes: [
    .font: F(fitSize(v, fmt == 0 ? 56 : 40, .light, name.frame.width), .light), .kern: fmt == 0 ? -1.0 : -0.5, .foregroundColor: name.textColor ?? .black])
}
func showChip(_ c: V3) {
  let k = ink(c), inkC = ns(k)
  let p = Pick(c: c, n: (picks.last?.n ?? 0) + 1, when: Date())
  picks = Array((picks + [p]).suffix(PICKS_MAX)); savePicks()
  let df = DateFormatter(); df.dateFormat = "MMM d, HH:mm"
  // the color's contrast with white and with black, as WCAG ratios: how well text in this color reads on each
  let onWhite = contrast(c, (1, 1, 1)), onBlack = contrast(c, (0, 0, 0))
  let ratio = String(format: L("%.1f:1 on white %@ · %.1f:1 on black %@", "beyaz üstünde %.1f:1 %@ · siyah üstünde %.1f:1 %@"), onWhite, grade(onWhite), onBlack, grade(onBlack))
  meta.stringValue = String(format: "%04d", p.n) + " · " + df.string(from: p.when) + " · " + ratio
  for l in [name, copied] { l.textColor = inkC }
  setValue(c)
  meta.textColor = ns(k, 0.78); paintChrome()
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  for v in [name, meta] as [NSView] { fade(v, 1, 0.5) }; chrome(true, 0.5)
  flash(L("copied ", "kopyalandı ") + FORMATS[fmt](c))
  out("    " + swatch(c) + bold(hexOf(c)) + "  " + dim(L("copied", "kopyalandı"))); shownPicks += 1
}
func finishScan() {
  let w1 = mean(samples[0]), b = mean(samples[1]), w2 = mean(samples[2])
  let w = ((w1.0 + w2.0) / 2, (w1.1 + w2.1) / 2, (w1.2 + w2.2) / 2)
  let d0 = (max(w.0 - b.0, 0), max(w.1 - b.1, 0), max(w.2 - b.2, 0))     // white minus black: the light bounced back, plus the screen's own light
  let d = (max(d0.0 - baseline.0, 0), max(d0.1 - baseline.1, 0), max(d0.2 - baseline.2, 0))   // the screen's own light, measured once with nothing held, taken out
  let drift = abs(w1.1 - w2.1) / max(w.1 - b.1, 1e-6)          // the object moved if the two whites disagree
  if debug { out(String(format: "    brightness %.0f%%, headroom %.2f, room %.1f, white %.1f / %.1f, black %.1f, bounced X %.1f Y %.1f Z %.1f, drift %.0f%%, found by %@", setting * 100, edr, room, w1.1, w2.1, b.1, d.0, d.1, d.2, drift * 100, byKey ? "space" : "\(lockKind)")) }
  if d.1 < (calibrated ? ref.1 * 0.07 : 0.5) {   // before this Mac has its white, any clear reading will do
    room = -1                      // nothing was there after all, so learn the room again from the lit page
    if lockKind == .probe && !byKey { probeCalibrated = true; probeDeltas = [probeLast * 1.2] }    // a probe that found "something" here shows what an empty probe looks like
    backToWatching(cool: 1.2); sfx.play("fail")
    if setting >= 0 && setting < 0.45 {
      note(L("turn the brightness up", "parlaklığı artır"), sub: L("at this brightness the screen is too dim to light it. halfway or brighter works best.", "bu parlaklıkta ekran onu aydınlatamayacak kadar karanlık. parlaklığın yarısı ya da daha parlağı en iyisi.")); return
    }
    note(L("nothing came back", "bir şey geri dönmedi"), sub: L("press it flat on the glass, right where it glows. very dark things can't be read.", "camın üstüne düz bastır, tam parladığı yere. çok koyu şeyler okunamaz.")); return
  }
  if drift > 0.3 {
    fails += 1; backToWatching(cool: 1.2); sfx.play("fail")
    if fails >= 2 { armed = false; liftHintAt = Date().addingTimeInterval(3); note(L("it kept moving", "kıpırdamaya devam etti"), sub: L("take it away, then hold it still against the glass.", "kaldır, sonra camın üstünde sabit tut.")) }
    else { note(L("it moved", "kıpırdadı"), sub: L("keep holding it still. trying again.", "sabit tutmaya devam et. yeniden deneniyor.")) }
    return
  }
  fails = 0
  if settingWhite && calibStep == 0 {   // step 0: the screen's own light, with nothing held, so it can be taken out later
    baseline = d0; calibStep = 1; UserDefaults.standard.set([d0.0, d0.1, d0.2], forKey: BASE_KEY)
    backToWatching(cool: 0.5); sfx.play("tick"); armed = true; sayIdle(); return
  }
  if settingWhite {    // step 1: white paper, which every color is measured against from now on
    ref = d; calibrated = true; calibStep = 0; UserDefaults.standard.set([d.0, d.1, d.2], forKey: WHITE_KEY); settingWhite = false; backToWatching(cool: 0.5); sfx.play("done"); haptic(.generic)
    armed = false; liftHintAt = Date().addingTimeInterval(3.5); note(L("white is set", "beyaz ayarlandı"), sub: L("every color is now measured against it. hold up anything.", "artık her renk buna göre ölçülüyor. herhangi bir şey tut.")); return
  }
  progress(1, ""); fade(progWrap, 0, 0.9); scanWord(L("got it", "tamam"), onBlack: false); sfx.play("done"); haptic(.generic)
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { if state == .pour { fade(prompt, 0, 0.7) } }   // the word fades as the color fills in
  lastBounce = d; newC = rgb(d); state = .pour; t0 = Date(); bg = (1, 1, 1); chip = nil
  armed = false; awayFrames = 0; liftHintAt = Date().addingTimeInterval(POUR + 3)
}

func quit() {
  if shownPicks > 0 { out() }
  out("  ✓ " + bold(L("closed", "kapandı")) + "  " + dim(picks.isEmpty ? L("nothing measured", "hiçbir şey ölçülmedi") : (TR ? "\(picks.count) renk kayıtlı" : "\(picks.count) color\(picks.count == 1 ? "" : "s") saved")))
  if picks.count > 1 { out("    " + picks.suffix(10).map { swatch($0.c) }.joined()) }
  out()
  exit(0)
}
func toggleDeck() {
  guard state == .watching || state == .hold else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  if !how.isHidden { how.isHidden = true }
  deck.sel = max(0, min(picks.count, DECK_N) - 1); deck.isHidden.toggle(); deck.needsDisplay = true
  root.addSubview(hintBar, positioned: .above, relativeTo: deck)
  paintHints(hintInk()); layoutHints()
  if deck.isHidden { cooldownUntil = Date().addingTimeInterval(0.6) }
}
func cycleFormat() {
  guard state == .watching else { return }
  fmt = (fmt + 1) % FORMATS.count
  let target: V3? = deck.isHidden ? chip : deckPick()?.c
  if let c = target {
    if deck.isHidden { setValue(c) }
    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
    flash(L("copied ", "kopyalandı ") + FORMATS[fmt](c), on: onDeck())
  }
  deck.needsDisplay = true
}
// the selected color in your colors (it shows the most recent ones)
func deckPick() -> Pick? {
  let shown = picks.suffix(DECK_N); guard !shown.isEmpty else { return nil }
  return shown[shown.startIndex + min(deck.sel, shown.count - 1)]
}
func toggleHow() {
  guard state == .watching || state == .hold else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  if !deck.isHidden { deck.isHidden = true }
  if how.isHidden { how.refresh(); how.update(live) }
  how.isHidden.toggle(); sfx.play("tick")
  if how.isHidden { cooldownUntil = Date().addingTimeInterval(0.6) }
}
let WHITE: V3 = (1, 1, 1)
func onDeck() -> V3? { deck.isHidden ? nil : WHITE }
func deckCopy() {
  guard !deck.isHidden, let p = deckPick() else { return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](p.c), forType: .string)
  flash(L("copied ", "kopyalandı ") + FORMATS[fmt](p.c), on: WHITE)
}
// Command-C: copy what's shown, in the current format, without switching formats
func copyNow() {
  if !deck.isHidden { deckCopy(); return }
  guard state == .watching, let c = chip else { return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  flash(L("copied ", "kopyalandı ") + FORMATS[fmt](c))
}
// E: every color you've kept, one per line, in the format C is on. The lazy version: the clipboard only. A .gpl
// palette file is the next step, if the clipboard isn't enough.
func exportPicks() {
  guard state == .watching || state == .hold else { return }
  guard !picks.isEmpty else { flash(L("no colors yet", "henüz renk yok"), on: onDeck()); return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(picks.map { FORMATS[fmt]($0.c) }.joined(separator: "\n"), forType: .string)
  flash(L("copied \(picks.count) colors", "\(picks.count) renk kopyalandı"), on: onDeck())
}
// P: the palette file (.gpl): GIMP and Krita open it. A name ending in .css gets CSS variables instead. Every kept color, in the order you picked them.
func paletteText(_ list: [V3]) -> String {
  var t = "GIMP Palette\nName: nocamera\nColumns: 0\n#\n"
  for c in list { t += String(format: "%3d %3d %3d\t%@\n", Int((c.0 * 255).rounded()), Int((c.1 * 255).rounded()), Int((c.2 * 255).rounded()), hexOf(c)) }
  return t
}
// the Tailwind 3.4 palette: 22 hues in 11 shades each, the hex values from tailwindcss/colors. A function rather than
// a global, so nothing is set up before the self-test runs.
func twPalette() -> [(name: String, hex: Int)] {
  [
    ("slate-50", 0xf8fafc), ("slate-100", 0xf1f5f9), ("slate-200", 0xe2e8f0), ("slate-300", 0xcbd5e1), ("slate-400", 0x94a3b8), ("slate-500", 0x64748b), ("slate-600", 0x475569), ("slate-700", 0x334155), ("slate-800", 0x1e293b), ("slate-900", 0x0f172a), ("slate-950", 0x020617),
    ("gray-50", 0xf9fafb), ("gray-100", 0xf3f4f6), ("gray-200", 0xe5e7eb), ("gray-300", 0xd1d5db), ("gray-400", 0x9ca3af), ("gray-500", 0x6b7280), ("gray-600", 0x4b5563), ("gray-700", 0x374151), ("gray-800", 0x1f2937), ("gray-900", 0x111827), ("gray-950", 0x030712),
    ("zinc-50", 0xfafafa), ("zinc-100", 0xf4f4f5), ("zinc-200", 0xe4e4e7), ("zinc-300", 0xd4d4d8), ("zinc-400", 0xa1a1aa), ("zinc-500", 0x71717a), ("zinc-600", 0x52525b), ("zinc-700", 0x3f3f46), ("zinc-800", 0x27272a), ("zinc-900", 0x18181b), ("zinc-950", 0x09090b),
    ("neutral-50", 0xfafafa), ("neutral-100", 0xf5f5f5), ("neutral-200", 0xe5e5e5), ("neutral-300", 0xd4d4d4), ("neutral-400", 0xa3a3a3), ("neutral-500", 0x737373), ("neutral-600", 0x525252), ("neutral-700", 0x404040), ("neutral-800", 0x262626), ("neutral-900", 0x171717), ("neutral-950", 0x0a0a0a),
    ("stone-50", 0xfafaf9), ("stone-100", 0xf5f5f4), ("stone-200", 0xe7e5e4), ("stone-300", 0xd6d3d1), ("stone-400", 0xa8a29e), ("stone-500", 0x78716c), ("stone-600", 0x57534e), ("stone-700", 0x44403c), ("stone-800", 0x292524), ("stone-900", 0x1c1917), ("stone-950", 0x0c0a09),
    ("red-50", 0xfef2f2), ("red-100", 0xfee2e2), ("red-200", 0xfecaca), ("red-300", 0xfca5a5), ("red-400", 0xf87171), ("red-500", 0xef4444), ("red-600", 0xdc2626), ("red-700", 0xb91c1c), ("red-800", 0x991b1b), ("red-900", 0x7f1d1d), ("red-950", 0x450a0a),
    ("orange-50", 0xfff7ed), ("orange-100", 0xffedd5), ("orange-200", 0xfed7aa), ("orange-300", 0xfdba74), ("orange-400", 0xfb923c), ("orange-500", 0xf97316), ("orange-600", 0xea580c), ("orange-700", 0xc2410c), ("orange-800", 0x9a3412), ("orange-900", 0x7c2d12), ("orange-950", 0x431407),
    ("amber-50", 0xfffbeb), ("amber-100", 0xfef3c7), ("amber-200", 0xfde68a), ("amber-300", 0xfcd34d), ("amber-400", 0xfbbf24), ("amber-500", 0xf59e0b), ("amber-600", 0xd97706), ("amber-700", 0xb45309), ("amber-800", 0x92400e), ("amber-900", 0x78350f), ("amber-950", 0x451a03),
    ("yellow-50", 0xfefce8), ("yellow-100", 0xfef9c3), ("yellow-200", 0xfef08a), ("yellow-300", 0xfde047), ("yellow-400", 0xfacc15), ("yellow-500", 0xeab308), ("yellow-600", 0xca8a04), ("yellow-700", 0xa16207), ("yellow-800", 0x854d0e), ("yellow-900", 0x713f12), ("yellow-950", 0x422006),
    ("lime-50", 0xf7fee7), ("lime-100", 0xecfccb), ("lime-200", 0xd9f99d), ("lime-300", 0xbef264), ("lime-400", 0xa3e635), ("lime-500", 0x84cc16), ("lime-600", 0x65a30d), ("lime-700", 0x4d7c0f), ("lime-800", 0x3f6212), ("lime-900", 0x365314), ("lime-950", 0x1a2e05),
    ("green-50", 0xf0fdf4), ("green-100", 0xdcfce7), ("green-200", 0xbbf7d0), ("green-300", 0x86efac), ("green-400", 0x4ade80), ("green-500", 0x22c55e), ("green-600", 0x16a34a), ("green-700", 0x15803d), ("green-800", 0x166534), ("green-900", 0x14532d), ("green-950", 0x052e16),
    ("emerald-50", 0xecfdf5), ("emerald-100", 0xd1fae5), ("emerald-200", 0xa7f3d0), ("emerald-300", 0x6ee7b7), ("emerald-400", 0x34d399), ("emerald-500", 0x10b981), ("emerald-600", 0x059669), ("emerald-700", 0x047857), ("emerald-800", 0x065f46), ("emerald-900", 0x064e3b), ("emerald-950", 0x022c22),
    ("teal-50", 0xf0fdfa), ("teal-100", 0xccfbf1), ("teal-200", 0x99f6e4), ("teal-300", 0x5eead4), ("teal-400", 0x2dd4bf), ("teal-500", 0x14b8a6), ("teal-600", 0x0d9488), ("teal-700", 0x0f766e), ("teal-800", 0x115e59), ("teal-900", 0x134e4a), ("teal-950", 0x042f2e),
    ("cyan-50", 0xecfeff), ("cyan-100", 0xcffafe), ("cyan-200", 0xa5f3fc), ("cyan-300", 0x67e8f9), ("cyan-400", 0x22d3ee), ("cyan-500", 0x06b6d4), ("cyan-600", 0x0891b2), ("cyan-700", 0x0e7490), ("cyan-800", 0x155e75), ("cyan-900", 0x164e63), ("cyan-950", 0x083344),
    ("sky-50", 0xf0f9ff), ("sky-100", 0xe0f2fe), ("sky-200", 0xbae6fd), ("sky-300", 0x7dd3fc), ("sky-400", 0x38bdf8), ("sky-500", 0x0ea5e9), ("sky-600", 0x0284c7), ("sky-700", 0x0369a1), ("sky-800", 0x075985), ("sky-900", 0x0c4a6e), ("sky-950", 0x082f49),
    ("blue-50", 0xeff6ff), ("blue-100", 0xdbeafe), ("blue-200", 0xbfdbfe), ("blue-300", 0x93c5fd), ("blue-400", 0x60a5fa), ("blue-500", 0x3b82f6), ("blue-600", 0x2563eb), ("blue-700", 0x1d4ed8), ("blue-800", 0x1e40af), ("blue-900", 0x1e3a8a), ("blue-950", 0x172554),
    ("indigo-50", 0xeef2ff), ("indigo-100", 0xe0e7ff), ("indigo-200", 0xc7d2fe), ("indigo-300", 0xa5b4fc), ("indigo-400", 0x818cf8), ("indigo-500", 0x6366f1), ("indigo-600", 0x4f46e5), ("indigo-700", 0x4338ca), ("indigo-800", 0x3730a3), ("indigo-900", 0x312e81), ("indigo-950", 0x1e1b4b),
    ("violet-50", 0xf5f3ff), ("violet-100", 0xede9fe), ("violet-200", 0xddd6fe), ("violet-300", 0xc4b5fd), ("violet-400", 0xa78bfa), ("violet-500", 0x8b5cf6), ("violet-600", 0x7c3aed), ("violet-700", 0x6d28d9), ("violet-800", 0x5b21b6), ("violet-900", 0x4c1d95), ("violet-950", 0x2e1065),
    ("purple-50", 0xfaf5ff), ("purple-100", 0xf3e8ff), ("purple-200", 0xe9d5ff), ("purple-300", 0xd8b4fe), ("purple-400", 0xc084fc), ("purple-500", 0xa855f7), ("purple-600", 0x9333ea), ("purple-700", 0x7e22ce), ("purple-800", 0x6b21a8), ("purple-900", 0x581c87), ("purple-950", 0x3b0764),
    ("fuchsia-50", 0xfdf4ff), ("fuchsia-100", 0xfae8ff), ("fuchsia-200", 0xf5d0fe), ("fuchsia-300", 0xf0abfc), ("fuchsia-400", 0xe879f9), ("fuchsia-500", 0xd946ef), ("fuchsia-600", 0xc026d3), ("fuchsia-700", 0xa21caf), ("fuchsia-800", 0x86198f), ("fuchsia-900", 0x701a75), ("fuchsia-950", 0x4a044e),
    ("pink-50", 0xfdf2f8), ("pink-100", 0xfce7f3), ("pink-200", 0xfbcfe8), ("pink-300", 0xf9a8d4), ("pink-400", 0xf472b6), ("pink-500", 0xec4899), ("pink-600", 0xdb2777), ("pink-700", 0xbe185d), ("pink-800", 0x9d174d), ("pink-900", 0x831843), ("pink-950", 0x500724),
    ("rose-50", 0xfff1f2), ("rose-100", 0xffe4e6), ("rose-200", 0xfecdd3), ("rose-300", 0xfda4af), ("rose-400", 0xfb7185), ("rose-500", 0xf43f5e), ("rose-600", 0xe11d48), ("rose-700", 0xbe123c), ("rose-800", 0x9f1239), ("rose-900", 0x881337), ("rose-950", 0x4c0519),
  ]
}
// the nearest Tailwind color, by straight-line distance in OKLab, where equal steps look about equally different
func nearestTailwind(_ c: V3) -> String {
  let (x, y, z) = oklab(c)
  func dist(_ hex: Int) -> Double { let (a, b, d) = oklab(fromHex(hex)); return pow(a - x, 2) + pow(b - y, 2) + pow(d - z, 2) }
  return twPalette().min { dist($0.hex) < dist($1.hex) }!.name
}
// P, with a name ending in .css: CSS variables, one per color, each noting its nearest Tailwind color
func cssText(_ list: [V3]) -> String {
  var t = ":root {\n"
  for (i, c) in list.enumerated() { t += "  --nocamera-\(i + 1): \(hexOf(c)); /* nearest Tailwind: \(nearestTailwind(c)) */\n" }
  return t + "}\n"
}
func savePalette() {
  guard state == .watching || state == .hold else { return }
  guard !picks.isEmpty else { flash(L("no colors yet", "henüz renk yok"), on: onDeck()); return }
  let panel = NSSavePanel()
  panel.nameFieldStringValue = "nocamera.gpl"
  NSApp.activate(ignoringOtherApps: true)
  guard panel.runModal() == .OK, let url = panel.url else { return }
  do {
    let list = picks.map { $0.c }
    try (url.pathExtension.lowercased() == "css" ? cssText(list) : paletteText(list)).write(to: url, atomically: true, encoding: .utf8)
    flash(L("saved \(picks.count) colors", "\(picks.count) renk kaydedildi"), on: onDeck())
  } catch { flash(L("couldn't save", "kaydedilemedi"), on: onDeck()) }
}
// the keys take the chip's text color, or dark gray on the white page and over your colors
func hintInk() -> NSColor { deck.isHidden ? (chip.map { ns(ink($0)) } ?? NSColor(white: 0.2, alpha: 1)) : NSColor(white: 0.2, alpha: 1) }
// K: pick the text color, then the background, then clear
func togglePair() {
  guard !deck.isHidden, let p = deckPick() else { return }
  pair = pair.count == 2 ? [] : pair + [p.c]
  deck.needsDisplay = true
}
func deleteFromDeck() {
  guard !deck.isHidden, let p = deckPick(), let i = picks.firstIndex(where: { $0.n == p.n && $0.when == p.when }) else { return }
  picks.remove(at: i); savePicks(); deck.sel = max(0, min(deck.sel, min(picks.count, DECK_N) - 1)); deck.needsDisplay = true; sfx.play("tick")
}
addHint("esc") { if !how.isHidden { toggleHow() } else if !deck.isHidden { toggleDeck() } else { quit() } }
addHint("D") { sfx.play("tick"); toggleDeck() }
addHint("E") { exportPicks() }
addHint("P") { savePalette() }
addHint("C") { cycleFormat() }
func setWhite() {
  guard state == .watching || state == .hold, !overlayOpen(), !noColorShown else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  sfx.play("tick"); settingWhite = true; showLabels(false); msgUntil = nil; fade(arrow, 1)
  calibStep = 0; baseline = (0, 0, 0); sayIdle()
}
addHint("w") { setWhite() }
addHint("?") { toggleHow() }
func toggleSound() {
  sfx.on.toggle(); if !sfx.on { sfx.stopRise() } else { sfx.play("tick") }
  paintHints(hintInk()); layoutHints()
}
addHint("M") { toggleSound() }
addHint("T") { toggleLanguage() }
// [t] switches the language and keeps it; the screen's text is set again in the new one
func toggleLanguage() {
  TR.toggle(); UserDefaults.standard.set(TR, forKey: "nocamera.tr"); sfx.play("tick")
  rebuildHow(); paintHints(hintInk()); layoutHints(); deck.needsDisplay = true
  if state == .watching && !overlayOpen() && msgUntil == nil { sayIdle() }
}
func rebuildHow() {   // the how-it-works page is all text, so it's built again in the new language
  let hidden = how.isHidden; how.removeFromSuperview()
  how = HowView(frame: root.bounds, notchDepth: screen.safeAreaInsets.top); how.isHidden = hidden; root.addSubview(how)
}
if !calibrated { settingWhite = true; calibStep = 0 }   // nothing is measured until this Mac has its white
paintChrome(); sayIdle(); chrome(true, 0.8)
if ProcessInfo.processInfo.environment["NOCAMERA_AGAIN"] == nil {
  out("  ✓ " + bold(L("open on your macbook's screen", "macbook'unun ekranında açıldı")))
  out("    " + dim(L("hold something against the top of the screen. esc quits.", "ekranın üst kenarına bir şey tut. çıkmak için esc.")))
  out()
}

NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
  let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
  // with Command held, only the usual Mac shortcuts: Command-Q and Command-W quit, Command-C copies
  if e.modifierFlags.contains(.command) {
    if key == "q" || key == "w" { quit() } else if key == "c" { copyNow() }
    return nil
  }
  switch key {
  case "\u{1b}": if !how.isHidden { toggleHow() } else if !deck.isHidden { toggleDeck() } else { quit() }
  case "?", "/", "h": toggleHow()
  case "q": quit()
  case "d": sfx.play("tick"); toggleDeck()
  case "e": exportPicks()
  case "p": savePalette()
  case "k": togglePair()
  case "c": cycleFormat()
  case "\r": deckCopy()
  case "m": toggleSound()
  case "t": toggleLanguage()
  case "w": setWhite()
  case " ":   // measure now; the scan itself shows whether anything is there
    guard !overlayOpen(), !noColorShown, !dimBlocked, state == .watching || state == .hold else { break }
    measureNow = true
  default:
    if e.keyCode == 51 || e.keyCode == 117 { deleteFromDeck() }
    if e.keyCode == 123, !deck.isHidden { deck.sel = max(0, deck.sel - 1); deck.needsDisplay = true }
    if e.keyCode == 124, !deck.isHidden, !picks.isEmpty { deck.sel = min(min(picks.count, DECK_N) - 1, deck.sel + 1); deck.needsDisplay = true }
  }
  return nil
}
// ctrl-c in the terminal closes it the same way esc does, with the summary
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
  signal(sig, SIG_IGN)
  let src = DispatchSource.makeSignalSource(signal: sig, queue: .main); src.setEventHandler { quit() }; src.resume()
  signalSources.append(src)
}
// switched to another app mid-measurement: the screen light it was using is gone, so stop cleanly
NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
  if state == .hold || state == .scan { backToWatching(cool: 0.6); sfx.stopRise() }
}
// after the Mac sleeps or the display wakes, the room may have changed: learn it again
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
  room = -1; cooldownUntil = Date().addingTimeInterval(1); if state == .hold { backToWatching(cool: 1) }
}
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
  room = -1; cooldownUntil = Date().addingTimeInterval(1); if state == .hold { backToWatching(cool: 1) }
}
// The lid closed with a display plugged in, a display was plugged in or out, or the resolution changed. Checked
// again a second later, since the screens can disappear for a moment while macOS rearranges them.
func screensChanged() {
  guard let s = NSScreen.screens.first(where: isBuiltIn) else {
    if !tty { alert(L("the lid closed, so nocamera stopped", "kapak kapandı, nocamera durdu"), L("open it and open nocamera again.", "kapağı aç, nocamera'yı yeniden aç.")); exit(0) }
    if shownPicks > 0 { out() }
    out("  ↓ " + bold(L("the lid closed, so nocamera stopped", "kapak kapandı, nocamera durdu"))); out("    " + dim(L("open it and run nocamera again.", "kapağı aç, sonra nocamera'yı yeniden çalıştır."))); out()
    exit(0)
  }
  if s.frame.size != screen.frame.size {
    // a new resolution: start over, laid out for it (same process, so the terminal and the install folder stay)
    _ = setenv("NOCAMERA_AGAIN", "1", 1)
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    var args = CommandLine.arguments.map { strdup($0) } + [nil]
    _ = execv(path, &args)
  } else if s.frame != win.frame { win.setFrame(s.frame, display: true) }
}
// This also fires whenever the screen's HDR range changes, which every scan causes, so it acts only when the
// built-in screen is really gone or has changed size.
NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
  DispatchQueue.main.asyncAfter(deadline: .now() + 1) { screensChanged() }
}
// if another app takes over the screen (Cmd-Tab, Mission Control), the window comes back when you return
NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
  win.makeKeyAndOrderFront(nil); cooldownUntil = Date().addingTimeInterval(0.6); if state == .hold { backToWatching(cool: 0.6) }
}

let start = Date()
Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
  let now = Date(), t = now.timeIntervalSince(start), e = now.timeIntervalSince(t0)
  if let r = readXYZ() { live = r; sensorMissing = 0 }
  else { sensorMissing += 1; if sensorMissing % 60 == 0, let s = findSensor() { sensor = s } }   // lost (after sleep): find it again
  if now.timeIntervalSince(lastBrightCheck) > 0.25 { lastBrightCheck = now; brightNow = brightnessSetting() ?? -1 }
  // A sensor that still reads no color after 4 seconds of a lit white page only measures brightness (a MacBook
  // without True Tone). With the brightness very low it may just be too dark, so that waits for the brightness.
  if live.0 + live.1 + live.2 > 0 {
    sawColor = true
    if noColorShown { noColorShown = false; sayIdle() }
  } else if !sawColor && t > 4 && !(brightNow >= 0 && brightNow < 0.45) {
    if !noColorShown {
      noColorShown = true
      say(L("this mac's light sensor can't see color", "bu mac'in ışık sensörü renk göremiyor"), sub: L("it needs a macbook with true tone: a macbook pro from 2018 on,\nor a macbook air from 2019 on. press esc to quit.", "true tone'lu bir macbook gerekiyor: 2018 ve sonrası macbook pro,\nya da 2019 ve sonrası macbook air. çıkmak için esc'ye bas."))
    }
    return
  }
  let v = live, mov = moving(now)
  let pulse = sin(t * .pi * 2 / 4.2)
  // The light at the top breathes in size, not brightness, because the sensor compares readings and needs a steady
  // light. It's fainter over a color, and brightens briefly for each probe in a lit room.
  let baseI = (chip == nil ? 1.4 : 0.5) + probeLevel(now) * (chip == nil ? 2.4 : 1.2)
  let baseR = chip == nil ? 92.0 + 10 * pulse : 70.0 + 7 * pulse
  var haloI = baseI, haloR = baseR, swellI = 0.0, swellR = baseR, breath = 0.0, scan = false, pourR = 0.0, rimI = 0.0
  if let m = msgUntil, now > m, state == .watching {
    msgUntil = nil
    if settingWhite { sayIdle() } else if !armed { fade(prompt, 0); fade(sub, 0) } else { sayIdle() }
  }
  switch state {
  case .watching, .hold:
    if live.0 + live.1 + live.2 == 0 { break }   // a dropped reading (the sensor sends zeros now and then): skip it
    if overlayOpen() { prox = 0; break }
    // in the background, under another window, the screen saver or a sleeping display: nothing is lit to measure
    if !app.isActive || !win.occlusionState.contains(.visible) {
      if state == .hold { backToWatching(cool: 1) }
      prox *= 0.9; near = 0; measureNow = false; break
    }
    // too dim to light anything: say so, with a meter that fills as the brightness goes up (blocks below 45%,
    // clears at 50%, so it can't flicker at the line)
    if brightNow >= 0 && (brightNow < 0.45 || (dimBlocked && brightNow < 0.5)) {
      if !dimBlocked {
        dimBlocked = true; hintNow = "dim"; msgUntil = nil
        if state == .hold { state = .watching; sfx.stopRise() }
        showLabels(false); fade(arrow, 0); placeProgress(underSub: true); tintProgress(NSColor(white: 0.5, alpha: 1)); fade(progWrap, 1, 0.2)
        say(L("turn the brightness up", "parlaklığı artır"), sub: L("it needs the screen at least halfway up to light what you hold. press the brightness key a few times.", "tuttuğun şeyi aydınlatmak için ekranın en az yarısı kadar parlak olmalı. parlaklık tuşuna birkaç kez bas."))
      }
      progress(brightNow / 0.5, String(format: L("brightness %.0f%%  ·  needs 50%%", "parlaklık %.0f%%  ·  50%% gerekli"), brightNow * 100))
      prox *= 0.9; near = 0; measureNow = false
      break
    }
    if dimBlocked {
      dimBlocked = false; hintNow = ""; fade(progWrap, 0, 0.3); flash(L("bright enough", "parlaklık yeterli"), sound: "lock")
      room = -1; cooldownUntil = now.addingTimeInterval(0.8); showLabels(true); resetProbe(now.addingTimeInterval(1.1))
      if armed { sayIdle() } else { fade(prompt, 0); fade(sub, 0) }
      break
    }
    recent.append(v.1); if recent.count > 30 { recent.removeFirst() }     // the last half second
    // being carried or tilted: pause, then relearn the room where it was set down
    if mov {
      if !wasMoving {
        wasMoving = true
        if state == .hold { state = .watching; showLabels(true); fade(progWrap, 0, 0.25); sfx.stopRise() }
        say(L("set the mac down to measure", "ölçmek için mac'i yere koy"), gray: true); fade(arrow, 0); msgUntil = nil
      }
      near = 0; measureNow = false; prox *= 0.9; room = -1; cooldownUntil = now.addingTimeInterval(0.8)
      resetProbe(now.addingTimeInterval(1.1))
      break
    }
    if wasMoving { wasMoving = false; hintNow = "moved"; msgUntil = now.addingTimeInterval(0.01) }
    if now < cooldownUntil { prox *= 0.9; break }
    if room < 0 { room = v.1; recent = [v.1] }
    var probeLock = false
    if probing() {
      if let there = probe(now, v.1) {
        hits = there ? hits + 1 : 0; nopes = there ? 0 : nopes + 1; lastProbe = there
        probeSaysThere = hits >= 2 || (there && probeStrong)
        // the level says something is there (or covering), but two probes in a row find nothing: the room's own
        // light changed (a lamp switched on or off, a cloud), so take the new level as the room
        if !there && nopes >= 2 && ((v.1 < coverLine() && !armed) || v.1 > presentLine()) {
          room = v.1; recent = [v.1]; if !armed { armed = true; fails = 0 }
        }
        probeLock = there && probeStrong && armed && now.timeIntervalSince(lastCancel) > 0.6    // a clear answer: measure now
      }
      // the probe's answer holds only while the reading stays near where it was when the probe ran
      if probeSaysThere && abs(v.1 - probeBase) > 0.35 * probeBase + 3 { probeSaysThere = false; hits = 0 }
    } else if state == .watching {
      if probeAt < now.addingTimeInterval(0.3) { probeAt = now.addingTimeInterval(0.3) }
      probePre = []; probeTop = []; probeSaysThere = false; hits = 0
    }
    // while a probe brightens the glow, its light reaches the sensor too, so the level means nothing until it's over
    let quiet = !(probing() && inProbe(now))
    if !quiet && !recent.isEmpty { recent.removeLast() }
    let low = v.1 < coverLine()
    let present = v.1 > presentLine() || low || probeSaysThere, away = v.1 < awayLine() && !low
    if quiet && state == .watching {
      if v.1 < room && !low && !lit() { room += 0.15 * (v.1 - room) }   // darker: follow quickly (dim rooms)
      else if away { room += 0.02 * (v.1 - room) }                      // follows the room's light while nothing is close
      else if !present { room += 0.002 * (v.1 - room) }                 // and, slowly, a room that got brighter
    }
    let lo = recent.min() ?? 0, hi = recent.max() ?? 0, steady = recent.count >= 20 && hi - lo < max(0.25 * hi, 1.5)
    if quiet { awayFrames = away ? awayFrames + 1 : 0 }
    // taken away for 0.3 s (and, in a lit room, the last probe agrees): ready to measure the next thing
    if !armed && awayFrames > 18 && (!lit() || lastProbe == false) {
      armed = true; fails = 0
      if msgUntil == nil { hintNow = ""; if settingWhite { sayIdle() } else { sayIdle() } }
    }
    // so it never gets stuck waiting: if something still seems to be there 5 s after the hint, unchanged, and no
    // probe agrees, the room level is wrong, so learn it again and get ready
    if !armed && present && steady && now > liftHintAt.addingTimeInterval(5) && !probeSaysThere {
      room = v.1; armed = true; fails = 0; liftHintAt = .distantFuture
      if msgUntil == nil { hintNow = ""; sayIdle() }
    }
    // how close it is, which sets how far the glow reaches down the screen; a margin above the room keeps small
    // changes from moving it
    var target = min(1, max(0, (v.1 - room - max(room * 0.2, 3)) / max(room * 0.6, 6)))
    if lit() { target = max(target, min(1, max(0, (room * 0.8 - v.1) / (room * 0.35)))) }
    if !armed { target = 0 }
    if quiet { prox += (target - prox) * 0.12 }
    if state == .watching {
      if quiet { near = armed && present && steady ? near + 1 : 0 } else if probeSaysThere && armed { near += 1 }
      if probeLock || (near > 12 && now.timeIntervalSince(lastCancel) > 0.6) || measureNow {
        lockKind = probeLock ? .probe : v.1 > presentLine() ? .rise : low ? .cover : .probe; byKey = measureNow && !probeLock
        state = .hold; t0 = now; msgUntil = nil; showLabels(false); hintNow = ""
        placeProgress(underSub: false); tintProgress(NSColor(white: 0.45, alpha: 1)); progress(0, ""); fade(progWrap, 1, 0.2); fade(sub, 0)
        say(L("hold still", "sabit tut"), gray: true); fade(arrow, 0)
        sfx.play("lock"); sfx.rise(); haptic(.alignment)
      }
    } else if !measureNow && ((lockKind == .rise && v.1 < room + 0.8 * (presentLine() - room)) || (lockKind == .cover && v.1 > room * 0.8)) {
      // pulled away before the scan started (when a probe found it, the level can't tell it's gone; the scan will)
      state = .watching; near = 0; lastCancel = now; showLabels(true); fade(progWrap, 0, 0.25); sfx.stopRise()
      if settingWhite { sayIdle() } else if chip == nil { sayIdle() } else { say(L("hold up the next thing", "sıradaki şeyi tut"), gray: true) }
    } else if e > HOLD { measureNow = false; startScan() }
    else { progress(e / TOTAL, "") }
    // hints while you hold something up, shown only when it's ready to measure and nothing else is on screen
    var hint = ""
    if state == .watching && msgUntil == nil {
      if !armed { hint = present && now > liftHintAt ? "lift" : "" }
      else { hint = present ? (steady ? "" : "still") : (target > 0.25 ? "closer" : "") }
    }
    if hint != hintNow {
      hintNow = hint
      switch hint {
      case "closer": say(L("closer", "biraz daha yaklaştır"), sub: L("press it flat on the glass where it glows, or press space.", "camın üstüne, parladığı yere düz bastır ya da space'e bas.")); fade(arrow, 1)
      case "still": say(L("hold it still", "sabit tut"), gray: true); fade(arrow, 0)
      case "lift": say(L("take it away to measure the next thing", "sonraki şeyi ölçmek için kaldır"), gray: true); fade(arrow, 0)
      default:
        if state == .watching {
          if !armed { fade(prompt, 0); fade(sub, 0) }
          else if settingWhite { sayIdle() } else { sayIdle() }
        }
      }
    }
    swellI = prox * 3.6; swellR = baseR + prox * 230
    if state == .hold { haloI += 1.2 * min(1, e / HOLD); haloR += 40 * min(1, e / HOLD) }   // the glow builds just before the scan
  case .scan:
    scan = true; haloI = 0
    if mov { backToWatching(cool: 1); sfx.play("fail"); note(L("the mac moved", "mac hareket etti"), sub: L("keep it still while it measures.", "ölçerken sabit tut.")); break }
    var acc0 = 0.0, step = 0
    while step < STEPS.count && e >= acc0 + STEPS[step] { acc0 += STEPS[step]; step += 1 }
    if step >= STEPS.count { finishScan(); break }
    let x = e - acc0
    if step != lastStep {
      lastStep = step
      if step == 1 { haptic(.levelChange); sfx.play("blink"); scanWord(L("reading the room", "oda okunuyor"), onBlack: true); track.backgroundColor = NSColor(white: 0.42, alpha: 0.3).cgColor }
      else if step == 2 { sfx.play("tick"); scanWord(L("reading its color", "rengi okunuyor"), onBlack: false); track.backgroundColor = NSColor(white: 0.45, alpha: 0.25).cgColor }
    }
    let page = 1 / scanPeak
    switch step {
    case 0: breath = page + (1 - page) * ease(x / 0.3)       // from page white up to full HDR white
    case 1: breath = 1 - ease(x / RAMP)                      // the blink
    default: breath = ease(x / RAMP)
    }
    if x > STEPS[step] - TAIL { samples[step].append(v) }
    progress((HOLD + e) / TOTAL, "")
    // As the answer comes in: once there's a white reading, the progress line takes on the color (at first with no
    // room light taken out, then against the black reading). The pour finishes it.
    if !samples[0].isEmpty {
      let w = mean(samples[0] + samples[2]), b = samples[1].isEmpty ? (0.0, 0.0, 0.0) : mean(samples[1])
      let est = (max(0, w.0 - b.0), max(0, w.1 - b.1), max(0, w.2 - b.2))
      if est.1 > ref.1 * 0.07 {
        let c = ns(rgb(est))
        CATransaction.begin(); CATransaction.setAnimationDuration(0.35); fill.backgroundColor = c.cgColor; CATransaction.commit()
      }
    }
  case .pour:
    let q = ease(e / POUR), R = hypot(Double(W) / 2, Double(H)) * 1.12 * (q * 0.97 + 0.03)
    pourR = R; rimI = 2.6 * pow(1 - q, 1.5); haloI = (1 - q) * 3; haloR = 160
    if e > POUR {
      chip = newC; bg = newC; showChip(newC); fade(prompt, 0); fade(sub, 0)
      state = .watching; near = 0; prox = 0; recent = []; hintNow = ""; resetProbe(now.addingTimeInterval(0.6))
    }
  }
  let s = light.window?.backingScaleFactor ?? 2
  let bgL = linV(bg), pc = linV(newC), mk = linV(chip.map { ink($0) } ?? (0.07, 0.07, 0.07))
  light.render([Float(swellI), Float(swellR * Double(s)), Float(t), Float(haloI), Float(haloR * Double(s)), Float(breath), scan ? 1 : 0,
                Float(pourR * Double(s)), Float(rimI), Float(W * s / 2), Float(16 * s), Float(scanPeak),
                Float(bgL.0), Float(bgL.1), Float(bgL.2), 1, Float(pc.0), Float(pc.1), Float(pc.2), 1,
                Float(mk.0), Float(mk.1), Float(mk.2), Float(state == .hold ? 1 : prox)])
  if now.timeIntervalSince(lastSensorText) > 0.12 {
    lastSensorText = now
    sensorL.stringValue = String(format: L("sensor  X %5.1f  Y %5.1f  Z %5.1f   camera off", "sensör  X %5.1f  Y %5.1f  Z %5.1f   kamera kapalı"), live.0, live.1, live.2)
    if !how.isHidden { how.update(live) }
  }
}
app.run()
