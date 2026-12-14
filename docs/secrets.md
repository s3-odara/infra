# シークレット管理

## 構成と不変条件

管理者復旧鍵には YubiKey 上の PGP 鍵を使う。ホスト・ゲストともに `sops-nix` が起動時に `/var/lib/sops-nix/key.txt`（専用 age 秘密鍵）で復号し、各 systemd ユニットへ `LoadCredential` 等で最小限の秘密だけを渡す。

```text
secrets/
├── hosts/<HOST>/
│   ├── recipient.txt       # ホスト age 公開鍵
│   ├── identity.sops.json  # PGP 暗号化済み age 秘密鍵
│   └── secrets.sops.yaml   # PGP + ホスト age 鍵で暗号化した実データ
├── guests/<HOST>/<GUEST>/
│   ├── recipient.txt
│   ├── identity.sops.json
│   └── secrets.sops.yaml
└── github-apps/
    └── *.sops.json         # PGP のみで暗号化した GitHub App 秘密鍵
```

- 平文と age 秘密鍵は Git・Nix store に入れない。
- **暗号文（`secrets.sops.yaml`）は各ホスト・ゲストの NixOS closure に同梱される**。暗号文を更新して `main` へ push すれば `system.autoUpgrade` でも反映される。
- **初期化済みホストの強制**: `secrets/hosts/<HOST>/secrets.sops.yaml` が存在するホストでは、`infra.guest.secrets.enable = true`（デフォルト）の全ゲストに対して暗号文の存在をビルド時に強制する。不要なゲストは `infra.guest.secrets.enable = false;` を明示する。
- **`.sops.yaml` は自動生成**: `recipient.txt` 群から `just regenerate-sops` で生成する。手動編集は禁止し、`just check` でドリフトを検証する。

## 初期化と復旧

`manage-secrets` では `host` がホスト自身を表す予約語。管理端末からリモート実行する場合は `--target me@<HOST>` を付ける（GPG agent forwarding 済みホスト上なら省略）。

```bash
# 新規作成（age 鍵生成 → identity.sops.json / recipient.txt 保存 → .sops.yaml 再生成 → key.txt 配置）
just manage-secrets --target me@<HOST> init <GUEST|host>

# 実データの編集（管理端末で実行）
nix run .#sops -- edit secrets/guests/<HOST>/<GUEST>/secrets.sops.yaml
nix run .#sops -- edit secrets/hosts/<HOST>/secrets.sops.yaml

# 既存 identity.sops.json から同じ age 鍵を復元（既存 key.txt は上書きしない）
just manage-secrets --target me@<HOST> restore <GUEST|host>
```

## 必須キー一覧

`sops edit` はキー名を検査しない。現行の NixOS 構成が参照するキーは次のとおり。

| 対象 | キー | 条件・備考 |
| --- | --- | --- |
| **Host** | `ntfy_topic` | 常時（`infra.host.secrets.enable`） |
| | `healthchecks_ping_url` | `infra.host.secrets.enableHealthchecks = true` |
| | `ct_search_api_key` | `infra.host.ctMonitor.enable = true` |
| **Backup 有効ゲスト** (`knot`, `prosody`, `radicale`, `tuwunel`) | `ntfy_topic`, `r2_access_key_id`, `r2_secret_access_key`, `restic_repository_password` | `modules/guest/backup.nix` |
| **ACME 有効ゲスト** (`nginx`, `prosody`, `rtc`) | `ntfy_topic`, `<guest>_tsig_secret` | `modules/guest/acme-rfc2136.nix` |
| **knot** | `nginx_tsig_secret`, `prosody_tsig_secret`, `rtc_tsig_secret` | RFC2136 TSIG 検証用 |
| **prosody** | `turn_external_secret` | `rtc` と共有 |
| **rtc** | `turn_external_secret`, `livekit_api_secret` | `livekit_api_secret` は `tuwunel` と共有 |
| **tuwunel** | `turn_external_secret`, `livekit_api_secret`, `matrix_bot_device_id`, `matrix_bot_access_token`, `matrix_bot_control_room_id`, `tuwunel_admin_access_token` | `matrix_bot_access_token` は非管理者、`tuwunel_admin_access_token` は管理 API 専用 |
| **sygnal** | `vapid_private_key` | PEM 形式（複数行） |
| **radicale** | `radicale_htpasswd` | `USER:<bcrypt ハッシュ>` |
| **wireguard** | なし | `infra.guest.secrets.enable = false` |
