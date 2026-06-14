# 日本語テキスト対応 Azure HorizonDB 検索デモ

Azure HorizonDB を使い、**日本語テキストを対象にハイブリッド検索・Rerank・AI パイプラインを構築**するための SQL クエリ集です。

DiskANN によるベクトル検索、pg_fts (BM25) による日本語全文検索、両者を Reciprocal Rank Fusion (RRF) で統合するハイブリッド検索を、すべて HorizonDB 内の SQL だけで実装します。

---

## ファイル構成

```
horizon-japanese-search-demo/
├── README.md                          # このファイル
├── 01_extensions_and_settings.sql     # 拡張機能有効化・Azure OpenAI 設定
├── 02_japanese_articles_table.sql     # 日本語サンプルテーブル定義・データ投入
├── 03_pipeline_embed.sql              # AI Pipeline でベクトル埋め込み生成
└── 04_hybrid_search_and_rerank.sql    # ハイブリッド検索・Rerank クエリ集
```

---

## 前提条件

| 項目 | 内容 |
|------|------|
| **Azure HorizonDB** | `azure.extensions = vector,age,azure_ai,pg_fts,pg_diskann` を設定済み |
| **Azure OpenAI** | `text-embedding-3-small` のデプロイが必要 (PATTERN 5 の Rerank を使う場合は reranker モデルも) |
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
| 1 | `01_extensions_and_settings.sql` | 拡張機能有効化・Azure OpenAI 設定 |
| 2 | `02_japanese_articles_table.sql` | 日本語テーブルとサンプルデータ |
| 3 | `03_pipeline_embed.sql` | AI Pipeline でベクトル埋め込み生成 (Azure OpenAI を呼び出します) |

> **VS Code の場合:** ファイルを開いて `Ctrl+A` で全選 → 右クリック「Execute Query」 (または `F5`)。
> ステートメント単位で実行したい場合は、該当クエリを選択してから実行します。

### 3. 検索クエリを実行

`04_hybrid_search_and_rerank.sql` を開き、試したいパターンのクエリを選択して実行します。
各クエリは独立した文として書かれているので、パターン単位で選択して実行してください。
先頭の `SET search_path = public, pgfts, "$user";` も一度実行しておくと確実です。

---

## 検索の実装方針

`04_hybrid_search_and_rerank.sql` の各パターンは、専用の検索関数に頼らず、
標準 SQL の CTE でベクトル検索・全文検索・RRF 統合を組み立てています。
使用している主な演算子・関数は次のとおりです。

| 要素 | 記法 | 説明 |
|------|------|------|
| クエリ埋め込み | `azure_openai.create_embeddings('text-embedding-3-small', '...')::vector` | クエリ文をベクトル化 |
| ベクトル距離 | `embedding <=> q_vec` | コサイン距離 (小さいほど類似)。DiskANN インデックスを使用 |
| 全文検索マッチ | `chunk_text operator(pgfts.@@?) '...'::text` | BM25 のキーワードマッチ (WHERE 句、bool を返す) |
| BM25 スコア | `pgfts.fts_score(chunk_text)` | BM25 スコア (大きいほど関連度が高い) |

> `chunk_text` の全文検索インデックスは `analyzer = 'japanese'` で作成しているため、
> 日本語が形態素解析され、文中の単語でもヒットします。

---

## 各クエリパターンの説明

### PATTERN 1 — ベクトル検索のみ (DiskANN + コサイン距離)

```sql
WITH query AS (
    SELECT azure_openai.create_embeddings(
        'text-embedding-3-small',
        'ノイズキャンセリングで音楽を楽しみたい'
    )::vector AS q_vec
)
SELECT a.id, a.title, a.category,
       c.embedding <=> query.q_vec AS distance,
       LEFT(c.chunk_text, 120) AS chunk_preview
FROM jp_article_embedding_pipeline_output c
CROSS JOIN query
JOIN japanese_articles a ON a.id = c.doc_id
ORDER BY c.embedding <=> query.q_vec
LIMIT 5;
```

**特徴:** 意味的に近い文書を取得。「ワイヤレスイヤホン」というキーワードが含まれなくても関連文書が見つかります。

---

### PATTERN 2 — 全文検索のみ (BM25)

