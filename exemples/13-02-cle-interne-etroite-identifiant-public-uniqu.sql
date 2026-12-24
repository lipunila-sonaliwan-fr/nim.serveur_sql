-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Dossier;
create table dbo.Dossier(
    DossierId int identity(1, 1) not null constraint PK_Dossier primary key clustered,
    Public_   uniqueidentifier not null constraint DF_Dossier_Public default newid()
              constraint UQ_Dossier_Public unique nonclustered,
    Titre     nvarchar(80) not null);
insert dbo.Dossier(Titre) values (N'Premier'), (N'Second');
select DossierId, len(cast(Public_ as varchar(36))) as LongueurGuid, Titre
from dbo.Dossier;
GO
