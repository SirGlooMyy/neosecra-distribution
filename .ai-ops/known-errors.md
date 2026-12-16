# Known Errors - neosecra-distribution

## 2026-12-16 · Assessment yükseltme ve geri alma ön koşulları

- `/tmp` ayrı dosya sistemindeyse ön yedekten sonra `.env.v1` yazımı `EXDEV` ile duruyordu. Geçici dosya artık hedef dizinde oluşturuluyor. Atomik yazım, 0600 izinleri ve fsync korunuyor. Geçiş kilidini sahibi olan ajan kapatıyor.
- Standart Minisign geri alma belgesi güvenilir yorum ve ikinci imza satırını içerir. Doğrulayıcı artık imza belgesini bütün olarak kullanıyor. Son kullanma tarihi ve ürün, kanal, edisyon, sürüm ve nonce kontrolleri geçerli.
- Compose servis listesinde erken biten `grep -q`, kalan çıktıyı yazan sürece SIGPIPE gönderip `pipefail` altında beat servisini yok sayabiliyordu. Yükseltme tam servis çıktısını alıyor ve listeleme hatasında duruyor. Test izinde ikinci yükseltmede eski beat imajı ve sentetik akışta `0 141 0` görüldü.
- İzole POC 1.3.95 → 1.3.96 ve imzalı 1.3.96 → 1.3.95 geçti. Ajan exit 0, TLS, şifreli PostgreSQL geri yükleme ve sentetik kayıt doğrulandı. Müşteri kabulünde gerçek sürüm imzası ve Güncelleme Merkezi akışı ayrıca doğrulanacak.

No recurring governance errors recorded. Add only reproducible errors and permanent mitigations; never store secrets.
