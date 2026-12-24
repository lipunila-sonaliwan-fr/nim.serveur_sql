-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @saisie nvarchar(100) = N'x'' or 1 = 1 --';
exec sp_executesql N'select count(*) as Lus from dbo.Client where Nom = @nom',
                   N'@nom nvarchar(60)', @nom = @saisie;
GO
