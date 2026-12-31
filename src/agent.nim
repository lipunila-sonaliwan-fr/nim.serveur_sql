# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- SQL Agent : travaux planifiés ----
# Les travaux, étapes, planifications et historiques sont de vraies tables de msdb, et les procédures qui les tiennent (sp_add_job…)
# sont écrites en T-SQL, créées au premier démarrage. Ne reste ici que ce que T-SQL ne sait pas faire : attendre l'heure et lancer
# chaque travail dans une session à lui, au nom de son propriétaire.
const AgentVersion = 1
const AgentTables = """
create table dbo.syssessions(session_id int identity primary key, agent_start_date datetime not null)
create table dbo.syscategories(category_id int identity primary key, category_class int not null, category_type tinyint not null, name sysname not null)
create table dbo.sysjobs(job_id uniqueidentifier not null primary key, originating_server_id int not null default 0, name sysname not null unique, enabled tinyint not null default 1, description nvarchar(512), start_step_id int not null default 1, category_id int not null default 1, owner_sid varbinary(85) not null, notify_level_eventlog int not null default 0, notify_level_email int not null default 0, notify_level_netsend int not null default 0, notify_level_page int not null default 0, notify_email_operator_id int not null default 0, notify_netsend_operator_id int not null default 0, notify_page_operator_id int not null default 0, delete_level int not null default 0, date_created datetime not null default getdate(), date_modified datetime not null default getdate(), version_number int not null default 1)
create table dbo.sysjobsteps(job_id uniqueidentifier not null, step_id int not null, step_name sysname not null, subsystem nvarchar(40) not null, command nvarchar(max), flags int not null default 0, additional_parameters nvarchar(max), cmdexec_success_code int not null default 0, on_success_action tinyint not null default 1, on_success_step_id int not null default 0, on_fail_action tinyint not null default 2, on_fail_step_id int not null default 0, server sysname null, database_name sysname null, database_user_name sysname null, retry_attempts int not null default 0, retry_interval int not null default 0, os_run_priority int not null default 0, output_file_name nvarchar(200), last_run_outcome int not null default 5, last_run_duration int not null default 0, last_run_retries int not null default 0, last_run_date int not null default 0, last_run_time int not null default 0, proxy_id int, step_uid uniqueidentifier default newid(), primary key(job_id, step_id))
create table dbo.sysschedules(schedule_id int identity primary key, schedule_uid uniqueidentifier not null default newid(), originating_server_id int not null default 0, name sysname not null, owner_sid varbinary(85) not null, enabled int not null default 1, freq_type int not null default 1, freq_interval int not null default 0, freq_subday_type int not null default 0, freq_subday_interval int not null default 0, freq_relative_interval int not null default 0, freq_recurrence_factor int not null default 0, active_start_date int not null, active_end_date int not null default 99991231, active_start_time int not null default 0, active_end_time int not null default 235959, date_created datetime not null default getdate(), date_modified datetime not null default getdate(), version_number int not null default 1)
create table dbo.sysjobschedules(schedule_id int not null, job_id uniqueidentifier not null, next_run_date int not null default 0, next_run_time int not null default 0, primary key(schedule_id, job_id))
create table dbo.sysjobservers(job_id uniqueidentifier not null, server_id int not null default 0, last_run_outcome tinyint not null default 5, last_outcome_message nvarchar(4000), last_run_date int not null default 0, last_run_time int not null default 0, last_run_duration int not null default 0, primary key(job_id, server_id))
create table dbo.sysjobactivity(session_id int not null, job_id uniqueidentifier not null, run_requested_date datetime, run_requested_source sysname null, queued_date datetime, start_execution_date datetime, last_executed_step_id int, last_executed_step_date datetime, stop_execution_date datetime, job_history_id int, next_scheduled_run_date datetime, primary key(session_id, job_id))
create table dbo.sysjobhistory(instance_id int identity primary key, job_id uniqueidentifier not null, step_id int not null, step_name sysname not null, sql_message_id int not null default 0, sql_severity int not null default 0, message nvarchar(4000), run_status int not null, run_date int not null, run_time int not null, run_duration int not null, operator_id_emailed int not null default 0, operator_id_netsent int not null default 0, operator_id_paged int not null default 0, retries_attempted int not null default 0, server sysname not null)
create index ix_histo on dbo.sysjobhistory(job_id, instance_id)
create table dbo.sysoperators(id int identity primary key, name sysname not null unique, enabled tinyint not null default 1, email_address nvarchar(100), category_id int not null default 0)
insert dbo.syscategories(category_class,category_type,name) values(1,1,N'[Uncategorized (Local)]'),(1,1,N'Database Maintenance'),(1,1,N'Data Collector'),(1,1,N'Full-Text'),(1,1,N'REPL-Snapshot'),(2,3,N'[Uncategorized]')
"""
const AgentProcs = """
create view dbo.sysjobs_view as select j.*, @@servername as originating_server, 0 as master_server from dbo.sysjobs j where j.owner_sid = suser_sid() or is_srvrolemember('sysadmin') = 1 or is_member('SQLAgentReaderRole') = 1 or is_member('SQLAgentOperatorRole') = 1
GO
create function dbo.agent_datetime(@date int, @time int) returns datetime as begin return dateadd(second, @time / 10000 * 3600 + @time / 100 % 100 * 60 + @time % 100, convert(datetime, convert(char(8), nullif(@date, 0)), 112)) end
GO
create procedure dbo.sp_agent_travail @job_id uniqueidentifier output, @job_name sysname output, @ecrire bit = 1 as
begin
  -- retrouve un travail par son nom ou son identifiant, et contrôle que l'appelant y a droit
  set nocount on
  if @job_id is null and @job_name is null begin raiserror(N'Supply either @job_id or @job_name to identify the job.', 16, 1) return 1 end
  declare @o varbinary(85)
  select @job_id = job_id, @job_name = name, @o = owner_sid from dbo.sysjobs where (@job_id is null or job_id = @job_id) and (@job_name is null or name = @job_name)
  if @@rowcount = 0 begin declare @n nvarchar(200) = isnull(@job_name, convert(nvarchar(50), @job_id)) raiserror(N'The specified @job_name (''%s'') does not exist.', 16, 1, @n) return 1 end
  if @o <> suser_sid() and is_srvrolemember('sysadmin') = 0 and (@ecrire = 1 or is_member('SQLAgentReaderRole') = 0 and is_member('SQLAgentOperatorRole') = 0)
  begin raiserror(N'Only a system administrator can work on a job owned by another login.', 16, 1) return 1 end
  return 0
end
GO
create procedure dbo.sp_add_category @class varchar(8) = 'JOB', @type varchar(12) = 'LOCAL', @name sysname as
begin
  set nocount on
  if exists(select * from dbo.syscategories where name = @name and category_class = case @class when 'JOB' then 1 when 'ALERT' then 2 else 3 end) begin raiserror(N'The specified @name (''%s'') already exists.', 16, 1, @name) return 1 end
  insert dbo.syscategories(category_class, category_type, name) values(case @class when 'JOB' then 1 when 'ALERT' then 2 else 3 end, case @type when 'LOCAL' then 1 when 'MULTI-SERVER' then 2 else 3 end, @name)
  return 0
end
GO
create procedure dbo.sp_delete_category @class varchar(8) = 'JOB', @name sysname as
begin
  set nocount on
  declare @i int = (select category_id from dbo.syscategories where name = @name)
  if @i is null or @i < 7 begin raiserror(N'The specified @name (''%s'') does not exist or cannot be deleted.', 16, 1, @name) return 1 end
  update dbo.sysjobs set category_id = 1 where category_id = @i
  delete dbo.syscategories where category_id = @i
  return 0
end
GO
create procedure dbo.sp_add_operator @name sysname, @enabled tinyint = 1, @email_address nvarchar(100) = null, @pager_address nvarchar(100) = null, @weekday_pager_start_time int = 90000, @weekday_pager_end_time int = 180000, @saturday_pager_start_time int = 90000, @saturday_pager_end_time int = 180000, @sunday_pager_start_time int = 90000, @sunday_pager_end_time int = 180000, @pager_days tinyint = 0, @netsend_address nvarchar(100) = null, @category_name sysname = null as
begin
  set nocount on
  insert dbo.sysoperators(name, enabled, email_address) values(@name, @enabled, @email_address)
  return 0
end
GO
create procedure dbo.sp_delete_operator @name sysname, @reassign_to_operator sysname = null as begin set nocount on delete dbo.sysoperators where name = @name return 0 end
GO
create procedure dbo.sp_add_job @job_name sysname, @enabled tinyint = 1, @description nvarchar(512) = null, @start_step_id int = 1, @category_name sysname = null, @category_id int = null, @owner_login_name sysname = null, @notify_level_eventlog int = 2, @notify_level_email int = 0, @notify_level_netsend int = 0, @notify_level_page int = 0, @notify_email_operator_name sysname = null, @notify_netsend_operator_name sysname = null, @notify_page_operator_name sysname = null, @delete_level int = 0, @job_id uniqueidentifier = null output, @originating_server sysname = null as
begin
  set nocount on
  declare @sid varbinary(85) = suser_sid(isnull(@owner_login_name, suser_sname()))
  if @sid is null begin raiserror(N'The specified @owner_login_name (''%s'') is invalid.', 16, 1, @owner_login_name) return 1 end
  if @sid <> suser_sid() and is_srvrolemember('sysadmin') = 0 begin raiserror(N'Only a system administrator can specify a different job owner.', 16, 1) return 1 end
  if exists(select * from dbo.sysjobs where name = @job_name) begin raiserror(N'The specified @job_name (''%s'') already exists.', 16, 1, @job_name) return 1 end
  if @category_name is not null set @category_id = (select category_id from dbo.syscategories where name = @category_name and category_class = 1)
  if @category_name is not null and @category_id is null begin raiserror(N'The specified @category_name (''%s'') does not exist.', 16, 1, @category_name) return 1 end
  set @job_id = newid()
  insert dbo.sysjobs(job_id, name, enabled, description, start_step_id, category_id, owner_sid, notify_level_eventlog, notify_level_email, notify_level_netsend, notify_level_page, notify_email_operator_id, delete_level)
  values(@job_id, @job_name, @enabled, isnull(@description, N'No description available.'), @start_step_id, isnull(@category_id, 1), @sid, @notify_level_eventlog, @notify_level_email, @notify_level_netsend, @notify_level_page, isnull((select id from dbo.sysoperators where name = @notify_email_operator_name), 0), @delete_level)
  return 0
end
GO
create procedure dbo.sp_update_job @job_id uniqueidentifier = null, @job_name sysname = null, @new_name sysname = null, @enabled tinyint = null, @description nvarchar(512) = null, @start_step_id int = null, @category_name sysname = null, @owner_login_name sysname = null, @notify_level_eventlog int = null, @notify_level_email int = null, @notify_level_netsend int = null, @notify_level_page int = null, @notify_email_operator_name sysname = null, @notify_netsend_operator_name sysname = null, @notify_page_operator_name sysname = null, @delete_level int = null, @automatic_post bit = 1 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  if @new_name is not null and @new_name <> @job_name and exists(select * from dbo.sysjobs where name = @new_name) begin raiserror(N'The specified @new_name (''%s'') already exists.', 16, 1, @new_name) return 1 end
  if @owner_login_name is not null and (suser_sid(@owner_login_name) is null or suser_sid(@owner_login_name) <> suser_sid() and is_srvrolemember('sysadmin') = 0) begin raiserror(N'The specified @owner_login_name (''%s'') is invalid.', 16, 1, @owner_login_name) return 1 end
  declare @c int = (select category_id from dbo.syscategories where name = @category_name and category_class = 1)
  if @category_name is not null and @c is null begin raiserror(N'The specified @category_name (''%s'') does not exist.', 16, 1, @category_name) return 1 end
  update dbo.sysjobs set name = isnull(@new_name, name), enabled = isnull(@enabled, enabled), description = isnull(@description, description), start_step_id = isnull(@start_step_id, start_step_id), category_id = isnull(@c, category_id), owner_sid = isnull(suser_sid(@owner_login_name), owner_sid),
    notify_level_eventlog = isnull(@notify_level_eventlog, notify_level_eventlog), notify_level_email = isnull(@notify_level_email, notify_level_email), delete_level = isnull(@delete_level, delete_level), date_modified = getdate(), version_number = version_number + 1 where job_id = @job_id
  return 0
end
GO
create procedure dbo.sp_delete_job @job_id uniqueidentifier = null, @job_name sysname = null, @originating_server sysname = null, @delete_history bit = 1, @delete_unused_schedule bit = 1 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  declare @s table(id int)
  insert @s select schedule_id from dbo.sysjobschedules where job_id = @job_id
  delete dbo.sysjobschedules where job_id = @job_id
  if @delete_unused_schedule = 1 delete dbo.sysschedules where schedule_id in (select id from @s) and schedule_id not in (select schedule_id from dbo.sysjobschedules)
  delete dbo.sysjobsteps where job_id = @job_id
  delete dbo.sysjobservers where job_id = @job_id
  delete dbo.sysjobactivity where job_id = @job_id
  if @delete_history = 1 delete dbo.sysjobhistory where job_id = @job_id
  delete dbo.sysjobs where job_id = @job_id
  return 0
end
GO
create procedure dbo.sp_add_jobserver @job_id uniqueidentifier = null, @job_name sysname = null, @server_name sysname = null, @automatic_post bit = 1 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  if isnull(@server_name, N'(LOCAL)') not in (N'(LOCAL)', N'(local)', @@servername) begin raiserror(N'The specified @server_name (''%s'') does not exist.', 16, 1, @server_name) return 1 end
  if exists(select * from dbo.sysjobservers where job_id = @job_id) begin raiserror(N'Job ''%s'' is already targeted at server ''%s''.', 16, 1, @job_name, @@servername) return 1 end
  insert dbo.sysjobservers(job_id) values(@job_id)
  return 0
end
GO
create procedure dbo.sp_delete_jobserver @job_id uniqueidentifier = null, @job_name sysname = null, @server_name sysname = null as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  delete dbo.sysjobservers where job_id = @job_id
  return 0
end
GO
create procedure dbo.sp_agent_etape @subsystem nvarchar(40), @on_success_action tinyint, @on_fail_action tinyint, @database_user_name sysname as
begin
  set nocount on
  if @subsystem <> N'TSQL' begin raiserror(N'Seul le sous-système TSQL est pris en charge : « %s » demanderait d''exécuter un programme sur la machine.', 16, 1, @subsystem) return 1 end
  if @on_success_action not between 1 and 4 or @on_fail_action not between 1 and 4 begin raiserror(N'The specified action is invalid (valid values are 1 to 4).', 16, 1) return 1 end
  if @database_user_name is not null and is_srvrolemember('sysadmin') = 0 begin raiserror(N'Only a system administrator can specify @database_user_name.', 16, 1) return 1 end
  return 0
end
GO
create procedure dbo.sp_add_jobstep @job_id uniqueidentifier = null, @job_name sysname = null, @step_id int = null, @step_name sysname, @subsystem nvarchar(40) = N'TSQL', @command nvarchar(max) = null, @additional_parameters nvarchar(max) = null, @cmdexec_success_code int = 0, @on_success_action tinyint = 1, @on_success_step_id int = 0, @on_fail_action tinyint = 2, @on_fail_step_id int = 0, @server sysname = null, @database_name sysname = null, @database_user_name sysname = null, @retry_attempts int = 0, @retry_interval int = 0, @os_run_priority int = 0, @output_file_name nvarchar(200) = null, @flags int = 0, @proxy_id int = null, @proxy_name sysname = null, @step_uid uniqueidentifier = null output as
begin
  set nocount on
  declare @r int, @m int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  exec @r = dbo.sp_agent_etape @subsystem, @on_success_action, @on_fail_action, @database_user_name
  if @r <> 0 return 1
  if exists(select * from dbo.sysjobsteps where job_id = @job_id and step_name = @step_name) begin raiserror(N'The specified @step_name (''%s'') already exists.', 16, 1, @step_name) return 1 end
  set @m = isnull((select max(step_id) from dbo.sysjobsteps where job_id = @job_id), 0)
  if @step_id is null or @step_id > @m + 1 set @step_id = @m + 1
  if @step_id < 1 begin raiserror(N'The specified @step_id is invalid.', 16, 1) return 1 end
  declare @milieu bit = case when @step_id <= @m then 1 else 0 end      -- insérée avant d'autres : les renvois suivent
  while @m >= @step_id begin update dbo.sysjobsteps set step_id = @m + 1 where job_id = @job_id and step_id = @m set @m -= 1 end
  update dbo.sysjobsteps set on_success_step_id += 1 where job_id = @job_id and on_success_step_id >= @step_id and @milieu = 1
  update dbo.sysjobsteps set on_fail_step_id += 1 where job_id = @job_id and on_fail_step_id >= @step_id and @milieu = 1
  set @step_uid = newid()
  insert dbo.sysjobsteps(job_id, step_id, step_name, subsystem, command, flags, additional_parameters, cmdexec_success_code, on_success_action, on_success_step_id, on_fail_action, on_fail_step_id, server, database_name, database_user_name, retry_attempts, retry_interval, os_run_priority, output_file_name, step_uid)
  values(@job_id, @step_id, @step_name, @subsystem, @command, @flags, @additional_parameters, @cmdexec_success_code, @on_success_action, @on_success_step_id, @on_fail_action, @on_fail_step_id, @server, isnull(@database_name, N'master'), @database_user_name, @retry_attempts, @retry_interval, @os_run_priority, @output_file_name, @step_uid)
  update dbo.sysjobs set date_modified = getdate(), version_number += 1 where job_id = @job_id
  return 0
end
GO
create procedure dbo.sp_update_jobstep @job_id uniqueidentifier = null, @job_name sysname = null, @step_id int, @step_name sysname = null, @subsystem nvarchar(40) = null, @command nvarchar(max) = null, @additional_parameters nvarchar(max) = null, @cmdexec_success_code int = null, @on_success_action tinyint = null, @on_success_step_id int = null, @on_fail_action tinyint = null, @on_fail_step_id int = null, @server sysname = null, @database_name sysname = null, @database_user_name sysname = null, @retry_attempts int = null, @retry_interval int = null, @os_run_priority int = null, @output_file_name nvarchar(200) = null, @flags int = null, @proxy_id int = null, @proxy_name sysname = null as
begin
  set nocount on
  declare @r int, @a tinyint = isnull(@on_success_action, 1), @b tinyint = isnull(@on_fail_action, 2), @s nvarchar(40) = isnull(@subsystem, N'TSQL')
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  exec @r = dbo.sp_agent_etape @s, @a, @b, @database_user_name
  if @r <> 0 return 1
  update dbo.sysjobsteps set step_name = isnull(@step_name, step_name), command = isnull(@command, command), on_success_action = isnull(@on_success_action, on_success_action), on_success_step_id = isnull(@on_success_step_id, on_success_step_id), on_fail_action = isnull(@on_fail_action, on_fail_action), on_fail_step_id = isnull(@on_fail_step_id, on_fail_step_id),
    database_name = isnull(@database_name, database_name), database_user_name = case when @database_user_name = N'' then null else isnull(@database_user_name, database_user_name) end, retry_attempts = isnull(@retry_attempts, retry_attempts), retry_interval = isnull(@retry_interval, retry_interval), output_file_name = isnull(@output_file_name, output_file_name), flags = isnull(@flags, flags) where job_id = @job_id and step_id = @step_id
  if @@rowcount = 0 begin raiserror(N'The specified @step_id (''%d'') does not exist.', 16, 1, @step_id) return 1 end
  update dbo.sysjobs set date_modified = getdate(), version_number += 1 where job_id = @job_id
  return 0
end
GO
create procedure dbo.sp_delete_jobstep @job_id uniqueidentifier = null, @job_name sysname = null, @step_id int as
begin
  set nocount on
  declare @r int, @m int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  set @m = (select max(step_id) from dbo.sysjobsteps where job_id = @job_id)
  delete dbo.sysjobsteps where job_id = @job_id and (step_id = @step_id or @step_id = 0)
  if @@rowcount = 0 begin raiserror(N'The specified @step_id (''%d'') does not exist.', 16, 1, @step_id) return 1 end
  while @step_id > 0 and @step_id < @m begin update dbo.sysjobsteps set step_id = @step_id where job_id = @job_id and step_id = @step_id + 1 set @step_id += 1 end
  return 0
end
GO
create procedure dbo.sp_add_schedule @schedule_name sysname, @enabled tinyint = 1, @freq_type int = 1, @freq_interval int = 0, @freq_subday_type int = 0, @freq_subday_interval int = 0, @freq_relative_interval int = 0, @freq_recurrence_factor int = 0, @active_start_date int = null, @active_end_date int = 99991231, @active_start_time int = 0, @active_end_time int = 235959, @owner_login_name sysname = null, @schedule_uid uniqueidentifier = null output, @schedule_id int = null output, @originating_server sysname = null as
begin
  set nocount on
  declare @sid varbinary(85) = suser_sid(isnull(@owner_login_name, suser_sname()))
  if @sid is null or @sid <> suser_sid() and is_srvrolemember('sysadmin') = 0 begin raiserror(N'The specified @owner_login_name (''%s'') is invalid.', 16, 1, @owner_login_name) return 1 end
  if @freq_type not in (1, 4, 8, 16, 32, 64, 128) begin raiserror(N'The specified @freq_type is invalid (valid values are 1, 4, 8, 16, 32, 64, 128).', 16, 1) return 1 end
  if @freq_type = 128 begin raiserror(N'La fréquence 128 (processeur inactif) n''est pas prise en charge.', 16, 1) return 1 end
  if @freq_type in (4, 8, 16, 32) and @freq_interval < 1 begin raiserror(N'The specified @freq_interval is invalid.', 16, 1) return 1 end
  if @freq_type in (8, 16, 32) and @freq_recurrence_factor < 1 set @freq_recurrence_factor = 1
  if @freq_subday_type in (2, 4, 8) and @freq_subday_interval < 1 or @freq_subday_type not in (0, 1, 2, 4, 8) begin raiserror(N'The specified @freq_subday_interval is invalid.', 16, 1) return 1 end
  if @freq_type in (4, 8, 16, 32) and @freq_subday_type = 0 set @freq_subday_type = 1
  set @schedule_uid = isnull(@schedule_uid, newid())
  insert dbo.sysschedules(schedule_uid, name, owner_sid, enabled, freq_type, freq_interval, freq_subday_type, freq_subday_interval, freq_relative_interval, freq_recurrence_factor, active_start_date, active_end_date, active_start_time, active_end_time)
  values(@schedule_uid, @schedule_name, @sid, @enabled, @freq_type, @freq_interval, @freq_subday_type, @freq_subday_interval, @freq_relative_interval, @freq_recurrence_factor, isnull(nullif(@active_start_date, 0), convert(int, convert(char(8), getdate(), 112))), @active_end_date, @active_start_time, @active_end_time)
  set @schedule_id = scope_identity()
  return 0
end
GO
create procedure dbo.sp_agent_planif @schedule_id int output, @schedule_name sysname output, @ecrire bit = 1 as
begin
  set nocount on
  declare @n int, @o varbinary(85), @i int, @x sysname
  select @n = count(*), @i = min(schedule_id), @o = max(owner_sid), @x = max(name) from dbo.sysschedules where (@schedule_id is null or schedule_id = @schedule_id) and (@schedule_name is null or name = @schedule_name)
  if @n = 0 or @schedule_id is null and @schedule_name is null begin raiserror(N'The specified schedule does not exist.', 16, 1) return 1 end
  if @n > 1 begin raiserror(N'There are two or more schedules named "%s". Specify @schedule_id instead of @schedule_name.', 16, 1, @schedule_name) return 1 end
  select @schedule_id = @i, @schedule_name = @x
  if @ecrire = 1 and @o <> suser_sid() and is_srvrolemember('sysadmin') = 0 begin raiserror(N'Only the owner of a schedule or a system administrator can change it.', 16, 1) return 1 end
  return 0
end
GO
create procedure dbo.sp_attach_schedule @job_id uniqueidentifier = null, @job_name sysname = null, @schedule_id int = null, @schedule_name sysname = null, @automatic_post bit = 1 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  exec @r = dbo.sp_agent_planif @schedule_id output, @schedule_name output
  if @r <> 0 return 1
  if not exists(select * from dbo.sysjobschedules where job_id = @job_id and schedule_id = @schedule_id) insert dbo.sysjobschedules(schedule_id, job_id) values(@schedule_id, @job_id)
  return 0
end
GO
create procedure dbo.sp_detach_schedule @job_id uniqueidentifier = null, @job_name sysname = null, @schedule_id int = null, @schedule_name sysname = null, @delete_unused_schedule bit = 0, @automatic_post bit = 1 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  exec @r = dbo.sp_agent_planif @schedule_id output, @schedule_name output, 0
  if @r <> 0 return 1
  delete dbo.sysjobschedules where job_id = @job_id and schedule_id = @schedule_id
  if @@rowcount = 0 begin raiserror(N'The schedule is not attached to the job.', 16, 1) return 1 end
  if @delete_unused_schedule = 1 and not exists(select * from dbo.sysjobschedules where schedule_id = @schedule_id) delete dbo.sysschedules where schedule_id = @schedule_id
  return 0
end
GO
create procedure dbo.sp_add_jobschedule @job_id uniqueidentifier = null, @job_name sysname = null, @name sysname, @enabled tinyint = 1, @freq_type int = 1, @freq_interval int = 0, @freq_subday_type int = 0, @freq_subday_interval int = 0, @freq_relative_interval int = 0, @freq_recurrence_factor int = 0, @active_start_date int = null, @active_end_date int = 99991231, @active_start_time int = 0, @active_end_time int = 235959, @schedule_id int = null output, @automatic_post bit = 1, @schedule_uid uniqueidentifier = null output as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  exec @r = dbo.sp_add_schedule @schedule_name = @name, @enabled = @enabled, @freq_type = @freq_type, @freq_interval = @freq_interval, @freq_subday_type = @freq_subday_type, @freq_subday_interval = @freq_subday_interval, @freq_relative_interval = @freq_relative_interval, @freq_recurrence_factor = @freq_recurrence_factor, @active_start_date = @active_start_date, @active_end_date = @active_end_date, @active_start_time = @active_start_time, @active_end_time = @active_end_time, @schedule_uid = @schedule_uid output, @schedule_id = @schedule_id output
  if @r <> 0 return 1
  insert dbo.sysjobschedules(schedule_id, job_id) values(@schedule_id, @job_id)
  return 0
end
GO
create procedure dbo.sp_update_schedule @schedule_id int = null, @name sysname = null, @new_name sysname = null, @enabled tinyint = null, @freq_type int = null, @freq_interval int = null, @freq_subday_type int = null, @freq_subday_interval int = null, @freq_relative_interval int = null, @freq_recurrence_factor int = null, @active_start_date int = null, @active_end_date int = null, @active_start_time int = null, @active_end_time int = null, @owner_login_name sysname = null, @automatic_post bit = 1 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_planif @schedule_id output, @name output
  if @r <> 0 return 1
  if @owner_login_name is not null and (suser_sid(@owner_login_name) is null or is_srvrolemember('sysadmin') = 0) begin raiserror(N'The specified @owner_login_name (''%s'') is invalid.', 16, 1, @owner_login_name) return 1 end
  if @freq_type not in (1, 4, 8, 16, 32, 64) begin raiserror(N'The specified @freq_type is invalid (valid values are 1, 4, 8, 16, 32, 64).', 16, 1) return 1 end
  update dbo.sysschedules set name = isnull(@new_name, name), enabled = isnull(@enabled, enabled), freq_type = isnull(@freq_type, freq_type), freq_interval = isnull(@freq_interval, freq_interval), freq_subday_type = isnull(@freq_subday_type, freq_subday_type), freq_subday_interval = isnull(@freq_subday_interval, freq_subday_interval), freq_relative_interval = isnull(@freq_relative_interval, freq_relative_interval), freq_recurrence_factor = isnull(@freq_recurrence_factor, freq_recurrence_factor),
    active_start_date = isnull(@active_start_date, active_start_date), active_end_date = isnull(@active_end_date, active_end_date), active_start_time = isnull(@active_start_time, active_start_time), active_end_time = isnull(@active_end_time, active_end_time), owner_sid = isnull(suser_sid(@owner_login_name), owner_sid), date_modified = getdate(), version_number += 1 where schedule_id = @schedule_id
  return 0
end
GO
create procedure dbo.sp_update_jobschedule @job_id uniqueidentifier = null, @job_name sysname = null, @name sysname, @new_name sysname = null, @enabled tinyint = null, @freq_type int = null, @freq_interval int = null, @freq_subday_type int = null, @freq_subday_interval int = null, @freq_relative_interval int = null, @freq_recurrence_factor int = null, @active_start_date int = null, @active_end_date int = null, @active_start_time int = null, @active_end_time int = null as
begin
  set nocount on
  declare @r int, @i int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  set @i = (select min(s.schedule_id) from dbo.sysschedules s join dbo.sysjobschedules j on j.schedule_id = s.schedule_id where j.job_id = @job_id and s.name = @name)
  if @i is null begin raiserror(N'The specified @name (''%s'') does not exist.', 16, 1, @name) return 1 end
  exec @r = dbo.sp_update_schedule @schedule_id = @i, @new_name = @new_name, @enabled = @enabled, @freq_type = @freq_type, @freq_interval = @freq_interval, @freq_subday_type = @freq_subday_type, @freq_subday_interval = @freq_subday_interval, @freq_relative_interval = @freq_relative_interval, @freq_recurrence_factor = @freq_recurrence_factor, @active_start_date = @active_start_date, @active_end_date = @active_end_date, @active_start_time = @active_start_time, @active_end_time = @active_end_time
  return @r
end
GO
create procedure dbo.sp_delete_schedule @schedule_id int = null, @schedule_name sysname = null, @force_delete bit = 0, @automatic_post bit = 1 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_planif @schedule_id output, @schedule_name output
  if @r <> 0 return 1
  if @force_delete = 0 and exists(select * from dbo.sysjobschedules where schedule_id = @schedule_id) begin raiserror(N'The schedule was not deleted because it is being used by one or more jobs.', 16, 1) return 1 end
  delete dbo.sysjobschedules where schedule_id = @schedule_id
  delete dbo.sysschedules where schedule_id = @schedule_id
  return 0
end
GO
create procedure dbo.sp_delete_jobschedule @job_id uniqueidentifier = null, @job_name sysname = null, @name sysname, @keep_schedule int = 0 as
begin
  set nocount on
  declare @r int, @i int, @d bit = 1 - @keep_schedule
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  set @i = (select min(s.schedule_id) from dbo.sysschedules s join dbo.sysjobschedules j on j.schedule_id = s.schedule_id where j.job_id = @job_id and s.name = @name)
  if @i is null begin raiserror(N'The specified @name (''%s'') does not exist.', 16, 1, @name) return 1 end
  exec @r = dbo.sp_detach_schedule @job_id = @job_id, @schedule_id = @i, @delete_unused_schedule = @d
  return @r
end
GO
create procedure dbo.sp_start_job @job_name sysname = null, @job_id uniqueidentifier = null, @error_flag int = 1, @server_name sysname = null, @step_name sysname = null, @output_flag int = 1 as
begin
  set nocount on
  declare @r int, @e int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  if not exists(select * from dbo.sysjobservers where job_id = @job_id) begin raiserror(N'Cannot start job ''%s'' because it does not have any job server(s) defined. Associate the job with a job server by calling sp_add_jobserver.', 16, 1, @job_name) return 1 end
  if not exists(select * from dbo.sysjobsteps where job_id = @job_id) begin raiserror(N'Cannot start the job "%s" because it does not have any job steps defined.', 16, 1, @job_name) return 1 end
  if @step_name is not null begin set @e = (select step_id from dbo.sysjobsteps where job_id = @job_id and step_name = @step_name) if @e is null begin raiserror(N'The specified @step_name (''%s'') does not exist.', 16, 1, @step_name) return 1 end end
  exec @r = sp_atlas_agent 'start', @job_id, @e
  if @r = 2 begin raiserror(N'SQLServerAgent Error: Request to run job %s refused because the job is already running from a previous request.', 16, 1, @job_name) return 1 end
  if @r = 3 begin raiserror(N'SQLServerAgent is not currently running so it cannot be notified of this action.', 16, 1) return 1 end
  if @output_flag = 1 print N'Job ''' + @job_name + N''' started successfully.'
  return 0
end
GO
create procedure dbo.sp_stop_job @job_name sysname = null, @job_id uniqueidentifier = null, @originating_server sysname = null, @server_name sysname = null as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output
  if @r <> 0 return 1
  exec @r = sp_atlas_agent 'stop', @job_id
  if @r <> 0 begin raiserror(N'SQLServerAgent Error: Request to stop job %s refused because the job is not currently running.', 16, 1, @job_name) return 1 end
  print N'Job ''' + @job_name + N''' stopped successfully.'
  return 0
end
GO
create procedure dbo.sp_help_job @job_id uniqueidentifier = null, @job_name sysname = null, @job_aspect varchar(9) = null, @job_type varchar(12) = null, @owner_login_name sysname = null, @subsystem nvarchar(40) = null, @category_name sysname = null, @enabled tinyint = null, @execution_status int = null as
begin
  set nocount on
  if @job_id is not null or @job_name is not null begin declare @r int exec @r = dbo.sp_agent_travail @job_id output, @job_name output, 0 if @r <> 0 return 1 end
  if isnull(@job_aspect, 'JOB') in ('JOB', 'ALL')
    select j.job_id, @@servername as originating_server, j.name, j.enabled, j.description, j.start_step_id, c.name as category, suser_sname(j.owner_sid) as owner, j.notify_level_eventlog, j.notify_level_email, j.notify_level_netsend, j.notify_level_page, isnull(o.name, N'(unknown)') as notify_email_operator, N'(unknown)' as notify_netsend_operator, N'(unknown)' as notify_page_operator, j.delete_level, j.date_created, j.date_modified, j.version_number,
      isnull(v.last_run_date, 0) as last_run_date, isnull(v.last_run_time, 0) as last_run_time, isnull(v.last_run_outcome, 5) as last_run_outcome, isnull(n.d, 0) as next_run_date, isnull(n.t, 0) as next_run_time, isnull(n.s, 0) as next_run_schedule_id,
      case when a.start_execution_date is not null and a.stop_execution_date is null then 1 else 4 end as current_execution_status, isnull((select convert(nvarchar(12), e.step_id) + N' (' + e.step_name + N')' from dbo.sysjobsteps e where e.job_id = j.job_id and a.stop_execution_date is null and e.step_id = isnull(a.last_executed_step_id, 0) + 1), N'0 (unknown)') as current_execution_step, 0 as current_retry_attempt,
      (select count(*) from dbo.sysjobsteps e where e.job_id = j.job_id) as has_step, (select count(*) from dbo.sysjobschedules e where e.job_id = j.job_id) as has_schedule, case when v.job_id is null then 0 else 1 end as has_target, 1 as type
    from dbo.sysjobs_view j join dbo.syscategories c on c.category_id = j.category_id left join dbo.sysjobservers v on v.job_id = j.job_id left join dbo.sysoperators o on o.id = j.notify_email_operator_id left join dbo.sysjobactivity a on a.job_id = j.job_id and a.session_id = (select max(session_id) from dbo.syssessions)
      outer apply (select top 1 x.next_run_date d, x.next_run_time t, x.schedule_id s from dbo.sysjobschedules x where x.job_id = j.job_id and x.next_run_date > 0 order by x.next_run_date, x.next_run_time) n
    where (@job_id is null or j.job_id = @job_id) and (@enabled is null or j.enabled = @enabled) and (@category_name is null or c.name = @category_name) and (@owner_login_name is null or suser_sname(j.owner_sid) = @owner_login_name) and (@execution_status is null or @execution_status = case when a.start_execution_date is not null and a.stop_execution_date is null then 1 else 4 end) order by j.name
  if @job_id is not null and isnull(@job_aspect, 'ALL') in ('ALL', 'STEPS') exec dbo.sp_help_jobstep @job_id = @job_id
  if @job_id is not null and isnull(@job_aspect, 'ALL') in ('ALL', 'SCHEDULES') exec dbo.sp_help_jobschedule @job_id = @job_id
  return 0
end
GO
create procedure dbo.sp_help_jobstep @job_id uniqueidentifier = null, @job_name sysname = null, @step_id int = null, @step_name sysname = null, @suffix bit = 0 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output, 0
  if @r <> 0 return 1
  select step_id, step_name, subsystem, command, flags, cmdexec_success_code, on_success_action, on_success_step_id, on_fail_action, on_fail_step_id, server, database_name, database_user_name, retry_attempts, retry_interval, os_run_priority, output_file_name, last_run_outcome, last_run_duration, last_run_retries, last_run_date, last_run_time, proxy_id from dbo.sysjobsteps where job_id = @job_id and (@step_id is null or step_id = @step_id) and (@step_name is null or step_name = @step_name) order by step_id
  return 0
end
GO
create procedure dbo.sp_help_schedule @schedule_id int = null, @schedule_name sysname = null, @attached_schedules_only bit = null, @include_description bit = 0 as
begin
  set nocount on
  select s.schedule_id, s.schedule_uid, s.name as schedule_name, s.enabled, s.freq_type, s.freq_interval, s.freq_subday_type, s.freq_subday_interval, s.freq_relative_interval, s.freq_recurrence_factor, s.active_start_date, s.active_end_date, s.active_start_time, s.active_end_time, s.date_created, cast(null as nvarchar(4000)) as schedule_description, (select count(*) from dbo.sysjobschedules j where j.schedule_id = s.schedule_id) as job_count
  from dbo.sysschedules s where (@schedule_id is null or s.schedule_id = @schedule_id) and (@schedule_name is null or s.name = @schedule_name) and (s.owner_sid = suser_sid() or is_srvrolemember('sysadmin') = 1 or is_member('SQLAgentReaderRole') = 1) order by s.schedule_id
  return 0
end
GO
create procedure dbo.sp_help_jobschedule @job_id uniqueidentifier = null, @job_name sysname = null, @schedule_name sysname = null, @schedule_id int = null, @include_description bit = 0 as
begin
  set nocount on
  declare @r int
  exec @r = dbo.sp_agent_travail @job_id output, @job_name output, 0
  if @r <> 0 return 1
  select s.schedule_id, s.name as schedule_name, s.enabled, s.freq_type, s.freq_interval, s.freq_subday_type, s.freq_subday_interval, s.freq_relative_interval, s.freq_recurrence_factor, s.active_start_date, s.active_end_date, s.active_start_time, s.active_end_time, s.date_created, cast(null as nvarchar(4000)) as schedule_description, j.next_run_date, j.next_run_time, s.schedule_uid, (select count(*) from dbo.sysjobschedules x where x.schedule_id = s.schedule_id) as job_count
  from dbo.sysschedules s join dbo.sysjobschedules j on j.schedule_id = s.schedule_id where j.job_id = @job_id and (@schedule_id is null or s.schedule_id = @schedule_id) and (@schedule_name is null or s.name = @schedule_name) order by s.schedule_id
  return 0
end
GO
create procedure dbo.sp_help_jobhistory @job_id uniqueidentifier = null, @job_name sysname = null, @step_id int = null, @sql_message_id int = null, @sql_severity int = null, @start_run_date int = null, @end_run_date int = null, @start_run_time int = null, @end_run_time int = null, @minimum_run_duration int = null, @run_status int = null, @minimum_retries int = null, @oldest_first int = 0, @server sysname = null, @mode varchar(7) = 'SUMMARY' as
begin
  set nocount on
  if @job_id is not null or @job_name is not null begin declare @r int exec @r = dbo.sp_agent_travail @job_id output, @job_name output, 0 if @r <> 0 return 1 end
  select h.instance_id, h.job_id, j.name as job_name, h.step_id, h.step_name, h.sql_message_id, h.sql_severity, h.message, h.run_status, h.run_date, h.run_time, h.run_duration, cast(null as nvarchar(20)) as operator_emailed, cast(null as nvarchar(20)) as operator_netsent, cast(null as nvarchar(20)) as operator_paged, h.retries_attempted, h.server
  from dbo.sysjobhistory h join dbo.sysjobs_view j on j.job_id = h.job_id where (@job_id is null or h.job_id = @job_id) and (@step_id is null or h.step_id = @step_id) and (@run_status is null or h.run_status = @run_status) and (@start_run_date is null or h.run_date >= @start_run_date) and (@end_run_date is null or h.run_date <= @end_run_date) and (@start_run_time is null or h.run_time >= @start_run_time) and (@end_run_time is null or h.run_time <= @end_run_time)
    and (@minimum_run_duration is null or h.run_duration >= @minimum_run_duration) and (@sql_message_id is null or h.sql_message_id = @sql_message_id) and (@sql_severity is null or h.sql_severity = @sql_severity) and (@minimum_retries is null or h.retries_attempted >= @minimum_retries) order by case when @oldest_first = 1 then h.instance_id else -h.instance_id end
  return 0
end
GO
create procedure dbo.sp_help_jobactivity @job_id uniqueidentifier = null, @job_name sysname = null, @session_id int = null as
begin
  set nocount on
  select a.session_id, a.job_id, j.name as job_name, a.run_requested_date, a.run_requested_source, a.queued_date, a.start_execution_date, a.last_executed_step_id, a.last_executed_step_date as last_exectued_step_date, a.stop_execution_date, a.next_scheduled_run_date, a.job_history_id, h.message, h.run_status, h.operator_id_emailed, h.operator_id_netsent, h.operator_id_paged
  from dbo.sysjobactivity a join dbo.sysjobs_view j on j.job_id = a.job_id left join dbo.sysjobhistory h on h.instance_id = a.job_history_id where a.session_id = isnull(@session_id, (select max(session_id) from dbo.syssessions)) and (@job_id is null or a.job_id = @job_id) and (@job_name is null or j.name = @job_name) order by j.name
  return 0
end
GO
create procedure dbo.sp_purge_jobhistory @job_name sysname = null, @job_id uniqueidentifier = null, @oldest_date datetime = null as
begin
  set nocount on
  if @job_id is not null or @job_name is not null begin declare @r int exec @r = dbo.sp_agent_travail @job_id output, @job_name output if @r <> 0 return 1 end
  else if is_srvrolemember('sysadmin') = 0 begin raiserror(N'Only a system administrator can purge the history of every job.', 16, 1) return 1 end
  delete dbo.sysjobhistory where (@job_id is null or job_id = @job_id) and (@oldest_date is null or dbo.agent_datetime(run_date, run_time) < @oldest_date)
  print convert(nvarchar(12), @@rowcount) + N' history entries purged.'
  return 0
end
GO
create role SQLAgentUserRole
create role SQLAgentReaderRole
create role SQLAgentOperatorRole
alter role SQLAgentUserRole add member SQLAgentReaderRole
alter role SQLAgentReaderRole add member SQLAgentOperatorRole
declare @s nvarchar(max) = N''
select @s += N'grant execute on dbo.' + name + N' to SQLAgentUserRole; ' from sys.procedures where name not in (N'sp_agent_travail', N'sp_agent_etape', N'sp_agent_planif', N'sp_add_operator', N'sp_delete_operator', N'sp_add_category', N'sp_delete_category')
exec(@s)
grant select on dbo.sysjobs_view to SQLAgentUserRole
grant select on dbo.syscategories to SQLAgentUserRole
"""

