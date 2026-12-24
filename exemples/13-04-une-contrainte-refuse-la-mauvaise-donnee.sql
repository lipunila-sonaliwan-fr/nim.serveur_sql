-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Remise;
create table dbo.Remise(
    ProduitId int not null constraint FK_Remise_Produit references dbo.Produit(ProduitId),
    Taux decimal(4,2) not null constraint CK_Remise_Taux check (Taux between 0 and 50),
    Debut date not null, Fin date not null,
    constraint PK_Remise primary key (ProduitId, Debut),
    constraint CK_Remise_Dates check (Fin > Debut));
GO
insert dbo.Remise values (1, 80, '20250101', '20250201');
GO
