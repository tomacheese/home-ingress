# home-ingress

自宅の各マシンのサービスを、外出先のブラウザから認証付きで開けるようにするための cloudflared + Caddy のスタックです。各マシンに同じ Compose を置き、違うのは自マシンの名前だけです。

この README では、ドメインに `example.com`、マシン名に `machine1`・`machine2` のような仮の名前を使います。

## 構成の考え方

経路は 2 本あります。

- 外から：ブラウザ → Cloudflare エッジ（TLS 終端と認証）→ Cloudflare Tunnel → どれかのマシンの cloudflared → そのマシンの Caddy → 自マシンの Traefik、または他マシンの受け口 → サービス
- 家の中から：端末 → DNS（`{マシン}` と `*.{マシン}` が LAN の IP を指す）→ そのマシンの Traefik → サービス。Cloudflare のエッジは通りません

このリポジトリが担うのは、外からの経路のうち、各マシンの cloudflared と Caddy です。Cloudflare 側の設定（トンネル、認証、DNS）と、Traefik は含みません。

### 名前の規則

| 種類 | 形 | 例 |
|---|---|---|
| 外側の名前 | `{サービス}-{マシン}.example.com`（1 階層） | `app-machine1.example.com` |
| 内側の名前 | `{サービス}.{マシン}.example.com`（2 階層） | `app.machine1.example.com` |
| マシン自体の名前 | `{マシン}.example.com` | `machine1.example.com` |

マシン名にハイフンは含めません。Caddy は受けた名前を次の順序で解釈します。

1. その名前に CNAME レコードがあれば、旧名のエイリアスとして、CNAME の行き先（新しい外側の名前）を使う
2. 行き先（または CNAME が無い名前そのもの）を、最後のハイフンで「サービス」と「マシン」に分ける

この順序のため、ハイフンを含む旧名（例：`old-name.example.com` を `app-machine1.example.com` へ向ける CNAME）が、マシン名と誤って解釈されることはありません。

### 中継

- 自マシン宛て：自機の Traefik の `web-internal` へ http で渡します。Host は内側の名前に書き換えます
- 他マシン宛て：`{マシン}.example.com` を DNS で引き、解決した IP が RFC1918 の範囲（`10/8`、`172.16/12`、`192.168/16`）にあるものだけへ、https で中継します。範囲の外（Cloudflare のプロキシの IP など）しか返らない名前、存在しないマシン名は、中継せずに 503 を返します。SNI と Host は内側の名前です

解釈できない名前（ドメイン直下の 1 ラベルでない、ハイフンが無い、など）は 404 です。

### TLS の区間

| 区間 | 方式 |
|---|---|
| ブラウザ ⇔ Cloudflare エッジ | TLS（エッジが終端） |
| エッジ ⇔ cloudflared | トンネルの暗号化接続 |
| cloudflared → Caddy、Caddy → 自機 Traefik | http（同一マシン内だけ） |
| Caddy → 他機の受け口 | TLS（相手が `*.{マシン}.example.com` の証明書で終端） |

LAN をまたぐ区間は必ず TLS です。証明書を持つのは Cloudflare エッジと各マシンの Traefik だけで、Caddy と cloudflared は持ちません。

## コンテナ

| コンテナ | 役割 | イメージ |
|---|---|---|
| `cloudflared` | トンネルのコネクタ。起動ラッパーが Caddy の疎通を見て、届かなくなったら cloudflared を止める | `ghcr.io/tomacheese/home-ingress-cloudflared` |
| `caddy` | 名前の解釈と振り分け。自作モジュール入り | `ghcr.io/tomacheese/home-ingress-caddy` |
| `ip-updater` | 自宅の公開 IPv4 を Zero Trust の IP リストの自分の出口の枠へ反映する（出口ごとに 1 台） | `ghcr.io/tomacheese/home-ingress-ip-updater` |

すべて Watchtower（`nicholas-fedor/watchtower`）の対象ラベル（`com.centurylinklabs.watchtower.enable=true`）を付けています。イメージは GitHub Actions が毎週作り直し、Caddy 本体と cloudflared の更新を取り込みます。

cloudflared のイメージは、公式イメージのバイナリを alpine にコピーしたものです。公式イメージにはシェルが無く、起動ラッパーを動かせないためです。

## 使い方

### 前提

- Docker と Docker Compose
- Traefik が同じマシンで動いていて、次を満たしていること
  - Caddy 専用のエントリポイント `web-internal` があり、ホストへポートを公開していない
  - エントリポイント側で TLS を有効にし（`http.tls`）、ルーター側には `tls` のラベルを付けない
  - Caddy と共有する外部ネットワーク `ingress` に参加している
- Cloudflare 側で、トンネルの作成、トンネルの ingress（`*.example.com` → `http://caddy:80`）、ワイルドカードの CNAME、アクセス制御が済んでいること

### 置き方

