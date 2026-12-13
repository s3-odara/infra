# infra

NixOS ホスト上に Incus コンテナゲストを構築し、各ゲストへ NixOS 構成を適用するインフラ定義リポジトリ。

```text
topology.json       ネットワーク・ホスト・ゲスト配置の正本（SSOT）
non-public-ipv4.json 非公開 IPv4 遮断レンジの正本（Nix / OpenTofu 共通）
hosts/              ホスト固有の NixOS 構成・カーネル設定
guests/             ゲストごとの NixOS 構成
modules/            ホスト・ゲスト共通モジュールおよび機能別モジュール
packages/           カスタムパッケージ（overlay 経由で pkgs.infra.* として提供）
tofu/               Incus リソース（network / profile / instance / ACL / forward / storage）
cloudflare/         R2 バケット本体・公開無効化・Bucket Lock / Lifecycle
github/             GitHub リポジトリ設定・ルールセット・環境
secrets/            SOPS 暗号文（ホスト・ゲスト・GitHub App）
scripts/            just および CI から呼ぶ補助スクリプト
```

## 基本コマンド

```bash
just check              # Nix / OpenTofu / Shell / .sops.yaml の静的検証
just apply-tofu         # Incus リソースの適用（ホスト上で doas 実行）
just upgrade-guests     # GitHub main の同一スナップショットから全ゲストを適用
just upgrade-host       # GitHub main からホストを適用
just help               # 全タスク一覧
```

## ドキュメント

- [設計とアーキテクチャ](docs/architecture.md) — SSOT の依存関係、権限・ビルド境界、Incus ACL 設計、IPv6 方針
- [シークレット管理](docs/secrets.md) — SOPS / YubiKey / age 鍵の運用と必須キー一覧
- [導入と運用](docs/operations.md) — 初回導入、低メモリ転送、外部依存状態、手動初期化手順
- [ワークアラウンド一覧](docs/workarounds.md) — 現行の回避策と撤去条件
