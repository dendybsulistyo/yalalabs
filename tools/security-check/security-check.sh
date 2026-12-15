#!/usr/bin/env bash
# security-check — cek keamanan sistem sendiri sebelum publish.
#
#   ./security-check.sh init <host>        daftarkan target + buat token kepemilikan
#   ./security-check.sh code <repo-path>   cek statis kode (Laravel / Spring)
#   ./security-check.sh live <host>        cek dari luar (hanya target terdaftar & terverifikasi)
#
# Pengaman anti-abuse:
#  - target live hanya dari targets.conf, wajib ada token di /.well-known/ksg-security-check.txt
#  - tidak ada flood, brute force, atau payload exploit; request dibatasi & diberi jeda
#  - isi file sensitif tidak pernah disimpan / ditampilkan
#  - setiap run tercatat di runs.log
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
CONF="$DIR/targets.conf"
LOG="$DIR/runs.log"
MAX_REQ=40
REQ=0
FAIL=0; WARN=0; PASS=0

if [ -t 1 ]; then R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'; else R=; G=; Y=; B=; N=; fi
fail(){ FAIL=$((FAIL+1)); echo "${R}✗ GAGAL${N}  $1"; [ -n "${2:-}" ] && echo "          ↳ $2"; }
warn(){ WARN=$((WARN+1)); echo "${Y}! CEK${N}    $1"; [ -n "${2:-}" ] && echo "          ↳ $2"; }
pass(){ PASS=$((PASS+1)); echo "${G}✓ LULUS${N}  $1"; }
head1(){ echo; echo "${B}== $1${N}"; }
log(){ echo "$(date '+%F %T') user=$(whoami) $*" >> "$LOG"; }
summary(){
  echo; echo "${B}Ringkasan:${N} ${G}$PASS lulus${N}, ${Y}$WARN perlu dicek${N}, ${R}$FAIL gagal${N}"
  log "result pass=$PASS warn=$WARN fail=$FAIL"
  [ "$FAIL" -eq 0 ]
}

# ---------------------------------------------------------------- init
cmd_init(){
  local host="${1:?host wajib}"
  if grep -q "^$host " "$CONF" 2>/dev/null; then
    echo "Target sudah terdaftar:"; grep "^$host " "$CONF"; return 0
  fi
  local tok; tok="ksc-$(openssl rand -hex 16)"
  echo "$host $tok" >> "$CONF"
  log "init $host"
  cat <<EOF
Target $host didaftarkan.

Taruh file ini di server $host (bukti bahwa server ini milik kita):
  path : /.well-known/ksg-security-check.txt
  isi  : $tok

Laravel: simpan di public/.well-known/ksg-security-check.txt
Spring : simpan di src/main/resources/static/.well-known/ksg-security-check.txt
EOF
}

# ---------------------------------------------------------------- code
g(){ grep -rnE --include="$1" "$2" "${@:3}" 2>/dev/null; }

