# home-ingress

自宅の各マシンのサービスを、外出先のブラウザから認証付きで開けるようにするための cloudflared + Caddy のスタックです。各マシンに同じ Compose を置きます。

この README では、ドメインに `example.com`、マシン名に `machine1`・`machine2` のような仮の名前を使います。

## 構成の考え方

経路は 2 本あります。

- 外から：ブラウザ → Cloudflare エッジ（TLS 終端と認証）→ Cloudflare Tunnel → どれかのマシンの cloudflared → そのマシンの Caddy → 宛先のマシンの Traefik（自マシン・他マシンとも同じ中継）→ サービス
- 家の中から：端末 → DNS（`{マシン}` と `*.{マシン}` が LAN の IP を指す）→ そのマシンの Traefik → サービス。Cloudflare のエッジは通りません

このリポジトリが担うのは、外からの経路のうち、各マシンの cloudflared と Caddy です。Cloudflare 側の設定（トンネル、認証、DNS）と、Traefik は含みません。

### 名前の規則

| 種類 | 形 | 例 |
|---|---|---|
| 外側の名前 | `{サービス}-{マシン}.example.com`（1 階層） | `app-machine1.example.com` |
| 内側の名前 | `{サービス}.{マシン}.example.com`（2 階層） | `app.machine1.example.com` |
| マシン自体の名前 | `{マシン}.example.com` | `machine1.example.com` |

マシン名にハイフンは含めません。Caddy は受けた名前を次の順序で解釈します。

1. 環境変数 `HOST_OVERRIDES` に `外側の名前=内側の名前` の対応があれば、通常の解釈をせず、その内側の名前へ中継する。SNI と Host も内側の名前になる。CNAME は引かない
2. その名前に CNAME レコードがあれば、旧名のエイリアスとして、CNAME の行き先（新しい外側の名前）を使う
3. 行き先（または CNAME が無い名前そのもの）を、最後のハイフンで「サービス」と「マシン」に分ける

この順序のため、ハイフンを含む旧名（例：`old-name.example.com` を `app-machine1.example.com` へ向ける CNAME）が、マシン名と誤って解釈されることはありません。

### 名前の対応付け（`HOST_OVERRIDES`）

規則に従わない外側の名前を、特定の内側の名前へ対応付けられます。`.env` の `HOST_OVERRIDES` に、`外側の名前=内側の名前` をカンマで並べます（空白は入れません。全マシン共通の値にします）。

```sh
HOST_OVERRIDES=legacy.example.com=machine1.example.com,odd-name.example.com=app.machine2.example.com
```

- 外側の名前は `{ラベル}.example.com`（1 階層）です
- 内側の名前は `{マシン}.example.com` または `{サービス}.{マシン}.example.com` です。中継先の解決と、RFC1918 の範囲かどうかの判定は、通常の経路と同じです
- 空なら、通常の解釈だけです。同じ外側の名前を 2 回書く、形が違う、ドメインの外の名前を書くと、Caddy は起動に失敗します
- `HOST_OVERRIDES` は新しいイメージが必要です。先にイメージを更新し、次に `Caddyfile` と `compose.yaml` を更新してください。順序が逆だと、Caddy が未知のサブディレクティブで起動に失敗します
- 具体的な値は配置の段階で各マシンの `.env` に入れ、リポジトリには書きません

### 中継

自マシン宛ても他マシン宛ても、`{マシン}.example.com` を DNS で引き、解決した IP が RFC1918 の範囲（`10/8`、`172.16/12`、`192.168/16`）にあるものだけへ、https で中継します。範囲の外（Cloudflare のプロキシの IP など）しか返らない名前、存在しないマシン名は、中継せずに 503 を返します。SNI と Host は内側の名前です。内側の名前で開けるサービスは、サービス側に追加の設定をしなくても、外側の名前で開けます

解釈できない名前（ドメイン直下の 1 ラベルでない、ハイフンが無い、など）は 404 です。

### TLS の区間

| 区間 | 方式 |
|---|---|
| ブラウザ ⇔ Cloudflare エッジ | TLS（エッジが終端） |
| エッジ ⇔ cloudflared | トンネルの暗号化接続 |
| cloudflared → Caddy | http（同一マシン内だけ） |
| Caddy → Traefik（自機・他機とも） | TLS（相手が `*.{マシン}.example.com` の証明書で終端） |

Caddy から先の区間は必ず TLS です。証明書を持つのは Cloudflare エッジと各マシンの Traefik だけで、Caddy と cloudflared は持ちません。

## コンテナ

