-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Facture; drop table if exists dbo.FactureJournal;
create table dbo.Facture(FactureId int identity(1, 1) primary key, Montant decimal(9,2));
create table dbo.FactureJournal(Id int identity(9000, 1) primary key, FactureId int);
GO
create trigger dbo.Facture_i on dbo.Facture after insert as
insert dbo.FactureJournal(FactureId) select FactureId from inserted;
GO
insert dbo.Facture(Montant) values (10);
select @@identity as AvecIdentity, scope_identity() as AvecScope;
declare @cles table(FactureId int, Montant decimal(9,2));
insert dbo.Facture(Montant) output inserted.FactureId, inserted.Montant into @cles
values (20), (30), (40);
select FactureId, Montant from @cles order by FactureId;
GO
