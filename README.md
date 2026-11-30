# LaDock — Universal Application Docker Automation v3.0

Otomasi modern untuk men-deploy aplikasi web dan hasil migrasi cPanel ke Docker secara instan — mendukung mode **Monolith** maupun **Microservices**, dengan **layout folder bersih**, **deteksi stack luas**, **manajemen database sentral**, dan **Web Control Center**.

---

## 🌟 Fitur Utama

1. **Dukungan Ekstraksi Arsip Universal**:
   - Ekstraksi otomatis arsip **`.zip`**, **`.tar.gz`**, **`.tgz`**, dan **`cpmove`**.
   - Backup cPanel multi-aplikasi ditata menjadi service terpisah; aplikasi root web dan dump SQL bernama tetap dipertahankan.
   - Validasi integritas berkas (corrupt check).
   - Pencegahan kerentanan keamanan **Path Traversal / Zip-Slip** (`../`).
2. **Deteksi Stack & Dependensi Komprehensif (`stack.json`)**:
   - Bahasa/Runtime: PHP, Node.js, Python, Go, Ruby, Java.
   - Framework: Laravel, CodeIgniter, Symfony, WordPress, Express, Next.js, Django, Flask, dll.
   - Package manager: Composer, npm, yarn, pnpm, pip, poetry, bundler, go modules.
   - Versi runtime didahulukan dari base image yang dikenali di `Dockerfile`, lalu file versi proyek (`.php-version`, `.nvmrc`, `.python-version`, `.go-version`, `.ruby-version`, `.java-version`, `.tool-versions`), lalu manifest; `stack.json` mencatat versi, sumber, dan constraint yang terdeteksi.
   - Kebutuhan ekstensi PHP, web server, dan jenis database juga tersimpan di `stack.json`.
   - Runtime untuk build otomatis: PHP (default 8.2), Node.js (20), Python (3.11), Go (1.22), Ruby (3.3), dan Java (21). Runtime dan versi boleh berbeda di setiap service. Untuk PHP legacy yang terdeteksi tanpa versi eksplisit, fallback kompatibilitasnya PHP 7.4; marker versi proyek tetap diutamakan.
   - Deteksi microservice mengenali instalasi WordPress sebagai satu aplikasi; plugin dan library di `wp-content`/`wp-includes` tidak dibangun sebagai service terpisah.
   - Jika proyek menyediakan `Dockerfile`, LaDock menggunakannya; jika tidak, LaDock membuat Dockerfile runtime yang sesuai. Port container standar dapat diubah lewat `LADOCK_CONTAINER_PORT` atau `PORT` pada `.env`.
   - Versi didahulukan dari file versi proyek, kemudian manifest; jika tidak tersedia, detector memakai default runtime yang tercatat sebagai `detector_default` di `stack.json`.
   - Build otomatis memakai entrypoint konvensional (`scripts.start` untuk Node, Django/Flask/FastAPI atau `main.py` untuk Python, `go build` dari root, Rails/Rack untuk Ruby, serta Spring Boot via Maven/Gradle wrapper). Ini bukan jaminan semua versi/struktur kompatibel: versi image harus tersedia dan dependency aplikasi harus cocok. Struktur atau entrypoint khusus, serta bahasa/runtime di luar daftar build otomatis, perlu menyediakan Dockerfile sendiri.
3. **Restrukturisasi Folder Hasil Deployment yang Bersih**:
   - Tidak lagi mengotori folder dengan berkas hidden `.docker/` atau `.docker-compose-app.yml`.
   - Kode aplikasi hasil deployment tersimpan lokal di `docker/apps/<app_name>/src/`.
   - `docker-compose.yml`, `Dockerfile`, `apache-vhost.conf`, `.dockerignore`, `.env`, `stack.json`, dan `logs/` berada di root aplikasi.
   - File sementara seperti `.env.bak` tidak lagi dibuat/ditinggalkan.
