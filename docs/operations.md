# 導入と運用

## 初回導入の順序

1. **ホスト OS 導入**（管理端末から実行、`nixos-anywhere` が対象ディスクを再パーティションし既存データを消去する）:
   ```bash
   just install-host <HOST> root@<TARGET>
   ```
   実行時に入力した `me` の doas パスワードハッシュが一時ディレクトリ経由で `/etc/nixos-secrets/me-password-hash` へ配置される。
2. **Incus 構築とシークレット初期化**: ホストへリポジトリを配置し、`just apply-tofu` → `just manage-secrets init <GUEST|host>`（[シークレット管理](secrets.md)）→ 暗号文を `main` へ push → `just upgrade-guests` の順で実行する。

## デプロイの挙動と低メモリ転送

- **`just upgrade-host`**: GitHub `main` の最新スナップショットへ `nixos-rebuild switch` を実行する。
- **`just upgrade-guests [GUEST...]`**: GitHub `main` の単一コミットへ固定し、対象全ゲストの closure を事前フェッチ（キャッシュ欠落時は全件中断）してから一括適用する。
- **ゲストの直接転送（キャッシュ未反映・低メモリ環境）**: ゲストに SSH サーバーはないため、管理端末でビルドして Incus ホスト経由でゲストの root `nix-store` へ差分転送・アクティベートする。
  ```bash
  just deploy-guest-closures me@<HOST>
  ```
- **ホストの直接転送（管理端末ビルド）**: `me` を `trusted-users` に入れない設計のため `nix copy --to ssh-ng://` は使わず、NAR を mode `0600` で転送し root で import する。
  ```bash
  out=$(nix build --no-link --print-out-paths ".#nixosConfigurations.<HOST>.config.system.build.toplevel")
  nix-store --export $(nix-store --query --requisites "$out") |
    ssh -T me@<HOST> 'umask 077; cat > ~/.nixos-system.nar'
  ssh -t me@<HOST> "doas sh -c 'nix-store --import < /home/me/.nixos-system.nar >/dev/null &&
    rm -f /home/me/.nixos-system.nar &&
    nix-env --profile /nix/var/nix/profiles/system --set \"$out\" &&
    \"$out/bin/switch-to-configuration\" switch'"
  ```
  doas が失敗した場合は `/home/me/.nixos-system.nar` が残るため、同じ `$out` で 2 番目の `ssh -t` のみ再実行できる（不要時は手動削除）。

## バックアップされない外部依存状態

ACME のアカウント鍵と証明書秘密鍵はバックアップしないが、外部 DNS の **CAA `accounturi`**、XMPP の **DANE TLSA**、およびホストの **CT 監視 SPKI ピン**（`modules/certificates.nix`）がこれらに依存している。`nginx` / `prosody` / `rtc` ゲストを削除して再作成した場合は再登録が必要。

```bash
# accounturi
for guest in nginx prosody rtc; do
  echo "=== $guest ==="
  incus exec "$guest" -- nix shell nixpkgs#jq -c sh -ceu \
    'find /var/lib/acme/.lego/accounts -type f -name account.json -exec jq -er ".registration.uri" {} \;'
done

# TLSA / CT 監視用 SPKI SHA-256
for guest in nginx prosody rtc; do
  echo "=== $guest ==="
  incus exec "$guest" -- nix shell nixpkgs#openssl -c bash -o pipefail -ceu '
    for cert in /var/lib/acme/*/fullchain.pem; do
      printf "%s: " "$(basename "$(dirname "$cert")")"
      openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum
    done'
done
```

## 外部インフラ適用（Cloudflare R2 / GitHub）

- **`just apply-cloudflare`**: 管理端末で `Account → Workers R2 Storage → Edit` 権限の `CLOUDFLARE_API_TOKEN` を設定して実行する。`cloudflare/r2-archives.tf` は対象バケット本体（`prevent_destroy`）・`r2.dev` 公開無効化・Lock（183 日）・Lifecycle（`archive/` 184 日削除、未完了マルチパート 7 日自動中断）の**全ルールセットを所有**するため、ダッシュボードで手動設定したルールは適用時に上書きされる。
- **`just apply-github`**: `secrets/github-apps/infra-tofu.private-key.sops.json` を YubiKey PGP で復号して適用する（レシピ内で `GITHUB_TOKEN` / `GH_TOKEN` を解除する）。

