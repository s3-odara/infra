# 設計とアーキテクチャ

## 複数ホストの前提（ホスト移行モデル）

`topology.json` に複数ホストを定義しているが、冗長構成（Active-Active / HA）ではなく**単一ホスト間の移行**を前提としている。全ホストで Incus プライベートサブネットを `10.77.3.1/24`（ゲートウェイ `10.77.3.1`）に統一し、ゲスト側の NixOS 構成を変更せずに別ホストへ移行できるようにしている。

## SSOT とリポジトリ横断の依存関係

| 正本 | 参照元・生成先 | 注意点 |
| --- | --- | --- |
| `topology.json` | `flake.nix`（`nixosConfigurations.<HOST>` と `<HOST>-<GUEST>` を自動生成）、`modules/topology.nix`、`tofu/`、`cloudflare/r2-archives.tf`（`monthly_archive: true` のバケットを生成）、`scripts/guest-list.sh`、CI | `guests.<GUEST>.monthly_archive` と `infra.guest.backup.enable` が一致しないと Nix 評価が assertion で失敗する。 |
| `modules/certificates.nix` | ACME 証明書 SAN、Knot の RFC2136 更新許可オーナー、ホスト CT 監視の SPKI ピン | ドメイン追加・鍵再生成時はここを更新する。 |
| `cachix.json` | Nix substituter（`modules/cachix.nix`）、GitHub Actions 変数（`github/main.tf`） | キャッシュ切替時の正本。 |
| `non-public-ipv4.json` | ゲスト nftables egress（`modules/guest/non-public-ipv4.nix`）、Incus Network ACL（`tofu/acls.tf`） | 外部宛先から除外する非公開 IPv4 レンジの正本。 |
| `secrets/**/recipient.txt` | `.sops.yaml`（`just regenerate-sops` で生成）、ゲスト月次バックアップ暗号化（`modules/guest/secrets.nix` / `backup.nix`） | `.sops.yaml` は手動編集しない。`just check` でドリフトを検証する。 |

## 権限・ビルド・セキュリティ境界

- **Incus の特権分離**: OpenTofu は `doas`（root）で実行し `tofu/` の state を root 所有とする。一方、ゲスト操作は非特権ユーザー `me`（UID 1000）と制限付きプロジェクト `user-1000`（`nesting=block`、`privilege=isolated`、managed device 限定、`incusbr0` と `default` プールのみ許可）で行う。`tofu` を `me` で直接実行すると state の所有者が混在する。
- **ホスト・ゲストでのローカルビルド禁止**: 全環境で `max-jobs = 0`・`always-allow-substitutes = true` とし、ローカルビルドを行わない。closure は CI（Cachix）または管理端末から供給する。
- **`me` を Nix `trusted-users` に入れない**: `trusted-users` はパスワードレス root 相当のため追加しない。管理端末からホストへ直接転送する場合は `nix copy --to ssh-ng://` ではなく、NAR を SSH 転送して root で `nix-store --import` する（[導入と運用](operations.md)）。
- **モノリシックカーネルと auditd ロック**: ホストカーネルは `CONFIG_MODULES=n`（Clang 22 / `KMALLOC_PARTITION_TYPED`）で構築し、`auditd` は起動後に `-e 2` でロックする。
- **多層閉じ込め（AppArmor / Landlock）**: ホストの主要サービスは AppArmor（enforce）で閉じ込め、シークレット領域を `audit deny` で保護する。カスタムパッケージ（`matrix-bot` / `audit-alerts` / `nix-store-dedup`）はプロセス自身で Landlock を適用する。
- **Matrix bot の特権分離**: `tuwunel` ゲストのボット系は、管理 API 専用（`tuwunel-admin`、`Accept=yes` socket activation + `PollLimit`、C 依存ゼロ）・Meet 通話管理と公開 HTTP（`meetd`、C 依存ゼロ）・非管理者 Matrix 同期クライアント（`matrix-bot`、固定制御 DM ルームとサーバー側 `/sync` フィルタ）の 3 プロセスへ別 UID・Landlock・`0600` Unix ソケットで分離している。
- **ゲストログ集約**: 各ゲストは `10.77.3.1:19532` のホスト `systemd-journal-remote` へ journal を送信する。ログ内のメタデータ偽装は可能だが、`SplitMode = "host"` により TCP 送信元 IP 単位でファイル分離され、送信済みログをゲスト側から削除できない。