4. **Penyimpanan Aplikasi & Database Lokal Terstruktur**:
   - Source aplikasi hasil deployment disimpan di `docker/apps/<app_name>/`.
   - Semua aplikasi memakai satu MySQL sentral (`ladock_mysql`) pada port host 3310; tiap service microservice memiliki schema dan kredensial terpisah.
   - File dump `.sql` diorganisir rapi di **`mysql/db/<app_name>/`** (`data.sql`, `schema.sql`, snapshot bertanggal, dan `README.md`).
   - Tersedia helper script: `./scripts/db_dump.sh` dan `./scripts/db_restore.sh`.
5. **Web Control Center & Monitoring Dashboard**:
   - Dashboard web modern (port default `9090`).
   - Monitor status container, CPU & RAM realtime, probe port HTTP.
   - **Deploy Hub**: Upload arsip `.zip`/`.tar.gz`, konfigurasi port, dan tombol deploy dengan **streaming log terminal realtime via SSE**.
   - **Database Manager**: 1-klik Backup dan Restore database.
   - **Editor Konfigurasi**: Edit `config.json` dan `.ladock_db.env` langsung dari web browser.
   - **Log Viewer & Riwayat**: Cari, filter, dan download log container serta riwayat deployment.

---

## 📁 Struktur Repositori & Hasil Deployment

### 1. Struktur Repositori LaDock
```text
automasi/
├── config.json                  <- Konfigurasi utama terpusat
├── .ladock_db.env               <- Konfigurasi environment MySQL sentral
├── deploy.sh                    <- Script utama deployment otomatis
├── destroy.sh                   <- Cleanup container & project
├── monitor.sh                   <- Launcher web control center
├── central_db.sh                <- Inisialisasi & manager MySQL sentral
├── docker/                      <- Data runtime Docker (diabaikan Git)
│   ├── apps/
│   │   └── <app_name>/          <- Aplikasi hasil deployment
│   │       └── src/             <- Source aplikasi monolith
│   └── db/
│       └── ladock_mysql/data/   <- Datadir fisik MySQL sentral
├── mysql/
│   ├── README.md                <- Dokumentasi penyimpanan DB lokal
│   └── db/                      <- Folder penyimpanan dump SQL per aplikasi
│       └── <app_name>/
│           ├── schema.sql
│           ├── data.sql
│           └── README.md
├── scripts/
│   ├── extract_archive.py       <- Ekstraksi aman .zip, .tar.gz (Zip-Slip safe)
│   ├── detect_stack.py          <- Deteksi stack & dependensi -> stack.json
│   ├── db_dump.sh               <- Script backup DB ke mysql/db/<app>/
│   ├── db_restore.sh            <- Script restore DB dari mysql/db/<app>/
│   ├── db_import.py             <- Utilitas impor dump SQL ke container MySQL
│   ├── normalize_assets.py      <- Normalisasi URL aset hardcoded ke lokal
│   ├── start_ui.sh              <- Launcher server control center
│   └── ...
├── monitor/
│   ├── server.js                <- Backend API & SSE streaming (Node.js)
│   ├── server.py                <- Fallback backend server (Python 3)
│   └── public/                  <- Antarmuka frontend (HTML5/CSS3/Vanilla JS)
├── templates/
│   ├── Dockerfile               <- Template image PHP-Apache universal
│   ├── docker-compose-app.yml.tpl
│   └── apache-vhost.conf.tpl
└── tests/
    ├── test_archive.py          <- Unit test ekstraksi & proteksi zip-slip
    ├── test_normalize_assets.py  <- Unit test normalisasi path aset & URL
    ├── test_stack_detection.py  <- Unit test deteksi multi-stack
    └── test_deploy_structure.sh <- Test simulasi struktur deployment
```

