-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
declare @client int = 101, @depuis datetime = null;
select CommandeId, Jour, Statut from dbo.Commande
where (@client is null or ClientId = @client)
  and (@depuis is null or Jour >= @depuis);
GO
exec sp_atlas_conseils;
GO
-- APRES
declare @client int = 101, @depuis datetime = null;
declare @sql nvarchar(max) =
    N'select CommandeId, Jour, Statut from dbo.Commande where 1 = 1';
if @client is not null set @sql += N' and ClientId = @client';
if @depuis is not null set @sql += N' and Jour >= @depuis';
exec sp_executesql @sql, N'@client int, @depuis datetime', @client, @depuis;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
