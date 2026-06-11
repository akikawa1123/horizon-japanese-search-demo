-- =============================================================================
-- 01_extensions_and_settings.sql
-- 日本語テキスト向け Azure HorizonDB セットアップ
-- 実行順: このファイルを最初に実行してください
-- =============================================================================

-- 拡張機能の有効化
-- azure.extensions パラメーターグループに必要な設定:
--   vector, age, azure_ai, pg_fts, pg_diskann
--
-- pg_durable は azure_ai 拡張機能の一部として自動的に利用可能です。
-- パラメーターグループへの別途追加は不要ですが、CREATE EXTENSION は必要です。
CREATE EXTENSION IF NOT EXISTS pg_durable;   -- azure_ai の実行エンジン (azure_ai の一部)
CREATE EXTENSION IF NOT EXISTS azure_ai;     -- ai.* パイプライン API (AI Pipeline を含む)
CREATE EXTENSION IF NOT EXISTS vector;       -- ベクトル型
CREATE EXTENSION IF NOT EXISTS pg_fts;       -- BM25 全文検索
CREATE EXTENSION IF NOT EXISTS pg_diskann;   -- DiskANN ベクトルインデックス

SET search_path = public, pgfts, "$user";

-- =============================================================================
-- Azure OpenAI エンドポイントの設定
-- ご自身のエンドポイントと API キーに書き換えてください
-- =============================================================================
SELECT azure_ai.set_setting(
    'azure_openai.endpoint',
    '<YOUR_AZURE_OPENAI_ENDPOINT>'   -- 例: https://your-resource.openai.azure.com/
);
SELECT azure_ai.set_setting(
    'azure_openai.subscription_key',
    '<YOUR_AZURE_OPENAI_KEY>'        -- Azure Portal → リソース → キーとエンドポイント
);

-- 設定確認
SELECT azure_ai.get_setting('azure_openai.endpoint');
