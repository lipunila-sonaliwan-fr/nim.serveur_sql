-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Tache;
create table dbo.Tache(Id int primary key, Etat char(1) not null);
insert dbo.Tache values (1, 'N'), (2, 'N'), (3, 'N');
GO
