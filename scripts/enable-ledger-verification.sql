-- Ledger verification for the Toolbox database.
--
--   sqlcmd -S localhost -d ToolboxContext -E -C -b -i scripts\enable-ledger-verification.sql
--
-- Step 1 makes snapshot isolation available. sys.sp_verify_database_ledger only runs with it, migrations run inside
-- one transaction where ALTER DATABASE is not allowed, and the option only makes that isolation level available:
-- existing readers keep their current behaviour.
-- Step 2 verifies the ledger: every block of the hash chain and every table hash are recomputed and compared with
-- the digest. It fails with an error if anything does not match.
-- Both steps are safe to run again.
ALTER DATABASE CURRENT SET ALLOW_SNAPSHOT_ISOLATION ON;
GO
-- The procedure needs at least one digest and takes it from the database itself, which proves the chain is
-- internally consistent. To detect a rewrite of the whole database, store the digest somewhere else and verify
-- against that copy with sys.sp_verify_database_ledger_from_digest_storage.
SET NOCOUNT ON;
CREATE TABLE #digest ([digest] nvarchar(max));
INSERT INTO #digest EXEC sys.sp_generate_database_ledger_digest;
-- Each row is already a JSON document, so the rows are joined into a JSON array without escaping them.
DECLARE @digests nvarchar(max) = N'[';
SELECT @digests = @digests + CASE WHEN ROW_NUMBER() OVER (ORDER BY (SELECT 1)) > 1 THEN N',' ELSE N'' END + [digest] FROM #digest;
SET @digests = @digests + N']';
DECLARE @result int;
EXEC @result = sys.sp_verify_database_ledger @digests = @digests;
DROP TABLE #digest;
IF @result <> 0
    THROW 51007, N'Ledger verification failed: the approval or release evidence history was changed.', 1;
SELECT CONCAT('Ledger verified. Blocks in the chain: ', COUNT(*), '.') AS [Result] FROM [sys].[database_ledger_blocks];
GO
