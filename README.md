# LaDock

LaDock adalah otomasi deployment aplikasi web berbasis Docker. Proyek ini mendeteksi
stack aplikasi, menyiapkan konfigurasi runtime/Compose, menjalankan aplikasi sebagai
monolith atau kumpulan microservice, dan menghubungkan aplikasi ke MySQL sentral.
Dashboard web opsional menyediakan ringkasan container, deployment, backup database,
konfigurasi, dan log.

## Persyaratan

- Linux dengan Bash.
- Docker Engine dan Docker Compose (plugin `docker compose` atau executable `docker-compose`).
- Python 3 untuk helper deployment dan server dashboard fallback.
- Node.js opsional; jika tersedia, dashboard menggunakan `monitor/server.js`.
- Koneksi internet saat pertama kali image Docker perlu diunduh.

Port default yang dipakai: MySQL **3310**, aplikasi monolith **8080**, dashboard
**9090**, dan phpMyAdmin **8095**. Pastikan port tersebut tersedia atau tentukan
port aplikasi/dashboard lain saat menjalankan perintah.

## Memulai

Jalankan perintah dari direktori utama repository:

```bash
# Menyiapkan jaringan dan database sentral (container ladock_mysql).
./central_db.sh start

# (Opsional) Jalankan phpMyAdmin pada port 8095.
docker run -d --name ladock_phpmyadmin --restart unless-stopped \
  --network ladock_net -p 8095:80 \
  -e PMA_HOST=ladock_mysql phpmyadmin/phpmyadmin

# (Opsional) Jalankan dashboard pada port default 9090.
./scripts/start_ui.sh start
```

Dashboard tersedia di `http://localhost:9090`, dan phpMyAdmin di
`http://localhost:8095`. Untuk menjalankan ulang container phpMyAdmin yang sudah
pernah dibuat gunakan `docker start ladock_phpmyadmin`; jangan menjalankan `docker run`
kedua kali dengan nama container yang sama.

Konfigurasi dan kredensial database dibaca dari `config.json` dan, bila tersedia,
`.ladock_db.env`. Jangan menyalin nilai rahasia ke dokumentasi, command line yang
disimpan di shell history, atau repository publik. Lindungi file konfigurasi yang
berisi kredensial dan gunakan nilai lokal yang sesuai dengan lingkungan.

## Deployment

### Aplikasi monolith

```bash
./deploy.sh /path/absolut/ke/aplikasi
```

Port HTTP default adalah 8080 dan port host MySQL default adalah 3310. Untuk aplikasi
Laravel, deteksi runtime mengambil informasi dari `composer.json`; versi PHP dapat
diberikan sebagai argumen opsional:

```bash
./deploy.sh /path/absolut/ke/aplikasi 8080 3310 8.2
```

Arsip `.zip`, `.tar.gz`, `.tgz`, atau `.tar.bz2` dapat dideploy langsung:

```bash
./deploy.sh --archive=/path/absolut/ke/aplikasi.zip
```

Untuk memeriksa penggunaan service sebelum deployment, tambahkan `--check-only`.
Opsi penting lainnya meliputi `--skip-import`, `--force-import`,
`--replace-existing`, `--mode=monolith`, dan `--mode=microservice`. Gunakan
daftar opsi di bagian deployment [track.txt](track.txt); `deploy.sh` tidak
menyediakan flag `--help`.

### Microservices

Berikan folder root yang berisi beberapa aplikasi; pemindai akan menemukan service
yang didukung dan memilih port berurutan mulai dari 8081 secara default.

```bash
./deploy.sh /path/absolut/ke/root-service --mode=microservice
```

Atur port awal dengan `--base-app-port=8081`, kedalaman pemindaian dengan
`--max-depth=5`, atau batasi service dengan `--include-service=nama1,nama2` dan
`--exclude-service=nama`. `deploy.alur` menjelaskan urutan internal deployment.

## Operasi umum

```bash
# Status atau penghentian database sentral
./central_db.sh status
./central_db.sh stop

# Status, log, atau penghentian dashboard
./scripts/start_ui.sh status
./scripts/start_ui.sh logs
./scripts/start_ui.sh stop

# Backup dan restore database; baca peringatan sebelum melakukan restore
./scripts/db_dump.sh nama_aplikasi
./scripts/db_restore.sh nama_aplikasi

# Hentikan container aplikasi tanpa menghapus source atau data database
./destroy.sh nama_aplikasi
```

Backup dan metadata database aplikasi disimpan di `mysql/db/<nama_aplikasi>/`.
Panduan penyimpanan dan akses database lebih lengkap ada di
[mysql/README.md](mysql/README.md).

