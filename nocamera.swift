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
//   esc    quit                   D  your colors             C  copy as hex, rgb or oklch
//   ?      how it works           M  sound on or off         F  follow on X
//   space  measure now            W  measure your own white (not shown on screen; it ships calibrated)
//   In your colors: click or use the arrow keys to choose, return copies, delete removes.
import AppKit
import AVFAudio          // for the sound effects (AVAudioEngine); nothing here uses the camera
import IOKit
import IOKit.hid
import Metal
import QuartzCore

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
func fail(_ title: String, _ lines: [String], code: Int32) -> Never {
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
if !builtInScreenOn() {
  // wait for it rather than quit, since opening the lid is all it takes
  out("  ↑ " + bold("Open your MacBook's lid"))
  out("    " + dim("nocamera reads the light sensor next to the camera,"))
  out("    " + dim("so the lid has to be open. It starts on its own."))
  out()
  if tty { print("\u{1B}[?25l", terminator: ""); signal(SIGINT) { _ in print("\r\u{1B}[2K\u{1B}[?25h"); exit(130) } }
  var i = 0
  while !builtInScreenOn() {
    if tty { print("\r  " + SPIN[i % SPIN.count] + " " + dim("Waiting for the lid · ctrl-c cancels"), terminator: ""); fflush(stdout) }
    i += 1; usleep(100_000)
  }
  if tty { print("\r\u{1B}[2K\u{1B}[?25h", terminator: "") }
  out("  ✓ Lid open"); out()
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
  fail("This Mac has no light sensor nocamera can read", ["It needs a MacBook with True Tone:", "MacBook Pro from 2018 on, or MacBook Air from 2019 on."], code: 2)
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
// The reference white. A scan lights the object with all the light the screen can give. A MacBook screen caps how
// bright a fully white screen can get, and asking for the most reaches that cap at most brightness settings, so the
// light is about the same whatever the setting. `ref` is a white object lit that way, measured on an M5 Max
// MacBook Pro. W measures your own white object instead and remembers it.
var ref: V3 = (641.7, 674.2, 712.8)
if let a = UserDefaults.standard.array(forKey: "nocamera.white") as? [Double], a.count == 3 { ref = (a[0], a[1], a[2]) }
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
let FORMATS: [(V3) -> String] = [hexOf, { c in "rgb \(Int((c.0 * 255).rounded())) \(Int((c.1 * 255).rounded())) \(Int((c.2 * 255).rounded()))" }, oklch]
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
func contrast(_ a: V3, _ b: V3) -> Double { let x = luma(a), y = luma(b); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
func isLight(_ c: V3) -> Bool { contrast(c, inkFor(c, dark: true)) >= contrast(c, inkFor(c, dark: false)) }
func ink(_ c: V3) -> V3 { inkFor(c, dark: isLight(c)) }
func ns(_ c: V3, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: a) }
func luma(_ c: V3) -> Double { 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2) }
struct Pick { let c: V3; let n: Int; let when: Date }
var picks: [Pick] = []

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
func label(_ size: CGFloat, _ w: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
  let l = NSTextField(labelWithString: "")
  l.font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: w) : NSFont.systemFont(ofSize: size, weight: w)
  l.textColor = NSColor(white: 0.07, alpha: 1); l.alphaValue = 0
  return l
}
let LOGO_PATH = "M8.83199 101.888C7.97866 101.888 7.25332 101.674 6.65599 101.248C6.22932 100.65 6.01599 99.7543 6.01599 98.5596C6.01599 97.109 5.97332 96.0423 5.88799 95.3596C5.80265 94.677 5.54665 94.1223 5.11999 93.6956C4.52265 93.0983 3.71199 92.7996 2.68799 92.7996H2.30399H2.04799C1.45065 92.7996 0.981321 92.629 0.639988 92.2876C0.213321 91.861 -1.21593e-05 90.837 -1.21593e-05 89.2156L0.255988 86.2716L0.127988 69.2476C0.127988 66.3463 0.213321 62.0796 0.383988 56.4476C0.383988 54.5703 0.895988 53.6316 1.91999 53.6316L2.81599 53.7596L4.09599 53.8876C4.69332 53.8876 5.37599 53.8023 6.14399 53.6316C6.91199 53.461 7.42399 53.2476 7.67999 52.9916C8.36265 52.309 8.70399 51.0716 8.70399 49.2796L8.57599 44.4156V41.3436V40.3196C8.57599 38.9543 8.78932 37.973 9.21599 37.3756C9.72799 37.0343 10.1973 36.8636 10.624 36.8636L11.264 36.9916H11.904C12.7573 36.9916 13.3547 36.7356 13.696 36.2236C14.2933 35.541 14.464 34.2183 14.208 32.2556L13.952 30.0796C13.952 29.0556 14.1653 28.245 14.592 27.6476C15.104 27.1356 15.8293 26.8796 16.768 26.8796H17.792C18.048 26.965 18.432 27.0076 18.944 27.0076C19.968 27.0076 20.8213 26.6663 21.504 25.9836C22.1867 25.045 22.4 23.637 22.144 21.7596C22.0587 21.5036 22.016 21.077 22.016 20.4796C22.016 19.6263 22.2293 18.901 22.656 18.3036C23.0827 17.877 23.68 17.6636 24.448 17.6636C24.7893 17.6636 25.0453 17.7063 25.216 17.7916H25.856C26.2827 17.877 26.88 17.9196 27.648 17.9196C30.0373 17.9196 31.36 16.1276 31.616 12.5436C31.7013 10.1543 33.152 8.95962 35.968 8.95962C36.3947 8.95962 36.736 9.00229 36.992 9.08762H38.656C40.192 9.08762 41.2587 8.70362 41.856 7.93562C42.4533 7.25296 42.752 6.18629 42.752 4.73562C42.752 3.88229 42.7093 3.19962 42.624 2.68762L42.496 1.66362C42.496 1.23695 42.624 0.89562 42.88 0.639618C43.136 0.212952 43.648 -0.00038147 44.416 -0.00038147H44.672C45.3547 0.0849508 47.5307 0.127617 51.2 0.127617H60.032C68.3093 0.127617 73.1733 0.255618 74.624 0.51162C75.7333 0.682289 76.4587 1.06629 76.8 1.66362C77.1413 2.26096 77.312 3.32762 77.312 4.86362C77.2267 5.63162 77.184 6.99695 77.184 8.95962V13.0556V14.2076C77.184 14.6343 77.2267 14.933 77.312 15.1036C77.312 16.5543 77.2693 17.749 77.184 18.6876C77.0987 19.541 76.8427 20.181 76.416 20.6076C76.0747 20.949 75.5627 21.1196 74.88 21.1196L73.472 20.8636H72.832C71.808 20.8636 71.1253 21.333 70.784 22.2716C70.528 23.2103 70.4 24.405 70.4 25.8556V27.1356V36.7356V41.5996C70.4 43.6476 70.144 44.9276 69.632 45.4396C69.376 45.6956 68.992 45.8236 68.48 45.8236H67.84C67.6693 45.7383 67.4133 45.6956 67.072 45.6956C66.304 45.6956 65.7067 45.9516 65.28 46.4636C64.8533 46.8903 64.5973 47.4876 64.512 48.2556C64.4267 48.9383 64.384 49.621 64.384 50.3036C64.5547 52.437 64.5547 54.613 64.384 56.8316V60.4156V61.1836C64.5547 64.085 64.256 65.9196 63.488 66.6876C63.0613 67.1143 62.464 67.3276 61.696 67.3276C61.2693 67.3276 60.9707 67.285 60.8 67.1996H60.416C59.8187 67.1996 59.392 67.3703 59.136 67.7116C58.7093 68.053 58.4533 68.6076 58.368 69.3756C58.368 70.0583 58.368 70.6983 58.368 71.2956V71.5516C58.4533 72.2343 58.496 73.301 58.496 74.7516C58.6667 77.3116 58.752 79.3596 58.752 80.8956C58.752 83.1996 58.5813 85.2476 58.24 87.0396C58.1547 87.2956 58.112 87.6796 58.112 88.1916C58.112 88.8743 58.3253 89.5143 58.752 90.1116C59.264 90.709 60.0747 91.0076 61.184 91.0076H61.568C61.7387 91.093 61.9947 91.1356 62.336 91.1356C63.1893 91.1356 63.8293 90.8796 64.256 90.3676C64.8533 89.941 65.0667 88.9596 64.896 87.4236V86.5276C64.896 85.589 65.0667 84.949 65.408 84.6076C65.664 84.2663 66.0907 84.0956 66.688 84.0956H67.072H67.584C68.864 84.0956 69.8027 83.7116 70.4 82.9436C71.3387 82.005 71.7227 80.341 71.552 77.9516C71.4667 77.6103 71.424 77.141 71.424 76.5436C71.424 75.605 71.5947 74.8796 71.936 74.3676C72.2773 74.0263 72.7467 73.8556 73.344 73.8556C73.7707 73.8556 74.1973 73.8983 74.624 73.9836H75.776H76.16H76.8L77.824 73.8556C78.4213 73.8556 78.848 74.0263 79.104 74.3676C79.616 74.709 79.7867 75.6476 79.616 77.1836C79.5307 77.6956 79.488 78.421 79.488 79.3596C79.488 81.0663 79.36 82.261 79.104 82.9436C78.848 83.6263 78.2507 83.9676 77.312 83.9676H76.416C76.2453 83.8823 75.9893 83.8396 75.648 83.8396C74.88 83.8396 74.24 84.0956 73.728 84.6076C73.1307 85.3756 72.8747 86.741 72.96 88.7036C73.0453 89.1303 73.088 89.7276 73.088 90.4956C73.088 92.0316 72.832 93.0556 72.32 93.5676C71.8933 93.9943 71.3387 94.2076 70.656 94.2076L69.376 94.0796L68.224 93.8236C67.3707 93.8236 66.6453 94.1223 66.048 94.7196C65.28 95.573 65.024 96.9383 65.28 98.8156V99.7116C65.28 100.394 65.152 100.949 64.896 101.376C64.5547 101.717 63.9147 101.888 62.976 101.888H62.336L60.032 101.76H58.368C58.0267 101.845 57.472 101.888 56.704 101.888H56.448C53.8027 101.802 51.968 101.717 50.944 101.632C50.0053 101.461 49.3227 101.162 48.896 100.736C48.128 99.9676 47.744 98.005 47.744 94.8476L47.872 89.9836C47.872 89.1303 47.9147 88.4903 48 88.0636C48 85.9303 48.0427 84.3516 48.128 83.3276V82.6876V81.4076C48.128 80.2983 47.9147 79.4876 47.488 78.9756C46.976 78.4636 46.208 78.2076 45.184 78.2076C43.648 78.2076 42.5813 78.549 41.984 79.2316C41.3013 79.9143 41.088 81.109 41.344 82.8156V83.8396C41.344 84.7783 41.216 85.461 40.96 85.8876C40.704 86.1436 40.32 86.2716 39.808 86.2716L38.656 86.1436C37.4613 85.8023 36.5653 85.6316 35.968 85.6316C34.688 85.6316 33.8347 86.101 33.408 87.0396C33.0667 87.9783 32.896 89.2583 32.896 90.8796C32.896 91.733 32.6827 92.2876 32.256 92.5436C31.8293 92.7996 31.104 92.9276 30.08 92.9276H29.824H29.696C28.2453 92.9276 27.136 93.3116 26.368 94.0796C25.7707 94.933 25.472 95.957 25.472 97.1516C25.472 97.8343 25.5147 98.3463 25.6 98.6876V99.5836C25.6 100.437 25.4293 101.034 25.088 101.376C24.832 101.717 24.192 101.888 23.168 101.888H22.784L15.104 101.76L9.08799 101.888H8.83199ZM20.608 90.1116C22.5707 90.1116 23.68 89.429 23.936 88.0636C24.0213 87.637 24.064 87.0396 24.064 86.2716C24.1493 85.4183 24.32 84.8636 24.576 84.6076C24.9173 84.181 25.5147 83.9676 26.368 83.9676C26.9653 83.9676 27.4347 84.0103 27.776 84.0956L30.208 84.2236H30.592C32.128 84.053 33.1093 83.669 33.536 83.0716C34.1333 82.389 34.304 81.2796 34.048 79.7436L33.92 77.6956C33.92 76.1596 34.176 75.093 34.688 74.4956C35.2 73.9836 35.8827 73.7276 36.736 73.7276L38.4 73.9836C38.7413 74.069 39.2107 74.1116 39.808 74.1116C40.7467 74.1116 41.472 73.813 41.984 73.2156C42.6667 72.4476 42.88 71.125 42.624 69.2476V68.6076C42.624 67.7543 42.7947 67.0716 43.136 66.5596C43.4773 66.133 44.0747 65.9196 44.928 65.9196H45.44H45.952C47.232 65.9196 48.0853 65.5783 48.512 64.8956C49.3653 64.0423 49.7067 62.4636 49.536 60.1596C49.4507 59.3916 49.4507 58.6663 49.536 57.9836C49.536 56.9596 49.4933 56.1916 49.408 55.6796V54.6556C49.408 52.949 49.7067 51.797 50.304 51.1996C50.6453 50.773 51.2427 50.5596 52.096 50.5596H52.736H53.376C55.7653 50.5596 56.96 48.8103 56.96 45.3116L57.088 39.0396L57.216 30.2076C57.216 28.501 57.4293 27.4343 57.856 27.0076C58.0267 26.837 58.2827 26.7516 58.624 26.7516L59.264 26.8796C59.6053 26.965 60.0747 27.0076 60.672 27.0076C61.696 27.0076 62.464 26.709 62.976 26.1116C63.744 25.3436 64.128 23.893 64.128 21.7596V14.2076V13.8236V13.0556C64.128 11.9463 63.872 11.1356 63.36 10.6236C62.848 10.1116 62.08 9.85562 61.056 9.85562H57.856H54.016H50.048H49.408C48.384 9.85562 47.6587 10.069 47.232 10.4956C46.8053 10.9223 46.592 11.477 46.592 12.1596V12.7996C46.592 14.165 46.336 15.189 45.824 15.8716C45.3973 16.2983 44.5013 16.5116 43.136 16.5116H42.752H42.368C41.856 16.5116 41.472 16.5543 41.216 16.6396H40.704C39.5093 16.6396 38.656 16.853 38.144 17.2796C37.376 17.9623 37.0347 19.157 37.12 20.8636V21.6316C37.12 23.0823 36.8213 24.1916 36.224 24.9596C35.712 25.4716 35.0293 25.7276 34.176 25.7276C33.664 25.7276 33.28 25.685 33.024 25.5996C32.768 25.5143 32.384 25.4716 31.872 25.4716C30.848 25.4716 30.0373 25.7703 29.44 26.3676C28.5867 27.3063 28.288 28.9276 28.544 31.2316V31.6156L28.672 33.4076C28.672 34.3463 28.5013 35.029 28.16 35.4556C27.9893 35.6263 27.6907 35.7116 27.264 35.7116H26.624C26.1973 35.6263 25.7707 35.5836 25.344 35.5836C24.1493 35.5836 23.2533 35.925 22.656 36.6076C21.7173 37.6316 21.376 39.5943 21.632 42.4956C21.8027 44.9703 21.504 46.6343 20.736 47.4876C20.1387 47.9143 19.4987 48.1276 18.816 48.1276L17.792 47.9996H17.024C16.1707 47.9996 15.488 48.2556 14.976 48.7676C14.2933 49.4503 13.952 50.8156 13.952 52.8636L14.08 63.8716L13.952 72.9596L14.08 84.2236L13.952 85.5036L13.824 86.6556C13.824 87.5943 13.9947 88.3196 14.336 88.8316C14.7627 89.2583 15.232 89.4716 15.744 89.4716L17.28 89.7276C18.4747 89.9836 19.584 90.1116 20.608 90.1116ZM92.912 102.144C91.8027 102.144 91.0347 101.845 90.608 101.248C90.1813 100.65 89.968 99.7116 89.968 98.4316C89.968 91.4343 90.0107 87.4236 90.096 86.3996C90.2667 84.2663 90.7787 82.9436 91.632 82.4316C92.5707 81.8343 94.32 81.5356 96.88 81.5356L102.768 81.4076C108.144 81.3223 113.52 81.237 118.896 81.1516L122.864 81.2796C123.803 81.2796 124.4 81.109 124.656 80.7676C124.997 80.341 125.168 79.6583 125.168 78.7196L125.296 70.0156C125.296 68.1383 124.869 66.7303 124.016 65.7916C123.163 64.853 122.011 64.3836 120.56 64.3836L103.664 64.2556H99.184C98.2453 64.2556 97.648 63.8716 97.392 63.1036C97.136 62.3356 97.008 61.3116 97.008 60.0316L96.624 54.6556C96.5387 52.2663 95.6 50.645 93.808 49.7916C92.9547 49.365 91.376 49.1516 89.072 49.1516C87.8773 49.1516 87.0667 48.981 86.64 48.6396C86.2133 48.213 86 47.3596 86 46.0796L86.128 39.5516C86.2133 36.9916 86.256 34.4316 86.256 31.8716L86.128 21.1196C86.128 20.0956 86.3413 19.4556 86.768 19.1996C87.1947 18.8583 88.0053 18.6876 89.2 18.6876L93.552 18.9436C95.6 18.9436 96.88 18.517 97.392 17.6636C97.8187 16.8956 98.0747 15.2316 98.16 12.6716C98.3307 10.1116 98.3733 7.89295 98.288 6.01562C98.1173 4.22362 98.3307 2.98629 98.928 2.30362C99.6107 1.53562 100.805 1.19429 102.512 1.27962C105.584 1.36495 110.021 1.40762 115.824 1.40762H129.136C130.416 1.40762 131.312 1.62096 131.824 2.04762C132.336 2.47429 132.549 3.41295 132.464 4.86362C132.379 8.19162 132.464 10.709 132.72 12.4156C132.976 14.1223 133.659 15.445 134.768 16.3836C135.877 17.237 137.712 17.621 140.272 17.5356C142.064 17.4503 143.259 17.749 143.856 18.4316C144.539 19.029 144.88 20.2236 144.88 22.0156C144.88 26.1116 144.709 36.2663 144.368 52.4796L143.984 82.1756C143.984 84.053 143.771 85.333 143.344 86.0156C142.917 86.6983 141.936 86.997 140.4 86.9116C137.925 86.8263 136.176 87.1676 135.152 87.9356C134.128 88.6183 133.488 89.685 133.232 91.1356C132.976 92.5863 132.848 94.933 132.848 98.1756C132.848 99.797 132.507 100.906 131.824 101.504C131.141 102.016 129.989 102.229 128.368 102.144C121.712 101.973 116.848 101.888 113.776 101.888L103.408 102.016C101.616 102.101 98.1173 102.144 92.912 102.144ZM108.784 45.1836C110.405 45.1836 111.685 45.141 112.624 45.0556L117.104 44.9276L122.608 45.0556H122.992C123.931 45.0556 124.571 44.8423 124.912 44.4156C125.253 43.989 125.424 43.221 125.424 42.1116L125.296 28.5436C125.296 26.6663 124.912 25.3436 124.144 24.5756C123.461 23.7223 122.224 23.2956 120.432 23.2956H119.28C118.427 23.381 117.531 23.4236 116.592 23.4236C115.653 23.3383 114.715 23.2956 113.776 23.2956C110.363 23.2956 108.272 23.765 107.504 24.7036C106.565 25.8983 106.096 29.653 106.096 35.9676V42.2396C106.096 43.2636 106.267 44.0316 106.608 44.5436C107.035 44.9703 107.76 45.1836 108.784 45.1836ZM169.81 102.272C167.421 102.442 165.671 102.058 164.562 101.12C163.453 100.181 162.898 98.5596 162.898 96.2556C162.898 95.1463 162.941 94.293 163.026 93.6956C163.111 93.269 163.154 92.6716 163.154 91.9036C163.154 90.1116 162.599 88.8743 161.49 88.1916C160.722 87.765 159.314 87.5516 157.266 87.5516C155.986 87.5516 155.047 87.4663 154.45 87.2956C153.597 87.125 152.957 86.8263 152.53 86.3996C151.933 85.8023 151.591 84.8636 151.506 83.5836C151.506 82.2183 151.506 80.981 151.506 79.8716C151.335 74.581 151.25 70.613 151.25 67.9676L151.378 52.0956L151.506 33.0236L151.378 27.1356C151.207 23.8076 151.165 21.205 151.25 19.3276C151.25 18.5596 151.335 18.0476 151.506 17.7916C151.847 17.365 152.445 17.0663 153.298 16.8956C153.725 16.8103 154.365 16.7676 155.218 16.7676H157.65C158.674 16.7676 159.442 16.725 159.954 16.6396C162.514 16.1276 163.538 14.1223 163.026 10.6236L162.77 7.80762C162.77 5.58895 163.325 4.05296 164.434 3.19962C165.629 2.26095 167.421 1.87695 169.81 2.04762C173.479 2.38896 177.063 2.55962 180.562 2.55962C183.463 2.55962 186.706 2.43162 190.29 2.17562C194.13 1.91962 196.05 3.71162 196.05 7.55162C196.05 8.40495 196.007 9.04495 195.922 9.47162C195.837 9.98362 195.794 10.6663 195.794 11.5196C195.794 13.3116 196.093 14.6343 196.69 15.4876C197.373 16.2556 198.397 16.6396 199.762 16.6396C200.53 16.6396 201.127 16.597 201.554 16.5116C201.895 16.4263 202.407 16.3836 203.09 16.3836C206.333 16.3836 207.741 18.8583 207.314 23.8076C207.229 24.917 207.186 26.453 207.186 28.4156V33.1516C207.015 39.2956 206.93 44.757 206.93 49.5356L207.058 63.1036C207.143 65.4076 207.186 68.4796 207.186 72.3196V76.4156C207.186 78.2076 207.229 79.573 207.314 80.5116C207.741 85.461 206.375 87.9356 203.218 87.9356C202.535 87.9356 202.023 87.893 201.682 87.8076L199.89 87.5516C198.269 87.5516 197.159 88.149 196.562 89.3436C195.965 90.453 195.751 92.245 195.922 94.7196C196.007 95.2316 196.05 95.9143 196.05 96.7676C196.05 100.608 194.13 102.357 190.29 102.016L181.33 101.76C177.49 101.76 173.65 101.93 169.81 102.272ZM168.402 86.5276C175.058 86.357 179.453 86.2716 181.586 86.2716L191.058 86.3996C192.253 86.3996 193.149 86.1436 193.746 85.6316C194.429 85.0343 194.77 83.925 194.77 82.3036L194.642 58.7516V51.8396C194.642 51.0716 194.642 50.261 194.642 49.4076C194.642 48.5543 194.471 47.8716 194.13 47.3596C193.789 46.7623 193.191 46.3783 192.338 46.2076C191.485 46.037 190.845 45.9516 190.418 45.9516C188.797 45.9516 187.559 46.549 186.706 47.7436C186.194 48.4263 185.895 49.1943 185.81 50.0476C185.725 50.8156 185.725 51.7543 185.81 52.8636V58.4956C185.81 59.2636 185.597 59.9463 185.17 60.5436C184.743 61.141 184.146 61.4823 183.378 61.5676H182.738C181.97 61.5676 181.415 61.525 181.074 61.4396C180.733 61.3543 180.178 61.3116 179.41 61.3116C176.85 61.3116 175.229 62.5063 174.546 64.8956C174.375 65.749 174.29 67.029 174.29 68.7356V70.0156C174.29 70.9543 174.205 71.637 174.034 72.0636C173.778 72.661 173.394 73.173 172.882 73.5996H172.754C172.242 73.7703 171.858 73.8556 171.602 73.8556C170.834 73.941 170.066 73.9836 169.298 73.9836C168.615 73.9836 167.933 74.0263 167.25 74.1116C166.909 74.197 166.567 74.2823 166.226 74.3676C165.885 74.3676 165.543 74.4103 165.202 74.4956C164.69 74.837 164.434 75.3916 164.434 76.1596C164.434 79.2316 164.349 81.4503 164.178 82.8156C164.349 84.0956 164.775 85.0343 165.458 85.6316C166.141 86.229 167.122 86.5276 168.402 86.5276ZM169.81 60.0316C171.431 59.7756 172.455 58.965 172.882 57.5996V56.5756C172.882 52.565 173.01 50.0476 173.266 49.0236C173.266 48.1703 173.565 47.4876 174.162 46.9756C174.674 46.3783 175.399 45.9516 176.338 45.6956C177.277 45.3543 178.855 45.013 181.074 44.6716C182.183 44.501 182.994 44.117 183.506 43.5196C184.018 42.9223 184.317 42.1116 184.402 41.0876C184.487 40.0636 184.53 39.0396 184.53 38.0156C184.53 37.589 184.487 36.7356 184.402 35.4556C184.402 34.1756 184.53 33.1943 184.786 32.5116C185.042 31.829 185.554 31.3596 186.322 31.1036C188.029 30.5916 189.351 30.293 190.29 30.2076C190.887 30.1223 191.527 30.0796 192.21 30.0796C192.893 29.9943 193.447 29.781 193.874 29.4396C194.386 29.0983 194.642 28.501 194.642 27.6476C194.727 26.709 194.727 25.8983 194.642 25.2156V22.0156C194.727 20.3943 194.429 19.3276 193.746 18.8156C193.149 18.2183 192.21 17.9196 190.93 17.9196H179.666L168.146 17.7916C166.61 17.7916 165.501 18.261 164.818 19.1996C164.221 20.1383 163.965 21.5463 164.05 23.4236L164.178 36.3516V48.7676V54.5276V56.5756C164.178 58.1116 164.477 59.221 165.074 59.9036C165.415 60.3303 165.97 60.5436 166.738 60.5436C167.25 60.5436 167.762 60.501 168.274 60.4156C168.786 60.245 169.298 60.117 169.81 60.0316Z"
func logo(_ ink: String) -> NSImage? {
  let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 208 103' width='208' height='103'><path fill='\(ink)' d='\(LOGO_PATH)'/></svg>"
  return NSImage(data: Data(svg.utf8))
}
let logoBlack = logo("#111111"), logoWhite = logo("#ffffff")
var DECK_N = 7                       // cards shown in your colors: as many as fit, set once the screen size is known
final class DeckView: NSView {
  var sel = 0
  override func draw(_ r: NSRect) {
    NSColor.white.setFill(); bounds.fill()
    let shown = Array(picks.suffix(DECK_N)), cw: CGFloat = 200, ch: CGFloat = 220, gap: CGFloat = 28
    let x0 = bounds.midX - (CGFloat(shown.count) * (cw + gap) - gap) / 2, y0 = bounds.midY - 110
    for (i, p) in shown.enumerated() {
      let lift: CGFloat = i == sel ? 14 : 0
      let card = NSRect(x: x0 + CGFloat(i) * (cw + gap), y: y0 + lift, width: cw, height: ch + 74)
      let sh = NSShadow(); sh.shadowBlurRadius = 30; sh.shadowOffset = NSSize(width: 0, height: -10); sh.shadowColor = NSColor(white: 0, alpha: 0.12)
      NSGraphicsContext.saveGraphicsState(); sh.set(); NSColor.white.setFill(); card.fill(); NSGraphicsContext.restoreGraphicsState()
      NSColor(srgbRed: p.c.0, green: p.c.1, blue: p.c.2, alpha: 1).setFill()
      NSRect(x: card.minX, y: card.maxY - ch, width: cw, height: ch).fill()
      func t(_ s: String, _ y: CGFloat, _ f: NSFont, _ g: CGFloat) {
        NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: NSColor(white: g, alpha: 1)]).draw(at: NSPoint(x: card.minX + 14, y: card.minY + y))
      }
      t(FORMATS[fmt](p.c), 40, .systemFont(ofSize: fmt == 0 ? 17 : 13, weight: .semibold), 0.07)
      t(String(format: "%04d", p.n), 10, .monospacedSystemFont(ofSize: 11, weight: .regular), 0.65)
    }
    let s = picks.isEmpty ? "No colors yet. Press esc and hold something against the top of the screen." : "Today: \(picks.count) color\(picks.count == 1 ? "" : "s")"
    let a = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor(white: 0.3, alpha: 1)])
    a.draw(at: NSPoint(x: bounds.midX - a.size().width / 2, y: picks.isEmpty ? bounds.midY : 112))
    if !picks.isEmpty {
      let g = NSAttributedString(string: "Click or ← → to choose   ·   return copies   ·   delete removes   ·   esc goes back",
                                 attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(white: 0.45, alpha: 1)])
      g.draw(at: NSPoint(x: bounds.midX - g.size().width / 2, y: 84))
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
    _ = label("Light sensor, beside the camera", .systemFont(ofSize: 13, weight: .medium), ink, NSRect(x: 0, y: top - 92, width: W, height: 18), .center)
    live.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); live.textColor = soft; live.alignment = .center
    live.frame = NSRect(x: 0, y: top - 112, width: W, height: 16); addSubview(live)
    // the title and the three tiles
    _ = label("How it sees color", .systemFont(ofSize: 30, weight: .semibold), ink, NSRect(x: 0, y: y(262, 38), width: W, height: 38), .center, kern: -0.5)
    let T: CGFloat = 192, gap: CGFloat = 64, x0 = W / 2 - (3 * T + 2 * gap) / 2, ty = y(340, T)
    let caps = ["The screen shines white light on it.", "It bounces back its own color.", "The sensor beside the camera reads that light."]
    for i in 0..<3 {
      let x = x0 + CGFloat(i) * (T + gap)
      let tile = i == 1 ? colorTile : NSView()
      tile.frame = NSRect(x: x, y: ty, width: T, height: T); tile.wantsLayer = true
      let l = tile.layer!; l.cornerRadius = 18; l.masksToBounds = false
      switch i {
      case 0:  // white light: a warm glow around a white tile
        l.backgroundColor = NSColor.white.cgColor; l.borderWidth = 1; l.borderColor = NSColor(white: 0, alpha: 0.08).cgColor
        l.shadowColor = NSColor(srgbRed: 1, green: 0.93, blue: 0.78, alpha: 1).cgColor; l.shadowOpacity = 1; l.shadowRadius = 34; l.shadowOffset = .zero
      case 1:
        l.shadowOpacity = 0.28; l.shadowRadius = 22; l.shadowOffset = CGSize(width: 0, height: -14)
      default:
        l.backgroundColor = NSColor(white: 0.957, alpha: 1).cgColor
      }
      addSubview(tile)
      _ = label(String(format: "%02d", i + 1), .monospacedDigitSystemFont(ofSize: 12, weight: .medium), NSColor(white: 0.54, alpha: 1),
                NSRect(x: x, y: ty - 40, width: T, height: 16))
      _ = label(caps[i], .systemFont(ofSize: 15), ink, NSRect(x: x, y: ty - 92, width: T, height: 44), lh: 1.15)
      if i < 2 { _ = label("→", .systemFont(ofSize: 18, weight: .light), NSColor(white: 0.62, alpha: 1), NSRect(x: x + T, y: ty + T / 2 - 12, width: gap, height: 24), .center) }
    }
    readTile.font = .monospacedDigitSystemFont(ofSize: 17, weight: .medium); readTile.textColor = NSColor(white: 0.2, alpha: 1)
    readTile.maximumNumberOfLines = 3; readTile.frame = NSRect(x: x0 + 2 * (T + gap) + 26, y: ty + T / 2 - 44, width: T - 40, height: 88); addSubview(readTile)
    _ = label("The screen blinks black once to measure the room's own light, which is then subtracted. It's the sensor macOS uses for True Tone. The camera stays off.",
              .systemFont(ofSize: 14), soft, NSRect(x: W / 2 - 260, y: y(690, 44), width: 520, height: 44), .center, lh: 1.25)
    // the way back: a pill-shaped button right under the text
    let back = NSMutableAttributedString(string: "esc   ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: ink])
    back.append(NSAttributedString(string: "Back to measuring", attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: ink]))
    let b = KeyButton(title: "", target: nil, action: nil)
    b.isBordered = false; b.refusesFirstResponder = true; b.attributedTitle = back
    b.target = b; b.action = #selector(KeyButton.go); b.run = { toggleHow() }
    let bw = b.fittingSize.width + 44
    b.frame = NSRect(x: W / 2 - bw / 2, y: y(770, 40), width: bw, height: 40)
    b.wantsLayer = true; b.layer?.cornerRadius = 20; b.layer?.borderWidth = 1
    b.layer?.borderColor = NSColor(white: 0, alpha: 0.16).cgColor; b.layer?.backgroundColor = NSColor(white: 0.97, alpha: 1).cgColor
    addSubview(b)
  }
  required init?(coder: NSCoder) { fatalError() }
  // before it opens: your last color and what the sensor read for it (a red hat's numbers until you've measured one)
  func refresh() {
    let c = picks.last?.c ?? (0.867, 0.239, 0.302), r = lastBounce ?? (57.2, 33.0, 13.2)
    colorTile.layer?.backgroundColor = ns(c).cgColor; colorTile.layer?.shadowColor = ns(c).cgColor
    let p = NSMutableParagraphStyle(); p.lineHeightMultiple = 1.5
    readTile.attributedStringValue = NSAttributedString(string: String(format: "X   %.1f\nY   %.1f\nZ   %.1f", r.0, r.1, r.2),
      attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor(white: 0.2, alpha: 1), .paragraphStyle: p])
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
// the MacBook's own screen, where the sensor is (an external display can't light the object)
func isBuiltIn(_ s: NSScreen) -> Bool {
  (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
}
guard let screen = NSScreen.screens.first(where: isBuiltIn) else {
  fail("nocamera needs the MacBook's own screen", ["It reads the light sensor next to the camera.", "Open the lid and run it again."], code: 1)
}
let W = screen.frame.width, H = screen.frame.height
DECK_N = max(1, min(7, Int(W - 68) / 228))
// Everything it says while you hold something up sits in the lower half, since the top is covered by what you hold.
let promptY = round(H * 0.36)
let win = KeyWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
win.backgroundColor = .white; win.collectionBehavior = [.fullScreenPrimary]
let root = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H)); win.contentView = root
let light = LightView(frame: root.bounds); root.addSubview(light)
let prompt = label(24, .medium), copied = label(14, .medium), name = label(56, .semibold), meta = label(15, mono: true)
let sensorL = label(11, mono: true), brand = NSImageView(frame: NSRect(x: 56, y: 34, width: 49, height: 24))
prompt.alignment = .center; copied.alignment = .center; sensorL.alignment = .right
prompt.frame = NSRect(x: 0, y: promptY, width: W, height: 58)
let pill = NSView(frame: NSRect(x: W / 2 - 52, y: promptY + 96, width: 104, height: 30))
pill.wantsLayer = true; pill.layer?.cornerRadius = 15; pill.alphaValue = 0
copied.frame = NSRect(x: 0, y: 6, width: 104, height: 18); copied.alphaValue = 1
pill.addSubview(copied)
name.frame = NSRect(x: 53, y: 104 + 28, width: W * 0.6, height: 68)
meta.frame = NSRect(x: 56, y: 104, width: W / 2, height: 22)
sensorL.frame = NSRect(x: W / 2, y: 66, width: W / 2 - 40, height: 16)   // above the row of keys, so they never overlap
brand.image = logoBlack; brand.imageScaling = .scaleProportionallyUpOrDown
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
var hintButtons: [(KeyButton, String, String)] = []
func addHint(_ key: String, _ what: String, _ run: @escaping () -> Void) {
  let b = KeyButton(title: "", target: nil, action: nil)
  b.isBordered = false; b.refusesFirstResponder = true; b.target = b; b.action = #selector(KeyButton.go)
  b.run = { if hintBar.alphaValue > 0.5 { run() } }     // hidden while measuring, so a click there does nothing
  hintBar.addArrangedSubview(b); hintButtons.append((b, key, what))
}
func paintHints(_ ink: NSColor) {
  for (b, key, what) in hintButtons {
    let a = NSMutableAttributedString(string: key + "  ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: ink])
    a.append(NSAttributedString(string: what, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: ink.withAlphaComponent(0.75)]))
    b.attributedTitle = a
  }
}
root.addSubview(hintBar)
// the a90 logo opens a90.com (a transparent button over it)
let logoLink = KeyButton(title: "", target: nil, action: nil)
logoLink.isBordered = false; logoLink.isTransparent = true; logoLink.refusesFirstResponder = true
logoLink.target = logoLink; logoLink.action = #selector(KeyButton.go); logoLink.frame = brand.frame.insetBy(dx: -6, dy: -6)
logoLink.run = { if brand.alphaValue > 0.5 { NSWorkspace.shared.open(URL(string: "https://a90.com")!) } }
root.addSubview(logoLink)
// "a90.com/nocamera" beside the logo; a click opens the page
let site = KeyButton(title: "", target: nil, action: nil)
site.isBordered = false; site.refusesFirstResponder = true; site.target = site; site.action = #selector(KeyButton.go)
site.run = { if site.alphaValue > 0.5 { NSWorkspace.shared.open(URL(string: "https://a90.com/nocamera")!) } }
site.alphaValue = 0; root.addSubview(site)
func paintSite(_ ink: NSColor) {
  let t = NSMutableAttributedString(string: "a90.com/", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .regular), .foregroundColor: ink.withAlphaComponent(0.55)])
  t.append(NSAttributedString(string: "nocamera", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: ink]))
  site.attributedTitle = t
  site.frame = NSRect(x: 56 + 49 + 16, y: 36, width: site.fittingSize.width, height: 20); layoutHints()
}
// centered, unless that would run into the logo on a narrow screen (or one set to larger text)
func layoutHints() {
  let w = hintBar.fittingSize.width
  hintBar.frame = NSRect(x: max(W / 2 - w / 2, site.frame.maxX + 28), y: 30, width: w, height: 24)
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
let how = HowView(frame: root.bounds, notchDepth: screen.safeAreaInsets.top); how.isHidden = true; root.addSubview(how)
func overlayOpen() -> Bool { !deck.isHidden || !how.isHidden }
win.setFrame(screen.frame, display: true)
win.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
app.presentationOptions = [.hideDock, .hideMenuBar]
NSCursor.setHiddenUntilMouseMoves(true)

func fade(_ v: NSView, _ a: CGFloat, _ d: Double = 0.45) { NSAnimationContext.runAnimationGroup { c in c.duration = d; v.animator().alphaValue = a } }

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
var cooldownUntil = Date().addingTimeInterval(0.6), msgUntil: Date? = nil, wasMoving = false, sensorMissing = 0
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
var TOTAL: Double { HOLD + STEPS.reduce(0, +) }     // about two seconds from "Hold still" to the color
var hintNow = ""
func ease(_ x: Double) -> Double { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }
func linV(_ c: V3) -> V3 { (lin(c.0), lin(c.1), lin(c.2)) }
let PROMPT = "Hold something against the top of the screen", SUB = "Press it flat on the glass, right where it glows.\nThe screen blinks once, then shows its color."
func whiteIsSet() -> Bool { UserDefaults.standard.array(forKey: "nocamera.white") != nil }
let SET_WHITE = "Set your white first"
let SET_WHITE_SUB = "Press W, then follow the intstructions to set a white reference.\n This is needed only once."
func inkNow(gray: Bool = false) -> NSColor {
  if let c = chip { return ns(ink(c), gray ? 0.82 : 1) }
  return NSColor(white: gray ? 0.36 : 0.07, alpha: 1)
}
// the prompt: one large centered line, with up to three lines of plain instructions under it in dark gray
func say(_ s: String, gray: Bool = false, sub subText: String = "") {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: NSFont.systemFont(ofSize: 46, weight: .semibold), .kern: -1.3, .foregroundColor: inkNow(gray: gray), .paragraphStyle: center])
  fade(prompt, 1)
  let lines = NSMutableParagraphStyle(); lines.alignment = .center; lines.lineHeightMultiple = 1.3
  let subInk: NSColor = chip.map { ns(ink($0), 0.82) } ?? NSColor(white: 0.27, alpha: 1)
  sub.attributedStringValue = NSAttributedString(string: subText, attributes: [
    .font: NSFont.systemFont(ofSize: 18), .foregroundColor: subInk, .paragraphStyle: lines])
  fade(sub, subText.isEmpty ? 0 : 1)
}
func scanWord(_ s: String, onBlack: Bool) {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: NSFont.systemFont(ofSize: 46, weight: .semibold), .kern: -1.3,
    .foregroundColor: NSColor(white: onBlack ? 0.42 : 0.3, alpha: 1), .paragraphStyle: center])
  prompt.alphaValue = 1
}
func sayIdle() {
  if chip == nil {
    if whiteIsSet() { say(PROMPT, sub: SUB); fade(arrow, 1) }
    else { say(SET_WHITE, sub: SET_WHITE_SUB); fade(arrow, 0) }       // first run: point at W
  } else {
    // after a measurement, keep a short reminder under the prompt until a white is set
    say("Hold up the next thing", gray: true, sub: whiteIsSet() ? "" : "Colors may be off until you press W and set your white.")
    fade(arrow, 0)
  }
}
// the corner pieces and the keys take the chip's text color, or gray on the white page
func paintChrome() {
  let k: NSColor = chip.map { ns(ink($0)) } ?? NSColor(white: 0.07, alpha: 1)
  paintHints(chip == nil ? NSColor(white: 0.2, alpha: 1) : k); layoutHints()
  paintSite(chip == nil ? NSColor(white: 0.12, alpha: 1) : k)
  sensorL.textColor = chip == nil ? NSColor(white: 0.45, alpha: 1) : k.withAlphaComponent(0.72)
  brand.image = chip.map { logo(hexOf(ink($0))) ?? logoBlack } ?? logoBlack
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
  scanWord("Lighting it", onBlack: false)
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
  pill.frame = NSRect(x: W / 2 - tw / 2, y: promptY + 96, width: tw, height: 30); copied.frame = NSRect(x: 0, y: 6, width: tw, height: 18)
  pill.layer?.backgroundColor = ns(k, isLight(c) ? 0.08 : 0.18).cgColor
  pill.layer?.borderColor = ns(k, isLight(c) ? 0.14 : 0.24).cgColor; pill.layer?.borderWidth = 1
  root.addSubview(pill, positioned: .above, relativeTo: nil)
  fade(pill, 1, 0.25); sfx.play(sound)
  flashID += 1; let id = flashID
  DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if id == flashID { fade(pill, 0, 0.6) } }
}
// the color's value, large: hex, rgb or oklch (C switches); the longer ones are set a little smaller
func setValue(_ c: V3) {
  let v = FORMATS[fmt](c)
  name.attributedStringValue = NSAttributedString(string: v, attributes: [
    .font: NSFont.systemFont(ofSize: fmt == 0 ? 56 : 40, weight: .semibold), .kern: fmt == 0 ? -1.0 : -0.5, .foregroundColor: name.textColor ?? .black])
}
func showChip(_ c: V3) {
  let k = ink(c), inkC = ns(k)
  let p = Pick(c: c, n: (picks.last?.n ?? 0) + 1, when: Date()); picks.append(p)
  let df = DateFormatter(); df.dateFormat = "MMM d, HH:mm"
  meta.stringValue = String(format: "%04d", p.n) + " · " + df.string(from: p.when)
  for l in [name, copied] { l.textColor = inkC }
  setValue(c)
  meta.textColor = ns(k, 0.78); paintChrome()
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  for v in [name, meta] as [NSView] { fade(v, 1, 0.5) }; chrome(true, 0.5)
  flash("✓  Copied " + FORMATS[fmt](c))
  out("    " + swatch(c) + bold(hexOf(c)) + "  " + dim("copied")); shownPicks += 1
}
func finishScan() {
  let w1 = mean(samples[0]), b = mean(samples[1]), w2 = mean(samples[2])
  let w = ((w1.0 + w2.0) / 2, (w1.1 + w2.1) / 2, (w1.2 + w2.2) / 2)
  let d = (max(w.0 - b.0, 0), max(w.1 - b.1, 0), max(w.2 - b.2, 0))
  let drift = abs(w1.1 - w2.1) / max(w.1 - b.1, 1e-6)          // the object moved if the two whites disagree
  if debug { out(String(format: "    brightness %.0f%%, headroom %.2f, room %.1f, white %.1f / %.1f, black %.1f, bounced X %.1f Y %.1f Z %.1f, drift %.0f%%, found by %@", setting * 100, edr, room, w1.1, w2.1, b.1, d.0, d.1, d.2, drift * 100, byKey ? "space" : "\(lockKind)")) }
  if d.1 < ref.1 * 0.07 {
    room = -1                      // nothing was there after all, so learn the room again from the lit page
    if lockKind == .probe && !byKey { probeCalibrated = true; probeDeltas = [probeLast * 1.2] }    // a probe that found "something" here shows what an empty probe looks like
    backToWatching(cool: 1.2); sfx.play("fail")
    if setting >= 0 && setting < 0.45 {
      note("Turn the brightness up", sub: "At this brightness the screen is too dim to light it. Above about half works best."); return
    }
    note("Nothing came back", sub: "Press it flat on the glass, right where it glows. Very dark things can't be read."); return
  }
  if drift > 0.3 {
    fails += 1; backToWatching(cool: 1.2); sfx.play("fail")
    if fails >= 2 { armed = false; liftHintAt = Date().addingTimeInterval(3); note("It kept moving", sub: "Take it away, then hold it still against the glass.") }
    else { note("It moved", sub: "Keep holding it still. Trying again.") }
    return
  }
  fails = 0
  if settingWhite {
    ref = d; UserDefaults.standard.set([d.0, d.1, d.2], forKey: "nocamera.white"); settingWhite = false; backToWatching(cool: 0.5); sfx.play("done"); haptic(.generic)
    armed = false; liftHintAt = Date().addingTimeInterval(3.5); note("White is set", sub: "Every color is now measured against it. Hold up anything."); return
  }
  progress(1, ""); fade(progWrap, 0, 0.9); scanWord("Got it", onBlack: false); sfx.play("done"); haptic(.generic)
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { if state == .pour { fade(prompt, 0, 0.7) } }   // the word fades as the color fills in
  lastBounce = d; newC = rgb(d); state = .pour; t0 = Date(); bg = (1, 1, 1); chip = nil
  armed = false; awayFrames = 0; liftHintAt = Date().addingTimeInterval(POUR + 3)
}