### 2. Struktur Folder Hasil Deployment (`docker/apps/<app_name>/`)
```text
docker/apps/<app_name>/
├── src/                         <- Seluruh source code aplikasi (Laravel/PHP/dll)
│   ├── app/
│   ├── public/
│   ├── vendor/
│   └── .env
├── docker-compose.yml           <- File compose utama yang bersih
├── Dockerfile                   <- Dockerfile aplikasi
├── apache-vhost.conf            <- Konfigurasi VirtualHost Apache
├── stack.json                   <- Spesifikasi stack & dependensi hasil deteksi
├── logs/                        <- Direktori log aplikasi
├── .dockerignore
└── .env
```

---

## 🚀 Panduan Penggunaan CLI

### 1. Deploy Aplikasi

```bash
chmod +x deploy.sh destroy.sh central_db.sh monitor.sh

# Dari File Arsip (.zip / .tar.gz / cpmove), port HTTP otomatis:
./deploy.sh /path/ke/aplikasi.zip

# Port eksplisit menjadi titik awal; jika sudah dipakai, LaDock memilih port kosong berikutnya:
./deploy.sh /path/ke/aplikasi.zip 8080 3310

# Dari Folder Source Code (port HTTP otomatis):
./deploy.sh /path/ke/folder-project

# Port HTTP manual:
./deploy.sh /path/ke/folder-project 8080 3310

# Dengan Opsi Lengkap:
./deploy.sh --archive=/path/arsip.zip --dest=./docker/apps/myapp 8080 3310 --force-import

# Override batas memori default (512M) untuk setiap service saat deploy:
./deploy.sh /path/ke/folder-project 8080 3310 --memory-limit=1G

# Batch deploy dengan checkpoint; lanjutkan batch terakhir yang gagal/terhenti:
./monitor.sh deploy /path/project-1 /path/project-2
./monitor.sh resume

# Atau lanjutkan checkpoint tertentu:
./monitor.sh resume queue_ID
```

Deploy Hub menjalankan setiap deployment sebagai worker background terpisah dari server dashboard, termasuk deployment satu project. Worker dan log tetap berjalan jika halaman atau server dashboard ditutup/restart. Checkpoint disimpan di `logs/deploy-queues/`; project yang sudah berhasil dilewati saat resume, sedangkan project aktif yang dihentikan akan dicoba ulang. Gunakan **Batalkan Deploy** di terminal atau Riwayat Deployment untuk menghentikan worker dengan aman, lalu **Lanjutkan** untuk resume dari checkpoint. Jika proses terhenti mendadak, checkpoint yang ditinggalkan juga dapat dilanjutkan dari Riwayat Deployment. `monitor.sh deploy` tetap menyediakan checkpoint melalui CLI. Jika proses sudah melewati pemeriksaan awal, resume melanjutkan target yang sama dan mengekstrak ulang arsip parsial bila diperlukan; backup deployment lama yang dibuat saat opsi replace dipilih tetap dipertahankan. ID checkpoint dan log tersedia pada Riwayat Deploy di dashboard.

Arsip yang diupload lewat dashboard tetap disimpan dengan prefix acak agar nama file yang sama tidak saling menimpa. Prefix khusus penyimpanan itu tidak dipakai untuk nama project: nama folder dan database mengikuti nama arsip yang sama seperti saat arsip diberikan langsung ke `deploy.sh` (prefix `cpmove-` tetap dilepas otomatis).

Batas memori default dikonfigurasi melalui `resources.memory_limit` di `config.json` (default `512M`). Opsi `--memory-limit=SIZE` mengatur batas custom seragam untuk service aplikasi. Dashboard Deploy Hub menyediakan kolom yang sama; jika dibiarkan kosong, nilai default konfigurasi digunakan. Port HTTP yang tidak diberikan dipilih otomatis mulai dari `default_ports.monolith_http` atau `default_ports.base_app_port` (default `8080`); port yang sudah dipakai akan dilewati dengan kenaikan `+1`. Untuk microservices, port akses langsung setiap service dialokasikan berurutan dari port kosong berikutnya. Dashboard memiliki tombol **Cek Port** untuk melihat port yang tersedia/terpakai. Port eksplisit menjadi titik awal pencarian, bukan jaminan memakai port tersebut. Port DB sentral tetap `3310` di host (`3306` di jaringan Docker).

