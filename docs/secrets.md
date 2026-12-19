# シークレット管理

## 仕組みとルール

管理者用の復旧鍵には YubiKey 上の PGP 鍵を使う。ホスト・ゲストは起動時に `/var/lib/sops-nix/key.txt`（各環境専用の age 秘密鍵）で `sops-nix` による復号を行い、各 systemd ユニットへ `LoadCredential` などで必要な秘密だけを渡す。

```text
secrets/
├── hosts/<HOST>/
│   ├── recipient.txt       # ホストの age 公開鍵
│   ├── identity.sops.json  # PGP で暗号化した age 秘密鍵
│   └── secrets.sops.yaml   # PGP + ホスト age 鍵で暗号化した実データ
├── guests/<HOST>/<GUEST>/
│   ├── recipient.txt
│   ├── identity.sops.json
│   └── secrets.sops.yaml
└── github-apps/
    └── *.sops.json         # PGP のみで暗号化した GitHub App 秘密鍵
```

- 平文と age 秘密鍵は Git にも Nix store にも入れない。
- 暗号文（`secrets.sops.yaml`）は各ホスト・ゲストの NixOS closure に含まれる。更新して `main` へ push すれば `system.autoUpgrade` でも反映される。
- `secrets/hosts/<HOST>/secrets.sops.yaml` があるホストでは、`infra.guest.secrets.enable = true`（デフォルト）の全ゲストに対して暗号文の存在をビルド時に検査する。シークレット不要なゲストは `infra.guest.secrets.enable = false;` を明示する。
- `.sops.yaml` は `recipient.txt` から `just regenerate-sops` で自動生成する。手動編集はせず、`just check` で差分を検知する。

## 初期化と復元

`manage-secrets` では `host` がホスト自身を指す予約語になっている。管理端末からリモートで実行する場合は `--target me@<HOST>` を付ける（GPG agent forwarding 済みのホスト上で叩くなら不要）。

```bash
# 新規作成（age 鍵生成 → identity.sops.json / recipient.txt 保存 → .sops.yaml 再生成 → key.txt 配置）
just manage-secrets --target me@<HOST> init <GUEST|host>

# 実データの編集（管理端末で実行）
nix run .#sops -- edit secrets/guests/<HOST>/<GUEST>/secrets.sops.yaml
nix run .#sops -- edit secrets/hosts/<HOST>/secrets.sops.yaml

# 既存の identity.sops.json から同じ age 鍵を復元（既存の key.txt は上書きしない）
just manage-secrets --target me@<HOST> restore <GUEST|host>
```

## 必須キー一覧

`sops edit` はキー名を検証しない。現行の NixOS 構成が参照するキーは次のとおり。

| 対象 | キー | 条件・備考 |
| --- | --- | --- |
| Host | `ntfy_topic` | 常時（`infra.host.secrets.enable`） |
| | `healthchecks_ping_url` | `infra.host.secrets.enableHealthchecks = true` |
| | `ct_search_api_key` | `infra.host.ctMonitor.enable = true` |
| Backup 有効ゲスト（`knot`, `prosody`, `radicale`, `tuwunel`） | `ntfy_topic`, `r2_access_key_id`, `r2_secret_access_key`, `restic_repository_password` | `modules/guest/backup.nix` |
| `push` | `autopush_fernet_key`, `autopush_auth_key` | 前者は通知 URL を保護する URL-safe Base64 の Fernet 鍵（既存 URL の利用には同じ鍵が必要）。後者は別のランダムな秘密文字列。 |
| ACME 有効ゲスト（`nginx`, `prosody`, `rtc`） | `ntfy_topic`, `<guest>_tsig_secret` | `modules/guest/acme-rfc2136.nix` |
| `knot` | `nginx_tsig_secret`, `prosody_tsig_secret`, `rtc_tsig_secret` | RFC2136 TSIG 検証用 |
| `prosody` | `turn_external_secret` | `rtc` と共有 |
| `rtc` | `turn_external_secret`, `livekit_api_secret` | `livekit_api_secret` は `tuwunel` と共有 |
| `tuwunel` | `turn_external_secret`, `livekit_api_secret`, `matrix_bot_device_id`, `matrix_bot_access_token`, `matrix_bot_control_room_id`, `tuwunel_admin_access_token` | `matrix_bot_access_token` は非管理者、`tuwunel_admin_access_token` は管理 API 専用 |
| `radicale` | `radicale_htpasswd` | `USER:<bcrypt ハッシュ>` |
| `wireguard` | なし | `infra.guest.secrets.enable = false` |
