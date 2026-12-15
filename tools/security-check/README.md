# security-check

Cek keamanan sistem sendiri sebelum publish. Isinya hanya pengecekan: tidak ada flood, brute force, atau exploit.

```bash
./security-check.sh code ../../                # cek kode repo (Laravel / Spring)
DEEP=1 ./security-check.sh code ~/Development/Java/KSGApps   # + OWASP dependency-check
./security-check.sh init staging.contoh.id     # daftarkan target baru → dapat token
./security-check.sh live yala.web.id           # cek dari luar
```

Exit code 0 = tidak ada GAGAL, jadi bisa dipasang di CI / sebelum deploy.

## Pengaman
- `live` hanya untuk host di `targets.conf` **dan** yang menyajikan tokennya di
  `/.well-known/ksg-security-check.txt`. Server orang lain tidak bisa dicek.
- Maksimal 40 request per run, jeda 0,4 detik. Tes login hanya 8x dengan akun palsu.
- Isi file sensitif yang ketemu tidak disimpan atau ditampilkan.
- Semua run tercatat di `runs.log` (tidak di-commit).

## targets.conf
`host token [path-login]` — path login default `/login`.

## Catatan
- Nginx yang memblokir semua dotfile harus mengecualikan `/.well-known/`:
  `location ^~ /.well-known/ { allow all; }` sebelum `location ~ /\. { deny all; }`.
- Spring Security: tambahkan `/.well-known/**` ke `permitAll()`.
- Host Tailscale (`*.ts.net`) hanya bisa dicek dari perangkat yang tergabung di tailnet.