```sql
SELECT a.id, a.title, a.category,
       pgfts.fts_score(c.chunk_text) AS bm25_score,
       LEFT(c.chunk_text, 120) AS chunk_preview
FROM jp_article_embedding_pipeline_output c
JOIN japanese_articles a ON a.id = c.doc_id
WHERE c.chunk_text operator(pgfts.@@?) '返品 交換 送料'::text
ORDER BY bm25_score DESC
LIMIT 5;
```

**特徴:** キーワードの出現頻度と文書内での希少性をスコアリング (BM25)。日本語トークナイザー (`analyzer='japanese'`) で形態素解析します。

---

### PATTERN 3 — ハイブリッド検索 (BM25 + DiskANN + RRF) ← 通常はこれを使用

```sql
WITH
query AS (SELECT azure_openai.create_embeddings('text-embedding-3-small', '...')::vector AS q_vec),
bm25 AS (  -- BM25 上位 50 件にランク付け
    SELECT c.doc_id, c.chunk_index,
           ROW_NUMBER() OVER (ORDER BY pgfts.fts_score(c.chunk_text) DESC) AS bm25_rank
    FROM jp_article_embedding_pipeline_output c
    WHERE c.chunk_text operator(pgfts.@@?) '...'::text
    ORDER BY pgfts.fts_score(c.chunk_text) DESC LIMIT 50
),
vec AS (   -- ベクトル上位 50 件にランク付け
    SELECT c.doc_id, c.chunk_index,
           ROW_NUMBER() OVER (ORDER BY c.embedding <=> query.q_vec) AS vec_rank
    FROM jp_article_embedding_pipeline_output c, query
    ORDER BY c.embedding <=> query.q_vec LIMIT 50
),
candidates AS (SELECT doc_id, chunk_index FROM bm25 UNION SELECT doc_id, chunk_index FROM vec)
SELECT a.id, a.title, a.category,
       (1.0 / (60 + COALESCE(b.bm25_rank, 1000))) +
       (1.0 / (60 + COALESCE(v.vec_rank,  1000))) AS rrf_score
FROM candidates ca
JOIN jp_article_embedding_pipeline_output c USING (doc_id, chunk_index)
JOIN japanese_articles a ON a.id = ca.doc_id
LEFT JOIN bm25 b USING (doc_id, chunk_index)
LEFT JOIN vec  v USING (doc_id, chunk_index)
ORDER BY rrf_score DESC LIMIT 10;
```

**特徴:** BM25 (キーワード一致) と DiskANN (セマンティック類似度) の結果を **Reciprocal Rank Fusion (RRF)** で統合。クエリ埋め込みは一度だけ生成して CTE で再利用します。単独の手法より精度が高く、ほとんどのユースケースで推奨です。

**RRF 計算式:**
$$\text{score}(d) = \sum_{i} \frac{1}{k + \text{rank}_i(d)}, \quad k = 60$$

ランクが付かなかった側は `COALESCE(..., 1000)` で大きい順位として扱います。

---

### PATTERN 4 — ハイブリッド検索 + カテゴリフィルター

PATTERN 3 の BM25・ベクトル各 CTE の `WHERE` 句に、元テーブルのカテゴリ条件を追加して母集団を絞り込みます。

```sql
... WHERE c.chunk_text operator(pgfts.@@?) '...'::text
      AND c.doc_id IN (SELECT id FROM japanese_articles WHERE category = '電子機器')
...
... WHERE c.doc_id IN (SELECT id FROM japanese_articles WHERE category = '電子機器')
```

**特徴:** 検索前にカテゴリで絞り込むことで、精度・速度の両方を改善できます。

---

### PATTERN 5 — ハイブリッド検索 + Rerank (azure_ai.rank)

```sql
-- STEP 1: RRF で上位 20 件を候補として取得 (hybrid_top20 CTE)
-- STEP 2: azure_ai.rank() (Cross-Encoder) でまとめて採点
reranked AS (
    SELECT * FROM azure_ai.rank(
        'お手入れが簡単な家電製品',
        ARRAY(SELECT chunk_text FROM hybrid_top20),                              -- document_contents
        ARRAY(SELECT doc_id::text || '-' || chunk_index::text FROM hybrid_top20) -- document_ids
    )
)
-- STEP 3: rank 昇順 (1 が最良) で最終ソート
```