| コンテナ | 役割 | イメージ |
|---|---|---|
| `cloudflared` | トンネルのコネクタ。起動ラッパーが Caddy の疎通を見て、届かなくなったら cloudflared を止める | `ghcr.io/tomacheese/home-ingress-cloudflared` |
| `caddy` | 名前の解釈と振り分け。自作モジュール入り | `ghcr.io/tomacheese/home-ingress-caddy` |
| `ip-updater` | 自宅の公開 IPv4 を Zero Trust の IP リストの自分の出口の枠へ反映する（出口ごとに 1 台）。有効にした 1 台は、公開 IPv6 の /64 も専用の枠へ反映する | `ghcr.io/tomacheese/home-ingress-ip-updater` |
| `launcher-updater` | Cloudflare Access の App Launcher のブックマークを、トンネルの ingress ホスト名と各マシンの Traefik のルーターから同期する（有効にする 1 台だけ） | `ghcr.io/tomacheese/home-ingress-launcher-updater` |

すべて Watchtower（`nicholas-fedor/watchtower`）の対象ラベル（`com.centurylinklabs.watchtower.enable=true`）を付けています。イメージは GitHub Actions が毎週作り直し、Caddy 本体と cloudflared の更新を取り込みます。

cloudflared のイメージは、公式イメージのバイナリを alpine にコピーしたものです。公式イメージにはシェルが無く、起動ラッパーを動かせないためです。

## 使い方

### 前提

- Docker と Docker Compose
- Traefik が各マシンで動いていて、`websecure` をマシンの LAN の IP の 443 で受け、`*.{マシン}.example.com` の証明書で応答すること。Caddy のコンテナから、自マシンの LAN の IP の 443 へ届くこと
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
| `INGRESS_DOMAIN` | はい | 管理するドメイン |
| `TUNNEL_TOKEN` | はい | Cloudflare Tunnel のトークン（全マシン共通） |
| `CADDY_HEALTH_URL` | いいえ | ラッパーが疎通を確認する URL。既定は `http://caddy:8081/` |
| `HOST_OVERRIDES` | いいえ | 外側の名前から内側の名前への対応付け（`外側=内側` をカンマ区切り）。既定は空 |
| `COMPOSE_PROFILES` | いいえ | IP 更新を置くマシンだけ `ip-updater`、ブックマーク同期を置く 1 台だけ `launcher-updater`（両方なら `ip-updater,launcher-updater`） |
| `EGRESS_ID` | IP 更新のみ | このマシンの出口の種類。`pppoe` または `ipoe` |
| `IPV6_ENABLED` | いいえ | `1` のとき、公開 IPv6 の /64 も IP リストの `egress:ipv6` の枠へ反映する。全体で 1 台だけ有効にする。既定は無効 |
| `CF_API_TOKEN` | IP 更新のみ | API トークン。権限は Zero Trust の Write だけにし、DNS の編集権限は付けない |
| `CF_ACCOUNT_ID` | IP 更新・ブックマーク同期 | Cloudflare のアカウント ID |
| `LIST_NAME` | いいえ | 更新する IP リスト名。既定は `home_ip` |
| `INTERVAL_SECONDS` | いいえ | 更新の間隔（秒）。既定は 300 |
| `LAUNCHER_CF_API_TOKEN` | ブックマーク同期のみ | Access のアプリの編集と、Cloudflare Tunnel の読み取りの権限を持つ API トークン。`CF_API_TOKEN` とは別にする |
| `LAUNCHER_MACHINES` | いいえ | ブックマークの元データにする Traefik のマシン名（空白区切り）。既定は `tomapi nuts orange pine recpi` |
| `LAUNCHER_INTERVAL_SECONDS` | いいえ | ブックマーク同期の間隔（秒）。既定は 600 |

### App Launcher のブックマーク同期

`launcher-updater` は、次の 2 つの和集合を、Cloudflare Access の App Launcher のブックマークに同期します。

- 全トンネルの ingress ホスト名（ブックマークの名前はトンネル名）
- `LAUNCHER_MACHINES` の各マシンの Traefik（`https://traefik.{マシン}.{ドメイン}/api/http/routers`）のルーターの `Host` から作る外側の名前 `{サービス}-{マシン}.{ドメイン}`（ブックマークの名前は `{サービス}-{マシン}`）。内側の名前 `{サービス}.{マシン}.{ドメイン}` だけを対象にし、`{マシン}.{ドメイン}` 自体のようにサービス部分が無い名前、`HostRegexp` は対象外です