# ---------------------------------------------------------------- prochaine heure
type
  Planif* = object
    id*, genre*, interv*, jour*, pas*, relatif*, facteur*: int      ## genre : freq_type ; jour, pas : freq_subday_type et _interval
    d0*, d1*, h0*, h1*: int                                          ## dates AAAAMMJJ, heures HHMMSS
proc versJour(d: int): int64 = mkTicks(clamp(d div 10000, 1, 9999), clamp(d div 100 mod 100, 1, 12), clamp(d mod 100, 1, daysInMonth(clamp(d div 10000, 1, 9999), clamp(d div 100 mod 100, 1, 12)))) div TicksDay
proc secondes(h: int): int = h div 10000 * 3600 + h div 100 mod 100 * 60 + h mod 100
proc jourVoulu(p: Planif, j: int64): bool =
  ## la planification comprend-elle le jour j ?
  let j0 = versJour(p.d0)
  if j < j0 or j > versJour(min(p.d1, 99991231)): return false
  let sem = int((j + 1) mod 7)              # 0 : dimanche (le jour 0 est un lundi)
  proc ymd(j: int64): tuple[y, m, d: int] = civil(j)
  let ((y, m, d), (y0, m0, _)) = (ymd(j), ymd(j0))
  let f = max(1, p.facteur)
  case p.genre
  of 1: j == j0
  of 4: (j - j0) mod max(1, p.interv) == 0
  of 8:
    # semaines comptées depuis celle du départ, qui commence un dimanche
    let (s, s0) = ((j - sem) div 7, (j0 - int((j0 + 1) mod 7)) div 7)
    (p.interv and (1 shl sem)) != 0 and (s - s0) mod f == 0
  of 16: d == p.interv and ((y - y0) * 12 + m - m0) mod f == 0
  of 32:
    if ((y - y0) * 12 + m - m0) mod f != 0: return false
    proc bon(k: int64): bool =
      let w = int((k + 1) mod 7)
      case p.interv
      of 1 .. 7: w == p.interv - 1
      of 8: true
      of 9: w in 1 .. 5
      else: w in {0, 6}
    if not bon(j): return false
    let prem = j - d + 1
    if p.relatif == 16:                      # le dernier du mois
      for k in j + 1 .. prem + daysInMonth(y, m) - 1: (if bon(k): return false)
      return true
    var n = 0
    for k in prem .. j: n += int(bon(k))
    n == (case p.relatif
      of 1: 1
      of 2: 2
      of 4: 3
      else: 4)
  else: false