`azure_ai.rank()` は **クエリ文字列・チャンク本文の配列・ID の配列**を受け取り、`id` / `rank` / `score` を返す集合関数として呼び出します。ID は `doc_id-chunk_index` の複合キーで一意化します。

**特徴:** Cross-Encoder がクエリと各チャンクの関連度を直接採点します。最も高精度ですが外部 API の呼び出しが発生します。reranker モデルが必要なため、`04` では既定でコメントアウトしています (RRF だけでも実用的です)。

| 手法 | 精度 | 速度 | API コスト |
|------|------|------|-----------|
| vector のみ | ★★★ | ★★★★★ | Embedding のみ |
| fulltext のみ | ★★★ | ★★★★★ | なし |
| hybrid (RRF) | ★★★★ | ★★★★ | Embedding のみ |
| hybrid + rerank | ★★★★★ | ★★★ | Embedding + Rerank |

---

### PATTERN 6 — 複数クエリの RRF アンサンブル

「商品を返品したい」「不良品の交換手続き」のように、同義・言い換えの複数クエリそれぞれでベクトル検索し、各結果のランクを RRF で統合します。ユーザーがどの言い回しで検索しても拾える検索システムを構築できます。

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
        │   (Azure OpenAI API を呼び出し)
        ▼
jp_article_embedding_pipeline_output テーブル
   (doc_id, chunk_index, chunk_text, embedding, metadata)
        │
        ├── BM25 インデックス   (idx_jp_chunks_fts,     analyzer='japanese') → 全文検索
        └── DiskANN インデックス (idx_jp_chunks_diskann, vector_cosine_ops)  → ベクトル検索
```

### シンクテーブルの構成

| カラム | 型 | 内容 |
|--------|----|------|
| `doc_id` | INT | 元テーブル `japanese_articles.id` に対応 |
| `chunk_index` | INT | チャンク番号 (本デモは各記事が短いため 0) |
| `chunk_text` | TEXT | チャンク後のテキスト |
| `embedding` | vector(1536) | 埋め込みベクトル |
| `metadata` | JSONB | メタデータ (任意) |

### トリガーと実行 (manual 運用)

パイプラインは `trigger => 'manual'` で作成しています。データ投入後に **`TRUNCATE` + `ai.backfill()`** で全件を 1 つの run でまとめて処理します。

```sql
TRUNCATE jp_article_embedding_pipeline_output;
SELECT ai.backfill('jp_article_embedding_pipeline');
```

> **なぜ manual + backfill なのか:** `doc_id` は run 内の連番として振られます。`on_change` で 1 件ずつ別 run として処理すると run ごとに `doc_id` が 1 から振り直され、ソース `id` と一致しなくなります。全件を 1 run で処理すれば `doc_id` 1..N がソース `id` と一致し、検索 SQL の `JOIN ... ON a.id = c.doc_id` が正しく動作します。
>
> 新しい記事を追加したときも、`TRUNCATE` + `ai.backfill()` で全件を再処理してください (`03_pipeline_embed.sql` の STEP 7 参照)。

> **補足 (件数確認):** `COUNT(*)` は fts インデックスの index-only scan が選ばれると 0 を返すことがあります。実件数は `COUNT(doc_id)` で確認してください。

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

## モデルの設定

`azure_openai.create_embeddings()` や `azure_ai.rank()` は、Azure OpenAI / Azure AI にデプロイしたモデルを参照します。使用するモデルを事前に設定してください。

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
`azure_ai.rank(..., NULL, '<reranker-model-alias>')` のようにエイリアスを指定します。

> 正確なパラメーター名は環境の azure_ai バージョンにより異なる場合があります。
> 詳細: [Semantic reranking with the rank() function](https://learn.microsoft.com/en-us/azure/horizondb/ai/semantic-rank-function)

---

## 関連リソース

- [Azure HorizonDB ドキュメント](https://learn.microsoft.com/en-us/azure/horizondb/)
- [AI パイプライン (HorizonDB)](https://learn.microsoft.com/en-us/azure/horizondb/ai/ai-pipelines)
- [ハイブリッド検索 (HorizonDB)](https://learn.microsoft.com/en-us/azure/horizondb/ai/hybrid-search)
- [全文検索 pg_textsearch (HorizonDB)](https://learn.microsoft.com/en-us/azure/horizondb/ai/full-text-search)
- [pgvector ドキュメント](https://github.com/pgvector/pgvector)
