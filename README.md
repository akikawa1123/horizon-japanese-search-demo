# 日本語テキスト対応 Azure HorizonDB 検索デモ

Azure HorizonDB を使い、**日本語テキストを対象にハイブリッド検索・Rerank・AI パイプラインを構築**するための SQL クエリ集です。

ベースとなるデモ（Zava Designer Agent）の仕組みを日本語向けに再構成しています。

---

## ファイル構成

```
japanese-search-demo/
├── README.md                          # このファイル
├── 01_extensions_and_settings.sql     # 拡張機能有効化・Azure OpenAI 設定・モデル登録
├── 02_japanese_articles_table.sql     # 日本語サンプルテーブル定義・データ投入
├── 03_pipeline_embed.sql              # AI Pipeline でベクトル埋め込み生成
└── 04_hybrid_search_and_rerank.sql    # ハイブリッド検索・Rerank クエリ集
```

---

## 前提条件

| 項目 | 内容 |
|------|------|
| **Azure HorizonDB** | `azure.extensions = vector,age,azure_ai,pg_fts,pg_diskann` を設定済み |
| **Azure OpenAI** | `text-embedding-3-small` と Chat モデルのデプロイが必要 |
| **psql または VS Code** | PostgreSQL 拡張 (ms-ossdata.vscode-pgsql) で接続 |

---

## セットアップ手順

各 SQL ファイルを **01 → 02 → 03 → 04 の順番**で開き、中身を実行します。

### 1. HorizonDB に接続

- **VS Code (推奨):** PostgreSQL 拡張 (ms-ossdata.vscode-pgsql) で接続プロファイルを作成し、クラスターに接続します。
- **psql:** 以下で接続します。

```bash
psql "host=<クラスター名>.horizondb.azure.com port=5432 dbname=postgres user=<ユーザー名> sslmode=require"
```

### 2. スクリプトを順番に実行

以下のファイルを**この順番で**エディターで開き、全体を選択して実行します。

| 順 | ファイル | 内容 |
|----|---------|------|
| 1 | `01_extensions_and_settings.sql` | 拡張機能有効化・Azure OpenAI 設定・モデル登録 |
| 2 | `02_japanese_articles_table.sql` | 日本語テーブルとサンプルデータ |
| 3 | `03_pipeline_embed.sql` | AI Pipeline でベクトル埋め込み生成 (Azure OpenAI を呼び出します) |

> **VS Code の場合:** ファイルを開いて `Ctrl+A` で全選 → 右クリック「Execute Query」 (または `F5`)。
> ステートメント単位で実行したい場合は、該当クエリを選択してから実行します。

### 3. 検索クエリを実行

`04_hybrid_search_and_rerank.sql` を開き、試したいパターンのクエリを選択して実行します。
各クエリの先頭にある `SET search_path ...` も含めて選択すると確実です。

---

## 各クエリパターンの説明

### PATTERN 1 — ベクトル検索のみ

```sql
SELECT ... FROM ai.search(
    query          => 'ノイズキャンセリングで音楽を楽しみたい',
    source_table   => 'jp_article_embedding_pipeline_output',
    content_column => 'chunk_text',
    search_type    => 'vector',
    top_k          => 5
) ...
```

**特徴:** 意味的に近い文書を取得。「ワイヤレスイヤホン」というキーワードが含まれなくても関連文書が見つかります。

---

### PATTERN 2 — 全文検索のみ (BM25)

```sql
SELECT ... FROM ai.search(
    ...
    search_type => 'fulltext',
    ...
)
```

**特徴:** キーワードの出現頻度と文書内での希少性をスコアリング (BM25)。日本語トークナイザーで形態素解析します。

---

### PATTERN 3 — ハイブリッド検索 ← 通常はこれを使用

```sql
SELECT ... FROM ai.search(
    ...
    search_type => 'hybrid',
    ...
)
```

**特徴:** BM25 (キーワード一致) + DiskANN (セマンティック類似度) の結果を **Reciprocal Rank Fusion (RRF)** で統合。単独の手法より精度が高く、ほとんどのユースケースで推奨です。

**RRF 計算式:**
$$\text{score}(d) = \sum_{i} \frac{1}{k + \text{rank}_i(d)}, \quad k = 60$$

---

### PATTERN 4 — ハイブリッド検索 + カテゴリフィルター

```sql
SELECT ... FROM ai.search(
    ...
    search_type => 'hybrid',
    filter      => 'doc_id IN (SELECT id FROM japanese_articles WHERE category = ''電子機器'')',
    ...
)
```

**特徴:** `filter` パラメーターで検索前に母集団を絞り込み。精度・速度の両方を改善できます。

---

### PATTERN 5 — ハイブリッド検索 + Rerank (azure_ai.rank)

```sql
-- STEP 1: ハイブリッドで候補を多めに取得
WITH hybrid_results AS (
    SELECT ... FROM ai.search(..., top_k => 15) ...
),
-- STEP 2: Cross-Encoder でスコアを付与
reranked AS (
    SELECT ...,
        azure_ai.rank(query, chunk_text, 'default-chat') AS rerank_score
    FROM hybrid_results
)
-- STEP 3: Rerank スコアで最終ソート
SELECT ... FROM reranked ORDER BY rerank_score DESC LIMIT 5;
```