code_laravel(){
  local p="$1"; cd "$p" || return
  head1 "Laravel: $(basename "$p")"

  # .env di git
  local t; t=$(git ls-files 2>/dev/null | grep -E '(^|/)\.env($|\.)' | grep -vE '\.example$')
  [ -n "$t" ] && fail ".env ikut ter-commit ke git" "$t — hapus dari git & ganti semua secret di dalamnya" || pass ".env tidak masuk git"

  # secret tertanam
  t=$(g '*.php' "(AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY|sk_live_[0-9a-zA-Z]{10,}|xox[bp]-[0-9a-zA-Z-]{10,})" app config routes resources database | cut -d: -f1,2)
  [ -n "$t" ] && fail "Kemungkinan secret tertulis di kode" "$t" || pass "Tidak ada pola secret di kode"

  # throttle login
  if g '*.php' "(login|authenticate)" routes app/Http/Controllers >/dev/null; then
    if g '*.php' "(throttle|RateLimiter)" routes app bootstrap config >/dev/null; then pass "Ada rate limit (throttle/RateLimiter)"
    else fail "Login tanpa rate limit" "Tambahkan ->middleware('throttle:5,1') pada route POST login"; fi
  fi

  # raw SQL dengan input user
  t=$(g '*.php' "(DB::raw|whereRaw|selectRaw|orderByRaw|havingRaw|DB::select|DB::statement)\(.*(\\\$request|\\\$_(GET|POST|REQUEST)|request\()" app routes | cut -d: -f1,2)
  [ -n "$t" ] && fail "Raw SQL menerima input user (risiko SQL injection)" "$t — pakai binding: whereRaw('x = ?', [\$v])" || pass "Tidak ada raw SQL dengan input user langsung"

  # blade unescaped
  t=$(g '*.blade.php' "\{!!" resources/views | cut -d: -f1,2)
  if [ -n "$t" ]; then warn "Output tanpa escape {!! !!} ($(echo "$t" | wc -l | tr -d ' ') tempat) — pastikan bukan input user (XSS)" "$(echo "$t" | head -8 | tr '\n' ' ')"
  else pass "Tidak ada {!! !!} di Blade"; fi

  # mass assignment
  t=$(g '*.php' "guarded\s*=\s*\[\s*\]" app/Models | cut -d: -f1)
  [ -n "$t" ] && warn "Model dengan \$guarded = [] (mass assignment terbuka)" "$(echo $t)" || pass "Tidak ada \$guarded = []"

  # upload tanpa validasi
  local f bad=""
  for f in $(g '*.php' "(->file\(|hasFile\(|->store(As)?\()" app | cut -d: -f1 | sort -u); do
    grep -qE "(mimes:|mimetypes:|'image'|\"image\"|File::types|->image\()" "$f" || bad="$bad $f"
  done
  [ -n "$bad" ] && warn "Upload tanpa aturan mimes/image di file yang sama (cek FormRequest-nya)" "$bad" || pass "Upload punya validasi tipe file"

  # IDOR heuristik
  bad=""
  for f in $(g '*.php' "(::find(OrFail)?\(\\\$|Route::.*\{[a-z_]+\})" app/Http/Controllers | cut -d: -f1 | sort -u); do
    grep -qE "(authorize|Gate::|->can\(|policy|auth\(\)->user\(\)->|user_id|Auth::id\(\)|abort_unless|abort_if)" "$f" || bad="$bad $(basename "$f")"
  done
  [ -n "$bad" ] && warn "Controller ambil data by ID tanpa cek otorisasi terlihat (risiko IDOR)" "$bad" || pass "Akses data by ID tampak dicek otorisasinya"

  # CORS
  grep -qE "'allowed_origins'\s*=>\s*\[\s*'\*'" config/cors.php 2>/dev/null && warn "CORS allowed_origins = '*'" "Batasi ke domain frontend sendiri" || pass "CORS tidak wildcard"

  # dependency
  if command -v composer >/dev/null && [ -f composer.lock ]; then
    composer audit --locked --no-interaction --format=plain >/tmp/ksc.$$ 2>&1
    local hi lo; hi=$(grep -ciE "^Severity: *(high|critical)" /tmp/ksc.$$); lo=$(grep -ciE "^Severity: *(low|medium)" /tmp/ksc.$$)
    if [ "$hi" -gt 0 ]; then fail "composer audit: $hi kerentanan high/critical" "jalankan: composer audit → composer update <paket>"
    elif [ "$lo" -gt 0 ]; then warn "composer audit: $lo kerentanan low/medium ($(grep -E '^Package:' /tmp/ksc.$$ | sort -u | sed 's/Package: //' | tr '\n' ' '))" "composer update <paket> saat sempat"
    else pass "composer audit bersih"; fi
    grep -qi "abandoned" /tmp/ksc.$$ && warn "Ada paket composer yang abandoned"
    rm -f /tmp/ksc.$$
  fi
  if command -v npm >/dev/null && [ -f package-lock.json ]; then
    npm audit --omit=dev --audit-level=high >/dev/null 2>&1 && pass "npm audit (prod, high+) bersih" || warn "npm audit menemukan paket rentan level high+" "jalankan: npm audit fix"
  fi
}

