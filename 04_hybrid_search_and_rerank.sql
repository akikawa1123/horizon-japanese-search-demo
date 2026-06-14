-- =============================================================================
-- 04_hybrid_search_and_rerank.sql
-- ハイブリッド検索 (BM25 + DiskANN + RRF) および Rerank クエリ集
-- 実行順: 03_pipeline_embed.sql の後に実行してください
--
-- 公式ドキュメント:
--   https://learn.microsoft.com/en-us/azure/horizondb/ai/hybrid-search
--
-- 検索パターン:
--   PATTERN 1: ベクトル検索のみ (DiskANN + コサイン距離)
--   PATTERN 2: 全文検索のみ (BM25)
--   PATTERN 3: ハイブリッド検索 (BM25 + DiskANN + RRF) ← 推奨
--   PATTERN 4: ハイブリッド検索 + カテゴリフィルター
--   PATTERN 5: ハイブリッド検索 + azure_ai.rank() による Rerank
--   PATTERN 6: 複数クエリ RRF アンサンブル
--
-- 演算子 / 関数 (pg_fts):
--   <=>                    コサイン距離 (小さいほど類似)
--   @@?                    BM25 全文検索マッチ (WHERE 句で使用、bool を返す)
--   pgfts.fts_score(col)   BM25 スコア (大きいほど関連度が高い)
--
-- 例: WHERE chunk_text @@? 'クエリ'  +  ORDER BY fts_score(chunk_text) DESC
-- 注: @@? のインデックスは analyzer = 'japanese' で作成されている必要があります。
-- =============================================================================

SET search_path = public, pgfts, "$user";

-- =============================================================================
-- PATTERN 1: ベクトル検索のみ (DiskANN + コサイン距離)
-- 意味的に近いチャンクを取得。キーワードが一致しなくても関連文書を発見できます。
-- <=> はコサイン距離 (小さいほど類似度が高い)
-- =============================================================================

WITH query AS (
    SELECT azure_openai.create_embeddings(
        'text-embedding-3-small',
        'ノイズキャンセリングで音楽を楽しみたい'   -- ← クエリを変えて試してください
    )::vector AS q_vec
)
SELECT
    a.id,
    a.title,
    a.category,
    c.embedding <=> query.q_vec AS distance,
    LEFT(c.chunk_text, 120)     AS chunk_preview
FROM jp_article_embedding_pipeline_output c
CROSS JOIN query
JOIN japanese_articles a ON a.id = c.doc_id
ORDER BY c.embedding <=> query.q_vec
LIMIT 5;


-- =============================================================================
-- PATTERN 2: 全文検索のみ (BM25)
-- @@? でキーワードマッチし、fts_score で BM25 スコア (大きいほど関連度が高い) により並べ替えます。
-- =============================================================================

SELECT
    a.id,
    a.title,
    a.category,
    pgfts.fts_score(c.chunk_text)   AS bm25_score,
    LEFT(c.chunk_text, 120)         AS chunk_preview
FROM jp_article_embedding_pipeline_output c
JOIN japanese_articles a ON a.id = c.doc_id
WHERE c.chunk_text operator(pgfts.@@?) '未使用 返品'::text   -- ← キーワードを変えて試してください
ORDER BY bm25_score DESC
LIMIT 5;


-- =============================================================================
-- PATTERN 3: ハイブリッド検索 (BM25 + DiskANN + RRF)  ← 推奨
-- BM25とベクトル検索の結果を Reciprocal Rank Fusion (RRF) で統合します。
-- クエリ埋め込みは一度だけ生成し CTE で再利用します。
-- =============================================================================

WITH
query AS (
    SELECT azure_openai.create_embeddings(
        'text-embedding-3-small',
        'リビングに置けるおしゃれな家具'
    )::vector AS q_vec
),
-- BM25 上位 50 件を取得してランク付け (fts_score が大きいほど上位)
bm25 AS (
    SELECT
        c.doc_id, c.chunk_index,
        ROW_NUMBER() OVER (ORDER BY pgfts.fts_score(c.chunk_text) DESC) AS bm25_rank
    FROM jp_article_embedding_pipeline_output c
    WHERE c.chunk_text operator(pgfts.@@?) 'リビングに置けるおしゃれな家具'::text
    ORDER BY pgfts.fts_score(c.chunk_text) DESC
    LIMIT 50
),
-- ベクトル上位 50 件を取得してランク付け
vec AS (
    SELECT
        c.doc_id, c.chunk_index,
        ROW_NUMBER() OVER (ORDER BY c.embedding <=> query.q_vec) AS vec_rank
    FROM jp_article_embedding_pipeline_output c, query
    ORDER BY c.embedding <=> query.q_vec
    LIMIT 50
),
-- どちらかに出現した全チャンクをまとめる
candidates AS (
    SELECT doc_id, chunk_index FROM bm25
    UNION
    SELECT doc_id, chunk_index FROM vec
)
SELECT
    a.id,
    a.title,
    a.category,
    -- RRF スコア: 1/(60 + rank_bm25) + 1/(60 + rank_vec)
    (1.0 / (60 + COALESCE(b.bm25_rank, 1000))) +
    (1.0 / (60 + COALESCE(v.vec_rank,  1000))) AS rrf_score,
    LEFT(c.chunk_text, 120)                    AS chunk_preview
