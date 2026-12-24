-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Annuaire;
create table dbo.Annuaire(
    Id int primary key, Courriel varchar(80) not null,
    Inverse as reverse(Courriel) persisted);
insert dbo.Annuaire(Id, Courriel)
select ClientId, Courriel from dbo.Client where Courriel is not null;
create index IX_Annuaire_Inverse on dbo.Annuaire(Inverse) include (Courriel);
GO
-- AVANT
set statistics tree on;
GO
select Id, Courriel from dbo.Annuaire
where Courriel like '%4999@exemple.fr';
GO
exec sp_atlas_conseils;
GO
-- APRES
select Id, Courriel from dbo.Annuaire
where Inverse like reverse('4999@exemple.fr') + '%';
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