Saat deploy, kredensial database dibaca hanya dari file `.env` service (`DB_DATABASE`, `DB_USERNAME`/`DB_USER`, dan `DB_PASSWORD`); `.env.example` tidak dibaca ataupun disalin sebagai fallback. Jika `.env` atau variabelnya tidak tersedia, LaDock memakai kredensial tersimpan atau membuat hanya nilai yang belum ada. Nilai aplikasi lain seperti `APP_KEY` tidak dibuat ulang atau ditimpa; file `.env` service dimuat langsung oleh Compose.

Deploy ditolak jika nama project yang sama sudah terdaftar dari file Compose deployment atau container Docker (termasuk container yang sedang berhenti). Proses deploy yang berjalan bersamaan untuk project yang sama juga dikunci dan ditolak. Untuk mengganti deployment arsip yang sudah ada secara sengaja, aktifkan **Ganti deployment arsip yang sudah ada (backup dulu)** di Deploy Hub atau gunakan `--replace-existing`. LaDock menyimpan source lama, dump SQL lokal, dan snapshot database aktif di `docker/backups/deployments/` sebelum ekstraksi; opsi ini tidak mengimpor dump baru secara paksa.

Source aplikasi disalin ke `docker/apps/<nama>/src` (atau `docker/apps/<nama>/apps/<service>` untuk microservices), bukan disinkronkan dari direktori asal. Untuk PHP, source hasil deploy dipasang sebagai bind mount: perubahan file di folder deploy biasanya langsung terlihat tanpa deploy ulang. Perubahan pada folder sumber asal tidak otomatis tersalin. Build PHP memilih Composer 2.2 LTS untuk runtime di bawah PHP 7.2.5 dan Composer 2 untuk runtime yang lebih baru. Gunakan **Redeploy** untuk membangun ulang container setelah perubahan dependency, Dockerfile/runtime, atau konfigurasi deployment; aplikasi dengan cache/framework tertentu mungkin perlu cache dibersihkan atau container direstart. Pemeliharaan Laravel hanya menjalankan perintah Artisan yang tersedia pada versi aplikasinya; kegagalan perintah yang dijalankan menghentikan deployment agar tidak dilaporkan sukses secara keliru.

Untuk aplikasi PHP lama yang memakai konfigurasi ADOdb `mysql`, deploy mengalihkan konfigurasi `lib/includes/database.php` ke driver `mysqli` dan kredensial dari `.env`. Compat helper juga memperbarui signature driver ADOdb lama, menangani hasil query non-recordset dengan aman, mengubah sintaks akses offset kurung kurawal pada library legacy (termasuk dependency Symfony 1), dan mengaktifkan constructor bernama `__construct` yang dibutuhkan PHP 8 pada library patTemplate. Image PHP menyertakan ekstensi `mysqli` dan `pdo_mysql`. Source aplikasi dipasang sebagai bind mount oleh Compose, jadi image tidak menyalin seluruh source saat build; ini mengurangi ukuran build context dan waktu build.

Untuk WordPress yang dijalankan di belakang gateway berbasis path, deploy menyelaraskan kredensial DB serta `WP_HOME`/`WP_SITEURL` dengan environment service. Karena gateway menghapus prefix route sebelum meneruskan request, konfigurasi WordPress dan aturan `.htaccess` disesuaikan agar homepage dan permalink tetap cocok dengan URL gateway. Pemeriksaan query kosong pada WordPress lama juga dinormalisasi agar tetap kompatibel dengan perbandingan PHP 8.