```sh
docker network create ingress   # 無ければ
git clone https://github.com/tomacheese/home-ingress.git
cd home-ingress
cp .env.example .env            # 値を埋める
docker compose up -d
```

### 環境変数（`.env`）

| 変数 | 必須 | 説明 |
|---|---|---|
| `MACHINE_NAME` | はい | このマシンの名前（ハイフンを含めない） |
| `INGRESS_DOMAIN` | はい | 管理するドメイン |
| `TRAEFIK_UPSTREAM` | はい | 自機の Traefik の `web-internal`（`ingress` ネットワーク内の `名前:ポート`） |
| `TUNNEL_TOKEN` | はい | Cloudflare Tunnel のトークン（全マシン共通） |
| `CADDY_HEALTH_URL` | いいえ | ラッパーが疎通を確認する URL。既定は `http://caddy:8081/` |
| `COMPOSE_PROFILES` | いいえ | IP 更新を置くマシンだけ `ip-updater` |
| `EGRESS_ID` | IP 更新のみ | このマシンの出口の種類。`pppoe` または `ipoe` |
| `CF_API_TOKEN` | IP 更新のみ | API トークン。権限は Zero Trust の Write だけにし、DNS の編集権限は付けない |
| `CF_ACCOUNT_ID` | IP 更新のみ | Cloudflare のアカウント ID |
| `LIST_NAME` | いいえ | 更新する IP リスト名。既定は `home_ip` |
| `INTERVAL_SECONDS` | いいえ | 更新の間隔（秒）。既定は 300 |

トンネルのトークンは全マシンで共有です。漏れた疑いがあるときは、トンネルを作り直して全マシンのトークンを入れ替えてください。`.env` は `.gitignore` 済みで、リポジトリには入れません。

### IP リストの枠

自宅の出口は PPPoE と IPoE に分かれていて、公開 IPv4 が別です。IP リスト（`LIST_NAME`）には、出口ごとに 1 件ずつ `/32` で持たせます。アイテムのコメントで枠を決めます。

| 出口 | `EGRESS_ID` | コメント |
|---|---|---|
| PPPoE（サーバー帯） | `pppoe` | `egress:pppoe` |
| IPoE（個人の端末） | `ipoe` | `egress:ipoe` |

- `ip-updater` は、自分の `EGRESS_ID` の枠だけを更新します。相手の枠と、どちらの枠でもないアイテムには触りません
- 自分の枠が無いときは、検出した値と同じ値の無コメントのアイテムにコメントを付けて引き継ぎます。無ければ追加します
- 引き継げなかった古い無コメントのアイテムは残ります。不要なら手で消してください
- 配置は、PPPoE の出口のマシンに `EGRESS_ID=pppoe`、IPoE の出口のマシンに `EGRESS_ID=ipoe` を入れ、どちらも `COMPOSE_PROFILES=ip-updater` にします

### サービスの追加

サービス側のコンテナに、内側の名前の Host ルールと、エントリポイント（`websecure` と `web-internal`）の Traefik ラベルを付けるだけです。Caddy と Cloudflare 側は触りません。旧名を残したいときは、DNS に旧名の CNAME（行き先は外側の名前）を 1 件足します。

## 障害時の動き

- Caddy だけが壊れたとき：ラッパーが cloudflared を止め、そのマシンのコネクタがトンネルから外れます。Caddy に届くようになれば、cloudflared を起動し直します
- IP 更新に失敗したとき：リストは前回の値のまま残り、次の回に再試行します。公開 IPv4 の検出が 2 か所で一致しない回は、書き換えません
- 検出した値を別の枠（または別のコメント付きアイテム）が持っているとき：リストは書き換えず、`error: ... is already held by another entry` をログに出します。リストを見て直してください
- どのコネクタに着地するかは Cloudflare 側が決めます。Caddy のアクセスログ（標準出力の JSON）で、着地したコネクタを確認できます

## トラブルシュートの入口

```sh
docker compose logs caddy          # アクセスログ（JSON）
docker compose logs cloudflared    # ラッパーの状態の遷移（疎通の断・復旧）と cloudflared のログ
docker compose logs ip-updater     # 更新・失敗の 1 行ログ
```

## Caddy モジュール（`caddy/`）

| モジュール | 役割 |
|---|---|
| `http.handlers.ingress_alias` | 受けた名前の CNAME を正引きしてエイリアスの行き先を求め、マシン名とサービス名を変数 `ingress.machine`・`ingress.service`・`ingress.inner` に設定する |
| `http.reverse_proxy.upstreams.ingress_lan` | dynamic upstreams。`{マシン}.{ドメイン}` を解決し、RFC1918 の範囲の IP だけを返す |

どちらも結果をキャッシュします。開発とテストは次のとおりです。

```sh
cd caddy && go vet ./... && go test ./... -race
sh cloudflared/test.sh
sh ip-updater/test.sh
sh test/e2e/run.sh   # ダミー DNS を使った結合確認（Docker が必要）
```