削除は、どちらの集合にも無いブックマークだけです。トンネル一覧、既存ブックマーク一覧、いずれかの Traefik の取得に失敗した回は、何も削除しません（既存ブックマーク一覧の取得に失敗した回は、作成もしません）。

次の点に注意してください。

- 置くのは 1 台だけです。複数台で動かすと、作成が競合します
- トンネルの ingress ホスト名だけを正とする従来のスクリプトを同時に動かさないでください。Traefik 由来のブックマークを「トンネルに無い」として消し、作成と削除を繰り返します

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

IPv6 で接続する端末は、送信元が IPv6 のプレフィックスになるため、IPv4 の枠では判定に当たりません。そのため、`IPV6_ENABLED=1` を入れたマシンの `ip-updater` は、次の枠も更新します。

| 対象 | コメント | 値の例 |
|---|---|---|
| 公開 IPv6 の上位 64 ビット | `egress:ipv6` | `2001:db8:1:2::/64` |

- `EGRESS_ID` とは無関係です。PPPoE と IPoE のどちらのマシンでも有効にできますが、有効にするのは全体で 1 台だけです。複数台で有効にすると、検出するプレフィックスが違えば、枠を交互に書き換えます
- 検出は IPv6 経由で、Cloudflare の trace と ipify の 2 か所が一致したときだけ採用します。グローバルユニキャスト（`2000::/3`）以外（ULA、リンクローカルなど）は対象にしません
- `ip-updater` は、ホストのグローバル IPv6 を検出するため、ホストのネットワーク（`network_mode: host`）で動きます。Docker の既定のブリッジのコンテナは IPv6 の出口を持たないためです。ホストにグローバル IPv6 が無いときは、`skip: could not detect a consistent public IPv6 prefix` をログに出し、IPv4 の更新だけを続けます
- 止めるときは `IPV6_ENABLED` を外します。リストに残った `egress:ipv6` のアイテムは手で消してください

### サービスの追加

サービス側のコンテナに、内側の名前の Host ルールと、エントリポイント（`websecure`）の Traefik ラベルを付けるだけです。Caddy と Cloudflare 側は触りません。旧名を残したいときは、DNS に旧名の CNAME（行き先は外側の名前）を 1 件足します。

## 障害時の動き

- Caddy だけが壊れたとき：ラッパーが cloudflared を止め、そのマシンのコネクタがトンネルから外れます。Caddy に届くようになれば、cloudflared を起動し直します
- IP 更新に失敗したとき：リストは前回の値のまま残り、次の回に再試行します。公開 IPv4（`IPV6_ENABLED=1` のときは公開 IPv6 も）の検出が 2 か所で一致しない回は、その枠を書き換えません。IPv4 と IPv6 は別々に更新し、片方の失敗がもう片方を止めません
- 検出した値を別の枠（または別のコメント付きアイテム）が持っているとき：リストは書き換えず、`error: ... is already held by another entry` をログに出します。リストを見て直してください
- ブックマーク同期で、取得の一部に失敗したとき：その回は削除せず、取得できた分だけ作成します。次の回に再試行します
- どのコネクタに着地するかは Cloudflare 側が決めます。Caddy のアクセスログ（標準出力の JSON）で、着地したコネクタを確認できます

## トラブルシュートの入口

```sh
docker compose logs caddy          # アクセスログ（JSON）
docker compose logs cloudflared    # ラッパーの状態の遷移（疎通の断・復旧）と cloudflared のログ
docker compose logs ip-updater     # 更新・失敗の 1 行ログ
docker compose logs launcher-updater  # 作成・削除・失敗の 1 行ログと、回ごとの要約
```

## Caddy モジュール（`caddy/`）

| モジュール | 役割 |
|---|---|
| `http.handlers.ingress_alias` | 受けた名前の CNAME を正引きしてエイリアスの行き先を求め、マシン名とサービス名を変数 `ingress.machine`・`ingress.service`・`ingress.inner` に設定する。`overrides`（`HOST_OVERRIDES`）に対応がある名前は、CNAME を引かずに対応先の内側の名前へ向ける |
| `http.reverse_proxy.upstreams.ingress_lan` | dynamic upstreams。`{マシン}.{ドメイン}` を解決し、RFC1918 の範囲の IP だけを返す |

どちらも結果をキャッシュします。開発とテストは次のとおりです。

```sh
cd caddy && go vet ./... && go test ./... -race
sh cloudflared/test.sh
sh ip-updater/test.sh
sh launcher-updater/test.sh
sh test/e2e/run.sh   # ダミー DNS を使った結合確認（Docker が必要）
```
