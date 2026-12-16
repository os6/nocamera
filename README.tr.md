# nocamera

**Bir şeyi MacBook'unun ekranına tut, sana rengini söylesin. Kamera kapalı kalır.**

English: [README.md](README.md)

> [os6/nocamera](https://github.com/os6/nocamera) projesinden uyarlandı, yazarı [Cody Collier](https://x.com/codycollier) (MIT).
> Fikir ve kodun büyük kısmı Cody'nin. Bu sürüm [yeqq](https://yeqq.com.tr) tarzında yeniden yapıldı: Outfit, siyah
> beyaz, küçük harf, `[yeqq]` işareti. Türkçe ve İngilizce konuşur, her Mac'in beyazını kendi ölçer.

Kameranın yanında, macOS'in True Tone için kullandığı küçük bir ışık sensörü var. Sadece ışığı ölçer. Bu yüzden
nocamera ekranı sensör için bir lambaya çevirir. Ekran tuttuğun şeyin üstüne beyaz ışık tutar. Sensöre geri dönen
ışık o şeyin rengini taşır. Sonra ekran bir an için siyaha döner. Böylece sensör odanın kendi ışığını ölçer ve bu ışık
çıkarılır. Kırmızı bir Noel Baba şapkası #D42E3F olarak okunur.

## 01 / başlamadan önce

```text
[ parlaklık yarıda ]    ekran lamba olur; yarısından karanlıksa çok koyu kalır
[ mat bir şey ]         kumaş, kâğıt, yaprak ve cilt en iyi okunanlar
[ düz bastır ]          camın üstüne, kameranın hemen altına, parladığı yere
```

Her Mac'te ilk çalıştırmada iki adım sorulur.

1. Camdan her şeyi çek, sonra space'e bas. Ekran kendi ışığını okur. Bundan sonra her renkten bu ışık çıkarılır.
2. Ekranın üst kenarına düz beyaz kâğıt tut. Her renk bu beyaza göre ölçülür.

İkisi o Mac için kaydedilir. Yeniden yapmak için **w**'ye bas.

Ölçerken ekran bir kez söner. Bu, sensörün odanın ışığını okuduğu andır. Renk ekranı doldurana kadar sabit tut.

## 02 / çalıştır

`[ kaynak koddan ]`

```sh
git clone https://github.com/1styeqq/nocamera
cd nocamera
sh nocamera.sh
```

Ya da GitHub'dan ZIP indir, aç ve o klasörde `sh nocamera.sh` çalıştır. Script `nocamera.swift` dosyasını bir kez
derler, `nocamera.app` olarak yanına koyar ve açar. Hiçbir şey indirmez, hiçbir şey kurmaz. Derlemek için Apple'ın
command line tools'u gerekir. Yoksa script nasıl yükleneceğini söyler. `./build.sh` `nocamera.app`'i Apple silicon
ve Intel için derler. Kalıcı olsun istersen Applications'a sürükle.

Script önce bunun True Tone'lu bir MacBook olduğunu kontrol eder.

Ölçtüğün her renk hemen panoya kopyalanır ve bir sonraki açılışta da kalır. **c** biçimi değiştirir (hex, rgb,
hsl, oklch, SwiftUI ya da UIKit), **e** bütün renklerini tek seferde kopyalar. **p** bunları bir GIMP paleti
(`.gpl`) olarak kaydeder. Ad `.css` ile bitiyorsa CSS değişkeni olarak kaydeder; her değişken en yakın Tailwind 3.4 rengini de yazar. Her renk, beyaz ve siyah üstündeki kontrast oranını ve WCAG derecesini (AA ya da AAA)
da gösterir. **k** bir metin rengi, sonra bir zemin rengi seçer ve aralarındaki kontrastı gösterir. Uygulama
menüsündeki **girişte aç**, nocamera'yı oturum açtığında başlatır (macOS 13 ve sonrası).

Arayüz Türkçe ya da İngilizce olur, macOS'in diline göre açılır. **t** ile değiştirirsin, seçim kaydedilir.

## 03 / gereksinimler

True Tone'lu bir MacBook: 2018 ve sonrası MacBook Pro, 2019 ve sonrası MacBook Air. macOS 13 ya da sonrası.
Parlaklık en az yarıda. Işık sensörü renk göremiyorsa ekranda bunu söyler. MacBook'un kendi ekranı gerekir; kapak
kapalıysa (bir monitöre takılıysa) kapağı açmanı ister.

```text
test edildi

MacBook Pro (Mac17,10)   M5 Max   macOS 27   aşağıdaki sayılar orijinal yazarın
MacBook (Mac16,12)       M4       macOS 27   bu sürüm burada çalıştırıldı; renkler bir referansla karşılaştırılmadı
```

Sensör ve ekran modelden modele değişir. Bu yüzden her Mac ilk çalıştırıldığında kendi beyazını ölçer; renkler başka
bir modelin sayılarıyla okunmaz.

## 04 / nasıl çalışır

Kısacası: ekran tuttuğun şeyin üstüne beyaz ışık tutar. Kameranın yanındaki ışık sensörü geri yansıyanı ölçer.
Kırmızı bir şey çoğunlukla kırmızı ışık geri yollar, mavi bir şey çoğunlukla mavi. Kısa bir siyah yanıp sönme odanın
kendi ışığını ölçer, o çıkarılır. Geriye nesnenin rengi kalır.

```text
ekran ──▶ nesne ──▶ sensör ──▶ siyahı çıkar ──▶ hex
beyaz     yansıtır  X Y Z      odanın ışığı    kopyalanır
ışık      rengini              gider
```

Sensör, macOS'in otomatik parlaklık ve True Tone için kullandığı ortam ışığı sensörü. True Tone'lu MacBook'larda birkaç
renk kanalı var. macOS bunları CIE X, Y ve Z'ye çevirir; gözün gördüğü rengin standart sayıları. Bunun herkese açık
bir API'si yok. nocamera sensörü IOKit'in özel HID olay sisteminden okur (`IOHIDServiceClientCopyEvent`, olay tipi 12,
alanlar 7 ile 9), saniyede çok kez. İzin gerektirmez.

Lamba: bir şey yaklaşınca ekran tam parlaklığa çıkar; destekleyen ekranlarda normal beyazın da üstüne. Bu ışık nesneye
çarpar, nesne bir kısmını yutar, kalan bir kısmı sensöre geri döner. Kırmızı bir Noel Baba şapkası çoğunlukla kırmızı
geri yollar.

Siyah yanıp sönme: sensör, nesnenin etrafından sızan oda ışığını da alır. Bu yüzden ekran 0,55 saniye beyaz, 0,45
saniye siyah, sonra 0,45 saniye beyaz olur. Siyah okuma sadece odanın ışığıdır. İki beyazın ortalamasından çıkarılır;
geriye nesneden yansıyan ekran ışığı kalır. İki beyaz okuma yüzde 30'dan fazla farklıysa nesne oynamıştır ve sabit
tutmanı ister.

Renk: önce ekranın kendi ışığı çıkarılır. Bu, Mac başına bir kez, hiçbir şey tutulmadan ölçülür. Sonra X, Y ve Z,
sensörün düz beyaz kâğıttan okuduğu değere bölünür; böylece beyaz kâğıt beyaz çıkar. Sonuç sRGB'ye çevrilir ve hex
kodu olarak kopyalanır. Beyazdan parlak okumalar beyazın parlaklığına indirilir. Çok az ışık geri dönerse (siyah ya da
çok koyu bir şey, ya da hiçbir şey yakın değilse) "bir şey geri dönmedi" der ve tahmin etmez.

Neden yarı parlaklık: tarama sırasında ekran ne kadar parlak olabilir, parlaklık ayarına bağlı. Yüzde 100 ve yüzde
51'de aynı kırmızı Noel Baba şapkası #D42E3F ve #E03345 olarak okundu. Yüzde 22 ve 15'te geri dönen ışık yaklaşık 30
kat zayıftı; okumak için fazla silikti. Bu yüzden yarının altında, parlaklığı artırmanı ister.

Bir şeyin orada olduğunu bilmek: ekranın üst kenarı beyazın da ötesine parlar. Loş bir odada oraya tutulan bir şey bu
parlaklığı geri yansıtır ve sensörün okuması odanın üstüne çıkar. Aydınlık bir odada, nesnenin engellediği oda ışığı
ile geri yansıyan parlaklık yaklaşık eşit çıkabilir. Bu yüzden her 1,3 saniyede parlaklık kısa süre artar. Oda ışığı
parlaklıkla değişmez, ama camdaki bir şeyden yansıyan ışık değişir. Her durumda nocamera okuma sabitleşene kadar bekler,
sonra ölçer. Bir şey yaklaştıkça parlaklık ekranda daha aşağıya uzanır; böylece tuttuğun şeyin ötesinde de tepkisini
görebilirsin. Oda seviyesini yalnızca hiçbir şey yakın değilken öğrenir. Mac hareket ederken yerleşik ivmeölçerle
duraklar. Hemen ölçmek için space'e bas.

Kod tek bir Swift dosyası, [nocamera.swift](nocamera.swift), hiçbir bağımlılığı yok. Yazı tipi Outfit (SIL Open Font
License), o dosyanın içine gömülü. `make-icon.swift` uygulama ikonunu çizer. Renk matematiğini kontrol etmek için
programı `NOCAMERA_SELFTEST=1` ile çalıştır: `selftest ok` yazar ve kapanır. [accuracy.swift](accuracy.swift) ölçtüğün renkleri bildiğin renklerle ΔE00 ile karşılaştırır:
`swift accuracy.swift patches.csv`.

## 05 / sınırlar

- Kamera hiç açılmaz. Yeşil ışık kapalı kalır, macOS kamera izni sormaz, kodda Mac uygulamalarının kamerayı okuduğu
  AVCapture'a dokunan hiçbir şey yok.
- Ekranın ışığı altındaki bir şeyin rengini ölçer; bu ışık gün ışığı beyazına yakın. Parlak ambalaj ekranı ayna gibi
  yansıtır ve daha soluk okunur. Kenarında boşluk kalacak şekilde gevşek tutulan bir şey, düz bastırılmış aynı şeyden
  yüzde 15 ila 45 daha koyu okunur.
- Sensörün arayüzü özel ve belgelenmemiş; bir macOS güncellemesi bunu bozabilir.

Yukarıdaki sayılar (kırmızı Noel Baba şapkası, parlaklık testleri) orijinal yazarın, M5 Max üzerinde ölçtüğü sayılar.
M4 bir referansla karşılaştırılmadı.

Orijinal: [Cody Collier](https://x.com/codycollier). Bu sürüm yeniden yapıldı ve iki dilli hale getirildi:
[yeqq](https://yeqq.com.tr). [MIT lisansı](LICENSE).
