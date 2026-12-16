#!/bin/sh
# nocamera: your MacBook sees the color of what you hold up to its screen, with the camera off.
#
#   sh nocamera.sh     from this folder (a clone or the unzipped source): builds nocamera.swift into ./nocamera.app,
#                      once, then opens it. It downloads nothing and installs nothing.
#
# Turkish when macOS prefers Turkish, English otherwise (the app follows the same rule; [t] switches it there).
# Building needs Apple's command line tools. If they're missing, this says how to get them.
set -e
cd "$(dirname "$0")"

case "$(defaults read -g AppleLanguages 2>/dev/null | tr -d ' \n"()' | cut -c1-2)" in tr) TR=1 ;; *) TR=0 ;; esac
L() { if [ "$TR" = 1 ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

TTY=""; [ -t 1 ] && TTY=1
if [ -n "$TTY" ]; then B=$(printf '\033[1m'); D=$(printf '\033[2m'); R=$(printf '\033[0m'); else B=; D=; R=; fi
say() { echo "  $1 ${B}$2${R}"; shift 2; for l in "$@"; do echo "    ${D}$l${R}"; done; echo; }
stop() { say "$@"; exit 1; }
ok() { echo "  ✓ $1${2:+  ${D}$2${R}}"; }

echo
echo "  ${B}nocamera${R}"
echo "  ${D}$(L "your macbook sees color through its screen" "macbook ekranından renk görür")${R}"
echo

# 1. a macbook with true tone, on macos 13 or later
[ "$(uname -s)" = "Darwin" ] || stop "✕" "$(L "this isn't a mac" "bu bir mac değil")" \
  "$(L "nocamera reads the light sensor next to a macbook's camera." "nocamera, macbook kamerasının yanındaki ışık sensörünü okur.")"
if [ -n "$SSH_CONNECTION" ] || [ -n "$SSH_TTY" ]; then
  stop "✕" "$(L "run it on the macbook itself" "macbook'un kendisinde çalıştır")" \
    "$(L "it opens on the macbook's own screen, so it can't run over ssh." "macbook'un kendi ekranında açılır, ssh üzerinden çalışamaz.")"
fi
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 13 ] || stop "✕" "$(L "nocamera needs macos 13 or later" "nocamera macos 13 ya da sonrasını gerektirir")" \
  "$(L "this mac has macos" "bu mac'te macos") $(sw_vers -productVersion)."
if ! pmset -g batt 2>/dev/null | grep -q InternalBattery; then
  stop "✕" "$(L "nocamera needs a macbook" "nocamera bir macbook gerektirir")" \
    "$(L "it reads the light sensor next to the camera, which desktop macs don't have." "kameranın yanındaki ışık sensörünü okur; masaüstü mac'lerde bu sensör yok.")"
fi
# true tone: macbook pro from 2018 (MacBookPro15), macbook air from 2019 (MacBookAir8,2), and every apple silicon macbook
model=$(sysctl -n hw.model 2>/dev/null || true)
case "$model" in
  MacBookPro[0-9],*|MacBookPro1[0-4],*|MacBookAir[0-7],*|MacBookAir8,1|MacBook[0-9]*,*)
    stop "✕" "$(L "this macbook's light sensor can't see color" "bu macbook'un ışık sensörü renk göremiyor")" \
      "$(L "nocamera needs true tone: macbook pro from 2018 on, macbook air from 2019 on." "nocamera true tone ister: 2018 ve sonrası macbook pro, 2019 ve sonrası macbook air.")" \
      "$(L "this one is a" "bu bir") $model." ;;
esac
chip=$(sysctl -n machdep.cpu.brand_string 2>/dev/null | sed 's/(R)//g; s/(TM)//g; s/ CPU.*//' || true)
ok "$(L "macbook with true tone" "true tone'lu macbook")" "$chip"

# 2. swift from apple's command line tools (/usr/bin/swiftc alone only offers to install them)
if ! swiftc --version >/dev/null 2>&1; then
  stop "✕" "$(L "apple's command line tools are missing" "apple'ın command line tools'u yok")" \
    "$(L "install them with:  xcode-select --install" "şununla yükle:  xcode-select --install")" \
    "$(L "then run nocamera again." "sonra nocamera'yı yeniden çalıştır.")"
fi
ok "$(L "apple's command line tools" "apple'ın command line tools'u")"

# 3. build the app once; the next start skips it while the source hasn't changed
app=nocamera.app; bin=$app/Contents/MacOS/nocamera
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"; cp AppIcon.icns LICENSE "$app/Contents/Resources/"
if [ -x "$bin" ] && [ "$bin" -nt nocamera.swift ]; then
  ok "$(L "built already" "daha önce derlendi")"
else
  echo "  $(L "building…" "derleniyor…")"
  if ! swiftc -O -suppress-warnings nocamera.swift -o "$bin" 2>.build.log; then
    sed 's/^/    /' .build.log | head -12
    stop "✕" "$(L "the build failed" "derleme başarısız")" \
      "$(L "the errors are above. if it's a new macos or xcode update, check the command line tools." "hatalar yukarıda. yeni bir macos ya da xcode sürümü yüklediysen command line tools'u kontrol et.")"
  fi
  rm -f .build.log
  ok "$(L "built" "derlendi")"
fi

echo
open "$app"     # it opens as an app, with its own icon in the Dock; quit it there or with esc