proc prochaine*(p: Planif, apres: int64): int64 =
  ## premier déclenchement strictement après cet instant ; 0 : plus aucun
  if p.genre in [64, 128]: return 0
  let (h0, h1) = (secondes(p.h0), secondes(p.h1))
  var j = max(apres div TicksDay, versJour(p.d0))
  let debut = apres div TicksDay
  let seul = p.genre == 1 or p.jour in [0, 1] or p.pas <= 0
  let pas = p.pas * (case p.jour
    of 2: 1
    of 4: 60
    else: 3600)
  # une plage qui passe minuit se finit le lendemain
  for _ in 0 .. 366 * 9:
    if not seul and h1 < h0 and p.jourVoulu(j - 1):
      let s = (if j == debut: int((apres - j * TicksDay) div TicksSec) + 1 else: 0)
      let x = h0 + (max(0, s + 86400 - h0) + pas - 1) div pas * pas - 86400
      if x <= h1: return j * TicksDay + x.int64 * TicksSec
    if p.jourVoulu(j):
      var s = (if j == debut: int((apres - j * TicksDay) div TicksSec) + 1 else: 0)
      if seul: (if s <= h0: return j * TicksDay + h0.int64 * TicksSec)
      else:
        let x = h0 + (max(0, s - h0) + pas - 1) div pas * pas
        if x <= (if h1 < h0: 86399 else: h1): return j * TicksDay + x.int64 * TicksSec
    if p.genre == 1 and j > versJour(p.d0): return 0
    inc j
  0

