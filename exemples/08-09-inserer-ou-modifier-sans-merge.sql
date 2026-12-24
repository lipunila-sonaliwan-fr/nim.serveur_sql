-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Stock;
create table dbo.Stock(ProduitId int primary key, Quantite int not null);
insert dbo.Stock values (1, 10);
GO
create or alter procedure dbo.Stock_ajouter @p int, @q int as
begin
    set nocount on; set xact_abort on;
    begin tran;
    update dbo.Stock with (updlock, serializable) set Quantite += @q where ProduitId = @p;
    if @@rowcount = 0 insert dbo.Stock(ProduitId, Quantite) values (@p, @q);
    commit;
end;
GO
exec dbo.Stock_ajouter 1, 5;
exec dbo.Stock_ajouter 2, 7;
select ProduitId, Quantite from dbo.Stock order by ProduitId;
GO