code_spring(){
  local p="$1"; cd "$p" || return
  head1 "Spring/Java: $(basename "$p")"
  local t props; props=$(find src/main/resources -name 'application*.properties' -o -name 'application*.yml' 2>/dev/null)

  t=$(git ls-files 2>/dev/null | grep -E '(^|/)\.env($|\.)' | grep -vE '\.example$')
  [ -n "$t" ] && fail ".env ikut ter-commit ke git" "$t" || pass ".env tidak masuk git"

  # password hardcode (nilai bukan ${ENV})
  t=$(grep -nE "(password|secret|api[-_.]?key|token)\s*[=:]\s*[^\s\$]" $props 2>/dev/null | grep -vE "[=:]\s*\\\$\{" | cut -d: -f1,2)
  [ -n "$t" ] && fail "Password/secret ditulis langsung di config (tidak dari env)" "$t — ganti jadi \${DB_PASSWORD} dsb, dan rotasi password yang sudah ter-commit" || pass "Secret di config diambil dari env"

  grep -qE "exposure\.include\s*[=:]\s*\*|exposure\.include\s*[=:].*(env|heapdump)" $props 2>/dev/null && fail "Actuator membuka endpoint sensitif (env/heapdump/*)" "Batasi: management.endpoints.web.exposure.include=health" || pass "Actuator tidak terbuka lebar"

  t=$(g '*.java' "(allowedOrigins\(\"\*\"\)|allowedOriginPatterns\(\"\*\"\)|@CrossOrigin\s*$|@CrossOrigin\(\s*\"\*\")" src | cut -d: -f1,2)
  [ -n "$t" ] && warn "CORS wildcard" "$t" || pass "CORS tidak wildcard"

  t=$(g '*.java' "(createQuery|createNativeQuery|executeQuery|queryForList|query)\(\s*\"[^\"]*\"\s*\+" src | cut -d: -f1,2)
  [ -n "$t" ] && warn "Query SQL dirangkai string — pastikan yang dirangkai bukan input user" "$(echo $t) — nilai dari user wajib lewat ? / :name" || pass "Tidak ada query SQL dirangkai string"

  t=$(g '*.java' "csrf\(\)\.disable\(\)|csrf\(.*disable" src | cut -d: -f1,2)
  [ -n "$t" ] && warn "CSRF dimatikan — aman hanya jika full API token (bukan session cookie)" "$t"

  t=$(g '*.java' "(AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY|sk_live_)" src | cut -d: -f1,2)
  [ -n "$t" ] && fail "Kemungkinan secret tertulis di kode" "$t" || pass "Tidak ada pola secret di kode Java"

  if [ "${DEEP:-0}" = 1 ]; then
    ./mvnw -q org.owasp:dependency-check-maven:check -DfailBuildOnCVSS=7 && pass "OWASP dependency-check bersih" || fail "OWASP dependency-check menemukan CVE ≥ 7" "lihat target/dependency-check-report.html"
  else
    warn "Cek dependency Java dilewati (lambat)" "jalankan dengan DEEP=1 untuk OWASP dependency-check"
  fi
}

cmd_code(){
  local p; p="$(cd "${1:?path repo wajib}" && pwd)" || exit 1
  log "code $p"
  if [ -f "$p/artisan" ]; then (code_laravel "$p"; summary)
  elif [ -f "$p/pom.xml" ]; then (code_spring "$p"; summary)
  else echo "Tipe project tidak dikenali: $p"; exit 2; fi
}