# ---------------------------------------------------------------- exécution
type
  SuitAgent = ref object of CapSink
    ## messages d'une étape
    texte: string
    num, sev: int
  Demande = tuple[job: string, etape: int, source: string]
  EnCours = ref object
    s: Sess
    arret: bool
var
  vAgent: Lock
  demandes: seq[Demande]
  travaux: Table[string, EnCours]        ## par job_id
  agentVit*: bool
  agentSession: int
initLock vAgent
method info(k: SuitAgent, num, state, sev: int, msg: string, line: int, prc: string) =
  if num in [-1, 5701, 5703, 3621]: return
  if sev > 10 and (k.num == 0 or sev >= k.sev): (k.num = num; k.sev = sev)
  if k.texte.len < 3600: k.texte.add (if k.texte != "": " " else: "") & msg & " [SQLSTATE " & (if sev > 10: "42000" else: "01000") & "] (" & (if sev > 10: "Error" else: "Message") & " " & $num & ")"
  k.rels.setLen 0
method row(k: SuitAgent, r: Row) = discard
proc agentSess(k: Sink, compte: string): Sess =
  result = newSess(k)
  result.user = compte; result.ident = Ident(login: compte); result.app = "SQLAgent"; result.host = "local"
  sessions.add result
proc finSess(s: Sess) =
  let i = sessions.find(s)
  if i >= 0: sessions.delete i
  s.closeSess
