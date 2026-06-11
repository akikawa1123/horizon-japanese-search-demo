-- =============================================================================
-- 03_pipeline_embed.sql
-- AI Pipeline によるベクトル埋め込み生成
-- 実行順: 02_japanese_articles_table.sql の後に実行してください
--
-- 公式ドキュメント:
--   https://learn.microsoft.com/ja-jp/azure/horizondb/ai/ai-pipelines
--
-- ai.create_pipeline() でチャンク分割 → 埋め込み生成を一括処理します。
-- on_change トリガーにより、テーブルへの新規 INSERT/UPDATE 時に自動実行されます。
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
    -- on_change: japanese_articles への INSERT/UPDATE で自動実行
    trigger => 'on_change',
    -- sink: 出力先テーブルを明示的に指定 (必須)
    sink    => ai.table_sink('jp_article_embedding_pipeline_output')
);

-- =============================================================================
-- STEP 3: コンパイル済み実行プランの確認 (任意)
-- =============================================================================
SELECT ai.explain('jp_article_embedding_pipeline');

-- =============================================================================
-- STEP 4: パイプラインの実行 (初回・全件処理)
-- =============================================================================
SELECT ai.run('jp_article_embedding_pipeline');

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
SELECT COUNT(*) AS total_chunks FROM jp_article_embedding_pipeline_output;

SELECT doc_id, chunk_index, LEFT(chunk_text, 80) AS chunk_preview
FROM jp_article_embedding_pipeline_output
ORDER BY doc_id, chunk_index;

-- =============================================================================
-- STEP 7: on_change トリガー確認 (新規レコード追加テスト)
-- =============================================================================
INSERT INTO japanese_articles (title, content, category, tags) VALUES (
    'エアコンの節電方法',
    '夏の電気代を抑えるためのエアコン節電テクニックをご紹介します。設定温度は28度を目安に、自動運転モードを活用しましょう。フィルターの定期的な掃除で冷暖房効率が大幅にアップします。',
    '家電',
    ARRAY['エアコン', '節電', '電気代']
);

-- 少し待ってからチャンク数が増えていることを確認
SELECT COUNT(*) AS total_chunks FROM jp_article_embedding_pipeline_output;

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