## Incus Network ACL の補集合設計

Incus Network ACL はアクション優先度（`drop` > `reject` > `allow`）で評価されるため、同一 ACL 内で広域 `drop` を狭域 `allow` で上書きできない。また bridge ACL の egress では `reject` が使えない。

そのため `tofu/acls.tf` では次の仕組みでブリッジ内（`10.77.3.0/24`）の横移動を防ぐ。

1. 他ゲストの `private_ports` に `source` として指定されている宛先を自動推論する。
2. ゲートウェイ `.1`、自動推論した宛先、`topology.json` の `allowed_egress_peers` の和集合を許可対象とし、`10.77.3.0/24` 上の**補集合 IP レンジ**を算出して `drop` ルールを生成する。
3. 外部通信は `default.egress.action = "allow"` とし、`non-public-ipv4.json` ベースの非公開 IPv4 遮断（`10.0.0.0/8` のブリッジ外補集合を含む）・ブリッジ内補集合遮断・ゲスト内 nftables による UID 単位の egress 制限（`infra.guest.egressPolicy`）を組み合わせる。なお、未管理コンテナ向けの `default` プロファイルは `default-deny` ACL（egress `drop`）でフェイルクローズする。

`topology.json` の `allowed_egress_peers` に書く必要があるのは、`private_ports` から自動導出されない内部通信先（例: `knot` の DNS、`nginx` へのヘアピン HTTPS）のみ。

## ホスト・ゲスト追加時の規約

- **ホスト追加**: `hosts/<HOST>/configuration.nix`、`hosts/<HOST>/kernel.config`、`topology.json` の `hosts.<HOST>` を追加する（`flake.nix` と `tofu/` は自動追従）。上流 NIC 差分は `10-uplink` に集約する。標準前提（単一ディスク Btrfs・IPv4 のみ・VPS 構成）と異なる物理特性は `hosts/` で `lib.mkForce` を重ねず、`modules/host/` 側へオプションを追加して吸収する。
- **ゲスト追加**: `guests/<GUEST>/configuration.nix` と `topology.json` の `guests.<GUEST>` および配置先 `hosts.<HOST>.guests` を追加する。ゲスト名は 63 文字以下の小文字英数字・`-`（DNS ラベル）とする。シークレット不要なゲストは `infra.guest.secrets.enable = false;` を明示する。

## IPv6 方針

現在はホスト・ゲストとも IPv6 を無効化している。ゲストへ IPv6 を提供するのは、Incus ACL を IPv4 と一元管理できる次のいずれかが使えるホストに限る。

- **`routed-prefix`（優先）**: 上流ルーターがゲスト用 prefix 全体をホストへ route する方式。Incus managed bridge に prefix を設定し、IPv6 NAT / forward は使わない。
- **`l2-bridge`**: 複数 MAC と promiscuous mode が provider 仕様として明示的に保証される場合のみ（動作確認だけでは採用しない）。

検証済み不採用・非対応の方針:

- **`routed-nic`**: Incus ACL 非対応のため不採用（IPv4/IPv6 でポリシー管理が分裂する）。
- **OVN**: DB 喪失時に OpenTofu state・Incus DB・OVN DB の整合が崩れる運用コストが現行規模に見合わないため不採用。
- NAT66、IPv6 network forward、provider 名による OpenTofu 分岐、動的 DHCPv6 PD の静的管理は行わない。
