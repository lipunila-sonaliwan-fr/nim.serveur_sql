-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Erreurs;
create table dbo.Erreurs(Quand datetime2 default sysdatetime(), Numero int,
                         Procedure_ sysname null, Ligne int, Texte nvarchar(2048));
GO
create or alter procedure dbo.Diviser @a int, @b int as
begin
    set nocount on; set xact_abort on;
    begin try
        begin tran;
        select @a / @b as Resultat;
        commit;
    end try
    begin catch
        if @@trancount > 0 rollback;
        insert dbo.Erreurs(Numero, Procedure_, Ligne, Texte)
        values (error_number(), error_procedure(), error_line(), error_message());
        throw;
    end catch;
end;
GO
exec dbo.Diviser 1, 0;
GO
select Numero, Procedure_, Ligne, Texte from dbo.Erreurs;
GO
