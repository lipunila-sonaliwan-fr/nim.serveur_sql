-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
-- AVANT
set statistics tree on;
GO
select count(*) as n from dbo.Commande;
GO
exec sp_atlas_conseils;
GO
-- APRES
select sum(row_count) as n from sys.dm_db_partition_stats
where object_id = object_id('dbo.Commande') and index_id in (0, 1);
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
