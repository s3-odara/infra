# ワークアラウンド一覧

現在有効な回避策とその撤去条件のみを記録する。

## サービス・パッケージ

### `autopush-rs` の `fernet_key` で `pythonMetadataCheckPhase` を無効化する

- **箇所**: `guests/push/configuration.nix`
- **理由**: nixpkgs の `autopush-rs` が内部で `format = "other"` の単一スクリプト（`fernet_key`）を `buildPythonApplication` でビルドしており、`.dist-info/METADATA` を生成しないため `pythonMetadataCheckPhase` で失敗する。
- **対応**: `pkgs.autopush-rs.override` で `buildPythonApplication` に `dontCheckPythonMetadata = true;` を渡す。
- **撤去条件**: 上流 nixpkgs の `autopush-rs` で `fernet_key` の `pythonMetadataCheckPhase` 失敗が修正され、`nixos-unstable` に反映されたとき。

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

### `incus.service` の `Requires=lxcfs.service` を上書きで外す

- **箇所**: `modules/host/default.nix`
- **理由**: NixOS の `virtualisation.incus` モジュールが `virtualisation.lxc.lxcfs.enable = false` でも無条件に `incus.service` へ `requires = [ "lxcfs.service" ... ]` を付与するため、socket activation が `Unit lxcfs.service not found.` で失敗する。
- **対応**: `systemd.services.incus.requires = lib.mkForce [ "incus.socket" ];` で `lxcfs.service` 依存を取り除く（`After=lxcfs.service` は存在しない unit でも無害なため上流のまま残す）。
- **撤去条件**: 上流 NixOS の `incus.nix` が `virtualisation.lxc.lxcfs.enable` に連動して `lxcfs.service` 依存を切り替えるようになったとき。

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

### Incus の DHCPv6 マルチキャスト要求を conntrack の対象外にする

- **箇所**: `modules/host/default.nix`
- **理由**: `incusbr0` からホストに届く DHCPv6 Solicit が `ct state invalid` と判定され、NixOS firewall の UDP 547 許可に到達する前に破棄される。dnsmasq が待ち受けていても、ゲストは固定 ULA を取得できない。
- **原因候補**: [netdev の議論](https://lists.openwall.net/netdev/2025/08/14/177)では、ICMPv6 の別事例で `bridge-nf-call-ip6tables` と bridge conntrack の併用が非互換と指摘されている。[Incus フォーラムの DHCPv6 更新不良](https://discuss.linuxcontainers.org/t/enabling-security-ipv6-filtering-causes-the-host-to-stop-responding-to-dhcpv6-renew-requests/24805)も関連事例だが、いずれも今回の Solicit 破棄と同じ原因かは未確認。
- **対応**: bridge conntrack より前に、`incusbr0` 配下からの `fe80::/10 → ff02::1:2` の UDP `546 → 547` だけを `notrack` にする。既存の受信許可と `invalid` の拒否は変更しない。
- **撤去条件**: 上流修正後、この規則を外しても、ゲストの起動時の DHCPv6 アドレス取得とリース更新がどちらも成功すると実機で確認できたとき。

### eturnal から LiveKit への TURN 中継で Incus の自己折り返しを避ける

- **箇所**: `guests/rtc/configuration.nix`, `guests/rtc/eturnal.nix`, `topology.json`
- **理由**: TURN/TLS 443 の接続と中継ポートの確保は成功するが、eturnal が LiveKit の公開 ICE 候補へ送る UDP は同じ `rtc` ゲストに DNAT される。bridge conntrack が hairpin SNAT より先にフローを確定するため、送信元がゲスト自身の IP のまま戻り、ICE 疎通に失敗する。
- **対応**: LiveKit は公開候補に加えて内部候補を広告する。eturnal の peer 例外は `rtc` 自身の IPv4 `/32` と IPv6 `/128` のみとし、UID 別 egress で同一ゲスト内の relay → media UDP 中継に限定する。この経路は `lo` を通るため、Incus ACL では `rtc` の自己宛て egress を許可しない。
- **撤去条件**: 上流修正を適用し、公開 IP への折り返しに必要な `rtc` の自己宛て egress 許可（`8caa691` 相当）を復元する。内部候補の広告・TURN の `/32` と `/128` の例外・追加の UID 別 egress 許可を外しても、TURN/TLS 443 固定の通話で IPv4 と IPv6 の各中継経路で双方向メディアが通ることを確認できたとき。

### Incus bridge 生成後に journal receiver を起動する

- **箇所**: `modules/host/journal.nix`
- **理由**: Incus が `incusbr0` を非同期作成するため、`systemd-journal-remote` の bind が失敗することがある。
- **対応**: socket を `incusbr0.device` に依存させ、bridge 消失時も停止する。
- **撤去条件**: Incus が bridge 起動を同期するか、receiver が bind 不要になったとき。

## Prosody / Web クライアント

### Prosody の `http_external_url` を明示する

- **箇所**: `guests/prosody/configuration.nix`
- **理由**: `net_multiplex` が多重化 TLS ポート（5281）を所有すると Prosody の port manager から有効な HTTPS service が見えず、`module:http_url()` が `http://disabled.invalid/` を返して招待ページ・ファイル共有 URL が壊れる。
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

### meet-web の iOS チャット送信でフォーカスと IME 入力を保つ

- **箇所**: [`packages/meet-web/src/chat.tsx`](../packages/meet-web/src/chat.tsx)
- **理由**: iOS Safari では、画面の送信ボタンをタップした後、キーボードが表示されたまま文字を入力できなくなることがある。`mousedown` に切り替えた後は、IME 確定後の送信は実機で動作したが、未確定のまま送信すると問題が残った。
- **対応**: iOS では入力欄にフォーカスがあるときだけ、送信ボタンの `mousedown` を `preventDefault()` する。IME 変換中のフォーム送信は止め、下書きを保持する。Android の `pointerdown` によるフォーカス維持と送信挙動は変更しない。
- **関連**: [WebKit #322721（`mousedown` による回避策と再現例）](https://bugs.webkit.org/show_bug.cgi?id=322721)、[WebKit #316402（類似報告）](https://bugs.webkit.org/show_bug.cgi?id=316402)。報告されているフォーカスの挙動は関連するが、IME 変換中の症状と同じ原因かは未確認。[Microsoft Bot Framework Web Chat の送信ボタン](https://github.com/microsoft/BotFramework-WebChat/blob/main/packages/component/src/SendBox/SendButton.tsx)は、画面のボタンから送信したあとにキーボードを維持しない別案。
- **撤去条件**: サポート対象の iOS 実機で、この分岐を外しても画面のボタンから一度だけ送信され、そのまま次の文字を入力でき、IME 変換中の操作でも誤送信や入力不能が起きないことを確認できたとき。

## ハードニング上の互換性緩和

### Incus ゲストの `console-getty` を無効化する

- **箇所**: `modules/guest/default.nix`
- **理由**: ゲストは `incus exec` で管理し、利用可能な `/dev/console` がない。
- **対応**: `console-getty.service` を無効化する。
- **撤去条件**: Incus ゲストへ利用可能な console を提供する構成へ変更したとき。
