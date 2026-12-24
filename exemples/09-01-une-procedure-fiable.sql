-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
create or alter procedure dbo.Commande_annuler @CommandeId int as
begin
    set nocount on;
    set xact_abort on;
    begin try
        begin tran;
        update dbo.Commande set Statut = 'ANNULEE'
        where CommandeId = @CommandeId and Statut = 'NOUVELLE';
        if @@rowcount = 0
            throw 50010, N'Commande introuvable ou déjà traitée.', 1;
        commit;
    end try
    begin catch
        if @@trancount > 0 rollback;
        throw;
    end catch;
end;
GO
