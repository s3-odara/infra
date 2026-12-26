# 導入と運用

## 初回導入の流れ

1. uplink は静的設定なので、導入前にプロバイダのコントロールパネルや導入前 OS の `ip -4 addr` / `ip -4 route` で MAC アドレス・IPv4 アドレス・prefix 長・ゲートウェイを確認し、`topology.json` の `hosts.<HOST>`（`public_ipv4`・`public_ipv4_prefix_length`・`public_ipv4_gateway`）と `infra.host.uplink.macAddress` に書く。IPv6 も同様に公開アドレス・prefix 長・ゲートウェイを確認し、`public_ipv6`・`public_ipv6_prefix_length`・`public_ipv6_gateway` を実値にする。`2001:db8::/32` の値は例示用なので、そのままインストールしない。
2. 管理端末でホストとシークレットを使う各ゲストの[シークレット](secrets.md)を初期化・編集し、`main` へ push する。
3. 管理端末からホスト OS を導入する（`nixos-anywhere` が対象ディスクを再パーティションし、既存データを消去する）。
   ```bash
   just install-host <HOST> root@<TARGET>
   ```
   導入時に `me` の doas パスワードを入力する。
4. 管理端末の WireGuard に `10.77.4.2/32` を割り当て、ホストの公開 IP（UDP 51820）を接続先、`10.77.4.1/32` を `AllowedIPs` に設定する。トンネル経由で `ssh me@10.77.4.1` に接続し、ホストにリポジトリを置いて `just apply-tofu` を実行する。
5. 管理端末で `just manage-secrets install me@10.77.4.1` を実行し、ホストで `just upgrade-guests` を実行する。

## デプロイと管理端末からの直接転送

- `just upgrade-host`: GitHub `main` の最新コミットへ `nixos-rebuild switch` する。
- `just upgrade-guests [GUEST...]`: GitHub `main` の単一コミットに固定し、対象全ゲストの closure を先に取得してから一括適用する（キャッシュに欠けがあれば全件中断する）。

キャッシュ未反映のときや低メモリ環境では、管理端末でビルドして直接転送する。

### ゲストへの直接転送

ゲストに SSH サーバーはないため、Incus ホスト経由でゲストの root `nix-store` へ差分転送してアクティベートする。

```bash
just deploy-guest-closures me@<HOST>
```

### ホストへの直接転送

`me` を `trusted-users` に入れていないため `nix copy --to ssh-ng://` は使えない。NAR を mode `0600` で転送し、root で import する。転送完了後に通知を出して Enter 待ちを挟むため、ビルドや転送中に 2 本目の SSH・doas 認証がタイムアウトしない。

```bash
(
  set -euo pipefail
  HOST='example-host'

  out=$(
    nix build --no-link --print-out-paths \
      ".#nixosConfigurations.${HOST}.config.system.build.toplevel"
  )

  nix-store --export $(nix-store --query --requisites "$out") |
    ssh -T "me@${HOST}" \
      'umask 077; cat > ~/.nixos-system.nar'

  printf '\033Ptmux;\033\033]9;archiveの転送が完了しました。\033\033\\\033\\' >/dev/tty
  printf 'doas認証を開始するにはEnterを押してください: ' >/dev/tty
  IFS= read -r _ </dev/tty

  ssh -t "me@${HOST}" \
    "doas sh -c 'nix-store --import < /home/me/.nixos-system.nar >/dev/null &&
      rm -f /home/me/.nixos-system.nar &&
      nix-env --profile /nix/var/nix/profiles/system --set \"$out\" &&
      \"$out/bin/switch-to-configuration\" switch'"
)
```

doas が失敗した場合は `/home/me/.nixos-system.nar` が残るので、同じ `$out` で 2 番目の `ssh -t` だけやり直せる（不要になったら手動で消す）。

### 管理用 WireGuard に接続できない場合

ホストの自動更新が動いていれば、`hosts/<HOST>/configuration.nix` に以下を追加して `main` へ push し、更新後の再起動を待って `ssh me@<公開IPv4>` で接続する。

```nix
networking.firewall.interfaces.uplink0.allowedTCPPorts = [ 22 ];
```

WireGuard 経由の接続を確認したら、追加した設定を `main` から削除し、ホストで `just upgrade-host` を実行して公開 SSH を閉じる。

## バックアップ対象外の外部依存状態

