-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
create or alter procedure dbo.Tache_finir @Id int as
begin
    set nocount on; set xact_abort on;
    declare @essai int = 1;
    while 1 = 1
    begin
        begin try
            begin tran;
            update dbo.Tache set Etat = 'F' where Id = @Id;
            commit;
            return 0;
        end try
        begin catch
            if @@trancount > 0 rollback;
            if error_number() not in (1205, 3960) or @essai >= 3 throw;
            set @essai += 1;
            waitfor delay '00:00:00.200';
        end catch;
    end;
end;
GO
exec dbo.Tache_finir 3;
select Id, Etat from dbo.Tache where Id = 3;
GO
