// accuracy.swift: how far nocamera's colors are from colors you already know, as CIEDE2000 (ΔE00).
//
//   swift accuracy.swift patches.csv
//
// patches.csv has a header line, then one patch per line: name, reference hex, measured hex. A name can't contain a
// comma. The reference is the hex of the color you know (a chart, a spec sheet); the measured one is what nocamera
// copied for that patch (c copies it). It prints a markdown table, then the mean ΔE00 and the worst patch. About 1 is
// roughly the smallest difference the eye notices side by side.
import Foundation

typealias Lab = (Double, Double, Double)

// sRGB to CIELAB, with the same white as nocamera.swift
func srgbToLab(_ c: (Double, Double, Double)) -> Lab {
  func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
  let (r, g, b) = (lin(c.0), lin(c.1), lin(c.2))
  let x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.9505
  let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
  let z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.089
  func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116 }
  return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
}

func rgbOf(hex s: String) -> (Double, Double, Double)? {
  var h = s.trimmingCharacters(in: .whitespaces)
  if h.hasPrefix("#") { h.removeFirst() }
  guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
  return (Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255)
}

// CIEDE2000 (Sharma, Wu and Dalal, 2005), with the usual weights kL = kC = kH = 1
func deltaE00(_ p: Lab, _ q: Lab) -> Double {
  let rad = Double.pi / 180
  func hue(_ b: Double, _ a: Double) -> Double { a == 0 && b == 0 ? 0 : (atan2(b, a) / rad + 360).truncatingRemainder(dividingBy: 360) }
  let C1 = hypot(p.1, p.2), C2 = hypot(q.1, q.2), Cb = (C1 + C2) / 2
  let G = 0.5 * (1 - sqrt(pow(Cb, 7) / (pow(Cb, 7) + pow(25, 7))))
  let a1 = (1 + G) * p.1, a2 = (1 + G) * q.1
  let C1p = hypot(a1, p.2), C2p = hypot(a2, q.2)
  let h1 = hue(p.2, a1), h2 = hue(q.2, a2)
  let zeroChroma = C1p * C2p == 0
  var dh = zeroChroma ? 0 : h2 - h1
  if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
  let dH = 2 * sqrt(C1p * C2p) * sin(dh / 2 * rad)
  var hb = h1 + h2
  if !zeroChroma {
    if abs(h1 - h2) > 180 { hb += h1 + h2 < 360 ? 360 : -360 }
    hb /= 2
  }
  let Lb = (p.0 + q.0) / 2, Cbp = (C1p + C2p) / 2
  let T = 1 - 0.17 * cos((hb - 30) * rad) + 0.24 * cos(2 * hb * rad) + 0.32 * cos((3 * hb + 6) * rad) - 0.20 * cos((4 * hb - 63) * rad)
  let dTheta = 30 * exp(-pow((hb - 275) / 25, 2))
  let RC = 2 * sqrt(pow(Cbp, 7) / (pow(Cbp, 7) + pow(25, 7)))
  let SL = 1 + 0.015 * pow(Lb - 50, 2) / sqrt(20 + pow(Lb - 50, 2))
  let SC = 1 + 0.045 * Cbp, SH = 1 + 0.015 * Cbp * T
  let RT = -sin(2 * dTheta * rad) * RC
  let dL = q.0 - p.0, dC = C2p - C1p
  return sqrt(pow(dL / SL, 2) + pow(dC / SC, 2) + pow(dH / SH, 2) + RT * (dC / SC) * (dH / SH))
}

// the formula's own check: published CIEDE2000 test pairs (Sharma, Wu and Dalal, 2005). If it's off, nothing is printed.
let known: [(Lab, Lab, Double)] = [
  ((50, 2.6772, -79.7751), (50, 0, -82.7485), 2.0425),
  ((50, -1.3802, -84.2814), (50, 0, -82.7485), 1.0000),
  ((50, 0, 0), (50, -1, 2), 2.3669),
  ((50, 2.49, -0.001), (50, -2.49, 0.0009), 7.1792),
]
for (p, q, want) in known where abs(deltaE00(p, q) - want) > 0.001 {
  print("the ΔE00 formula is off: got \(deltaE00(p, q)), want \(want)")
  exit(1)
}

guard CommandLine.arguments.count > 1, let file = CommandLine.arguments.last,
      let text = try? String(contentsOfFile: file, encoding: .utf8) else {
  print("usage: swift accuracy.swift patches.csv")
  exit(1)
}

var rows: [(name: String, ref: String, got: String, de: Double)] = []
for line in text.split(whereSeparator: \.isNewline) {
  let f = line.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
  guard f.count >= 3, let r = rgbOf(hex: f[1]), let m = rgbOf(hex: f[2]) else { continue }   // the header line is skipped here
  rows.append((f[0], f[1], f[2], deltaE00(srgbToLab(r), srgbToLab(m))))
}
guard !rows.isEmpty else {
  print("no patches in \(file)")
  exit(1)
}

print("| patch | reference | measured | ΔE00 |")
print("| --- | --- | --- | --- |")
for r in rows { print("| \(r.name) | \(r.ref) | \(r.got) | \(String(format: "%.2f", r.de)) |") }
let mean = rows.reduce(0) { $0 + $1.de } / Double(rows.count)
let worst = rows.max { $0.de < $1.de }!
print("\nmean ΔE00 \(String(format: "%.2f", mean)) over \(rows.count) patches; worst \(String(format: "%.2f", worst.de)) (\(worst.name))")
