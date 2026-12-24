-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Stock;
create table dbo.Stock(
    ProduitId int primary key, Quantite int not null check (Quantite >= 0));
insert dbo.Stock values (1, 10);
update dbo.Stock set Quantite -= 8 where ProduitId = 1 and Quantite >= 8;
select @@rowcount as Premiere;
update dbo.Stock set Quantite -= 8 where ProduitId = 1 and Quantite >= 8;
select @@rowcount as Seconde;
GO