proc interroger(s: Sess, q: string): seq[Row] =
  ## une requête interne ; les erreurs arrêtent l'appelant
  let k = CapSink(s.sink)
  k.rels.setLen 0
  for b in splitGo(q): (if not s.runBatch(b): raise err(50000, "SQL Agent : " & $s.lastErr & " dans " & b[0 ..< min(b.len, 300)]))
  if k.rels.len > 0 and k.rels[^1].rows != nil: (for i in 0 ..< k.rels[^1].rows.len: result.add k.rels[^1].rows.lire(i))
proc lit(x: string): string = "N'" & x.replace("'", "''") & "'"
proc entierDate(t: int64): tuple[d, h: int] =
  let c = civil(t div TicksDay)
  let s = int((t mod TicksDay) div TicksSec)
  (c.y * 10000 + c.m * 100 + c.d, s div 3600 * 10000 + s div 60 mod 60 * 100 + s mod 60)
proc duree(ms: int64): int = (let s = int(ms div 1000); s div 3600 * 10000 + s div 60 mod 60 * 100 + s mod 60)
proc installerAgent(s: Sess) =
  let d = srv.dbs["msdb"]
  s.db = d
  if d.objs.getOrDefault("dbo.sysjobs") == nil: discard s.interroger(AgentTables)
  # les procédures sont refaites quand le serveur en apporte de nouvelles
  let v = d.objs.getOrDefault("dbo.agent_version")
  if v == nil or v.text.find("return " & $AgentVersion & " ") < 0:
    for n in ["SQLAgentOperatorRole", "SQLAgentReaderRole", "SQLAgentUserRole"]:
      discard s.interroger("if database_principal_id('" & n & "') is not null begin declare @s nvarchar(max) = N''; select @s += N'alter role ' + quotename(r.name) + N' drop member ' + quotename(m.name) + N';' from sys.database_role_members x join sys.database_principals r on r.principal_id = x.role_principal_id join sys.database_principals m on m.principal_id = x.member_principal_id where r.name = '" & n & "'; exec(@s); drop role " & n & " end")
    for b in splitGo(AgentProcs):
      let m = strutils.splitWhitespace(b.strip)
      if m.len > 2 and m[0] == "create" and m[1] in ["procedure", "view", "function"]: discard s.interroger("drop " & m[1] & " if exists " & m[2].split('(')[0])
      discard s.interroger(b)
    discard s.interroger("create or alter function dbo.agent_version() returns int as begin return " & $AgentVersion & " end")
