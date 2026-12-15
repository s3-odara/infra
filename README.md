# infra

NixOS ホスト上に Incus コンテナを配置し、ホスト・ゲスト双方の NixOS 構成と周辺リソースを管理するリポジトリ。

## ディレクトリ構成

```text
topology.json         ネットワーク・ホスト・ゲスト配置の定義
non-public-ipv4.json  外部通信から除外する非公開 IPv4 レンジ（Nix / OpenTofu 共通）
hosts/                ホスト固有の NixOS 構成・カーネル設定
guests/               ゲストごとの NixOS 構成
modules/              ホスト・ゲスト共通および機能別モジュール
packages/             カスタムパッケージ（pkgs.infra.* として提供）
tofu/                 Incus リソース（network / profile / instance / ACL / forward / storage）
cloudflare/           R2 バケット設定（公開無効化・Bucket Lock・Lifecycle）
github/               GitHub リポジトリ設定・ルールセット・環境
secrets/              SOPS 暗号文（ホスト・ゲスト・GitHub App）
scripts/              just や CI から呼ぶ補助スクリプト
```

## よく使うコマンド

```bash
just check              # Nix / OpenTofu / Shell / .sops.yaml の静的チェック
just apply-tofu         # Incus リソースの適用（ホスト上で doas 実行）
just upgrade-guests     # GitHub main の同一コミットから全ゲストを適用
just upgrade-host       # GitHub main からホストを適用
just help               # タスク一覧
```

## ドキュメント

- [アーキテクチャ](docs/architecture.md): 定義ファイル間の依存関係、権限・ビルド境界、Incus ACL、IPv6 方針
- [シークレット管理](docs/secrets.md): SOPS / YubiKey / age 鍵の運用と必須キー一覧
- [導入と運用](docs/operations.md): 初回導入、管理端末からの直接転送、外部依存状態、手動初期化手順
- [ワークアラウンド一覧](docs/workarounds.md): 現行の回避策と撤去条件
