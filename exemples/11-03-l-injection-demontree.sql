-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @saisie nvarchar(100) = N'x'' or 1 = 1 --';
declare @sql nvarchar(400) =
    N'select count(*) as Lus from dbo.Client where Nom = N''' + @saisie + N'''';
print @sql;
exec (@sql);
GO