proc jetons(x, job, nom: string, etape: int, nomEtape: string): string =
  ## $(ESCAPE_SQUOTE(JOBNAME)) et les autres
  result = x
  if "$(" notin x: return
  let (d, h) = entierDate(nowTicks())
  for (k, v) in [("JOBID", "0x" & job.replace("-", "")), ("JOBNAME", nom), ("STEPID", $etape), ("STEPNAME", nomEtape), ("DATE", $d), ("TIME", align($h, 6, '0')), ("SRVR", srv.cfg.serverName), ("INST", ""), ("MACH", srv.cfg.serverName)]:
    result = result.multiReplace(("$(ESCAPE_SQUOTE(" & k & "))", v.replace("'", "''")), ("$(ESCAPE_NONE(" & k & "))", v), ("$(ESCAPE_DQUOTE(" & k & "))", v.replace("\"", "\"\"")), ("$(ESCAPE_RBRACKET(" & k & "))", v.replace("]", "]]")), ("$(" & k & ")", v))
proc derouler(d: Demande, c: EnCours) =
  ## un travail, de sa première à sa dernière étape
  prendreMoteur()
  let a = agentSess(CapSink(), srv.cfg.user)
  a.interne = true
  a.db = srv.dbs["msdb"]
  let j = lit(d.job)
  template sql(q: string): seq[Row] = a.interroger(q)
  let t0 = nowTicks()
  let m0 = getMonoTime()
  try:
    let r = sql("select name, start_step_id, suser_sname(owner_sid), delete_level from dbo.sysjobs where job_id = " & j)
    if r.len == 0: return
    let (nom, dep, compte, del) = (r[0][0].s[], r[0][1].i.int, (if r[0][2].isNull: "" else: r[0][2].s[]), r[0][3].i.int)
    discard sql("update dbo.sysjobactivity set run_requested_date = getdate(), run_requested_source = " & lit(d.source) & ", queued_date = null, start_execution_date = getdate(), last_executed_step_id = null, last_executed_step_date = null, stop_execution_date = null, job_history_id = null where session_id = " & $agentSession & " and job_id = " & j &
      "; if @@rowcount = 0 insert dbo.sysjobactivity(session_id, job_id, run_requested_date, run_requested_source, start_execution_date) values(" & $agentSession & ", " & j & ", getdate(), " & lit(d.source) & ", getdate())")
    var etape = (if d.etape > 0: d.etape else: dep)
    var (issue, dite, derniere, faites) = (1, "", 0, 0)
    proc noter(e: int, n, msg: string, num, sev, statut: int, debut: int64, ms: int64, essais: int) =
      let (dd, hh) = entierDate(debut)
      discard a.interroger("insert dbo.sysjobhistory(job_id, step_id, step_name, sql_message_id, sql_severity, message, run_status, run_date, run_time, run_duration, retries_attempted, server) values(" & j & ", " & $e & ", " & lit(n) & ", " & $num & ", " & $sev & ", " & lit(msg.runeSubStr(0, min(msg.runeLen, 4000))) & ", " & $statut & ", " & $dd & ", " & $hh & ", " & $duree(ms) & ", " & $essais & ", @@servername)")
    if compte == "":
      issue = 0; dite = "The job failed.  Unable to determine if the owner of job " & nom & " has server access."
      etape = 0
    while etape > 0:
      let e = sql("select step_name, command, database_name, database_user_name, retry_attempts, retry_interval, on_success_action, on_success_step_id, on_fail_action, on_fail_step_id from dbo.sysjobsteps where job_id = " & j & " and step_id = " & $etape)
      if e.len == 0: (if faites == 0: issue = 0); break
      proc tx(i: int): string = (if e[0][i].isNull: "" else: e[0][i].s[])
      proc nb(i: int): int = e[0][i].i.int
      inc faites
      derniere = etape
      var bon = false
      var essai = 0
      while true:
        let (d0, z0) = (nowTicks(), getMonoTime())
        let k = SuitAgent()
        let s = agentSess(k, compte)
        s.app = "SQLAgent - TSQL JobStep (Job 0x" & d.job.replace("-", "") & " : Step " & $etape & ")"
        withLock vAgent: c.s = s
        bon = true
        try:
          let base = findDb(tx(2))
          if base == nil: raise err(911, "Database '" & tx(2) & "' does not exist. Make sure that the name is entered correctly.")
          if not s.runBatch("use " & crochets(base.name)): bon = false
          if bon and tx(3) != "": bon = s.runBatch("execute as user = " & lit(tx(3)))
          if bon:
            for b in splitGo(jetons(tx(1), d.job, nom, etape, tx(0))):
              if b.strip == "": continue
              if not s.runBatch(b) or k.num != 0: (bon = false; break)
        except SqlErr as x: (k.info(x.num, 1, x.sev, x.msg, 1, ""); bon = false)
        except Defect as x: (k.info(50000, 1, 16, "Erreur interne : " & x.msg, 1, ""); bon = false)
        withLock vAgent: c.s = nil
        finSess(s)
        let ms = (getMonoTime() - z0).inMilliseconds
        let annule = c.arret
        let reste = not bon and not annule and essai < nb(4)
        let statut = (if annule: 3 elif bon: 1 elif reste: 2 else: 0)
        noter(etape, tx(0), "Executed as user: " & (if tx(3) != "": tx(3) else: compte) & ". " & k.texte & (if k.texte != "": ".  " else: "") & (case statut
          of 1: "The step succeeded."
          of 2: "The step failed and will be retried."
          of 3: "The step was cancelled (stopped)."
          else: "The step failed."), k.num, k.sev, statut, d0, ms, essai)
        let (dd, hh) = entierDate(d0)
        discard sql("update dbo.sysjobsteps set last_run_outcome = " & $statut & ", last_run_duration = " & $duree(ms) & ", last_run_retries = " & $essai & ", last_run_date = " & $dd & ", last_run_time = " & $hh & " where job_id = " & j & " and step_id = " & $etape & "; update dbo.sysjobactivity set last_executed_step_id = " & $etape & ", last_executed_step_date = getdate() where session_id = " & $agentSession & " and job_id = " & j)
        if not reste: break
        inc essai
        let fin = getMonoTime() + initDuration(minutes = max(0, nb(5)))
        rendreMoteur()
        while getMonoTime() < fin and not c.arret: sleep(200)
        prendreMoteur()
      if c.arret: (issue = 3; break)
      let (act, vers) = (if bon: (nb(6), nb(7)) else: (nb(8), nb(9)))
      case act
      of 1: (issue = 1; break)
      of 2: (issue = 0; break)
      of 3: (issue = int(bon); inc etape)
      else: (issue = int(bon); etape = vers)
      if faites > 10_000: (issue = 0; dite = "Le travail tourne en rond : arrêté après 10 000 étapes."; break)
    if dite == "": dite = "The job " & (case issue
      of 1: "succeeded"
      of 3: "was stopped prior to completion"
      else: "failed") & ".  The Job was invoked by " & d.source & ".  The last step to run was step " & $derniere & "."
    let ms = (getMonoTime() - m0).inMilliseconds
    noter(0, "(Job outcome)", dite, 0, 0, issue, t0, ms, 0)
    let (dd, hh) = entierDate(t0)
    discard sql("update dbo.sysjobactivity set stop_execution_date = getdate(), job_history_id = ident_current('dbo.sysjobhistory') where session_id = " & $agentSession & " and job_id = " & j & "; update dbo.sysjobservers set last_run_outcome = " & $issue & ", last_outcome_message = " & lit(dite) & ", last_run_date = " & $dd & ", last_run_time = " & $hh & ", last_run_duration = " & $duree(ms) & " where job_id = " & j &
      "; delete dbo.sysjobhistory where job_id = " & j & " and instance_id not in (select top 1000 instance_id from dbo.sysjobhistory where job_id = " & j & " order by instance_id desc)")
    if del == 3 or del == 1 and issue == 1 or del == 2 and issue != 1: discard sql("exec dbo.sp_delete_job @job_id = " & j)
  except SqlErr as e: stderr.writeLine e.msg
  finally:
    withLock vAgent: travaux.del d.job
    finSess(a)
    rendreMoteur()
