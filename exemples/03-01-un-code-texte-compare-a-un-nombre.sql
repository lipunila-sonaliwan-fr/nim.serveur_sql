-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Colis;
create table dbo.Colis(Suivi varchar(12) not null primary key, Poids int not null);
insert dbo.Colis select cast(n as varchar(12)), n % 50 from dbo.Nombre where n <= 20000;
GO
-- AVANT
set statistics tree on;
GO
select Suivi, Poids from dbo.Colis where Suivi = 4711;
GO
exec sp_atlas_conseils;
GO
-- APRES
select Suivi, Poids from dbo.Colis where Suivi = '4711';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
