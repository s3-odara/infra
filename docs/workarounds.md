# ワークアラウンド一覧

現在有効な回避策とその撤去条件のみを記録する。

## サービス・パッケージ

### Prosody 14 まで `csi_battery_saver` を使う

- **箇所**: `guests/prosody/configuration.nix`
- **理由**: 組み込みの `csi_simple` は Prosody 14 以降でないと使えない。
- **対応**: Community Module の `csi_battery_saver`・`csi_muc_priorities`・`track_muc_joins` を導入する。
- **撤去条件**: Prosody 14 で `csi_simple` へ切り替えられたとき。

### Tuwunel 2.1.1 を上流 flake からビルドする

- **箇所**: `flake.nix`, `flake.lock`
- **理由**: 固定中の nixpkgs の `matrix-tuwunel` は 2.1.0 で、MSC4174 に未対応。
- **対応**: v2.1.1 のタグ・コミットと上流の依存を固定し、`tuwunel` ゲストだけで上流のパッケージを使う。上流キャッシュや信頼鍵は追加せず、既存 CI でビルドする。Fenix は同梱の manifest を読むため、評価用 Rust manifest の個別配布は追加しない。
- **撤去条件**: nixpkgs が 2.1.1 以降を提供し、OIDC・LiveKit・Web Push を確認できたとき。

### 既存の HTTP pusher が移行を終えるまで Sygnal を運用する

- **箇所**: `guests/sygnal/`, `packages/sygnal/`, `guests/nginx/`
- **理由**: Tuwunel 2.1.1 は MSC4174 に対応するが、既存の HTTP pusher は自動では切り替わらない。
- **対応**: Sygnal を残したまま Sable で直送を登録し、テスト push とブラウザを閉じた状態での実通知を確認してから旧登録を削除する。
- **撤去条件**: 直送での Web Push を確認し、`push.matrix.odarah.org` を使う登録がなくなったとき。

### Sygnal の Python 依存をローカル定義・バージョン固定・制約緩和する

- **箇所**: `packages/sygnal/package.nix`, `packages/sygnal/pins.json`
- **理由**: nixpkgs に `opentracing` と `jaeger-client` がなく、`pywebpush 2.3` と Twisted 26 は Web Push を壊す。また上流 `pyproject.toml` の上限（`aioapns <4.0`, `prometheus_client <0.8`）が nixpkgs の版と合わない。
- **対応**: 欠落依存をローカル定義し、`pywebpush`・`Twisted` を pin し、`pyproject.toml` の上限を緩和する。
- **撤去条件**: nixpkgs または上流で依存関係が解決し、Web Push 配信を確認できたとき。

### Sygnal の期限切れ署名鍵証明書を限定的に許容する

- **箇所**: `scripts/update-sygnal.sh`
- **理由**: Sygnal v0.17.0 の署名 subkey が期限切れで更新証明書がない。
- **対応**: pinned key の期限切れ notice のみ許容し、期限切れ署名・失効鍵・fingerprint 不一致は拒否する。
- **撤去条件**: 上流が有効な署名または更新証明書を提供したとき。

### Tuwunel の remote media を 7 日で削除する