**特徴:** Cross-Encoder (LLM) がクエリと各チャンクの関連度を1対1で直接採点します。最も高精度ですが Azure OpenAI API の呼び出しが発生します。

| 手法 | 精度 | 速度 | API コスト |
|------|------|------|-----------|
| vector のみ | ★★★ | ★★★★★ | Embedding のみ |
| fulltext のみ | ★★★ | ★★★★★ | なし |
| hybrid (RRF) | ★★★★ | ★★★★ | Embedding のみ |
| hybrid + rerank | ★★★★★ | ★★★ | Embedding + Chat |

---

### PATTERN 6 — 複数クエリの RRF アンサンブル

同義語・言い換えクエリの結果を RRF で統合することで、ユーザーがどの言い回しで検索しても拾える検索システムを構築できます。

---

## AI Pipeline の仕組み

```
japanese_articles テーブル
        │
        │ ai.create_pipeline('jp_article_embedding_pipeline', ...)
        ▼
   [STEP 1] ai.chunk()
        │   content カラムを最大 512 トークンに分割
        │   前後 64 トークンのオーバーラップで文脈を保持
        ▼
   [STEP 2] ai.embed()
        │   chunk_text を text-embedding-3-small で 1536次元ベクトルに変換
        │   Azure OpenAI API を呼び出し (batch_size=20 で並列処理)
        ▼
jp_article_embedding_pipeline_output テーブル
   (id, doc_id, chunk_text, chunk_index, embedding)
        │
        ├── BM25 インデックス (idx_jp_chunks_fts) → 全文検索
        └── DiskANN インデックス (idx_jp_chunks_diskann) → ベクトル検索
```

**on_change トリガー:** `japanese_articles` に新しいレコードを INSERT すると自動的にパイプラインが再実行され、埋め込みが生成されます。

---

## 自分のデータで使うには

1. `02_japanese_articles_table.sql` のテーブル定義を自社スキーマに合わせて変更
2. INSERT の代わりに `\COPY` で CSV からデータを投入
3. `03_pipeline_embed.sql` の `source` と `steps` のカラム名を調整
4. `04_hybrid_search_and_rerank.sql` のクエリを自社のユースケースに合わせて変更

```sql
\COPY japanese_articles (title, content, category) 
FROM 'your_data.csv' 
WITH (FORMAT csv, HEADER true, ENCODING 'UTF8');
```

---

## モデルの外部登録

`azure_openai.create_embeddings()` や `azure_ai.rank()` は、Azure OpenAI / Azure AI にデプロイしたモデルを参照します。使用するモデルを事前に登録してください。

### 1. エンドポイントと認証情報の設定 (埋め込みモデル用)

`01_extensions_and_settings.sql` で設定済みです。エンドポイントとキーをご自身のリソースに書き換えます。

```sql
SELECT azure_ai.set_setting('azure_openai.endpoint', '<YOUR_AZURE_OPENAI_ENDPOINT>');
SELECT azure_ai.set_setting('azure_openai.subscription_key', '<YOUR_AZURE_OPENAI_KEY>');
```

`create_embeddings('text-embedding-3-small', ...)` の第1引数には Azure OpenAI の**デプロイ名**を指定します。

### 2. Reranker モデルの登録 (PATTERN 5 を使う場合のみ)

`azure_ai.rank()` は cross-encoder の reranker モデルが必要です。以下のいずれかで有効化します。

**(A) AI Model Management (限定プレビュー) を有効化**

有効化すると `default-reranker` (`Cohere-rerank-v4.0-fast`) が自動プロビジョニングされ、モデル名を省略して呼べます。

**(B) model registry に reranker モデルを手動登録**

```sql
-- reranker モデルをエイリアスとして登録 (例: my-reranker)
SELECT azure_ai.create_model(
    name              => 'my-reranker',
    model_type        => 'reranking',
    model_provider    => 'azure_ai',
    model_deployment  => '<RERANKER_DEPLOYMENT_NAME>',
    endpoint          => '<YOUR_AZURE_AI_ENDPOINT>',
    api_key           => '<YOUR_AZURE_AI_KEY>'
);

-- 登録済みモデルの確認
SELECT * FROM azure_ai.list_models();
```

登録後、`04_hybrid_search_and_rerank.sql` の PATTERN 5 のコメントアウトを解除し、
`azure_ai.rank(..., NULL, 'my-reranker')` のようにエイリアスを指定します。

> 正確なパラメーター名は環境の azure_ai バージョンにより異なる場合があります。
> 詳細: [Semantic reranking with the rank() function](https://learn.microsoft.com/en-us/azure/horizondb/ai/semantic-rank-function)

---

## 関連リソース

- [Azure HorizonDB ドキュメント](https://learn.microsoft.com/azure/postgresql/)
- [pgvector ドキュメント](https://github.com/pgvector/pgvector)
- [pg_fts (BM25) ドキュメント](https://github.com/paradedb/paradedb)
- 本リポジトリの元デモ: [`src/demo-sql/`](../demo-sql/)