FROM candidates ca
JOIN jp_article_embedding_pipeline_output c USING (doc_id, chunk_index)
JOIN japanese_articles a ON a.id = ca.doc_id
LEFT JOIN bm25 b USING (doc_id, chunk_index)
LEFT JOIN vec  v USING (doc_id, chunk_index)
ORDER BY rrf_score DESC
LIMIT 10;


-- =============================================================================
-- PATTERN 4: ハイブリッド検索 + カテゴリフィルター
-- 元テーブルの category で絞り込みつつ BM25 + vector + RRF を実行
-- =============================================================================

WITH
query AS (
    SELECT azure_openai.create_embeddings(
        'text-embedding-3-small',
        '電池持ちが良くて使いやすいもの'
    )::vector AS q_vec
),
bm25 AS (
    SELECT
        c.doc_id, c.chunk_index,
        ROW_NUMBER() OVER (ORDER BY pgfts.fts_score(c.chunk_text) DESC) AS bm25_rank
    FROM jp_article_embedding_pipeline_output c
    WHERE c.chunk_text operator(pgfts.@@?) '電池持ちが良くて使いやすいもの'::text
      AND c.doc_id IN (SELECT id FROM japanese_articles WHERE category = '電子機器')
    ORDER BY pgfts.fts_score(c.chunk_text) DESC
    LIMIT 50
),
vec AS (
    SELECT
        c.doc_id, c.chunk_index,
        ROW_NUMBER() OVER (ORDER BY c.embedding <=> query.q_vec) AS vec_rank
    FROM jp_article_embedding_pipeline_output c, query
    WHERE c.doc_id IN (SELECT id FROM japanese_articles WHERE category = '電子機器')
    ORDER BY c.embedding <=> query.q_vec
    LIMIT 50
),
candidates AS (
    SELECT doc_id, chunk_index FROM bm25
    UNION
    SELECT doc_id, chunk_index FROM vec
)
SELECT
    a.id,
    a.title,
    a.category,
    (1.0 / (60 + COALESCE(b.bm25_rank, 1000))) +
    (1.0 / (60 + COALESCE(v.vec_rank,  1000))) AS rrf_score,
    LEFT(c.chunk_text, 120)                    AS chunk_preview
FROM candidates ca
JOIN jp_article_embedding_pipeline_output c USING (doc_id, chunk_index)
JOIN japanese_articles a ON a.id = ca.doc_id
LEFT JOIN bm25 b USING (doc_id, chunk_index)
LEFT JOIN vec  v USING (doc_id, chunk_index)
ORDER BY rrf_score DESC
LIMIT 10;


-- =============================================================================
-- PATTERN 5: ハイブリッド検索 + azure_ai.rank() による Rerank
-- STEP 1: RRF で上位 20 件を候補として取得
-- STEP 2: azure_ai.rank() (Cross-Encoder) で最終スコアリング
-- より高精度ですが外部 API コールが発生するため実行時間が長くなります。
--
-- ⚠️ このパターンは reranker モデルが必要なため、既定ではコメントアウトしています。
-- azure_ai.rank() を使うには以下のいずれかが必要です:
--   (A) AI Model Management (限定プレビュー) を有効化
--       → 'default-reranker' (Cohere-rerank-v4.0-fast) が自動プロビジョニングされる
--   (B) model registry に reranker モデルを登録し、
--       azure_ai.rank(..., NULL, 'モデルエイリアス') で明示指定する
-- 詳細: https://learn.microsoft.com/en-us/azure/horizondb/ai/semantic-rank-function
--
-- reranker なしでも PATTERN 3 (RRF ハイブリッド検索) だけで十分実用的です。
-- reranker を有効化した場合は、以下のブロックのコメントを解除して実行してください。
-- =============================================================================