- **箇所**: `guests/tuwunel/configuration.nix`
- **理由**: 不要な remote media の蓄積を防ぐ必要がある。
- **対応**: バックアップ前の準備処理で `media delete-range 7d --older-than` を実行する。
- **撤去条件**: Tuwunel が[自動 media retention（#546）](https://github.com/matrix-construct/tuwunel/issues/546)を実装したとき。

## NixOS・カーネル・ビルド

### Prosody の証明書探索先を絶対パスで指定する

- **箇所**: `guests/prosody/configuration.nix`
- **理由**: NixOS モジュールが設定を `/run/prosody` に生成し、相対パスの `certs` が存在しない場所を指す。
- **対応**: `/etc/prosody/certs` を明示する。
- **撤去条件**: 上流モジュールが適切な探索先を設定するようになったとき。

### kernel config 生成で `preUnpack` を無効化する

- **箇所**: `modules/host/kernel.nix`（`generatedKernelConfig`）
- **理由**: 継承した `preUnpack` が `$dev/lib/modules` を作るが、config 生成用 derivation には `dev` output がない。
- **対応**: `preUnpack = ""` で無効化する。
- **撤去条件**: nixpkgs の hook が config-only derivation でも安全になったとき。

### `linuxManualConfig` へ `CONFIG_MODULES=n` を明示し、空の module tree を `aggregateModules` で回避する

- **箇所**: `modules/host/kernel.nix`, `modules/host/default.nix`
- **理由**: `linuxManualConfig` が `CONFIG_MODULES=n` を解析せず module closure を生成し、さらに nixpkgs が空の `/lib/modules` に対して `depmod` へ `.` を渡して失敗する。
- **対応**: `config.CONFIG_MODULES = "n"` を明示し、module tree が空なら `aggregateModules` overlay で `depmod` をスキップする。
- **撤去条件**: `linuxManualConfig` が `n` を自動解析し、上流が空の module tree を扱えるようになったとき。

### Virtual Swap Space 導入までディスクレス zswap の代わりに zram を使う

- **箇所**: `modules/host/maintenance.nix`, `modules/host/kernel.nix`
- **理由**: `CONFIG_SYSVIPC=n` と `CONFIG_DM_CRYPT=n`（`CONFIG_MD=n`）の構成でディスク swap を持たないが、現行カーネルの zswap はバックエンド swap なしで単独動作できない。
- **対応**: zswap を無効化し、`CONFIG_ZRAM=y`（`zstd`）のメモリ内圧縮 swap を使う。
- **撤去条件**: Linux カーネルに Virtual Swap Space が正式導入され、ディスクレス zswap で動作確認できたとき。

### Incus ゲストの再起動先を現在の NixOS generation へ更新する

- **箇所**: `modules/guest/default.nix`
- **理由**: Incus ゲストでは構成切替後も `/sbin/init` が古い generation を指したままになる。
- **対応**: `system.build.installBootLoader` で `/sbin/init` symlink を更新する。
- **撤去条件**: NixOS が Incus ゲストの init symlink を標準で更新するようになったとき。

### ベースイメージの Nix channel state を `tmpfiles` で削除する

- **箇所**: `modules/common.nix`
- **理由**: `nix.channel.enable = false` だけではベースイメージに含まれる `/root/.nix-channels` や channel profile が残り、`switch` 時の警告や古い store の GC 阻害を起こす。
- **対応**: `systemd.tmpfiles.rules` で channel state を削除する。
- **撤去条件**: ベースイメージに channel state が含まれなくなったとき。

### eturnal wrapper を `postFixup` で作る

- **箇所**: `packages/eturnal/package.nix`
- **理由**: `rebar3Relx` が `postInstall` を上書きする。
- **対応**: runtime `PATH` と `RUNTIME_DIRECTORY` を設定する wrapper を `postFixup` で作成する。
- **撤去条件**: `postInstall` を安全に追加できるか wrapper が不要になったとき。

### SOPS で生成する Knot 設定を起動時に検証する

- **箇所**: `guests/knot/configuration.nix`
- **理由**: runtime SOPS シークレットを含むためビルドサンドボックス内で設定を完全検証できない。
- **対応**: 起動前に `knotc conf-check` を実行する。
- **撤去条件**: シークレットを公開せずビルド時に検証できるようになったとき。

## Incus・ネットワーク

### Incus provider の ACL 表現差を吸収する

- **箇所**: `tofu/acls.tf`
- **理由**: provider が空 rule set を `null` に戻し、bridge ACL では `reject` を使えない。
- **対応**: 空 ACL を `null` にし、egress 拒否は `drop` にする。
- **撤去条件**: provider が空配列を保持し、bridge ACL で `reject` を使えるようになったとき。

### Incus bridge 生成後に journal receiver を起動する

- **箇所**: `modules/host/journal.nix`
- **理由**: Incus が `incusbr0` を非同期作成するため、`systemd-journal-remote` の bind が失敗することがある。
- **対応**: socket を `incusbr0.device` に依存させ、bridge 消失時も停止する。
- **撤去条件**: Incus が bridge 起動を同期するか、receiver が bind 不要になったとき。

## Prosody / Web クライアント

### Prosody の `http_external_url` を明示する

- **箇所**: `guests/prosody/configuration.nix`
- **理由**: `net_multiplex` が 443 を所有すると Prosody の port manager から有効な HTTPS service が見えず、`module:http_url()` が `http://disabled.invalid/` を返して招待ページ・ファイル共有 URL が壊れる。
- **対応**: main virtual host と HTTP file share に公開 HTTPS URL を明示する。
- **撤去条件**: `net_multiplex` 使用時も正しい external URL を解決できるようになったとき。

### Prosody の async-runner fallback へ HSTS を追加する

- **箇所**: `guests/prosody/configuration.nix`
- **理由**: async-runner fallback が固定ヘッダー集合のみを書き出し、`mod_http_hsts` のヘッダーを通常経路と同様には出力しない。
- **対応**: `server.lua` へ `Strict-Transport-Security` のシリアライズを直接追加する。
- **撤去条件**: 上流 fallback がレスポンスヘッダーを一般的にシリアライズするようになったとき。

### XMPP S2S direct TLS を 443 で広告しない

- **箇所**: `guests/knot/zones/odarah.org.zone`, `guests/prosody/configuration.nix`
- **理由**: `net_multiplex` は 443 の S2S 接続で peer 証明書を要求せず、secure S2S 認証が失敗する。
- **対応**: `_xmpps-server` の 443 SRV を置かず、direct TLS は 5270 で広告する（443 の C2S direct TLS は維持）。
- **撤去条件**: `net_multiplex` 経由の 443 でも S2S peer 証明書検証が動作するようになったとき。

### Cinny の runtime drag style をパッチし、埋め込み Element Call のみ CSP を緩和する

- **箇所**: `guests/nginx/web-clients.nix`, `guests/nginx/Caddyfile`
- **理由**: Cinny は drag 中に `CSSStyleSheet.insertRule()` でスタイルを注入し、埋め込み Element Call は動的 style element / attribute を生成するため、厳格な CSP と両立しない。
- **対応**: Cinny は対象 bundle の SHA-256 検証後に `style.textContent` へ書き換え、`/public/element-call/` のみ inline style を許可する別 CSP を適用する。
- **撤去条件**: Cinny / Element Call がそれぞれ厳格な CSP 下で動作するようになったとき。

### Element Call 0.28.x 向けに `livekit` transport を明示する

- **箇所**: `guests/tuwunel/configuration.nix`
- **理由**: Element Call 0.28.x は Tuwunel が自動広告する `m.livekit` ではなく `livekit` type を期待する。
- **対応**: `well_known.rtc_transports` に `{ type = "livekit"; url = livekitUrl; }` を追加する。
- **撤去条件**: 利用中の Element Call がすべて 0.29 以降になり、`m.livekit` のみで通話確認できたとき。

## ハードニング上の互換性緩和

### LXCFS のため Yama `ptrace_scope` を 2 にする

- **箇所**: `modules/host/hardening.nix`
- **理由**: `kernel.yama.ptrace_scope=3` では LXCFS が動作しない。
- **対応**: `2` に留める。
- **撤去条件**: LXCFS が scope 3 で動作するか、LXCFS を使わなくなったとき。

### Sygnal で `MemoryDenyWriteExecute` を無効にする

- **箇所**: `guests/sygnal/configuration.nix`
- **理由**: Python CFFI が実行可能メモリを必要とし、`MemoryDenyWriteExecute=true` では起動できない。
- **対応**: `sygnal.service` のみ設定しない。
- **撤去条件**: Sygnal の依存が実行可能メモリを必要としなくなったとき。

### Incus ゲストの `console-getty` を無効化する

- **箇所**: `modules/guest/default.nix`
- **理由**: ゲストは `incus exec` で管理し、利用可能な `/dev/console` がない。
- **対応**: `console-getty.service` を無効化する。
- **撤去条件**: Incus ゲストへ利用可能な console を提供する構成へ変更したとき。
