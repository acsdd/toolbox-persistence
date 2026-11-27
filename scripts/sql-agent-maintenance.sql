-- Schedules the daily maintenance procedure with SQL Server Agent.
--
-- Usage (from this folder):
--   sqlcmd -S localhost -E -C -b -i scripts\sql-agent-maintenance.sql
--
-- Safe to run again: an existing job with this name is replaced.
-- The job only runs while the SQL Server Agent service (SQLSERVERAGENT) is running.
USE [msdb];
GO
SET NOCOUNT ON;
DECLARE @jobName sysname = N'Toolbox Persistence Maintenance';
DECLARE @jobId uniqueidentifier;
DECLARE @owner sysname = SUSER_SNAME(); -- EXEC takes a variable here, not a function call

IF EXISTS (SELECT 1 FROM [dbo].[sysjobs] WHERE [name] = @jobName)
BEGIN
    SELECT @jobId = [job_id] FROM [dbo].[sysjobs] WHERE [name] = @jobName;
    EXEC [dbo].[sp_delete_job] @job_id = @jobId, @delete_unused_schedule = 1;
END

-- sp_add_job treats a non-NULL id as "insert an MSX job", which only SQL Server Agent may do.
SET @jobId = NULL;

EXEC [dbo].[sp_add_job]
    @job_name = @jobName,
    @enabled = 1,
    @notify_level_email = 0,
    @notify_level_netsend = 0,
    @notify_level_page = 0,
    @delete_level = 0,
    @description = N'Rolls finished usage up per day and removes expired telemetry for the Toolbox context store.',
    @category_name = N'[Uncategorized (Local)]',
    @owner_login_name = @owner, -- the login running this script
    @job_id = @jobId OUTPUT;

EXEC [dbo].[sp_add_jobstep]
    @job_id = @jobId,
    @step_id = 1,
    @step_name = N'Run maintenance',
    @subsystem = N'TSQL',
    @command = N'EXEC [agent].[RunMaintenance] @UsageRetentionDays = 90, @TelemetryRetentionDays = 180, @OutboxRetentionDays = 30;',
    @database_name = N'ToolboxContext',
    @retry_attempts = 1,
    @retry_interval = 5;

EXEC [dbo].[sp_add_jobserver]
    @job_id = @jobId,
    @server_name = @@SERVERNAME;

IF NOT EXISTS (SELECT 1 FROM [dbo].[sysschedules] WHERE [name] = N'Toolbox Persistence Maintenance Daily')
    EXEC [dbo].[sp_add_schedule]
        @schedule_name = N'Toolbox Persistence Maintenance Daily',
        @enabled = 1,
        @freq_type = 4,            -- daily
        @freq_interval = 1,        -- every day
        @freq_subday_type = 1,     -- at a specific time
        @freq_subday_interval = 0,
        @active_start_time = 031500; -- 03:15

SELECT @jobId = [job_id] FROM [dbo].[sysjobs] WHERE [name] = @jobName;
IF NOT EXISTS (SELECT 1 FROM [dbo].[sysjobschedules] WHERE [job_id] = @jobId)
    EXEC [dbo].[sp_attach_schedule]
        @job_id = @jobId,
        @schedule_name = N'Toolbox Persistence Maintenance Daily';

SELECT [j].[name], [j].[enabled] AS [Enabled], [s].[name] AS [Schedule] FROM [dbo].[sysjobs] AS [j]
LEFT JOIN [dbo].[sysjobschedules] AS [js] ON [js].[job_id] = [j].[job_id]
LEFT JOIN [dbo].[sysschedules] AS [s] ON [s].[schedule_id] = [js].[schedule_id]
WHERE [j].[job_id] = @jobId;
GO
