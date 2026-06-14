-- =============================================================================
-- 03_pipeline_embed.sql
-- AI Pipeline によるベクトル埋め込み生成
-- 実行順: 02_japanese_articles_table.sql の後に実行してください
--
-- 公式ドキュメント:
--   https://learn.microsoft.com/ja-jp/azure/horizondb/ai/ai-pipelines
--
-- ai.create_pipeline() でチャンク分割 → 埋め込み生成を一括処理します。
-- trigger => 'manual' のため、データ投入後に TRUNCATE + ai.backfill() で
-- 全件を 1 つの run でまとめて処理します。
--   ※ doc_id は run 内の連番で振られるため、on_change で 1 件ずつ処理すると
--     run ごとに doc_id が 1 から振り直され、ソース id と一致しなくなります。
--     全件を 1 run で処理すれば doc_id 1..N がソース id と一致し、
--     04 の検索 SQL (a.id = c.doc_id) が正しく動作します。
-- =============================================================================

SET search_path = public, pgfts, "$user";

-- =============================================================================
-- STEP 1: 出力シンクテーブルの作成 (必須)
-- 公式仕様: 以下の 5 カラムで定義すること
--   doc_id      INT        - 元テーブルの id
--   chunk_index INT        - チャンク番号
--   chunk_text  TEXT       - チャンク後のテキスト
--   embedding   vector(N)  - 埋め込みベクトル
--   metadata    JSONB      - メタデータ (任意)
-- =============================================================================
DROP TABLE IF EXISTS jp_article_embedding_pipeline_output CASCADE;

CREATE TABLE jp_article_embedding_pipeline_output (
    doc_id      INT,
    chunk_index INT,
    chunk_text  TEXT,
    embedding   vector(1536),
    metadata    JSONB
);

-- DiskANN インデックスをシンクテーブルに作成
-- spherical_quantized=true で精度・速度のバランスを最適化
CREATE INDEX idx_jp_chunks_diskann
    ON jp_article_embedding_pipeline_output
    USING diskann (embedding vector_cosine_ops)
    WITH (spherical_quantized = true);

-- BM25 全文検索インデックス (pg_fts)
-- 重要: 日本語テキストは analyzer = 'japanese' を指定しないと
--        形態素解析されず @@? 検索がヒットしません。
--        (利用可能なアナライザー: SELECT * FROM pgfts.list_fts_analyzers();)
CREATE INDEX idx_jp_chunks_fts
    ON jp_article_embedding_pipeline_output
    USING fts (chunk_text text_fts_ops (analyzer = 'japanese'));

-- =============================================================================
-- STEP 2: パイプラインの作成
-- =============================================================================
-- 既存パイプラインを削除してから再作成 (冪等実行のため)
DO $$
BEGIN
    PERFORM ai.drop_pipeline('jp_article_embedding_pipeline');
EXCEPTION WHEN OTHERS THEN
    NULL; -- 存在しない場合は無視
END;
$$;

SELECT ai.create_pipeline(
    name    => 'jp_article_embedding_pipeline',
    source  => ai.table_source(
        table_name => 'japanese_articles'   -- ソーステーブル
    ),
    steps   => ARRAY[
        -- STEP 2a: チャンク分割
        --   chunk_size: 512トークン (日本語約1500〜2000文字相当)
        --   overlap:    前後64トークンの重複で文脈を保持
        ai.chunk(
            input      => 'content',
            chunk_size => 512,
            overlap    => 64
        ),
        -- STEP 2b: 埋め込みベクトル生成
        --   model: 01_extensions_and_settings.sql で登録した 'my-embedding'
        --   input: ai.chunk() の出力カラム名 'chunk_text' を指定
        ai.embed(
            model      => 'text-embedding-3-small', -- azure_ai.set_setting() で設定したエンドポイントを使用
            input      => 'chunk_text',            -- ※ input_column ではなく input
            dimensions => 1536
        )
    ],
    -- manual: ai.run() / ai.backfill() を明示的に呼んだときのみ実行。
    --   on_change だと 1 件ずつ別の run で処理され、doc_id が run 内連番のため
    --   毎回 1 から振り直されてソース id と一致しなくなる (検索の JOIN が壊れる)。
    --   そのため全件を 1 run で処理する manual + backfill 運用にする。
    trigger => 'manual',
    -- sink: 出力先テーブルを明示的に指定 (必須)
    sink    => ai.table_sink('jp_article_embedding_pipeline_output')
);

