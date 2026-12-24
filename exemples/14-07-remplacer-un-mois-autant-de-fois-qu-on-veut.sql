-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Bilan;
create table dbo.Bilan(Mois date, Statut varchar(10), Nb int, primary key (Mois, Statut));
GO
create or alter procedure dbo.Bilan_calculer @Mois date as
begin
    set nocount on; set xact_abort on;
    select Statut, count(*) as Nb into #b from dbo.Commande
    where Jour >= @Mois and Jour < dateadd(month, 1, @Mois) group by Statut;
    begin tran;
    delete dbo.Bilan where Mois = @Mois;
    insert dbo.Bilan(Mois, Statut, Nb) select @Mois, Statut, Nb from #b;
    commit;
end;
GO
exec dbo.Bilan_calculer '20250601';
exec dbo.Bilan_calculer '20250601';
select Mois, Statut, Nb from dbo.Bilan order by Statut;
GO
