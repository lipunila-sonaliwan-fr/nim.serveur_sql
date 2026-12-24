-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Travail;
select CommandeId, ClientId into dbo.Travail from dbo.Commande where CommandeId <= 50000;
GO
-- AVANT
set statistics tree on;
GO
delete dbo.Travail;
select count(*) as Reste from dbo.Travail;
GO
exec sp_atlas_conseils;
GO
drop table if exists dbo.Travail;
select CommandeId, ClientId into dbo.Travail from dbo.Commande where CommandeId <= 50000;
GO
-- APRES
truncate table dbo.Travail;
select count(*) as Reste from dbo.Travail;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