Untuk backup cPanel, deployment berfokus pada **`public_html`** sebagai webroot utama. LaDock menempatkan aplikasi root sebagai service `root_web` dan setiap sub-aplikasi terdeteksi sebagai service sendiri. LaDock secara otomatis melakukan **pemeriksaan status penggunaan service** (`check_service_usage.py`): memeriksa virtual host cPanel (`userdata`: main_domain, sub_domains, addon_domains), catatan traffic/bandwidth HTTP, kesesuaian dump database, serta menyaring direktori uji coba/tesis akademik (seperti `tesis`) atau artefak backup yang tidak aktif. Hanya service yang **masih digunakan** yang dideploy secara default, menghemat alokasi port, memori, dan kontainer Docker. Opsi `--all-services` tersedia untuk memaksa seluruh service dideploy, `--include-service=<nama>` dan `--exclude-service=<nama>` untuk kontrol spesifik, serta `--check-only` untuk hanya melihat laporan status keaktifan service tanpa deploy.

Deployment berjalan langsung tanpa perantara gateway, baik pada mode monolith maupun microservices. Setiap service mendapatkan port HTTP langsung yang dialokasikan secara berurutan. Jika hanya satu aplikasi terdeteksi, deployment tetap mode monolith pada port langsung aplikasi. Dump SQL disimpan dengan nama database asal dan diimpor ke schema service yang sesuai. Default handshake MySQL memakai collation `utf8mb4_general_ci` agar client PHP/mysqlnd lama dapat tersambung; schema aplikasi tetap dapat memakai collation `utf8mb4_unicode_ci`. Konfigurasi database CodeIgniter dan Symfony 1 juga diselaraskan dengan kredensial service. Untuk CodeIgniter lama, constructor PHP 4 bernama sama dengan class dimodernisasi agar PHP 7.4 tidak menampilkan deprecation dan memutus session/header. Untuk deployment lokal, aturan secure-only Symfony 1 di salinan service diubah agar HTTP dapat digunakan; production tetap harus menyediakan terminasi TLS.

### 2. Menghentikan & Membersihkan Container

```bash
# Hentikan container aplikasi (tanpa menghapus image/DB)
./destroy.sh ./docker/apps/<app_name>

# Hentikan dan hapus image Docker terkait:
./destroy.sh ./docker/apps/<app_name> --with-images
```

---

## 🗄️ Manajemen Database Sentral & Penyimpanan Lokal

Data fisik MySQL sentral disimpan langsung di folder repo:
- Folder host: **`docker/db/ladock_mysql/data/`**
- Folder container: **`/var/lib/mysql`**
- Port Host: **`3310`** (Internal: `3306`)
- Container: **`ladock_mysql`**
- Network: **`ladock_net`**

Pada penggunaan pertama setelah perubahan, `central_db.sh` memindahkan datadir dari named volume lama ketika MySQL berhenti sementara. Named volume lama tidak dihapus dan tetap tersedia sebagai cadangan. MySQL mengelola file datadir; jangan mengedit atau menghapus file di dalamnya saat database berjalan.

### Perintah Backup & Restore
```bash
# Backup database ke mysql/db/<app_name>/
./scripts/db_dump.sh <app_name>

# Restore database dari mysql/db/<app_name>/data.sql
./scripts/db_restore.sh <app_name>
```

Source aplikasi monolith disalin ke `docker/apps/<app_name>/src/`, sedangkan microservice disalin ke `docker/apps/<project>/apps/<service>/`. Semua service aplikasi memakai MySQL sentral `ladock_mysql` melalui jaringan `ladock_net`, pada port internal `3306` dan port host `3310`. Tiap service mendapat database/schema dan kredensial tersendiri. Database lokal microservice dari deployment lama tidak diimpor otomatis; container lamanya dihentikan, sementara datadir dan Docker volume lama tetap dipertahankan terpisah.

Jika folder tujuan baru belum ada, deployment lama di `docker/<app_name>/` atau `docker/<project>/` dipindahkan ke `docker/apps/` saat deploy berikutnya. Datadir MySQL sentral lama di `docker/ladock_mysql/data/` disalin ke `docker/db/ladock_mysql/data/` saat `central_db.sh` dijalankan.

