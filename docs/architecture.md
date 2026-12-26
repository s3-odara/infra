# アーキテクチャ

## 複数ホスト定義の前提

`topology.json` には複数のホストが定義されているが、Active-Active や HA を組むのではなく、1 台稼働のままホストを載せ替える前提になっている。全ホストで Incus のプライベートサブネットを `10.77.3.1/24`（ゲートウェイ `10.77.3.1`）に統一し、ゲスト側の NixOS 構成を変えずに別ホストへ移せるようにしている。

## 定義ファイルと参照関係

リポジトリ全体で参照される定義ファイルは次のとおり。

| ファイル | 参照元・生成先 | 補足 |
| --- | --- | --- |
| `topology.json` | `flake.nix`（`nixosConfigurations.<HOST>` / `<HOST>-<GUEST>` を生成）、`modules/topology.nix`、`tofu/`、`cloudflare/r2-archives.tf`、`scripts/guest-list.sh`、CI | `guests.<GUEST>.monthly_archive` と `infra.guest.backup.enable` が食い違うと Nix 評価が assertion で落ちる。`monthly_archive: true` のゲストだけ R2 バケットが作られる。 |
| `modules/certificates.nix` | ACME 証明書 SAN、Knot の RFC2136 更新許可オーナー、ホスト CT 監視の SPKI ピン | ドメイン追加や鍵再生成時はここを更新する。 |
| `cachix.json` | Nix substituter（`modules/cachix.nix`）、GitHub Actions 変数（`github/main.tf`） | キャッシュ切替時に編集する。 |
| `non-public-ipv4.json` / `non-public-ipv6.json` | `modules/non-public-ips.nix`（ゲスト nftables egress、ホスト Unbound）、Incus Network ACL（`tofu/acls.tf`） | 外部宛先から除外する特殊用途アドレス。IPv6 は `2000::/3` のみを外部許可し、ULA・リンクローカル・マルチキャストは ACL と Unbound で別扱い。 |
| `secrets/**/recipient.txt` | `.sops.yaml`（`just regenerate-sops` で生成）、ゲスト月次バックアップ暗号化（`modules/guest/secrets.nix` / `backup.nix`） | `.sops.yaml` は手動編集しない。`just check` で差分を検知する。 |

## 権限・ビルド・分離の方針

### Incus の特権分離

OpenTofu は `doas`（root）で実行し、`tofu/` の state も root 所有にする。普段のゲスト操作は非特権ユーザー `me`（UID 1000）と制限付きプロジェクト `user-1000`（`nesting=block`、`privilege=isolated`、managed device のみ、`incusbr0` と `default` プールのみ許可）で行う。`tofu` を `me` で直接実行すると state の所有者が混ざるため避ける。

### ローカルビルド禁止と `trusted-users`

ホスト・ゲストとも `max-jobs = 0`・`always-allow-substitutes = true` とし、現地でビルドしない。closure は CI（Cachix）または管理端末から渡す。

`me` は Nix の `trusted-users` に入れない（実質パスワードレス root と同じため）。管理端末からホストへ直接送る場合は `nix copy --to ssh-ng://` ではなく、NAR を SSH 転送して root で `nix-store --import` する（手順は [導入と運用](operations.md)）。

### カーネル・auditd・閉じ込め

ホストカーネルは `CONFIG_MODULES=n`（Clang 22 / `KMALLOC_PARTITION_TYPED`）のモノリシック構成で、`auditd` は起動後に `-e 2` で設定をロックする。

ホストの主要サービスは AppArmor（enforce）で閉じ込め、シークレット領域には `audit deny` を入れている。カスタムパッケージのうち `matrix-bot`・`audit-alerts`・`nix-store-dedup` は起動時に自前で Landlock を適用する。

### `tuwunel` のボット構成

`tuwunel` ゲストのボット関連は次の 3 プロセスに分け、別 UID・Landlock・`0600` の Unix ソケットで分離している。

- `tuwunel-admin`: 管理 API 専用（登録トークン発行・ローカルメディア削除）。`Accept=yes` の socket activation と `PollLimit` で起動し、C 依存を持たない。
- `meetd`: LiveKit Meet の通話管理と公開 HTTP API を担当。C 依存を持たない。
- `matrix-bot`: 非管理者アカウントで動作する Matrix 同期クライアント。固定の制御 DM ルームとサーバー側 `/sync` フィルタのみを扱う。

### ゲストログ集約

各ゲストはホストの `systemd-journal-remote`（`10.77.3.1:19532`）へ journal を送る。ログ内のフィールド自体はゲスト側で偽装できるが、`SplitMode = "host"` で TCP 送信元 IP ごとにファイルを分けており、送信済みログをゲストから消すことはできない。

## Incus Network ACL の設計

Incus Network ACL は `drop` > `reject` > `allow` の優先度で評価されるため、同一 ACL 内で広い `drop` を狭い `allow` で上書きできない。また bridge ACL の egress では `reject` が使えない。

そのため `tofu/acls.tf` では、ブリッジ内（`10.77.3.0/24`）の横移動を補集合の `drop` ルールで塞いでいる。

1. 他ゲストの `private_ports` で `source` に指定されている宛先を自動抽出する。
2. ゲートウェイ（`.1`）、自動抽出した宛先、`topology.json` の `allowed_egress_peers` を合わせた許可集合を作り、`10.77.3.0/24` からそれを除いた補集合レンジに対して `drop` を生成する。
3. 外部通信は `default.egress.action = "allow"` としつつ、`non-public-ipv4.json` の非公開 IPv4 遮断（`10.0.0.0/8` のブリッジ外を含む）、上記のブリッジ内補集合遮断、ゲスト内 nftables による UID 単位の egress 制限（`infra.guest.egressPolicy`）を組み合わせる。

