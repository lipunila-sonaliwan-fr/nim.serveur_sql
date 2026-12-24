-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
create or alter procedure dbo.Remise_calculer @ClientId int, @Taux decimal(4,2) output as
begin
    set nocount on;
    set @Taux = 0;
    if not exists (select 1 from dbo.Client where ClientId = @ClientId) return;
    declare @nb int = (select count(*) from dbo.Commande where ClientId = @ClientId);
    if @nb >= 20 begin set @Taux = 10; return; end;
    if @nb >= 5  set @Taux = 5;
end;
GO
declare @t decimal(4,2);
exec dbo.Remise_calculer @ClientId = 101, @Taux = @t output;
select @t as Taux;
GO