-- =============================================================================
-- STEP 3: コンパイル済み実行プランの確認 (任意)
-- =============================================================================
SELECT ai.explain('jp_article_embedding_pipeline');

-- =============================================================================
-- STEP 4: パイプラインの実行 (全件処理)
-- backfill は全行を最初から 1 つの run で処理するため、ソースを id 順に読み
-- doc_id が 1..N (= ソース id) と一致する。事前に TRUNCATE で空にしておくこと。
-- =============================================================================
TRUNCATE jp_article_embedding_pipeline_output;
SELECT ai.backfill('jp_article_embedding_pipeline');

-- =============================================================================
-- STEP 5: 実行状況の確認
-- =============================================================================
-- パイプライン一覧
SELECT * FROM ai.list_pipelines();

-- 実行ステータス
SELECT * FROM ai.status('jp_article_embedding_pipeline');

-- pg_durable インスタンスの詳細履歴 (pending/completed/failed を確認)
SELECT id, label, status, created_at, completed_at
FROM df.instances
WHERE label = 'ai-pipeline:jp_article_embedding_pipeline'
ORDER BY created_at DESC
LIMIT 5;

-- =============================================================================
-- STEP 6: 出力テーブルの確認
-- =============================================================================
-- 注意: COUNT(*) は fts インデックス (idx_jp_chunks_fts) の index-only scan が
--       選ばれると 0 を返すことがある (カスタム AM が全件スキャン非対応のため)。
--       実列を数える COUNT(doc_id) を使うと順スキャンになり正しい件数が出る。
SELECT COUNT(doc_id) AS total_chunks FROM jp_article_embedding_pipeline_output;

SELECT doc_id, chunk_index, LEFT(chunk_text, 80) AS chunk_preview
FROM jp_article_embedding_pipeline_output
ORDER BY doc_id, chunk_index;

-- =============================================================================
-- STEP 7: 新規レコード追加 → 全件再処理
-- manual トリガーのため自動実行されない。新規記事を追加したら、
-- TRUNCATE + ai.backfill() で全件を 1 run で処理し直す
-- (doc_id をソース id と一致させたまま保つため)。
-- =============================================================================
INSERT INTO japanese_articles (title, content, category, tags) VALUES (
    'エアコンの節電方法',
    '夏の電気代を抑えるためのエアコン節電テクニックをご紹介します。設定温度は28度を目安に、自動運転モードを活用しましょう。フィルターの定期的な掃除で冷暖房効率が大幅にアップします。',
    '家電',
    ARRAY['エアコン', '節電', '電気代']
);

-- 全件再処理 (doc_id 1..N がソース id と一致する)
TRUNCATE jp_article_embedding_pipeline_output;
SELECT ai.backfill('jp_article_embedding_pipeline');

-- チャンク数が 11 になっていることを確認
SELECT COUNT(doc_id) AS total_chunks FROM jp_article_embedding_pipeline_output;

-- doc_id とソース id の対応を確認 (全行が正しく紐付いているか)
SELECT c.doc_id, a.id AS source_id, a.title
FROM jp_article_embedding_pipeline_output c
JOIN japanese_articles a ON a.id = c.doc_id
ORDER BY c.doc_id;

-- =============================================================================
-- STEP 8: 全件再処理 (参考)
-- データ投入後に backfill で既存レコードを処理する場合
-- =============================================================================
-- SELECT ai.backfill('jp_article_embedding_pipeline');

-- モデルやチャンクサイズを変えた場合はシンクテーブルをクリアしてから実行
-- TRUNCATE jp_article_embedding_pipeline_output;
-- SELECT ai.backfill('jp_article_embedding_pipeline');

-- =============================================================================
-- STEP 9: 一時停止・再開 (参考)
-- =============================================================================
-- SELECT ai.pause('jp_article_embedding_pipeline');
-- SELECT ai.resume('jp_article_embedding_pipeline');