## Matrix bot（`@invite-bot`）の暗号ストア・cross-signing 初期化

新規セットアップ時、または既存ストアへ cross-signing を有効化するときに 1 回だけ実行する。既存デバイス鍵は保持される。パスワードは `MATRIX_PASSWORD` または標準入力で渡す。

```bash
incus exec tuwunel -- systemctl stop matrix-bot.service
read -rsp 'Bot password: ' pw; echo
printf '%s\n' "$pw" | incus exec tuwunel -- sh -c '
  bot=$(systemctl show -p ExecStart --value matrix-bot.service)
  bot=${bot#*path=}; bot=${bot%%[ ;]*}
  exec systemd-run --wait --pipe \
    -p User=matrix-bot -p Group=matrix-bot \
    -p StateDirectory=matrix-bot -p PrivateTmp=true \
    -p LoadCredential=matrix-bot-access-token:/run/secrets/matrix_bot_access_token \
    -p LoadCredential=matrix-bot-device-id:/run/secrets/matrix_bot_device_id \
    "$bot" --initialize-crypto-store
'
unset pw
incus exec tuwunel -- systemctl start matrix-bot.service
```

`bot event=crypto_store_initialized` が出れば完了。新規に制御 DM ルームを作成して参加させる場合は、同様に `--join-control-room '<room_id>'` を 1 回だけ実行する。

### `@invite-bot` の非管理者化と SOPS 移行

登録トークン発行とローカルメディア削除は専用管理者アカウント（`tuwunel_admin_access_token`）で実行し、`@invite-bot` 自身は非管理者かつ固定 DM ルーム（`matrix_bot_control_room_id`）のみを監視する。既存環境から移行する手順は次のとおり。

1. Tuwunel に管理 API 専用の管理者アカウントを作成してアクセストークンを取得し、`nix run .#sops -- edit secrets/guests/<HOST>/tuwunel/secrets.sops.yaml` で `tuwunel_admin_access_token` と、現在の `@odara` ↔ `@invite-bot` DM のルーム ID（`matrix_bot_control_room_id`）を登録する。
2. `tuwunel` ゲストへデプロイし、`meetd.service` / `matrix-bot.service` / `tuwunel-admin-invite.socket` / `meetd-control.socket` の起動と `invite`・`call create`・`call close`・`meet.odarah.org`・`tuwunel-local-media-prune` を確認する。
3. 動作確認後、`@invite-bot:matrix.odarah.org` から Tuwunel の管理者権限を剥奪する（デバイス鍵・E2EE ストアの再初期化は不要）。

## 更新スクリプトの注意点

- **Sable / Cinny（`just update-web-clients`）**: Sable は上流の安定版リリースのみを追従する（`flake.nix` の `sable-next`）。Cinny を更新する場合は `guests/nginx/web-clients.nix` の drag-style パッチ対象 bundle パスと SHA-256 を再確認する。
- **Sygnal（`just update-sygnal`）**: 更新時は上流の Python バージョンと `packages/sygnal/package.nix` の個別固定依存が依然必要か確認する。

## ログ収集（`just collect-logs`）の範囲と境界

管理端末からホストと操作可能な全コンテナのログ・稼働情報を期間やサービスで絞らず収集する（特権が必要な項目のみ doas を要求）。

- 秘密鍵・SOPS 平文・アプリ DB・プロセス環境変数・メモリは直接の収集対象外（ただしログや設定ファイル自体に PII・認証情報が含まれる可能性はある）。
- ファイルログはシンボリックリンクを辿らない。範囲外・解決不能リンクは `log-symlinks.tsv` に、取得失敗や制限による欠落は収集記録に残す。