proc lancerTravail(d: Demande): int =
  ## 0 : lancé ; 2 : il tourne déjà ; 3 : l'agent est arrêté
  if not agentVit: return 3
  let c = EnCours()
  withLock vAgent:
    if d.job in travaux: return 2
    travaux[d.job] = c
  let x = d
  if not lancer(proc() {.gcsafe.} = ({.cast(gcsafe).}: derouler(x, c))):
    withLock vAgent: travaux.del d.job
    return 3
proc ordreAgent(s: Sess, quoi, job: string, etape: int): int =
  ## appelé par sp_start_job et sp_stop_job, qui ont contrôlé les droits ; à la main, il faut être administrateur
  if not (s.frame != nil and s.frame.obj != nil and lc(s.frame.obj.name) in ["sp_start_job", "sp_stop_job"] and srv.dbs["msdb"].objs.getOrDefault("dbo." & lc(s.frame.obj.name)) == s.frame.obj) and not s.estSysadmin: raise err(229, "The EXECUTE permission was denied on the object 'sp_atlas_agent', database 'msdb', schema 'dbo'.", 14)
  let j = job.toUpperAscii
  if quoi == "start":
    # parti seulement une fois la transaction validée : le travail pourrait sinon ne pas encore exister pour les autres
    return lancerTravail((j, etape, "User " & s.ident.login))
  withLock vAgent:
    let c = travaux.getOrDefault(j)
    if c == nil: return 1
    c.arret = true
    if c.s != nil: c.s.cancelReq = true