## Peta kode

| Area | Tanggung jawab |
| --- | --- |
| [deploy.sh](deploy.sh) | Orkestrasi utama: input/arsip, deteksi, persiapan runtime, Compose, dan deployment. |
| [central_db.sh](central_db.sh), [destroy.sh](destroy.sh) | Lifecycle MySQL sentral dan penghentian container aplikasi. |
| [scripts/](scripts/) | Helper Python/Bash untuk ekstraksi arsip, deteksi stack/service, konfigurasi DB, generasi Compose, port, backup, dan deployment bertahap. |
| [templates/](templates/) | Dockerfile, konfigurasi Apache, dan template Compose yang dipakai generator/deployer. |
| [monitor/server.js](monitor/server.js), [monitor/server.py](monitor/server.py) | Server API/dashboard; Node.js utama dengan implementasi Python fallback. |
| [monitor/public/](monitor/public/) | HTML, CSS, dan JavaScript untuk tab dashboard dan kontrol operasional. |
| [mysql/](mysql/) | Panduan dan direktori dump database per aplikasi. |
| [tests/](tests/) | Pengujian unit dan pengujian struktur deployment. |
| [deploy.alur](deploy.alur) | Diagram alur rinci untuk proses deployment. |
| [track.txt](track.txt) | Referensi perintah operasional dan helper script. |

### Katalog helper

| Script | Fungsi |
| --- | --- |
| `scripts/add_gateway_to_compose.py` | Menambahkan konfigurasi gateway opsional ke file Compose monolith. |
| `scripts/check_duplicate_deploy.py` | Memeriksa nama deployment terhadap folder dan container yang sudah ada. |
| `scripts/check_service_usage.py` | Mengidentifikasi service aktif dari metadata cPanel, traffic, dump DB, dan isi aplikasi. |
| `scripts/db_credentials.py` | Membuat username MySQL yang unik dan sesuai batas nama user. |
| `scripts/db_dump.sh`, `scripts/db_restore.sh` | Membuat dan memulihkan dump database sentral. |
| `scripts/db_import.py` | Menemukan atau menerima dump SQL lalu mengimpornya ke database deployment. |
| `scripts/deploy_batch.py` | Menyimpan status batch deployment berurutan agar dapat dilanjutkan. |
| `scripts/detect_php_version.py`, `scripts/select_composer_version.py` | Memilih versi PHP dan Composer yang kompatibel dengan project. |
| `scripts/detect_stack.py`, `scripts/runtime_build.py` | Mendeteksi framework/runtime lalu menghasilkan Dockerfile runtime dan metadata. |
| `scripts/env_config.py` | Membaca dan memperbarui file dotenv tanpa mengeksekusi isinya. |
| `scripts/extract_archive.py`, `scripts/extract_cpmove.py` | Mengekstrak arsip umum atau backup cPanel, menata project, dan menemukan dump DB. |
| `scripts/find_free_ports.py` | Mencari port host berurutan yang tidak sedang digunakan. |
| `scripts/find_laravel_projects.py`, `scripts/find_microservices.py` | Menemukan aplikasi Laravel atau service di dalam direktori root. |
| `scripts/generate_compose.py`, `scripts/generate_runtime_compose.py` | Membuat konfigurasi Compose untuk microservice atau runtime khusus. |
| `scripts/generate_gateway_conf.py` | Menghasilkan konfigurasi route/reverse proxy Apache untuk service. |
| `scripts/laravel_maintenance.sh` | Membersihkan cache dan menjalankan langkah maintenance Laravel yang tersedia. |
| `scripts/legacy_db_config.py` | Menyesuaikan pengaturan database berbagai framework PHP lama. |
| `scripts/normalize_assets.py` | Mengganti URL aset hardcoded hanya jika file aset lokal tersedia. |
| `scripts/start_ui.sh` | Mengelola proses dashboard: start, run, stop, restart, status, dan logs. |
| `scripts/update_adodb_config.py`, `scripts/update_wordpress_config.py` | Memperbarui konfigurasi aplikasi ADOdb/PHP legacy dan WordPress. |

Sebagian besar helper dijalankan otomatis oleh `deploy.sh`; contoh pemanggilan
manual untuk utilitas yang umum dipakai tercantum di [track.txt](track.txt).

## Pengujian

Jalankan suite Python dari root repository:

```bash
python3 -m pytest -q tests
```

Jika `pytest` belum tersedia, aktifkan environment Python proyek atau pasang
`pytest` pada environment pengembangan terlebih dahulu. Tes struktur deployment
shell juga dapat dijalankan terpisah:

```bash
bash tests/test_deploy_structure.sh
```