func quit() {
  if shownPicks > 0 { out() }
  out("  ✓ " + bold("Closed") + "  " + dim(picks.isEmpty ? "nothing measured" : "\(picks.count) color\(picks.count == 1 ? "" : "s") today"))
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
    flash("✓  Copied " + FORMATS[fmt](c), on: onDeck())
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
  flash("✓  Copied " + FORMATS[fmt](p.c), on: WHITE)
}
// Command-C: copy what's shown, in the current format, without switching formats
func copyNow() {
  if !deck.isHidden { deckCopy(); return }
  guard state == .watching, let c = chip else { return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  flash("✓  Copied " + FORMATS[fmt](c))
}
// the keys take the chip's text color, or dark gray on the white page and over your colors
func hintInk() -> NSColor { deck.isHidden ? (chip.map { ns(ink($0)) } ?? NSColor(white: 0.2, alpha: 1)) : NSColor(white: 0.2, alpha: 1) }
func deleteFromDeck() {
  guard !deck.isHidden, let p = deckPick(), let i = picks.firstIndex(where: { $0.n == p.n && $0.when == p.when }) else { return }
  picks.remove(at: i); deck.sel = max(0, min(deck.sel, min(picks.count, DECK_N) - 1)); deck.needsDisplay = true; sfx.play("tick")
}
addHint("esc", "Quit") { if !how.isHidden { toggleHow() } else if !deck.isHidden { toggleDeck() } else { quit() } }
addHint("D", "Your colors") { sfx.play("tick"); toggleDeck() }
addHint("C", "Copy as hex, rgb or oklch") { cycleFormat() }
func setWhite() {
  guard state == .watching || state == .hold, !overlayOpen(), !noColorShown else { return }
  if settingWhite {                                   // pressed W again: cancel
    settingWhite = false
    if state == .hold { backToWatching(cool: 0.5) }
    sfx.play("tick"); hintNow = ""; sayIdle(); return
  }
  if state == .hold { backToWatching(cool: 0.5) }
  guard state == .watching || state == .hold, !overlayOpen(), !noColorShown else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  sfx.play("tick"); settingWhite = true; showLabels(false); msgUntil = nil; fade(arrow, 1)
  say("Hold something white against the top of the screen", sub: "Paper, a white shirt, a napkin. Every color is then measured against it.")
}
addHint("?", "How it works") { toggleHow() }
func toggleSound() {
  sfx.on.toggle(); if !sfx.on { sfx.stopRise() } else { sfx.play("tick") }
  if let i = hintButtons.firstIndex(where: { $0.1 == "M" }) { hintButtons[i].2 = sfx.on ? "Sound on" : "Sound off" }
  paintHints(hintInk()); layoutHints()
}
addHint("M", "Sound on") { toggleSound() }
addHint("W", "Set white") { setWhite() }
func followOnX() {
  guard state == .watching || state == .hold else { return }
  sfx.play("tick"); NSWorkspace.shared.open(URL(string: "https://x.com/codycollier")!)
}
addHint("F", "Follow on X") { followOnX() }
paintChrome(); sayIdle(); chrome(true, 0.8)
if ProcessInfo.processInfo.environment["NOCAMERA_AGAIN"] == nil {
  out("  ✓ " + bold("Open on your MacBook's screen"))
  out("    " + dim("Hold something against the top of the screen. Esc quits."))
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
  case "c": cycleFormat()
  case "\r": deckCopy()
  case "m": toggleSound()
  case "f": followOnX()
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
    if shownPicks > 0 { out() }
    out("  ↓ " + bold("The lid closed, so nocamera stopped")); out("    " + dim("Open it and run nocamera again.")); out()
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
      say("This Mac's light sensor can't see color", sub: "It needs a MacBook with True Tone: a MacBook Pro from 2018 on,\nor a MacBook Air from 2019 on. Press esc to quit.")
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
    if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else if !armed { fade(prompt, 0); fade(sub, 0) } else { sayIdle() }
  }
  switch state {
  case .watching, .hold:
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
        say("Turn the brightness up", sub: "It needs the screen at least halfway up to light what you hold. Press the brightness key a few times.")
      }
      progress(brightNow / 0.5, String(format: "Brightness %.0f%%  ·  needs 50%%", brightNow * 100))
      prox *= 0.9; near = 0; measureNow = false
      break
    }
    if dimBlocked {
      dimBlocked = false; hintNow = ""; fade(progWrap, 0, 0.3); flash("✓  Bright enough", sound: "lock")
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
        say("Set the Mac down to measure", gray: true); fade(arrow, 0); msgUntil = nil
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
      if msgUntil == nil { hintNow = ""; if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else { sayIdle() } }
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
        say(settingWhite ? "Hold the white thing still" : "Hold still", gray: true); fade(arrow, 0)
        sfx.play("lock"); sfx.rise(); haptic(.alignment)
      }
    } else if !measureNow && ((lockKind == .rise && v.1 < room + 0.8 * (presentLine() - room)) || (lockKind == .cover && v.1 > room * 0.8)) {
      // pulled away before the scan started (when a probe found it, the level can't tell it's gone; the scan will)
      state = .watching; near = 0; lastCancel = now; showLabels(true); fade(progWrap, 0, 0.25); sfx.stopRise()
      if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else if chip == nil { sayIdle() } else { say("Hold up the next thing", gray: true) }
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
      case "closer": say("Closer", sub: "Press it flat on the glass where it glows, or press space."); fade(arrow, 1)
      case "still": say("Hold it still", gray: true); fade(arrow, 0)
      case "lift": say("Take it away to measure the next thing", gray: true); fade(arrow, 0)
      default:
        if state == .watching {
          if !armed { fade(prompt, 0); fade(sub, 0) }
          else if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else { sayIdle() }
        }
      }
    }
    swellI = prox * 3.6; swellR = baseR + prox * 230
    if state == .hold { haloI += 1.2 * min(1, e / HOLD); haloR += 40 * min(1, e / HOLD) }   // the glow builds just before the scan
  case .scan:
    scan = true; haloI = 0
    if mov { backToWatching(cool: 1); sfx.play("fail"); note("The Mac moved", sub: "Keep it still while it measures."); break }
    var acc0 = 0.0, step = 0
    while step < STEPS.count && e >= acc0 + STEPS[step] { acc0 += STEPS[step]; step += 1 }
    if step >= STEPS.count { finishScan(); break }
    let x = e - acc0
    if step != lastStep {
      lastStep = step
      if step == 1 { haptic(.levelChange); sfx.play("blink"); scanWord("Reading the room", onBlack: true); track.backgroundColor = NSColor(white: 0.42, alpha: 0.3).cgColor }
      else if step == 2 { sfx.play("tick"); scanWord("Reading its color", onBlack: false); track.backgroundColor = NSColor(white: 0.45, alpha: 0.25).cgColor }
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
    sensorL.stringValue = String(format: "sensor  X %5.1f  Y %5.1f  Z %5.1f   camera off", live.0, live.1, live.2)
    if !how.isHidden { how.update(live) }
  }
}
app.run()
