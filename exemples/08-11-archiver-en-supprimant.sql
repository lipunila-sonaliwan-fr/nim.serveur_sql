-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.StockArchive;
create table dbo.StockArchive(
    ProduitId int, Quantite int, Quand datetime2 default sysdatetime());
delete dbo.Stock output deleted.ProduitId, deleted.Quantite
into dbo.StockArchive(ProduitId, Quantite) where Quantite < 11;
select (select count(*) from dbo.Stock) as Stock,
       (select count(*) from dbo.StockArchive) as Archive;
GO