/*
WITH
query AS (
    SELECT azure_openai.create_embeddings(
        'text-embedding-3-small',
        'お手入れが簡単な家電製品'
    )::vector AS q_vec
),
bm25 AS (
    SELECT c.doc_id, c.chunk_index,
           ROW_NUMBER() OVER (ORDER BY pgfts.fts_score(c.chunk_text) DESC) AS bm25_rank
    FROM jp_article_embedding_pipeline_output c
    WHERE c.chunk_text operator(pgfts.@@?) 'お手入れが簡単な家電製品'::text
    ORDER BY pgfts.fts_score(c.chunk_text) DESC
    LIMIT 50
),
vec AS (
    SELECT c.doc_id, c.chunk_index,
           ROW_NUMBER() OVER (ORDER BY c.embedding <=> query.q_vec) AS vec_rank
    FROM jp_article_embedding_pipeline_output c, query
    ORDER BY c.embedding <=> query.q_vec
    LIMIT 50
),
candidates AS (
    SELECT doc_id, chunk_index FROM bm25 UNION SELECT doc_id, chunk_index FROM vec
),
hybrid_top20 AS (
    -- RRF で上位 20 件に絞る
    SELECT
        ca.doc_id, ca.chunk_index,
        c.chunk_text,
        (1.0 / (60 + COALESCE(b.bm25_rank, 1000))) +
        (1.0 / (60 + COALESCE(v.vec_rank,  1000))) AS rrf_score
    FROM candidates ca
    JOIN jp_article_embedding_pipeline_output c USING (doc_id, chunk_index)
    LEFT JOIN bm25 b USING (doc_id, chunk_index)
    LEFT JOIN vec  v USING (doc_id, chunk_index)
    ORDER BY rrf_score DESC
    LIMIT 20
),
-- STEP 2: azure_ai.rank() で Rerank
--   document_contents / document_ids は配列で渡す (集合関数)
--   戻り値の列: id (渡した document_ids), rank (1が最良), score (relevance)
--   document_id は doc_id-chunk_index の複合キーで一意化する
reranked AS (
    SELECT *
    FROM azure_ai.rank(
        'お手入れが簡単な家電製品',
        ARRAY(SELECT chunk_text FROM hybrid_top20),
        ARRAY(SELECT doc_id::text || '-' || chunk_index::text FROM hybrid_top20)
        -- , NULL, '<reranker-model-alias>'   -- model registry 使用時はエイリアスを指定
    )
)
SELECT
    a.id,
    a.title,
    a.category,
    h.rrf_score,
    r.score                                               AS rerank_score,
    LEFT(h.chunk_text, 120)                               AS chunk_preview
FROM hybrid_top20 h
JOIN reranked r
    ON r.id = h.doc_id::text || '-' || h.chunk_index::text
JOIN japanese_articles a ON a.id = h.doc_id
ORDER BY r.rank ASC
LIMIT 5;
*/


-- =============================================================================
-- PATTERN 6: 複数クエリの結果を RRF でアンサンブル
-- 「返品方法」「交換手続き」のように複数の言い回しで検索して統合
-- =============================================================================

WITH
q1_vec AS (
    SELECT azure_openai.create_embeddings('text-embedding-3-small', '商品を返品したい')::vector AS v
),
q2_vec AS (
    SELECT azure_openai.create_embeddings('text-embedding-3-small', '不良品の交換手続き')::vector AS v
),
r1 AS (
    SELECT c.doc_id, c.chunk_index,
           ROW_NUMBER() OVER (ORDER BY c.embedding <=> q1_vec.v) AS rank1
    FROM jp_article_embedding_pipeline_output c, q1_vec
    ORDER BY c.embedding <=> q1_vec.v
    LIMIT 20
),
r2 AS (
    SELECT c.doc_id, c.chunk_index,
           ROW_NUMBER() OVER (ORDER BY c.embedding <=> q2_vec.v) AS rank2
    FROM jp_article_embedding_pipeline_output c, q2_vec
    ORDER BY c.embedding <=> q2_vec.v
    LIMIT 20
),
candidates AS (
    SELECT doc_id, chunk_index FROM r1 UNION SELECT doc_id, chunk_index FROM r2
)
SELECT
    a.id,
    a.title,
    a.category,
    (1.0 / (60 + COALESCE(r1.rank1, 1000))) +
    (1.0 / (60 + COALESCE(r2.rank2, 1000))) AS rrf_score,
    LEFT(c.chunk_text, 120)                 AS chunk_preview
FROM candidates ca
JOIN jp_article_embedding_pipeline_output c USING (doc_id, chunk_index)
JOIN japanese_articles a ON a.id = ca.doc_id
LEFT JOIN r1 USING (doc_id, chunk_index)
LEFT JOIN r2 USING (doc_id, chunk_index)
ORDER BY rrf_score DESC
LIMIT 5;
