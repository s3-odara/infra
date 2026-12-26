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
- ホスト・ゲストともに `recipient.txt` または `identity.sops.json` が存在する場合は、対応する `secrets.sops.yaml` の存在もビルド時に検査する。シークレット不要なゲストは `infra.guest.secrets.enable = false;` を明示する。
- `.sops.yaml` は `recipient.txt` から `just regenerate-sops` で自動生成する。手動編集はせず、`just check` で差分を検知する。

## 初期化と鍵配置

管理端末で `init` を実行して age 鍵を生成する。ホストの鍵は `just install-host` が配置する。ゲストの鍵は `install` で配置し、ホストで `just upgrade-guests` を実行する。

```bash
# age 鍵の生成
just manage-secrets init <HOST>
just manage-secrets init <HOST> <GUEST>

# me の doas パスワードハッシュ（me_password_hash）
nix run .#mkpasswd -- -m yescrypt

# 管理用 WireGuard の秘密鍵（wg_admin_private_key）
nix shell .#wireguard-tools -c wg genkey

# 実データの編集
nix run .#sops -- edit secrets/hosts/<HOST>/secrets.sops.yaml
nix run .#sops -- edit secrets/guests/<HOST>/<GUEST>/secrets.sops.yaml

# 管理端末の [Peer] に設定するホストの公開鍵
nix run .#sops -- decrypt --extract '["wg_admin_private_key"]' secrets/hosts/<HOST>/secrets.sops.yaml \
  | nix shell .#wireguard-tools -c wg pubkey

# ゲストの鍵を配置（ゲスト名を省略すると全件。既存の key.txt は上書きしない）
just manage-secrets install me@10.77.4.1
just manage-secrets install me@10.77.4.1 <GUEST>...
```

## 必須キー一覧

`sops edit` はキー名を検証しない。現行の NixOS 構成が参照するキーは次のとおり。

| 対象 | キー | 条件・備考 |
| --- | --- | --- |
| Host | `ntfy_topic`, `me_password_hash`, `wg_admin_private_key` | 常時 |
| | `healthchecks_ping_url` | `infra.host.secrets.enableHealthchecks = true` |
| | `ct_search_api_key` | `infra.host.ctMonitor.enable = true` |
| Backup 有効ゲスト（`dav`, `knot`, `prosody`, `tuwunel`） | `ntfy_topic`, `r2_access_key_id`, `r2_secret_access_key`, `restic_repository_password` | `modules/guest/backup.nix` |
| `push` | `autopush_fernet_key`, `autopush_auth_key` | 前者は通知 URL を保護する URL-safe Base64 の Fernet 鍵（既存 URL の利用には同じ鍵が必要）。後者は別のランダムな秘密文字列。 |
| ACME 有効ゲスト（`nginx`, `prosody`, `rtc`） | `ntfy_topic`, `<guest>_tsig_secret` | `modules/guest/acme-rfc2136.nix` |
| `knot` | `nginx_tsig_secret`, `prosody_tsig_secret`, `rtc_tsig_secret` | RFC2136 TSIG 検証用 |
| `prosody` | `turn_external_secret` | `rtc` と共有 |
| `rtc` | `turn_external_secret`, `livekit_api_secret` | `livekit_api_secret` は `tuwunel` と共有 |
| `tuwunel` | `turn_external_secret`, `livekit_api_secret`, `matrix_bot_device_id`, `matrix_bot_access_token`, `matrix_bot_control_room_id`, `tuwunel_admin_access_token` | `matrix_bot_access_token` は非管理者、`tuwunel_admin_access_token` は管理 API 専用 |
| `wireguard` | なし | `infra.guest.secrets.enable = false` |