未管理コンテナが使う `default` プロファイルには egress `drop` の `default-deny` ACL を当てている。

`topology.json` の `allowed_egress_peers` に書くのは、`private_ports` から自動導出されない内部宛先（`knot` への DNS、`nginx` へのヘアピン HTTPS など）だけでよい。

## ホスト・ゲストの追加ルール

### ホストを追加するとき

`hosts/<HOST>/configuration.nix`、`hosts/<HOST>/kernel.config`、`topology.json` の `hosts.<HOST>` を追加する（`flake.nix` と `tofu/` は自動で追従する）。上流 NIC の MAC アドレスは `infra.host.uplink.macAddress` に寄せ、IPv4 アドレス・prefix 長・ゲートウェイは `topology.json` の `hosts.<HOST>` を正本として静的に設定する。標準前提（単一ディスク Btrfs・VPS）から外れる物理差分は、`hosts/` 側で `lib.mkForce` を重ねず `modules/host/` にオプションを足して吸収する。

### ゲストを追加するとき

`guests/<GUEST>/configuration.nix`、`topology.json` の `guests.<GUEST>`、配置先の `hosts.<HOST>.guests` を追加する。ゲスト名は 63 文字以下の小文字英数字と `-`（DNS ラベル）にする。シークレットを使わないゲストは `infra.guest.secrets.enable = false;` を明示する。

## IPv6 方針

全ホストで IPv6 を使う。上流からゲスト用の prefix をルーティングしてもらえないため、`incusbr0` で固定 ULA を配り、NAT66 でホストの公開 IPv6 を共有する。公開ポートは IPv4 と同じ `public_ports` から転送する。TURN/LiveKit はホストの公開アドレスを広告する。

- `routed-prefix`（利用できる場合は優先）: 上流ルーターがゲスト用 prefix 全体をホストへ route する方式。Incus managed bridge に prefix を設定して RA / DHCPv6 を配り、IPv6 NAT や forward は使わない。`public_ports` は ACL の許可だけに使う。`ip -6 address` に `/64` が見えても on-link の場合があるため、prefix 全体がホストへ route されていることと追加 source address の制限を事前に確認する。
- `l2-bridge`: 複数 MAC と promiscuous mode がプロバイダ仕様として明示されている場合のみ（実機で動いただけでは採用しない）。上流ルーターの RA / DHCPv6 をゲストが直接受ける。

IPv6 トンネルを使う場合はホストまたは外部ルーターで終端して固定 prefix を route し、OpenTofu からは `routed-prefix` として扱う。

以下は採用しない。

- `routed` NIC: Incus 7.7 では ACL を適用できるが、公開アドレスを共有する現構成では managed bridge の NAT と forward を使う。
- OVN: DB 喪失時に OpenTofu state・Incus DB・OVN DB の整合を直す運用コストが規模に見合わない。
- プロバイダ名による OpenTofu 分岐、動的 DHCPv6 PD の静的管理。

### 設計とハードニング

- uplink の IPv6 アドレス・prefix 長・ゲートウェイは `topology.json` で静的に設定する。uplink では RA と Redirect を受け入れず、NDP に必要なリンクローカルアドレスは有効にする。
- ゲストには RA で経路を、DHCPv6 で `host_id` に対応する固定アドレスを配る。DNS は IPv4 のブリッジゲートウェイを使う。ゲスト間の制限は NIC ごとの ACL と送信元アドレスフィルタリングで両アドレス族に適用する。
- 管理 SSH はホストの WireGuard（`wg-admin`）経由でも接続できる。UDP エンドポイントは IPv4/IPv6 両対応、トンネル内は IPv4 のみ。
- 出口 VPN は `wireguard` ゲストで提供する。UDP エンドポイントと VPN 内の出口は IPv6 にも対応する。VPN にはブリッジと別の ULA を使い、IPv4 と同じくゲストと Incus ホストで二段 NAT する。
- [RFC 9099](https://www.rfc-editor.org/rfc/rfc9099.html) を基準に、カーネルとファイアウォールの設定を確認する。
  - 拡張ヘッダーは一律拒否せず、解析と処理量の制限はカーネルに任せる（[RFC 7045 §2.1](https://www.rfc-editor.org/rfc/rfc7045.html#section-2.1)、[RFC 8200 §4.1](https://www.rfc-editor.org/rfc/rfc8200.html#section-4.1)）。
  - Linux は Routing Header Type 0 を送信元経路指定として処理しないため、境界での明示遮断は必須としない。他の Routing Header は一括拒否しない（[RFC 5095 §4.2](https://www.rfc-editor.org/rfc/rfc5095.html#section-4.2)）。
  - 上位層ヘッダーまで含まない先頭フラグメントは Linux のローカル再構成時に拒否される。ホストの転送時は破棄が任意なので、専用フィルターは設けない（[RFC 7112 §5](https://www.rfc-editor.org/rfc/rfc7112.html#section-5)）。
  - ICMPv6 は一括拒否せず、NDP・必要な RA / MLD・Packet Too Big（Path MTU Discovery 維持）を通す（[RFC 4890](https://www.rfc-editor.org/rfc/rfc4890.html)）。