---

## 🖥️ Web Control Center & Monitoring

Jalankan dashboard interaktif untuk mengontrol seluruh sistem:

```bash
# Jalankan di background (port 9090):
./monitor.sh start

# Atau tentukan custom port:
./monitor.sh start 8888

# Cek status / hentikan:
./monitor.sh status
./monitor.sh stop

# Deploy beberapa folder/arsip secara berurutan (port otomatis):
./monitor.sh deploy /path/ke/app-satu /path/ke/app-dua

# Ganti deployment arsip yang sudah ada setelah membuat backup:
./monitor.sh deploy /path/ke/cpmove-project.tar.gz --replace-existing

# Opsi yang sama diterapkan ke setiap project dalam antrean:
./monitor.sh deploy /path/ke/app-satu /path/ke/app-dua --memory-limit=1G
```
Akses di browser: **`http://localhost:9090`**

### Fitur Dashboard Web:
- **Overview**: Status kesehatan cluster, Central DB status pill, grafik CPU & RAM.
- **Deploy Hub**: Drag-and-drop upload arsip `.zip` / `.tar.gz`, konfigurasi port, dan live terminal streaming output via **Server-Sent Events (SSE)**.
- **Multi-deploy**: Masukkan beberapa path folder aplikasi atau unggah beberapa arsip di Deploy Hub untuk menjalankannya berurutan; semua opsi deploy yang dipilih berlaku ke setiap target.
- **Aplikasi**: Daftar aplikasi ter-deploy beserta badge stack, path, tombol redeploy, dan destroy.
- **Database Sentral**: Tinjau direktori `mysql/db/` dan jalankan backup / restore 1-klik.
- **Konfigurasi**: Editor visual untuk `config.json` dan `.ladock_db.env`.
- **Logs**: Streaming log realtime tiap container dengan filter teks dan tombol download.

---

## 🔧 Cara Menambah Stack Baru

Untuk menambahkan dukungan runtime atau framework baru (misalnya Python FastAPI atau Go):
1. Buka [scripts/detect_stack.py](file:///home/nizar/Documents/myCode/maDiskominfo/proyek/automasi/scripts/detect_stack.py).
2. Tambahkan pemeriksaan berkas penanda pada fungsi `detect_stack()`:
   ```python
   if "main.go" in files_in_root:
       stack["primary_language"] = "Go"
       stack["web_server"] = "Go HTTP"
   ```
3. Siapkan template Dockerfile terkait di folder `templates/` jika ingin menyediakan runtime container baru selain PHP/Apache.

---

## 🧪 Menjalankan Testing

Projek ini dilengkapi dengan test suite otomatis:

```bash
# Jalankan test ekstraksi arsip & proteksi zip-slip
python3 tests/test_archive.py

# Jalankan test deteksi multi-stack
python3 tests/test_stack_detection.py

# Jalankan simulasi struktur deployment
bash tests/test_deploy_structure.sh
```

---

## ❓ Troubleshooting

| Gejala | Penyebab Umum | Solusi |
|---|---|---|
| **Port conflict (3310 sudah terpakai)** | Ada service MySQL host lokal atau container lain di port 3310 | Ubah `LADOCK_DB_PORT` di `.ladock_db.env` dan samakan dengan `central_db.port` di `config.json` |
| **Aplikasi tidak bisa konek database** | Container aplikasi belum terhubung ke network `ladock_net` | Pastikan `networks: ladock_net` terdefinisi di `docker-compose.yml` |
| **Dump SQL tidak otomatis terimpor** | Database sudah berisi tabel dari deploy sebelumnya | Jalankan deploy dengan flag `--force-import` |
| **Zip-Slip Warning saat extract** | Berkas arsip mengandung entri dengan `../` | Sistem secara otomatis mengabaikan entri berbahaya demi keamanan |