proc prochainsAgent(s: Sess, id, nombre, depuis: string) =
  let r = s.execSelect(parseBatch("select schedule_id, freq_type, freq_interval, freq_subday_type, freq_subday_interval, freq_relative_interval, freq_recurrence_factor, active_start_date, active_end_date, active_start_time, active_end_time from msdb.dbo.sysschedules where schedule_id = " & $(try: parseInt(id) except ValueError: 0))[0].sel, nil, newCtx(s))
  if r.rows.len == 0: raise err(14262, "The specified @schedule_id ('" & id & "') does not exist.")
  proc n(i: int): int = r.rows.at(0)[][i].i.int
  let p = Planif(id: n(0), genre: n(1), interv: n(2), jour: n(3), pas: n(4), relatif: n(5), facteur: n(6), d0: n(7), d1: n(8), h0: n(9), h1: n(10))
  var t = (if depuis == "": nowTicks() else: convertTo(sv(depuis), ty(tNVarchar, 50), ty(tDateTime)).i)
  let o = mkRel("prochaine_execution d")
  for _ in 1 .. clamp((try: parseInt(nombre) except ValueError: 10), 1, 1000):
    t = p.prochaine(t)
    if t == 0: break
    o.rows.add @[dtv(t)]
  s.sendRel(o)
proc attendreSeconde() = sleep(1000 - int((nowTicks() mod TicksSec) div 10_000) mod 1000)
proc boucleAgent*() =
  ## une fois par seconde : quels travaux doivent partir ?
  prendreMoteur()
  let s = agentSess(CapSink(), srv.cfg.user)
  s.interne = true
  try:
    s.installerAgent
    agentSession = s.interroger("set nocount on; insert dbo.syssessions(agent_start_date) values(getdate()); select cast(scope_identity() as int)")[0][0].i.int
  except SqlErr as e:
    stderr.writeLine "SQL Agent arrêté : ", e.msg
    finSess(s); rendreMoteur()
    return
  agentVit = true
  let d = srv.dbs["msdb"]
  type Prevu = tuple[job: string, p: Planif, a: int64]
  var plan: seq[Prevu]
  var vers = ""
  proc table(n: string): Tbl = (let o = d.objs.getOrDefault("dbo." & n); if o == nil: nil else: o.tbl)
  proc etat(): string = (for n in ["sysjobs", "sysschedules"]: (let t = table(n); (if t != nil: result.add $t.ver & "/" & $t.id & " "))); (let t = table("sysjobschedules"); (if t != nil: result.add $t.live & "/" & $t.id))
  var liens = -1
  var demarre = true
  rendreMoteur()
  while true:
    # d'abord sans gêner personne : demander le moteur entier ferait attendre toute lecture derrière une longue
    prendreMoteur(partage = true, passe = true)
    let j = table("sysjobschedules")
    let agir = j != nil and j.chg.len == 0 and (etat() != vers or j.ver != liens) or plan.anyIt(it.a > 0 and it.a <= nowTicks())
    rendreMoteur()
    if not agir:
      attendreSeconde()
      continue
    prendreMoteur()
    try:
      let t = table("sysjobschedules")
      let e = etat()
      if t != nil and (e != vers or t.ver != liens) and t.chg.len == 0:
        # quelque chose a changé : tout est relu, les heures déjà fixées sont gardées
        var neuf: seq[Prevu]
        let ici = nowTicks()
        for r0 in s.interroger("select cast(j.job_id as varchar(36)), s.schedule_id, freq_type, freq_interval, freq_subday_type, freq_subday_interval, freq_relative_interval, freq_recurrence_factor, active_start_date, active_end_date, active_start_time, active_end_time from msdb.dbo.sysjobs j join msdb.dbo.sysjobschedules x on x.job_id = j.job_id join msdb.dbo.sysschedules s on s.schedule_id = x.schedule_id where j.enabled = 1 and s.enabled = 1 and exists(select * from msdb.dbo.sysjobservers v where v.job_id = j.job_id)"):
          let r = r0
          proc n(i: int): int = r[i].i.int
          let p = Planif(id: n(1), genre: n(2), interv: n(3), jour: n(4), pas: n(5), relatif: n(6), facteur: n(7), d0: n(8), d1: n(9), h0: n(10), h1: n(11))
          var a = -1'i64
          for y in plan: (if y.job == r[0].s[] and y.p == p: a = y.a)
          if a < 0: a = p.prochaine(ici - TicksSec)
          neuf.add (r[0].s[].toUpperAscii, p, a)
          if demarre and p.genre == 64: discard lancerTravail((r[0].s[].toUpperAscii, 0, "Start Sequence"))
        plan = neuf
        demarre = false
        var q = "set nocount on; update msdb.dbo.sysjobschedules set next_run_date = 0, next_run_time = 0 where next_run_date <> 0 and not exists(select * from msdb.dbo.sysjobs j join msdb.dbo.sysschedules s on s.schedule_id = sysjobschedules.schedule_id where j.job_id = sysjobschedules.job_id and j.enabled = 1 and s.enabled = 1);"
        for y in plan: (let (dd, hh) = (if y.a == 0: (0, 0) else: entierDate(y.a)); q.add " update msdb.dbo.sysjobschedules set next_run_date = " & $dd & ", next_run_time = " & $hh & " where job_id = " & lit(y.job) & " and schedule_id = " & $y.p.id & " and (next_run_date <> " & $dd & " or next_run_time <> " & $hh & ");")
        discard s.interroger(q)
        vers = etat(); liens = table("sysjobschedules").ver
      let ici = nowTicks()
      for y in plan.mitems:
        if y.a > 0 and y.a <= ici:
          discard lancerTravail((y.job, 0, "Schedule " & $y.p.id))
          y.a = y.p.prochaine(ici)           # les échéances manquées ne sont pas rattrapées
          let (dd, hh) = (if y.a == 0: (0, 0) else: entierDate(y.a))
          discard s.interroger("update msdb.dbo.sysjobschedules set next_run_date = " & $dd & ", next_run_time = " & $hh & " where job_id = " & lit(y.job) & " and schedule_id = " & $y.p.id & "; if @@rowcount > 0 update msdb.dbo.sysjobactivity set next_scheduled_run_date = msdb.dbo.agent_datetime(" & $dd & ", " & $hh & ") where session_id = " & $agentSession & " and job_id = " & lit(y.job))
          liens = table("sysjobschedules").ver
    except SqlErr as e: stderr.writeLine e.msg
    except Exception as e: noterFaute("SQL Agent, " & $e.name & ", " & e.msg)
    finally: rendreMoteur()
    attendreSeconde()
