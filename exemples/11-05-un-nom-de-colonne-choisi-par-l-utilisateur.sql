-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @tri sysname = N'Ville; drop table dbo.Client';
if not exists (select 1 from sys.columns
               where object_id = object_id('dbo.Client') and name = @tri)
    set @tri = N'Nom';
declare @sql nvarchar(400) =
    N'select top (2) ClientId, Nom from dbo.Client order by '
    + quotename(@tri) + N', ClientId';
exec sp_executesql @sql;
GO