ACME のアカウント鍵と証明書秘密鍵はバックアップしていない。外部 DNS の CAA `accounturi`、XMPP の DANE TLSA、ホストの CT 監視 SPKI ピン（`modules/certificates.nix`）がこれらを参照しているため、`nginx`・`prosody`・`rtc` ゲストを作り直した場合は再登録が要る。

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

## 外部リソースの適用（Cloudflare R2 / GitHub）

- `just apply-cloudflare`: 管理端末で `Account → Workers R2 Storage → Edit` 権限の `CLOUDFLARE_API_TOKEN` を設定して実行する。`cloudflare/r2-archives.tf` がバケット本体（`prevent_destroy`）・`r2.dev` 公開無効化・Bucket Lock（183 日）・Lifecycle（`archive/` 184 日削除、未完了マルチパート 7 日自動中断）のルール一式を管理しているため、ダッシュボード側の手動設定は適用時に上書きされる。
- `just apply-github`: `secrets/github-apps/infra-tofu.private-key.sops.json` を YubiKey PGP で復号して適用する（レシピ内で `GITHUB_TOKEN` と `GH_TOKEN` を unset する）。

## UnifiedPush（`push` ゲスト）

Sunup の接続先は `https://push.odarah.org`。通知の送信先と Matrix Gateway は `https://updates.push.odarah.org`。`push` および `dav` ゲストからの配送は nginx の既存 HTTPS 入口を経由し、送信元 IP と SNI で `updates.push.odarah.org` のみを Caddy（`127.0.0.1:8447`）へ転送する。Caddy 側は `strict_sni_host on` で SNI と `Host` の不一致を 421 で拒否して他サイトへの到達を防ぎつつ、`POST /_matrix/push/v1/notify` は Tuwunel 以外を 403 で遮断する。購読と未配信通知は Valkey に永続化するが、バックアップは構成していない。

## Matrix bot（`@invite-bot`）の初期設定

`tuwunel` のボット構成では、管理 API 用の管理者アカウント（`tuwunel_admin_access_token`）と、非管理者のボット用アカウント（`@invite-bot`、`matrix_bot_access_token`）を分けて使う。ボットは `matrix_bot_control_room_id` に指定した固定の制御 DM ルームだけを監視する。

シークレット（`matrix_bot_device_id`、`matrix_bot_access_token`、`matrix_bot_control_room_id`、`tuwunel_admin_access_token`）を配置したあと、初回のみ暗号ストアと cross-signing を初期化する。パスワードは `MATRIX_PASSWORD` か標準入力で渡す。

```bash
incus exec tuwunel -- systemctl stop matrix-bot.service
read -rsp 'Bot password: ' pw; echo
printf '%s\n' "$pw" | incus exec tuwunel -- sh -c '
  bot=$(systemctl show -p ExecStart --value matrix-bot.service)
  bot=${bot#*path=}; bot=${bot%%[ ;]*}
  exec systemd-run --wait --pipe \
    -p User=matrix-bot -p Group=matrix-bot \
    -p StateDirectory=matrix-bot -p PrivateTmp=true \
    -E MATRIX_HOMESERVER_ADDR=127.0.0.1:8008 \
    -p LoadCredential=matrix-bot-access-token:/run/secrets/matrix_bot_access_token \
    -p LoadCredential=matrix-bot-device-id:/run/secrets/matrix_bot_device_id \
    "$bot" --initialize-crypto-store
'
unset pw
incus exec tuwunel -- systemctl start matrix-bot.service
```

`bot event=crypto_store_initialized` が出れば初期化完了。新しく制御 DM ルームを作ってボットを参加させるときは、同じ要領で `--join-control-room '<room_id>'` を 1 回だけ実行する。

## ログ収集（`just collect-logs`）

管理端末からホストと操作可能な全コンテナのログ・稼働情報を、期間やサービスで絞らずまとめて取得する（特権が必要な項目だけ doas を求める）。具体的な収集項目は `scripts/collect-logs-remote.sh` を参照。

- 秘密鍵・SOPS 平文・アプリ DB・プロセス環境変数・メモリは直接の収集対象にしない（ログや設定ファイル自体に PII や認証情報が載る可能性はある）。
- ファイルログはシンボリックリンクを辿らない。範囲外・解決不能なリンクは `log-symlinks.tsv` に、取得失敗や時間・容量制限による欠落は収集記録に残す。