# ---------------------------------------------------------------- live
portopen(){ # timeout koneksi 3 dtk, jalan di macOS & Linux
  if [ "$(uname)" = Darwin ]; then nc -z -G 3 "$1" "$2" >/dev/null 2>&1
  else timeout 4 bash -c "echo >/dev/tcp/$1/$2" >/dev/null 2>&1; fi
}
req(){ # req METHOD URL [extra curl args]  → prints "status" ; body ke $BODY, header ke $HDR
  REQ=$(( $(cat "$CNT") + 1 )); echo $REQ > "$CNT"   # file: tetap terhitung walau dipanggil di $(...)
  if [ $REQ -gt $MAX_REQ ]; then echo "Batas $MAX_REQ request tercapai, berhenti." >&2; kill -TERM $$; exit 3; fi
  sleep 0.4
  local m="$1" u="$2"; shift 2
  curl -sS -k -m 10 -o "$BODY" -D "$HDR" -w '%{http_code}' -X "$m" -A "ksg-security-check/1.0 (self-audit)" "$@" "$u" 2>/dev/null || echo 000
}

cmd_live(){
  local host="${1:?host wajib}"
  local tok; tok=$(awk -v h="$host" '$1==h{print $2}' "$CONF" 2>/dev/null)
  [ -z "$tok" ] && { echo "Ditolak: $host tidak ada di targets.conf. Jalankan: $0 init $host"; log "live DENIED $host (not registered)"; exit 4; }

  BODY=$(mktemp); HDR=$(mktemp); CNT=$(mktemp); echo 0 > "$CNT"; trap 'rm -f "$BODY" "$HDR" "$CNT"' EXIT
  local base="https://$host"
  local s; s=$(req GET "$base/.well-known/ksg-security-check.txt")
  if [ "$s" = 000 ]; then base="http://$host"; s=$(req GET "$base/.well-known/ksg-security-check.txt"); fi
  if ! grep -qF "$tok" "$BODY"; then
    echo "Ditolak: token kepemilikan tidak ditemukan di $base/.well-known/ksg-security-check.txt (status $s)."
    log "live DENIED $host (token mismatch, status $s)"; exit 5
  fi
  log "live START $host"
  head1 "Live: $base"
  pass "Kepemilikan terverifikasi"

  # HTTPS
  if [ "${base#https}" != "$base" ]; then
    s=$(req GET "http://$host/")
    case "$s" in 301|302|307|308) pass "HTTP dialihkan ke HTTPS";; 000) pass "Port 80 tertutup";; *) fail "HTTP tidak dialihkan ke HTTPS (status $s)";; esac
  else
    fail "Tidak ada HTTPS" "Pasang sertifikat (Let's Encrypt / Cloudflare / tailscale cert)"
  fi

  # header
  s=$(req GET "$base/")
  local h; h=$(tr 'A-Z' 'a-z' < "$HDR")
  echo "$h" | grep -q "^strict-transport-security" && pass "HSTS aktif" || warn "Header HSTS tidak ada" "Strict-Transport-Security: max-age=31536000"
  echo "$h" | grep -qE "^x-frame-options|^content-security-policy:.*frame-ancestors" && pass "Proteksi clickjacking" || warn "X-Frame-Options / CSP frame-ancestors tidak ada"
  echo "$h" | grep -q "^x-content-type-options: *nosniff" && pass "X-Content-Type-Options nosniff" || warn "X-Content-Type-Options: nosniff tidak ada"
  local leak; leak=$(echo "$h" | grep -E "^(server|x-powered-by):.*[0-9]+\.[0-9]+" | tr -d '\r')
  [ -n "$leak" ] && warn "Versi software terlihat di header" "$leak — sembunyikan (server_tokens off; expose_php = Off)" || pass "Versi software tidak bocor di header"
  echo "$h" | grep -q "^cf-ray" && pass "Di belakang Cloudflare" || warn "Tidak terdeteksi Cloudflare/WAF di depan server"

  # path sensitif: status 200 + tanda isi asli (bukan halaman SPA)
  local item path sig
  for item in \
    "/.env|^[A-Z_]+=" "/.env.production|^[A-Z_]+=" "/.env.backup|^[A-Z_]+=" \
    "/.git/HEAD|^ref: " "/.git/config|\[core\]" \
    "/storage/logs/laravel.log|production\.(ERROR|INFO)" \
    "/vendor/composer/installed.json|\"packages\"" \
    "/phpinfo.php|PHP Version" "/info.php|PHP Version" \
    "/backup.sql|(CREATE TABLE|INSERT INTO)" "/db.sql|(CREATE TABLE|INSERT INTO)" \
    "/_ignition/health-check|can_execute_commands" "/telescope|telescope" \
    "/actuator/env|propertySources" "/actuator/heapdump|." \
    "/swagger-ui.html|swagger" "/v3/api-docs|openapi"
  do
    path="${item%%|*}"; sig="${item#*|}"
    s=$(req GET "$base$path")
    if [ "$s" = 200 ] && grep -qE "$sig" "$BODY" 2>/dev/null; then
      case "$path" in /swagger*|/v3/*) warn "Dokumentasi API publik: $path" "Pastikan memang boleh publik";;
        *) fail "Terbuka untuk publik: $path" "Blokir di web server; jika berisi secret, anggap sudah bocor → ganti semuanya";; esac
    else pass "Tertutup: $path ($s)"; fi
    : > "$BODY"   # isi tidak disimpan
  done

  # debug page
  s=$(req GET "$base/__ksc_$(openssl rand -hex 4)/%27%22")
  if grep -qE "(Whoops|Ignition|Stack trace|vendor/laravel|Illuminate\\\\|Whitelabel Error Page|at org\.springframework|\.java:[0-9]+\))" "$BODY"; then
    fail "Halaman error membocorkan detail debug" "Laravel: APP_DEBUG=false · Spring: server.error.include-stacktrace=never"
  else pass "Halaman error tidak membocorkan detail ($s)"; fi

  # rate limit login (dummy akun, bukan brute force)
  local lp; lp=$(awk -v h="$host" '$1==h{print $3}' "$CONF"); lp="${lp:-/login}"
  local got429=0 got419=0 i
  for i in 1 2 3 4 5 6 7 8; do
    s=$(req POST "$base$lp" -H 'Accept: application/json' -H 'Content-Type: application/json' --data '{"email":"ksc-test@invalid.example","password":"x","username":"ksc-test"}')
    [ "$s" = 429 ] && { got429=1; break; }
    [ "$s" = 419 ] && got419=1
  done
  if [ $got429 = 1 ]; then pass "Rate limit login aktif ($lp → 429 setelah $i percobaan)"
  elif [ $got419 = 1 ]; then warn "Rate limit login tidak bisa diuji dari luar (CSRF 419)" "Andalkan hasil cek kode (throttle)"
  else fail "Login $lp tidak membatasi percobaan (8x tanpa 429)" "Tambahkan throttle:5,1"; fi

  # port database
  local ip; ip="$host"
  local port open=""
  for port in 3306 5432 6379 27017 9200 11211; do
    portopen "$ip" $port && open="$open $port"
  done
  [ -n "$open" ] && fail "Port database/cache terbuka ke luar:$open" "ufw deny; bind ke 127.0.0.1" || pass "Port DB/cache (3306 5432 6379 27017 9200 11211) tertutup"

  REQ=$(cat "$CNT"); echo "  (total request: $REQ dari batas $MAX_REQ)"
  log "live END $host requests=$REQ"
  summary
}

case "${1:-}" in
  init) shift; cmd_init "$@";;
  code) shift; cmd_code "$@";;
  live) shift; cmd_live "$@";;
  *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//';;
esac
